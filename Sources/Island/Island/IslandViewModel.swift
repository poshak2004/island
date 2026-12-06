import AppKit
import IslandCore
import Observation
import SwiftUI

/// Drives the Island UI: combines activity state, presentation state, geometry and preferences.
/// Owns hover-intent / collapse timing. Features never touch this type directly.
@MainActor
@Observable
final class IslandViewModel {
    let manager: ActivityManager
    let settings: IslandSettings
    let accessibility: AccessibilityMonitor
    @ObservationIgnored var commands: CommandRouter
    /// One sink for the whole life of the Island: a new closure on every root pass would make every
    /// view that reads `islandCommands` re-render along with it.
    @ObservationIgnored private(set) var commandSink = IslandCommandSink { _ in }
    /// AirPods connection animation (separate component; the Island only reads its reveal state).
    @ObservationIgnored var airPods: AirPodsConnectionAnimator?
    /// The home surface (pins, suggestions). Set by the composition root.
    @ObservationIgnored var home: HomeModel?
    /// Home is open on top of live activities (via the house tab), until the Island closes.
    private(set) var showsHome = false
    /// Opened from the keyboard (the Island shortcut): it takes key focus so Tab, Space and the arrow
    /// keys work, and closes with Escape, the shortcut again, or a click outside.
    private(set) var keyboardFocused = false

    private(set) var presentation = IslandPresentation()
    private(set) var geometry: NotchGeometry?
    var searchHeight: CGFloat = 0
    /// Measured natural height of each expanded layout (content only), learned from the live view.
    private(set) var measuredContent: [ExpandedStyle: CGFloat] = [:]
    /// Bumped on every mode change; useful for diagnostics and tests.
    private(set) var transitionCount = 0
    private(set) var isAnimating = false

    @ObservationIgnored private var hoverWork: DispatchWorkItem?
    @ObservationIgnored private var collapseWork: DispatchWorkItem?
    @ObservationIgnored private var transientWork: DispatchWorkItem?
    @ObservationIgnored private var animationEndWork: DispatchWorkItem?
    /// Heights measured while the Island was mid-morph, applied when it settles.
    @ObservationIgnored private var pendingHeights: [ExpandedStyle: CGFloat] = [:]
    @ObservationIgnored private(set) var mouseInside = false
    @ObservationIgnored var onModeChange: ((IslandMode) -> Void)?
    /// Pointer entered/left the Island (after debouncing). Features use it, e.g. pause-on-hover.
    @ObservationIgnored var onPointerChange: ((Bool) -> Void)?
    /// Recent input → mode transitions (diagnostics; shown in the debug dump).
    @ObservationIgnored private(set) var trace: [String] = []
    private func note(_ s: String) {
        trace.append(String(format: "%.3f ", Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 100)) + s)
        if trace.count > 40 { trace.removeFirst(trace.count - 40) }
    }

    init(manager: ActivityManager, settings: IslandSettings, accessibility: AccessibilityMonitor, commands: CommandRouter) {
        self.manager = manager
        self.settings = settings
        self.accessibility = accessibility
        self.commands = commands
        presentation.hoverExpansionEnabled = settings.hoverExpansion
        commandSink = IslandCommandSink { [weak self] c in self?.commands.perform(c) }
        observeActivities()
    }

    // MARK: Derived state

    var mode: IslandMode { presentation.mode }
    var primary: Activity? { manager.primary }
    var secondaries: [Activity] { manager.secondaries }

    var metrics: IslandMetrics {
        IslandMetrics(
            notchSize: geometry?.notchSize ?? CGSize(width: DisplayResolver.virtualNotchWidth, height: 32),
            hasNotch: geometry?.hasNotch ?? false,
            scale: 1, // designed size, locked: other sizes broke the layout's proportions
            expandedCornerRadius: settings.cornerRadius
        )
    }

    var compactStyle: CompactStyle { ActivityPresentation.compactStyle(for: primary, showsTitle: settings.compactShowsTitle) }
    /// Secondary activities shown inside the compact Island.
    var minimals: [Activity] { mode == .compact ? Array(secondaries.prefix(IslandMetrics.maxMinimals)) : [] }
    var horizontalOffset: CGFloat { metrics.horizontalOffset(mode: mode, compact: compactStyle, minimals: minimals.count) }
    var isShowingHome: Bool { primary == nil || showsHome }
    var expandedStyle: ExpandedStyle { showsHome ? .home : ActivityPresentation.expandedStyle(for: primary) }

    func showHome(_ on: Bool) {
        guard showsHome != on else { return }
        withAnimation(IslandAnimation.contentChange(reduceMotion: reduceMotion)) { showsHome = on }
    }

    var islandSize: CGSize {
        metrics.size(mode: mode, compact: compactStyle, expanded: expandedStyle, searchHeight: searchHeight,
                     measuredContent: measuredContent[expandedStyle], minimals: minimals.count)
    }


    // HIG › Settings: follow the system's accessibility settings rather than duplicate them. The
    // force switches remain only for QA in debug builds.
    #if DEBUG
    var reduceMotion: Bool { settings.forceReduceMotion || accessibility.reduceMotion }
    var reduceTransparency: Bool { settings.forceReduceTransparency || accessibility.reduceTransparency }
    var highContrast: Bool { settings.forceHighContrast || accessibility.increaseContrast }
    #else
    var reduceMotion: Bool { accessibility.reduceMotion }
    var reduceTransparency: Bool { accessibility.reduceTransparency }
    var highContrast: Bool { accessibility.increaseContrast }
    #endif

    /// Everything the Core Animation surface needs to draw the current state.
    var surfaceGeometry: IslandSurfaceView.Geometry {
        let m = metrics, size = islandSize
        let ear = m.topEarRadius(mode: mode)
        let open = mode == .expanded || mode == .search
        let compactGlass = mode == .compact && settings.compactGlass
        // Reading surfaces (teleprompter) stay solid black: busy content behind glass hurts legibility.
        let rawGlass = reduceTransparency || (open && primaryPinsExpansion) ? 0 : (open || compactGlass ? settings.glassIntensity : 0)
        // Increase Contrast: keep a mostly dark backing so busy backgrounds can't wash out the text.
        let glass = highContrast ? min(rawGlass, Self.highContrastGlassCap) : rawGlass
        // Clear Liquid Glass with Apple's dimming layer (~35% at full intensity) keeps the Island light
        // and see-through while text stays legible; Increase Contrast keeps the denser regular glass.
        let clear = glass > 0 && !highContrast && (open || compactGlass)
        let dimming: CGFloat = glass == 0 ? 1 : (compactGlass && !open ? 0.42 - glass * 0.2
            : clear ? 1 - glass * Self.clearGlassDimRange : 1 - glass * 0.45)
        return IslandSurfaceView.Geometry(
            width: size.width + 2 * ear, height: max(size.height, 0.5), earRadius: ear,
            bottomRadius: m.bottomCornerRadius(mode: mode, height: size.height), offsetX: horizontalOffset,
            glass: glass, clearGlass: clear, dimming: dimming, visible: mode != .idle || m.hasNotch, highContrast: highContrast)
    }

    static let highContrastGlassCap: CGFloat = 0.4
    /// Full glass leaves 1 − 0.5 = 50% dimming: still clear, but it stays dark over white pages instead
    /// of turning light grey (which read as a shadow moving with the shape).
    static let clearGlassDimRange: CGFloat = 0.5

    var morphAnimation: Animation { IslandAnimation.morph(reduceMotion: reduceMotion, speed: settings.animationSpeed) }

    /// Window-local hit rect (anchor-relative, y downward).
    var hitRect: CGRect { metrics.hitRect(islandSize: islandSize, offset: horizontalOffset, mode: mode) }

    // MARK: Geometry

    func updateGeometry(_ g: NotchGeometry?) { geometry = g }

    /// Called by the expanded layout with its natural content height. Ignores sub-point jitter.
    func reportContentHeight(_ h: CGFloat, for style: ExpandedStyle) {
        guard h.isFinite, h > 0 else { return }
        let rounded = h.rounded(.up)
        if let old = measuredContent[style], abs(old - rounded) < 1 { pendingHeights[style] = nil; return }
        // Mid-morph, content swapping in and out reports in-between heights; retargeting the spring on
        // each one made the outline wobble. Keep the latest and apply it once the motion settles.
        if isAnimating, measuredContent[style] != nil {
            pendingHeights[style] = rounded
            return
        }
        withAnimation(morphAnimation) { measuredContent[style] = rounded }
    }

    private func applyPendingHeights() {
        guard !pendingHeights.isEmpty else { return }
        let pending = pendingHeights
        pendingHeights = [:]
        withAnimation(morphAnimation) { for (style, h) in pending { measuredContent[style] = h } }
    }

    // MARK: Input

    func mouseInsideChanged(_ inside: Bool) {
        guard inside != mouseInside else { return }
        mouseInside = inside
        note("pointer \(inside ? "in" : "out")")
        onPointerChange?(inside)
        hoverWork?.cancel()
        if inside {
            collapseWork?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.apply(.hoverBegan) }
            hoverWork = work
            let delay = mode == .compact || mode == .idle ? settings.hoverDelay : 0
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        } else {
            guard presentation.hovering || mode == .expanded else { return }
            let work = DispatchWorkItem { [weak self] in self?.apply(.hoverEnded) }
            hoverWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + settings.collapseDelay, execute: work)
        }
    }

    func click() { apply(.click) }
    func clickOutside() { apply(.clickOutside) }
    func escape() {
        if welcomePending { return completeWelcome() }
        apply(.escape)
    }

    /// The Island shortcut: open with keyboard focus, or close if it's already open that way.
    func toggleWithKeyboard() {
        if keyboardFocused, mode == .expanded {
            keyboardFocused = false
            collapse()
            return
        }
        keyboardFocused = true
        if mode == .expanded {
            onModeChange?(mode) // already open (hover): take focus now
        } else {
            expand()
        }
    }

    /// ← / → while the Island has keyboard focus: step through the live activities.
    func stepActivity(forward: Bool) {
        guard manager.ordered.count > 0 else { return }
        if showsHome { showHome(false); return }
        forward ? manager.selectNext() : manager.selectPrevious()
    }

    /// The first-run welcome is on screen: it stays open until Done (or Escape).
    var welcomePending: Bool { !settings.hasCompletedWelcome && isShowingHome }

    func completeWelcome() {
        settings.hasCompletedWelcome = true
        collapse()
    }

    /// First launch: open on Home so the welcome is the first thing people see.
    func presentWelcomeIfNeeded() {
        guard !settings.hasCompletedWelcome else { return }
        showHome(true)
        expand()
    }
    func toggleSearch() { apply(.toggleSearch) }
    func expand() { apply(.expand) }
    func collapse() { apply(.collapse) }

    func presentTransient(seconds: TimeInterval) {
        guard !settings.quietMode else { return } // quiet: nothing opens the Island by itself
        apply(.presentTransient)
        transientWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.apply(.transientEnded) }
        transientWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    func settingsChanged() {
        presentation.hoverExpansionEnabled = settings.hoverExpansion
    }

    func apply(_ input: IslandInput) {
        var next = presentation
        next.hoverExpansionEnabled = settings.hoverExpansion
        // Keyboard-opened needs no pin: an explicit expand is never closed by the pointer leaving,
        // while Escape, the shortcut and clicking outside still close it.
        next.pinsExpansion = primaryPinsExpansion || welcomePending
        next.handle(input)
        if !next.isExpanded { keyboardFocused = false }
        guard next != presentation else { return }
        let modeChanged = next.mode != presentation.mode
        note("\(input) → \(next.mode.rawValue)\(modeChanged ? "" : " (same)")")
        let opening = !presentation.isExpanded && next.isExpanded
        let closing = presentation.isExpanded && !next.isExpanded
        _ = (opening, closing)
        // The outline springs in Core Animation (IslandSurfaceView); SwiftUI only fades content.
        withAnimation(IslandAnimation.contentChange(reduceMotion: reduceMotion)) {
            presentation = next
            if next.mode == .idle || next.mode == .compact { showsHome = false } // search keeps you on Home
        }
        if modeChanged {
            transitionCount += 1
            markAnimating()
            if next.mode == .expanded, settings.hapticFeedback {
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            }
            #if DEBUG
            if ProcessInfo.processInfo.environment["ISLAND_TRACE"] != nil { NSLog("Island mode → %@ (%@)", next.mode.rawValue, String(describing: input)) }
            #endif
            onModeChange?(next.mode)
        }
        scheduleAutoCollapse()
    }

    private func scheduleAutoCollapse() {
        collapseWork?.cancel()
        guard settings.autoCollapse, presentation.mode == .expanded, presentation.reason == .click, !mouseInside else { return }
        let work = DispatchWorkItem { [weak self] in self?.apply(.autoCollapse) }
        collapseWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + settings.autoCollapseDelay, execute: work)
    }

    private func markAnimating() {
        isAnimating = true
        animationEndWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.isAnimating = false
            self?.applyPendingHeights()
        }
        animationEndWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6 / settings.animationSpeed, execute: work)
    }

    private func observeActivities() {
        manager.onChange = { [weak self] in self?.activitiesChanged() }
        activitiesChanged()
    }

    /// Synchronous, so the presentation can never drift from the activity state.
    /// Reading surfaces stay open while you work (see `IslandPresentation.pinsExpansion`).
    var primaryPinsExpansion: Bool {
        if case .teleprompter(let t) = primary?.content { return t.state != .finished }
        return false
    }

    private func activitiesChanged() {
        presentation.pinsExpansion = primaryPinsExpansion
        let has = manager.primary != nil
        if has != presentation.hasActivity { apply(.activityAvailabilityChanged(hasActivity: has)) }
    }
}
