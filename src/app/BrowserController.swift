import AppKit
import Combine
import SwiftUI

// One browser window: its sidebar, the space it shows and the CEF tab
// windows it holds. A tab is a separate frameless CEF window attached as a
// child of the window, so only the active tab's window is visible and it
// tracks the content area. What every window shares (spaces, tabs, pages)
// is in BrowserStore (Windows.swift); the properties below forward to it so
// the code reads as it did with one window.
final class BrowserController: NSObject, ObservableObject, NSWindowDelegate,
    ChaTabDelegate
{
    let store: BrowserStore
    private var storeChange: AnyCancellable?

    var spaces: [SpaceData] { get { store.spaces } set { store.spaces = newValue } }
    // Shown by this window only (a space is in one window at most).
    @Published var activeSpaceID: UUID
    // The visible space open before the secret one, to go back to.
    var lastVisibleSpaceID: UUID?
    // Favourites are shared by every space, as in Arc.
    var favorites: [TabData] { get { store.favorites } set { store.favorites = newValue } }
    var archive: [ArchivedTab] { get { store.archive } set { store.archive = newValue } }
    var profiles: [ProfileData] { get { store.profiles } set { store.profiles = newValue } }
    var favicons: [UUID: NSImage] { get { store.favicons } set { store.favicons = newValue } }
    var loadingTabs: Set<UUID> { get { store.loadingTabs } set { store.loadingTabs = newValue } }
    /// Tabs Claude worked on in the last few seconds (a sparkle on their row).
    var claudeTabs: Set<UUID> { get { store.claudeTabs } set { store.claudeTabs = newValue } }
    // What tabs play (Media.swift): the sidebar's speakers and mini player.
    var media: [UUID: MediaState] { get { store.media } set { store.media = newValue } }
    var lastPlayedTab: UUID? { get { store.lastPlayedTab } set { store.lastPlayedTab = newValue } }
    // The Boost editor (Boosts.swift): the site it edits, its panel, Zap mode.
    @Published var boostSite: String?
    var boostPanel: NSPanel?
    var routingPanel: NSPanel?
    // The hidden sidebar peeking out at the left edge (SidebarPeek.swift).
    var sidebarPeek: NSPanel?
    var sidebarPeekTimer: Timer?
    // "Copied" and the like, over the page's bottom (TabActions.swift).
    @Published var toastText: String?
    var toastSymbol = "checkmark.circle.fill"
    var toastPanel: NSPanel?
    var extensionsPanel: NSPanel?
    var lastExtensionPopup: String?
    var syncPanel: NSPanel?
    #if CHA_SYNC
    var sync: ChaSync? { get { store.sync } set { store.sync = newValue } }
    #endif
    // Search All Tabs (TabSearch.swift): pages' text asked of the renderer.
    var pageTextRequests: [String: (String) -> Void] {
        get { store.pageTextRequests }
        set { store.pageTextRequests = newValue }
    }
    @Published var zapping = false
    var miniPlayerDismissed: Set<UUID> {
        get { store.miniPlayerDismissed }
        set { store.miniPlayerDismissed = newValue }
    }
    @Published var sidebarVisible = true
    @Published var isFullscreen = false
    /// A page in full screen (its video's ⛶): which tab, and what to put
    /// back when it leaves — the window's full screen, the sidebar.
    var pageFullscreen: (tab: UUID, windowWasFullscreen: Bool, sidebarWasVisible: Bool)?
    @Published var addressText = ""
    @Published var focusAddressToken = 0  // Bumped to move focus to the field.
    @Published var commandQuery = "" { didSet { refreshCommandResults() } }
    @Published var commandResults: [CommandResult] = []
    @Published var commandSelection = 0
    @Published var canGoBack = false
    @Published var canGoForward = false

    // What the sidebar shows in place of the space's tabs.
    enum SidebarPage: Equatable {
        case tabs
        case editSpace(UUID, isNew: Bool)
        case downloads
    }
    @Published var sidebarPage: SidebarPage = .tabs
    @Published var slidingToDownloads = false

    // Space paging: how far the space's page is dragged sideways (points,
    // positive = towards the previous space) and which space sits next to it.
    @Published var pageOffset: CGFloat = 0
    @Published var pageNeighbor: (left: UUID?, right: UUID?) = (nil, nil)
    var pageAnimating = false
    var pageGeneration = 0

    @Published var sidebarWidth: CGFloat = 225
    static let minSidebarWidth: CGFloat = 180
    static let maxSidebarWidth: CGFloat = 420
    static let contentInset: CGFloat = 8
    // Unpinned tabs left alone this long go to the archive at launch.
    static let archiveAfter: TimeInterval = 12 * 3600
    // Pages switch without fading (the stress checks: off screen a fade
    // only ends with the next event, so every check would see one midway).
    static var instantPages = false

    var window: NSWindow!
    var sidebarView: NSView?
    private var tintView: NSView?  // The space's colour behind everything.
    private var contentWell: NSView?  // Drops a shadow under the page card.
    // Made in showWindow, once the sidebar view exists. (It used to be a
    // lazy var: the window's saved frame was restored before the sidebar
    // existed, the resize asked for the constraint, and it was made with no
    // view — the sidebar's width was then held by nothing and the page and
    // the sidebar drifted apart.)
    var sidebarWidthConstraint: NSLayoutConstraint?
    // Slides the sidebar out to the left (−width) and back.
    var sidebarLeadingConstraint: NSLayoutConstraint?
    var sidebarAnimating = false
    static let sidebarDuration: TimeInterval = 0.15
    var commandPanel: CommandPanel?
    var findPanel: CommandPanel?
    var peek: PeekController?
    var peekKeyMonitor: Any?
    let find = FindModel()
    var commandMode: CommandMode = .newTab
    var commandBarOpens = 0  // How many times it opened (the checks).
    @Published var commandFocusToken = 0  // Bumped to focus and select the field.
    var commandKeyMonitor: Any?
    // ⌃Tab: the tabs in recent order while ⌃ is held, and where it is.
    var recentTabsMonitor: Any?
    var recentCycle: [UUID]?
    var recentCycleIndex = 0
    var recentCycleSpace: UUID?
    var keepRecency = false
    var pinning = false
    var swipeMonitor: Any?
    var swipe = SwipeTracker()
    private var appearanceObservation: NSKeyValueObservation?
    // Every window's pages, by tab (the window holding one is its delegate).
    var liveTabs: [UUID: ChaTab] { store.liveTabs }
    var tabIDsByObject: [ObjectIdentifier: UUID] { store.tabIDsByObject }
    // Pages visited, for the command bar.
    var history: History { store.history }
    // Pages' text, for Search All Tabs (TabSearch.swift).
    var tabText: TabTextStore { store.tabText }

    // The first window: the state on disk.
    override convenience init() {
        self.init(store: BrowserStore(), spaceID: nil)
    }

    // A window on |spaceID|, or on the saved space for the first one.
    init(store: BrowserStore, spaceID: UUID?) {
        self.store = store
        let state = store.launchState
        let saved = spaceID ?? state.activeSpaceID
        // The secret space never opens by itself: a launch starts in a
        // visible one.
        let visible = store.spaces.filter { !$0.isSecret }
        activeSpaceID =
            visible.contains { $0.id == saved } ? saved! : visible[0].id
        sidebarWidth = CGFloat(state.sidebarWidth ?? 225)
        super.init()
        sidebarFraction = CGFloat(state.sidebarFraction ?? Double(sidebarWidth) / 1280)
        // Every window's sidebar follows the shared state.
        storeChange = store.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        store.add(self)
    }

    // MARK: - Window

    // |frame|: where a window other than the first goes (restored, or
    // cascaded from the one in front).
    func showWindow(frame: NSRect? = nil) {
        let isFirst = store.windows.first === self
        let window = BrowserWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 820),
            styleMask: [
                .titled, .closable, .miniaturizable, .resizable,
                .fullSizeContentView,
            ],
            backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.title = "cha"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 700, height: 420)
        // Arc's window moves by any empty part of the sidebar.
        window.isMovableByWindowBackground = true

        let background = NSVisualEffectView()
        background.material = .sidebar
        background.blendingMode = .behindWindow
        background.state = .followsWindowActiveState
        window.contentView = background

        // Arc washes the whole window in the space's colour and sets the page
        // on top of it as a card; both live under the sidebar.
        let tint = NSView(frame: background.bounds)
        tint.layer = CAGradientLayer()  // Layer-hosting: the layer comes first.
        tint.wantsLayer = true
        tint.autoresizingMask = [.width, .height]
        background.addSubview(tint)
        tintView = tint

        let well = NSView()
        well.wantsLayer = true
        well.layer?.cornerRadius = Self.contentCornerRadius
        well.layer?.shadowColor = NSColor.black.cgColor
        well.layer?.shadowOpacity = 0.22
        well.layer?.shadowRadius = 14
        well.layer?.shadowOffset = CGSize(width: 0, height: -3)
        background.addSubview(well)
        contentWell = well

        let sidebar = NSHostingView(rootView: SidebarView(controller: self))
        let widthConstraint = sidebar.widthAnchor.constraint(equalToConstant: sidebarWidth)
        sidebarWidthConstraint = widthConstraint
        let leading = sidebar.leadingAnchor.constraint(equalTo: background.leadingAnchor)
        sidebarLeadingConstraint = leading
        // The width is ours (sidebarWidth, which follows the window); left to
        // itself the hosting view pins its width to the SwiftUI content's
        // size, wins against the width constraint, and the page and the
        // sidebar drift apart when the window is resized.
        sidebar.sizingOptions = []
        sidebarView = sidebar
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(sidebar)
        NSLayoutConstraint.activate([
            leading,
            sidebar.topAnchor.constraint(equalTo: background.topAnchor),
            sidebar.bottomAnchor.constraint(equalTo: background.bottomAnchor),
            widthConstraint,
        ])

        if Diagnostics.headless || Diagnostics.screenMissing {
            if Diagnostics.screenMissing {
                NSLog("SCREEN %d is not connected: running off screen", Diagnostics.screenIndex ?? -1)
            }
            if let frame { window.setFrame(NSRect(origin: window.frame.origin, size: frame.size), display: false) }
            window.setFrameOrigin(Diagnostics.offscreenOrigin)
            window.orderFront(nil)
        } else if let index = Diagnostics.screenIndex {
            let screens = NSScreen.screens
            let screen = screens[index].visibleFrame
            let size = NSSize(
                width: min(1280, screen.width - 40), height: min(820, screen.height - 40))
            window.setFrame(
                NSRect(
                    x: screen.midX - size.width / 2, y: screen.midY - size.height / 2,
                    width: size.width, height: size.height), display: false)
            // Not active, it would sit under whatever is on that display;
            // a check needs it in view (and its pages painting).
            if Diagnostics.loud {
                window.makeKeyAndOrderFront(nil)
            } else {
                window.level = .floating
                window.orderFront(nil)
            }
            NSLog(
                "SCREEN %d of %d: window at %@ on %@", index, screens.count,
                NSStringFromRect(window.frame), window.screen?.localizedName ?? "-")
        } else {
            if let frame {
                window.setFrame(frame, display: false)
            } else if window.frame.origin == .zero {
                window.center()
            }
            window.makeKeyAndOrderFront(nil)
        }
        self.window = window
        // Only now, with the sidebar in place, may resizes reach us; the
        // saved frame is restored here for the same reason.
        window.delegate = self
        // A check run must not move the real window's saved frame. The
        // other windows keep theirs in the saved state.
        if isFirst, !Diagnostics.quiet, ProcessInfo.processInfo.environment["CHA_TEST"] == nil {
            window.setFrameAutosaveName("cha.main")
        }
        followWindowWidth()
        window.placeTrafficLights()
        if isFirst { Diagnostics.mark("window") }
        applySpaceTint()
        installSwipeMonitor()
        installRecentTabsMonitor()
        if isFirst {
            #if CHA_SYNC
            sync = ChaSync(controller: self)
            #endif
            installReopen()
            // Spaces' own profiles get ready while the first page loads.
            for profile in profiles { ChaTab.prepareProfile(profile.id.uuidString) }
        }
        window.acceptsMouseMovedEvents = true
        appearanceObservation = window.observe(\.effectiveAppearance) { [weak self] _, _ in
            DispatchQueue.main.async { self?.applySpaceTint(animated: false) }
        }

        activateTab(activeSpace.activeTabID)
    }

    static let contentCornerRadius: CGFloat = 12

    // Where a tab's window sits, in the main window's own coordinates.
    // The page is a card with a margin and rounded corners, in a window and
    // in full screen alike, while the sidebar shows. Full screen with the
    // sidebar hidden is the page alone: every edge, no corners.
    var pageFillsScreen: Bool { isFullscreen && !sidebarVisible }

    var contentLocalRect: NSRect {
        guard let content = window?.contentView else { return .zero }
        let inset = pageFillsScreen ? 0 : Self.contentInset
        let left = sidebarVisible ? sidebarWidth : inset
        return NSRect(
            x: left, y: inset,
            width: max(content.bounds.width - left - inset, 100),
            height: max(content.bounds.height - 2 * inset, 100))
    }

    var pageCornerRadius: CGFloat { pageFillsScreen ? 0 : Self.contentCornerRadius }

    // Corners and shadow follow the mode, on the card and every page.
    func applyPageShape() {
        contentWell?.layer?.cornerRadius = pageCornerRadius
        contentWell?.layer?.shadowOpacity = pageFillsScreen ? 0 : 0.22
        for tab in ownTabs.values { tab.setCornerRadius(pageCornerRadius) }
    }

    // The same rectangle in screen coordinates, where a CEF window lives.
    var contentScreenRect: NSRect {
        guard window != nil else { return .zero }
        return window.convertToScreen(contentLocalRect)
    }

    func layoutActiveTab() {
        layoutContentWell()
        repositionFindBar()
        repositionBoostPanel()
        peek?.layout()
        guard let id = activeSpace.activeTabID, let tab = liveTabs[id],
            let native = tab.nativeWindow
        else { return }
        native.setFrame(pageFrame(for: id), display: true)
        if let partner = splitPartner(id), let other = liveTabs[partner]?.nativeWindow {
            other.setFrame(pageFrame(for: partner), display: true)
        }
    }

    // The shadow needs a path of its own: the well itself is transparent, the
    // page's own window covers it.
    private func layoutContentWell() {
        guard let well = contentWell else { return }
        let rect = contentLocalRect
        well.frame = rect
        let radius = pageCornerRadius
        well.layer?.shadowPath =
            CGPath(
                roundedRect: CGRect(origin: .zero, size: rect.size),
                cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    var isDark: Bool {
        (window?.effectiveAppearance ?? NSApp.effectiveAppearance)
            .bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    // The window wears the active space's colour, as Arc's does; during a
    // swipe it is a blend of the two spaces.
    func applySpaceTint(_ theme: SpaceTheme? = nil, animated: Bool = true) {
        guard let gradient = tintView?.layer as? CAGradientLayer else { return }
        let tint = (theme ?? activeSpace.theme).color
        CATransaction.begin()
        if animated {
            CATransaction.setAnimationDuration(0.25)
        } else {
            CATransaction.setDisableActions(true)
        }
        let (top, bottom): (CGFloat, CGFloat) = isDark ? (0.42, 0.20) : (0.50, 0.26)
        gradient.colors = [
            tint.withAlphaComponent(top).cgColor,
            tint.withAlphaComponent(bottom).cgColor,
        ]
        gradient.startPoint = CGPoint(x: 0, y: 1)
        gradient.endPoint = CGPoint(x: 1, y: 0)
        CATransaction.commit()
    }

    func windowDidResize(_ notification: Notification) {
        followWindowWidth()
        layoutActiveTab()
        browserWindow?.placeTrafficLights()
    }
    func windowDidMove(_ notification: Notification) { layoutActiveTab() }

    var browserWindow: BrowserWindow? { window as? BrowserWindow }

    // The traffic lights go with the sidebar in a window. In full screen
    // they stay: macOS shows them with the menu bar when the pointer reaches
    // the top.
    func updateTrafficLights() {
        browserWindow?.trafficLightsHidden = !isFullscreen && !sidebarVisible
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        isFullscreen = true
        updateTrafficLights()
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        isFullscreen = true
        updateTrafficLights()
        applyPageShape()
        layoutActiveTab()
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        isFullscreen = false
        applyPageShape()
    }

    // MARK: Full screen, animated by us

    // macOS animates only the main window; the page is a window of its own
    // and used to jump into place afterwards, flashing. With a custom
    // animation the window grows to the screen in 250 ms and every step lays
    // the page out again (windowDidResize), so they move as one.
    static let fullscreenDuration: TimeInterval = 0.25
    private static var frameBeforeFullscreen: [ObjectIdentifier: NSRect] = [:]

    func customWindowsToEnterFullScreen(for window: NSWindow) -> [NSWindow]? { [window] }
    func customWindowsToExitFullScreen(for window: NSWindow) -> [NSWindow]? { [window] }

    func window(
        _ window: NSWindow, startCustomAnimationToEnterFullScreenWithDuration duration: TimeInterval
    ) {
        Self.frameBeforeFullscreen[ObjectIdentifier(window)] = window.frame
        let screen = (window.screen ?? NSScreen.main ?? NSScreen.screens[0]).frame
        let level = window.level
        window.level = .mainMenu + 1  // Above the menu bar while it grows.
        window.styleMask.insert(.fullScreen)
        isFullscreen = true
        applyPageShape()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.fullscreenDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            window.animator().setFrame(screen, display: true)
        } completionHandler: { [weak self] in
            window.level = level
            self?.layoutActiveTab()
        }
    }

    func window(
        _ window: NSWindow, startCustomAnimationToExitFullScreenWithDuration duration: TimeInterval
    ) {
        let target = Self.frameBeforeFullscreen[ObjectIdentifier(window)] ?? window.frame
        window.styleMask.remove(.fullScreen)
        isFullscreen = false
        applyPageShape()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.fullscreenDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            window.animator().setFrame(target, display: true)
        } completionHandler: { [weak self] in
            self?.layoutActiveTab()
            self?.browserWindow?.placeTrafficLights()
        }
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        isFullscreen = false
        applyPageShape()
        layoutActiveTab()
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        isFullscreen = false
        // The window left full screen (⌃⌘F, the green button) under a page
        // that was in it: the page leaves too.
        if let page = pageFullscreen {
            pageFullscreen = nil
            if page.sidebarWasVisible, !sidebarVisible { toggleSidebar(animated: false) }
            liveTabs[page.tab]?.executeJavaScript("document.fullscreenElement && document.exitFullscreen()")
        }
        updateTrafficLights()
        applyPageShape()
        layoutActiveTab()
    }

    // ⌘N, the Dock, hop: the main window in front. It is put back on a screen
    // if its saved place is on none (a monitor since unplugged or asleep).
    func showMainWindow() {
        guard !isQuitting, let window else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        if !Diagnostics.quiet,
            !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(window.frame) })
        {
            let mouse = NSEvent.mouseLocation
            let screen = (NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main ?? NSScreen.screens[0])
                .visibleFrame
            var frame = window.frame
            frame.size.width = min(frame.width, screen.width)
            frame.size.height = min(frame.height, screen.height)
            frame.origin = NSPoint(x: screen.midX - frame.width / 2, y: screen.midY - frame.height / 2)
            window.setFrame(frame, display: true)
        }
        if Diagnostics.quiet {
            window.orderFront(nil)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
        layoutActiveTab()
        if let id = activeTabID { showOnly(tabID: id) }
        NSLog("WINDOW shown")
    }

    // Activated with no window on screen (hop, the Dock, ⌘-Tab): show it.
    // Activated with the window on another desktop (cha in full screen, the
    // user on another desktop): go there. macOS follows the key window, which
    // is often the page's own window, and that one, a transient child, never
    // took it there: cha came forward with nothing of it on screen (seen from
    // hop and the Dock, 2026-11-25).
    func installReopen() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak store] _ in
            // One observer for the app (the first window installs it): with
            // no window on screen the one in front comes back.
            guard let store, !store.isQuitting, let front = store.front, let window = front.window
            else { return }
            let shown = store.windows.contains { $0.window?.isVisible == true && $0.window?.isMiniaturized == false }
            if !shown {
                front.showMainWindow()
            } else if !window.isOnActiveSpace {
                Diagnostics.tabLog("activated on another desktop: going to cha's window")
                window.makeKeyAndOrderFront(nil)
                front.activeTab?.focus()
            }
        }
    }

    // Closing the only window quits, the same way ⌘Q does; with others
    // open only this one goes (Windows.swift).
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard store.windows.count > 1, store.windows.contains(where: { $0 === self }) else {
            NSApp.terminate(nil)
            return false
        }
        closeThisWindow()
        return true
    }

    // A closed window lets go of the shared state and of its views, which
    // hold this controller (it would go on redrawing an unseen sidebar).
    func windowWillClose(_ notification: Notification) {
        guard !store.windows.contains(where: { $0 === self }) else { return }
        storeChange = nil
        appearanceObservation = nil
        DispatchQueue.main.async { [window] in
            window?.delegate = nil
            window?.contentView = nil
        }
    }

    // MARK: - Quitting

    var isQuitting: Bool { store.isQuitting }
    var pendingCloses: Int {
        get { store.pendingCloses }
        set { store.pendingCloses = newValue }
    }

    // ⌘Q: every window and page (BrowserStore.prepareToQuit).
    func prepareToQuit(_ completion: @escaping () -> Void) {
        store.prepareToQuit(completion)
    }

    func finishQuit() { store.finishQuit() }

    // MARK: - Tabs

    var activeSpace: SpaceData {
        get { spaces.first { $0.id == activeSpaceID } ?? spaces[0] }
        set {
            guard let index = spaces.firstIndex(where: { $0.id == newValue.id })
            else { return }
            spaces[index] = newValue
            scheduleSave()
        }
    }

    var activeTabID: UUID? { activeSpace.activeTabID }

    // New tabs go to the top of today's list, as in Arc.
    func newTab(url: String = "about:blank", pinned: Bool = false) {
        if ChaTab.isExternalURL(url) {
            ExternalLinks.handle(url, userGesture: true)  // no empty tab for another app's link
            return
        }
        var space = activeSpace
        let tab = TabData(url: url, isPinned: pinned)
        let firstUnpinned = space.tabs.firstIndex { !$0.isPinned } ?? space.tabs.count
        space.tabs.insert(tab, at: firstUnpinned)
        activeSpace = space
        activateTab(tab.id)  // makes it the active one, leaving the old tab properly
        if url == "about:blank" { focusAddressBar() }
    }

    func activateTab(_ id: UUID?, transition: PageTransition = .fade) {
        // A tab of a space another window shows opens there, in front.
        if let id, let home = spaceContaining(id)?.id, let other = otherWindow(showing: home) {
            other.bringToFront()
            other.activateTab(id, transition: transition)
            return
        }
        if id != activeTabID {
            endPageFullscreen()
            closeFindBar()
            peek?.close()
            pictureInPictureForSwitch(from: activeTabID, to: id)
        }
        // A tab of another space: that space comes forward first, so the
        // space in front never has another space's tab as its own.
        if let id, let home = spaceContaining(id)?.id, home != activeSpaceID {
            selectSpace(home, animated: false)
            if activeSpace.activeTabID != id { activateTab(id, transition: .none) }
            return
        }
        guard let id, let data = tabData(id) else {
            hideAllTabs()
            addressText = ""
            canGoBack = false
            canGoForward = false
            return
        }
        var space = activeSpace
        space.activeTabID = id
        activeSpace = space
        if !keepRecency { update(tabID: id) { $0.lastActive = Date() } }
        addressText = data.url

        takeOver(id)  // A favourite another window shows comes here.
        let tab = liveTab(id, url: data.url)
        refreshKeepsSite(id)
        contentWell?.isHidden = false
        showOnly(tabID: id, transition: transition)
        canGoBack = tab.canGoBack
        canGoForward = tab.canGoForward
        window?.title = data.displayTitle
        if tab.nativeWindow != nil, !Diagnostics.quiet { tab.focus() }
    }

    // Tabs restored from disk have no browser yet; one is made on demand.
    // The profile a tab opens in: its space's; a favourite, the open space's.
    func profileKey(for id: UUID) -> String? {
        let space = spaceContaining(id) ?? activeSpace
        return space.profileID?.uuidString
    }

    @discardableResult
    func liveTab(_ id: UUID, url: String) -> ChaTab {
        let profile = profileKey(for: id)
        if let existing = liveTabs[id] {
            if existing.profileID == profile { return existing }
            // A favourite opened from a space with another profile loads
            // again in that profile.
            unload(id)
        }
        let tab = ChaTab(url: url, screenFrame: contentScreenRect, profile: profile)
        register(tab, as: id)
        Diagnostics.mark("first-tab-created")
        return tab
    }

    func register(_ tab: ChaTab, as id: UUID) {
        tab.delegate = self
        tab.setCornerRadius(pageCornerRadius)
        store.liveTabs[id] = tab
        store.tabIDsByObject[ObjectIdentifier(tab)] = id
        pin(tab)
    }

    // A page may resize or move its own window (window.resizeTo); the shown
    // one snaps back to the content area, the hidden ones don't matter. The
    // window holding the page then (it may move to another) does it.
    func pin(_ tab: ChaTab) {
        guard let native = tab.nativeWindow else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self, weak tab] in
                if let self, let tab, self.liveTabs.values.contains(where: { $0 === tab }) { self.pin(tab) }
            }
            return
        }
        for name in [NSWindow.didResizeNotification, NSWindow.didMoveNotification] {
            NotificationCenter.default.addObserver(forName: name, object: native, queue: .main) {
                [weak tab, weak native] _ in
                guard let self = tab?.delegate as? BrowserController, let native, !self.pinning,
                    let id = self.liveTabs.first(where: { $0.value.nativeWindow === native })?.key,
                    id == self.activeTabID || self.activeTabID.flatMap({ self.splitPartner($0) }) == id,
                    native.parent != nil, !self.pageAnimating, !self.sidebarAnimating,
                    self.window?.inLiveResize == false,
                    native.alphaValue > 0.99
                else { return }
                let target = self.pageFrame(for: id)
                // Chromium rounds frames: only a real move counts, and the
                // fix-up itself doesn't come back here.
                guard !native.frame.isClose(to: target) else { return }
                self.pinning = true
                native.setFrame(target, display: true)
                self.pinning = false
            }
        }
    }

    // A little window's page closed while quitting counts towards the wait.
    func littleTabClosed() { store.closedWhileQuitting() }

    // How the page changes: never a cut, never a show. A tab crossfades in
    // 100 ms, a space's page in 150 ms while the sidebar slides.
    enum PageTransition: Equatable {
        case none
        case fade
        case slide(forward: Bool)
    }

    // The page doesn't travel: moving it drew the eye away from the sidebar.
    static let slideDistance: CGFloat = 0

    func showOnly(tabID: UUID, transition: PageTransition = .none) {
        guard let window else { return }
        let target = pageFrame(for: tabID)
        // Split View: the other tab of the pair is shown beside it, at once.
        let partner = splitPartner(tabID)
        takeOver(tabID)
        if let partner {
            takeOver(partner)
            if let data = tabData(partner) { liveTab(partner, url: data.url) }
        }
        var incoming: NSWindow?
        var beside: NSWindow?
        var outgoing: [NSWindow] = []
        for (id, tab) in ownTabs {
            guard let native = tab.nativeWindow else { continue }
            if id == tabID {
                incoming = native
            } else if id == partner {
                beside = native
            } else if native.parent != nil || native.isVisible {
                outgoing.append(native)
            }
        }
        guard let incoming else {
            for native in outgoing { hidePage(native) }
            return
        }
        if let partner, let beside {
            if beside.parent !== window { window.addChildWindow(beside, ordered: .above) }
            beside.alphaValue = 1
            beside.setFrame(pageFrame(for: partner), display: true)
            beside.orderFront(nil)
        }
        let transition = partner == nil ? transition : .none
        let wasShown = incoming.parent === window && incoming.isVisible && incoming.alphaValue > 0.99
        let animate = transition != .none && !wasShown && !outgoing.isEmpty && !Self.instantPages
        if incoming.parent !== window { window.addChildWindow(incoming, ordered: .above) }

        guard animate else {
            incoming.alphaValue = 1
            incoming.setFrame(target, display: true)
            front(incoming)
            for native in outgoing { hidePage(native) }
            return
        }

        var dx: CGFloat = 0
        if case .slide(let forward) = transition { dx = forward ? Self.slideDistance : -Self.slideDistance }
        incoming.alphaValue = 0
        incoming.setFrame(target.offsetBy(dx: dx, dy: 0), display: true)
        front(incoming)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = transition == .fade ? 0.1 : Self.switchDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            incoming.animator().alphaValue = 1
            if dx != 0 { incoming.animator().setFrame(target, display: true) }
            for native in outgoing {
                native.animator().alphaValue = 0
                if dx != 0 {
                    native.animator().setFrame(native.frame.offsetBy(dx: -dx, dy: 0), display: true)
                }
            }
        } completionHandler: { [weak self] in
            guard let self else { return }
            // Not the pages shown since (the tab in front and the other half
            // of its split).
            let shown = [self.activeTabID, self.activeTabID.flatMap { self.splitPartner($0) }]
                .compactMap { $0.flatMap { self.liveTabs[$0]?.nativeWindow } }
            for native in outgoing where !shown.contains(where: { $0 === native }) {
                self.hidePage(native)
            }
            incoming.alphaValue = 1
        }
    }

    private func front(_ native: NSWindow) {
        if Diagnostics.quiet { native.orderFront(nil) } else { native.makeKeyAndOrderFront(nil) }
    }

    private func hidePage(_ native: NSWindow) {
        native.parent?.removeChildWindow(native)
        native.orderOut(nil)
        native.alphaValue = 1
    }

    // The space's page slides in as the sidebar starts sliding, not after.
    func revealSpace(_ spaceID: UUID, forward: Bool) {
        guard let space = space(spaceID),
            let id = space.activeTabID,
            let data = tabData(id)
        else {
            hideAllTabs()
            return
        }
        takeOver(id)
        liveTab(id, url: data.url)
        showOnly(tabID: id, transition: .slide(forward: forward))
    }

    // Nothing open: no page, no card, just the window's colour.
    var nothingOpen: Bool { activeTab == nil }

    private func hideAllTabs() {
        contentWell?.isHidden = true
        for tab in ownTabs.values {
            guard let native = tab.nativeWindow else { continue }
            native.parent?.removeChildWindow(native)
            native.orderOut(nil)
        }
    }

    // Drops a tab's browser but keeps the tab: what ⌘W does to pinned tabs
    // and favourites in Arc.
    func unload(_ id: UUID) {
        guard let tab = store.liveTabs.removeValue(forKey: id) else { return }
        forgetMedia(id)
        store.tabIDsByObject.removeValue(forKey: ObjectIdentifier(tab))
        if let native = tab.nativeWindow { native.parent?.removeChildWindow(native) }
        tab.end("tab")
        loadingTabs.remove(id)
    }

    func isLoaded(_ id: UUID) -> Bool { liveTabs[id] != nil }

    // Pages whose tab left the model (BrowserStore sweeps after changes).
    func closeOrphanPages() {
        guard !isQuitting else { return }
        let known = Set(spaces.flatMap { $0.tabs.map(\.id) } + favorites.map(\.id))
        for (id, tab) in liveTabs where !known.contains(id) {
            Diagnostics.tabLog(
                "a page with no tab, closing: "
                    + (tab.profileID != nil && tab.profileID == Diagnostics.secretProfileID
                        ? "(secret space)" : tab.currentURL))
            unload(id)
        }
    }

    // ⌘W: unpinned tabs go to the archive; pinned ones and favourites are
    // only unloaded and stay where they are.
    func closeTab(_ id: UUID) {
        // The other half of a split takes the page area.
        let partner = tabData(id)?.isPinned == true ? nil : splitPartner(id)
        if tabData(id)?.isPinned != true { unsplit(id) }
        if favorites.contains(where: { $0.id == id }) || tabData(id)?.isPinned == true {
            unload(id)
            // The window showing it (Claude may close a tab of another).
            for window in store.windows where window.activeSpace.activeTabID == id {
                window.activateNeighbor(of: id, in: window.activeSpace)
            }
            return
        }
        guard var space = spaceContaining(id),
            let index = space.tabs.firstIndex(where: { $0.id == id })
        else { return }
        unload(id)
        recentlyClosed.append(ClosedTab(tab: space.tabs[index], spaceID: space.id, index: index))
        space.tabs.remove(at: index)
        if space.activeTabID == id {
            // The other half of its split, else the next tab below, or above
            // when it was the last one.
            let unpinned = space.tabs.filter { !$0.isPinned }
            let next = space.tabs[index...].first { !$0.isPinned } ?? unpinned.last
            space.activeTabID = partner ?? next?.id
        }
        replace(space)
        store.window(showing: space.id)?.activateTab(space.activeTabID)
    }

    // After ⌘W: the next of today's tabs, or nothing open at all. Pinned tabs
    // and favourites are never opened on their own (closing one after another
    // used to cycle through them forever).
    func activateNeighbor(of id: UUID, in space: SpaceData) {
        let next = space.unpinnedTabs.first { $0.id != id }
        var space = space
        space.activeTabID = next?.id
        replace(space)
        activateTab(next?.id)
    }

    // ⌘1…⌘9: favourites, then pinned tabs, then today's, as the sidebar
    // lists them.
    func activateTabAtIndex(_ index: Int) {
        let space = activeSpace
        let ordered = favorites + space.pinnedTabs + space.unpinnedTabs
        guard ordered.indices.contains(index) else { return }
        activateTab(ordered[index].id)
    }

    func closeActiveTab() {
        if let id = activeSpace.activeTabID { closeTab(id) }
    }

    // ⌘⇧T: the last tab ⌘W (or Clear) took away comes back where it was, in
    // its own space, with its name and folder. Only the page's address
    // survives, not its back/forward history. Kept for this run only.
    struct ClosedTab {
        var tab: TabData
        var spaceID: UUID
        var index: Int
    }
    var recentlyClosed: [ClosedTab] {
        get { store.recentlyClosed }
        set { store.recentlyClosed = newValue }
    }

    func reopenClosedTab() {
        guard let closed = recentlyClosed.popLast() else {
            NSSound.beep()
            return
        }
        // Its space is in another window: it comes back there.
        if let other = otherWindow(showing: closed.spaceID) {
            recentlyClosed.append(closed)
            other.bringToFront()
            other.reopenClosedTab()
            return
        }
        var tab = closed.tab
        if tabData(tab.id) != nil { tab.id = UUID() }  // already back some other way
        if tab.folderID != nil,
            !(spaces.first { $0.id == closed.spaceID }?.folders.contains { $0.id == tab.folderID } ?? false)
        {
            tab.folderID = nil
        }
        let home = spaces.contains { $0.id == closed.spaceID } ? closed.spaceID : activeSpaceID
        if home != activeSpaceID { selectSpace(home, animated: false) }
        var space = activeSpace
        // Today's tabs never go above the pinned ones.
        let firstUnpinned = space.tabs.firstIndex { !$0.isPinned } ?? space.tabs.count
        let index = min(max(closed.index, tab.isPinned ? 0 : firstUnpinned), space.tabs.count)
        space.tabs.insert(tab, at: index)
        activeSpace = space
        sidebarPage = .tabs
        activateTab(tab.id)
    }

    // Drag and drop in the sidebar: reorder, pinning or unpinning the tab to
    // match where it lands.
    func moveTab(_ id: UUID, before targetID: UUID) {
        guard id != targetID else { return }
        if favorites.contains(where: { $0.id == targetID }) {
            addToFavorites(id, before: targetID)
            return
        }
        guard var tab = takeTab(id), var space = spaceContaining(targetID),
            let target = space.tabs.first(where: { $0.id == targetID })
        else { return }
        tab.isPinned = target.isPinned
        tab.folderID = target.folderID
        if tab.isPinned, tab.pinnedURL == nil { tab.pinnedURL = tab.url }
        let to = space.tabs.firstIndex { $0.id == targetID } ?? space.tabs.count
        space.tabs.insert(tab, at: to)
        replace(space)
    }

    // Drop on the pinned or today section itself, after the last tab there.
    func moveTab(_ id: UUID, toSection pinned: Bool, folder: UUID? = nil) {
        guard var tab = takeTab(id) else { return }
        var space = activeSpace
        tab.isPinned = pinned
        tab.folderID = pinned ? folder : nil
        if pinned, tab.pinnedURL == nil { tab.pinnedURL = tab.url }
        if pinned {
            let lastPinned = space.tabs.lastIndex { $0.isPinned && $0.folderID == folder }
            let firstToday = space.tabs.firstIndex { !$0.isPinned } ?? space.tabs.count
            space.tabs.insert(tab, at: lastPinned.map { $0 + 1 } ?? firstToday)
        } else {
            let firstToday = space.tabs.firstIndex { !$0.isPinned } ?? space.tabs.count
            space.tabs.insert(tab, at: firstToday)
        }
        if space.activeTabID == nil { space.activeTabID = tab.id }
        replace(space)
    }

    // Removes a tab from wherever it is (a space or the favourites) without
    // touching its browser, so it can be put somewhere else.
    private func takeTab(_ id: UUID) -> TabData? {
        if let index = favorites.firstIndex(where: { $0.id == id }) {
            let tab = favorites.remove(at: index)
            scheduleSave()
            return tab
        }
        guard var space = spaceContaining(id),
            let index = space.tabs.firstIndex(where: { $0.id == id })
        else { return nil }
        let tab = space.tabs.remove(at: index)
        replace(space)
        return tab
    }

    func moveTab(_ id: UUID, toSpace spaceID: UUID) {
        unsplit(id)
        guard spaces.contains(where: { $0.id == spaceID }),
            spaceContaining(id)?.id != spaceID
        else { return }
        let wasActive = activeSpace.activeTabID == id
        guard var tab = takeTab(id),
            var destination = spaces.first(where: { $0.id == spaceID })
        else { return }
        tab.folderID = nil
        let firstToday = destination.tabs.firstIndex { !$0.isPinned } ?? destination.tabs.count
        destination.tabs.insert(tab, at: firstToday)
        if destination.activeTabID == nil { destination.activeTabID = tab.id }
        replace(destination)
        if wasActive {
            // The tab's window belongs to the other space now.
            var space = activeSpace
            space.activeTabID = space.unpinnedTabs.first?.id
            replace(space)
            activateTab(space.activeTabID)
        }
        // Another window showing that space with nothing open shows it.
        if let other = otherWindow(showing: spaceID), other.activeTabID == tab.id {
            other.activateTab(tab.id, transition: .none)
        }
    }

    func togglePin(_ id: UUID) {
        if favorites.contains(where: { $0.id == id }) {
            removeFromFavorites(id)
            return
        }
        guard var space = spaceContaining(id),
            let index = space.tabs.firstIndex(where: { $0.id == id })
        else { return }
        var tab = space.tabs.remove(at: index)
        tab.isPinned.toggle()
        tab.folderID = nil
        tab.pinnedURL = tab.isPinned ? tab.url : nil
        let firstToday = space.tabs.firstIndex { !$0.isPinned } ?? space.tabs.count
        space.tabs.insert(tab, at: firstToday)
        replace(space)
        refreshKeepsSite(id)
    }

    func addToFavorites(_ id: UUID, before targetID: UUID? = nil) {
        guard var tab = takeTab(id) else { return }
        tab.isPinned = true
        tab.folderID = nil
        tab.pinnedURL = tab.pinnedURL ?? tab.url
        let index = targetID.flatMap { t in favorites.firstIndex { $0.id == t } } ?? favorites.count
        favorites.insert(tab, at: index)
        scheduleSave()
        refreshKeepsSite(id)
    }

    // A favourite that is let go becomes a pinned tab of the current space.
    func removeFromFavorites(_ id: UUID) {
        guard let index = favorites.firstIndex(where: { $0.id == id }) else { return }
        var tab = favorites.remove(at: index)
        tab.isPinned = true
        var space = activeSpace
        let firstToday = space.tabs.firstIndex { !$0.isPinned } ?? space.tabs.count
        space.tabs.insert(tab, at: firstToday)
        replace(space)
    }

    func resetToPinnedURL(_ id: UUID) {
        guard let pinned = tabData(id)?.pinnedURL else { return }
        update(tabID: id) { $0.url = pinned }
        if let tab = liveTabs[id] { tab.loadURL(pinned) }
        if activeSpace.activeTabID == id { addressText = pinned }
    }

    // Renaming a tab; an empty name gives it back the page's title.
    func renameTab(_ id: UUID, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        update(tabID: id) { $0.customTitle = name.isEmpty ? nil : name }
        if activeTabID == id, let tab = tabData(id) { window?.title = tab.displayTitle }
    }

    func duplicateTab(_ id: UUID) {
        guard let tab = tabData(id) else { return }
        newTab(url: tab.url)
    }

    func copyLink(_ id: UUID? = nil) {
        guard let id = id ?? activeSpace.activeTabID, let tab = tabData(id) else { return }
        BrowserController.clipboard.clearContents()
        BrowserController.clipboard.setString(liveTabs[id]?.currentURL ?? tab.url, forType: .string)
        showToast("Copied URL")
    }

    func navigate(to input: String) {
        let url = normalizedURL(from: input)
        if ChaTab.isExternalURL(url) {
            ExternalLinks.handle(url, userGesture: true)
            return
        }
        guard let id = activeSpace.activeTabID else {
            newTab(url: url)
            return
        }
        addressText = url
        if let tab = liveTabs[id] {
            tab.loadURL(url)
        } else {
            update(tabID: id) { $0.url = url }
            activateTab(id)
        }
    }

    var activeTab: ChaTab? {
        guard let id = activeSpace.activeTabID else { return nil }
        return liveTabs[id]
    }

    func goBack() { activeTab?.goBack() }
    func goForward() { activeTab?.goForward() }
    func reload() { activeTab?.reload() }
    func reloadClearingCache() { activeTab?.reloadClearingCache() }

    func focusAddressBar() {
        if !sidebarVisible { toggleSidebar() }
        openCommandBar(mode: .current)
    }

    // Dragging the sidebar's right edge.
    // The sidebar keeps its share of the window: dragging its edge sets the
    // share, resizing the window (or full screen) scales the sidebar with it.
    var sidebarFraction: CGFloat = 0.176

    func setSidebarWidth(_ width: CGFloat) {
        applySidebarWidth(width)
        if let windowWidth = window?.frame.width, windowWidth > 0 {
            sidebarFraction = sidebarWidth / windowWidth
        }
        scheduleSave()
    }

    private func applySidebarWidth(_ width: CGFloat) {
        sidebarWidth = min(max(width.rounded(), Self.minSidebarWidth), Self.maxSidebarWidth)
        sidebarWidthConstraint?.constant = sidebarWidth
        layoutActiveTab()
    }

    func followWindowWidth() {
        guard let windowWidth = window?.frame.width, windowWidth > 0 else { return }
        let target = (sidebarFraction * windowWidth).rounded()
        if abs(target - sidebarWidth) >= 1 { applySidebarWidth(target) }
    }

    // The sidebar slides out to the left while the page widens into its
    // place, and back, in 150 ms on an ease-out curve (quick start, soft
    // landing). One frame clock drives both: on every display refresh the
    // sidebar's offset and the page's frame are set from the same eased
    // progress (two separate AppKit animations drifted apart and stuttered).
    // The page's shape (card or whole screen) and the traffic lights change
    // at the start.
    func toggleSidebar(animated: Bool = true) {
        let showing = !sidebarVisible
        if showing { stopSidebarPeekWatch() } else { startSidebarPeekWatch() }
        guard animated, let sidebar = sidebarView, let leading = sidebarLeadingConstraint, window != nil
        else {
            stopSidebarSlide()
            sidebarLeadingConstraint?.constant = 0
            sidebarVisible = showing
            sidebarView?.isHidden = !showing
            updateTrafficLights()
            applyPageShape()
            window?.contentView?.layoutSubtreeIfNeeded()
            layoutActiveTab()
            return
        }
        // Mid-slide toggles start from where the sidebar is now.
        let fromOffset = sidebarAnimating ? leading.constant : (showing ? -sidebarWidth : 0)
        let page = activeTab?.nativeWindow
        let fromPage = page?.frame ?? .zero
        stopSidebarSlide()
        leading.constant = fromOffset
        sidebar.isHidden = false
        sidebarVisible = showing
        updateTrafficLights()
        applyPageShape()
        repositionFindBar()
        peek?.layout()
        sidebarSlide = SidebarSlide(
            start: CACurrentMediaTime(), fromOffset: fromOffset, toOffset: showing ? 0 : -sidebarWidth,
            fromPage: fromPage, toPage: contentScreenRect, page: page)
        sidebarAnimating = true
        if Diagnostics.headless || window.screen == nil {
            // Off screen there is no display to sync to: a 120 Hz timer.
            let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] _ in self?.sidebarTick() }
            RunLoop.main.add(timer, forMode: .common)
            sidebarTimer = timer
        } else {
            let link = window.displayLink(target: self, selector: #selector(sidebarFrame(_:)))
            link.add(to: .main, forMode: .common)
            sidebarLink = link
        }
        sidebarTick()
    }

    struct SidebarSlide {
        let start: CFTimeInterval
        let fromOffset: CGFloat, toOffset: CGFloat
        let fromPage: NSRect, toPage: NSRect
        weak var page: NSWindow?
    }
    private var sidebarSlide: SidebarSlide?
    private var sidebarLink: CADisplayLink?
    private var sidebarTimer: Timer?

    @objc private func sidebarFrame(_ link: CADisplayLink) { sidebarTick() }

    // Ease-out cubic: most of the way early, settling gently.
    static func easeOut(_ t: Double) -> Double { 1 - pow(1 - t, 3) }

    private func sidebarTick() {
        guard let slide = sidebarSlide, let leading = sidebarLeadingConstraint else { return }
        let t = min(1, (CACurrentMediaTime() - slide.start) / Self.sidebarDuration)
        let e = CGFloat(Self.easeOut(t))
        func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * e }
        leading.constant = mix(slide.fromOffset, slide.toOffset)
        window?.contentView?.layoutSubtreeIfNeeded()
        if let page = slide.page, slide.fromPage != .zero {
            let f = NSRect(
                x: mix(slide.fromPage.minX, slide.toPage.minX), y: mix(slide.fromPage.minY, slide.toPage.minY),
                width: mix(slide.fromPage.width, slide.toPage.width),
                height: mix(slide.fromPage.height, slide.toPage.height))
            page.setFrame(f.integral, display: true)
        }
        sidebarProgress.append(Double(e))
        if t >= 1 { NSLog("SIDEBAR slide: %d frames (%@)", sidebarProgress.count, sidebarLink != nil ? "display link" : "timer") }
        if t >= 1 { finishSidebarSlide() }
    }

    private func finishSidebarSlide() {
        stopSidebarSlide()
        sidebarLeadingConstraint?.constant = 0
        if !sidebarVisible { sidebarView?.isHidden = true }
        layoutActiveTab()
    }

    private func stopSidebarSlide() {
        sidebarLink?.invalidate()
        sidebarLink = nil
        sidebarTimer?.invalidate()
        sidebarTimer = nil
        sidebarSlide = nil
        sidebarAnimating = false
    }

    // Eased progress of each frame of the last slide (the checks).
    var sidebarProgress: [Double] = []

    func toggleFullscreen() { window.toggleFullScreen(nil) }

    // MARK: - Archive

    func addToArchive(_ tab: TabData, spaceID: UUID?) {
        guard !tab.url.isEmpty, tab.url != "about:blank",
            space(spaceID)?.isSecret != true
        else { return }
        archive.insert(
            ArchivedTab(url: tab.url, title: tab.displayTitle, spaceID: spaceID), at: 0)
        if archive.count > 500 { archive.removeLast(archive.count - 500) }
        scheduleSave()
    }

    // Arc's "Clear": today's tabs of the space go to the archive.
    func clearToday(_ spaceID: UUID? = nil) {
        guard var space = spaces.first(where: { $0.id == (spaceID ?? activeSpaceID) })
        else { return }
        for tab in space.unpinnedTabs.reversed() {
            unload(tab.id)
            let index = space.tabs.firstIndex { $0.id == tab.id } ?? space.tabs.count
            recentlyClosed.append(ClosedTab(tab: tab, spaceID: space.id, index: index))
        }
        space.tabs.removeAll { !$0.isPinned }
        if let active = space.activeTabID, !space.tabs.contains(where: { $0.id == active }),
            !favorites.contains(where: { $0.id == active })
        {
            space.activeTabID = nil
        }
        replace(space)
        store.window(showing: space.id)?.activateTab(space.activeTabID)
    }

    func restoreArchived(_ id: UUID) {
        guard let index = archive.firstIndex(where: { $0.id == id }) else { return }
        // Its space is in another window: it comes back there.
        if let spaceID = archive[index].spaceID, let other = otherWindow(showing: spaceID) {
            other.bringToFront()
            other.restoreArchived(id)
            return
        }
        let item = archive.remove(at: index)
        if let spaceID = item.spaceID, spaceID != activeSpaceID,
            spaces.contains(where: { $0.id == spaceID })
        {
            selectSpace(spaceID, animated: false)
        }
        newTab(url: item.url)
        update(tabID: activeSpace.activeTabID ?? UUID()) { $0.title = item.title }
        sidebarPage = .tabs
    }

    // Unpinned tabs nobody looked at for 12 hours (or the space's own
    // choice), except the open one.
    func archiveStaleTabs(now: Date = Date()) {
        for index in spaces.indices {
            var space = spaces[index]
            let hours = space.archiveAfterHours ?? Int(Self.archiveAfter / 3600)
            guard hours > 0 else { continue }
            let cutoff = now.addingTimeInterval(-Double(hours) * 3600)
            let stale = space.tabs.filter {
                !$0.isPinned && $0.id != space.activeTabID
                    && ($0.lastActive ?? .distantPast) < cutoff
            }
            guard !stale.isEmpty else { continue }
            for tab in stale { addToArchive(tab, spaceID: space.id) }
            let ids = Set(stale.map(\.id))
            space.tabs.removeAll { ids.contains($0.id) }
            spaces[index] = space
        }
        // Tabs from before lastActive existed start counting now.
        for s in spaces.indices {
            for t in spaces[s].tabs.indices where spaces[s].tabs[t].lastActive == nil {
                spaces[s].tabs[t].lastActive = Date()
            }
        }
    }

    // MARK: - ChaTabDelegate

    func tabDidBecomeReady(_ tab: ChaTab) {
        guard let id = tabIDsByObject[ObjectIdentifier(tab)] else { return }
        if activeSpace.activeTabID == id {
            showOnly(tabID: id)
            if !Diagnostics.quiet { tab.focus() }
        } else if let active = activeTabID, splitPartner(active) == id {
            showOnly(tabID: active)  // The other half of the split in front.
        } else if let native = tab.nativeWindow {
            native.orderOut(nil)
        }
    }

    func tabDidUpdate(_ tab: ChaTab) {
        guard let id = tabIDsByObject[ObjectIdentifier(tab)] else { return }
        update(tabID: id) {
            if !tab.title.isEmpty { $0.title = tab.title }
            $0.url = tab.currentURL
        }
        noteVisit(tabID: id, url: tab.currentURL, title: tab.title)
        noteMedia(tabID: id, tab: tab)
        if let icon = tab.favicon, favicons[id] !== icon {
            favicons[id] = icon
            if let host = URL(string: tab.currentURL)?.host { FaviconStore.save(icon, host: host) }
        }
        if tab.isLoading { loadingTabs.insert(id) } else { loadingTabs.remove(id) }
        if activeSpace.activeTabID == id {
            addressText = tab.currentURL
            canGoBack = tab.canGoBack
            canGoForward = tab.canGoForward
            window?.title = tab.title.isEmpty ? "cha" : tab.title
        }
    }

    /// A tab showing a new address is a visit, in the tab's space (a
    /// favourite's, shared by all, in the space it was opened from); the same
    /// address getting its title is not. Nothing from the secret space is kept.
    func noteVisit(tabID id: UUID, url: String, title: String) {
        let space = spaceContaining(id)
        guard space?.isSecret != true else { return }
        let spaceID = space?.id ?? activeSpaceID
        if store.visitedURL[id] == url {
            history.retitle(url, title: title, in: spaceID)
        } else {
            store.visitedURL[id] = url
            history.visit(url, title: title, in: spaceID)
        }
    }

    /// Chromium made a tab's window active on the page's behalf (the
    /// floating call window's "Back to tab", a popup focusing its opener):
    /// a tab in the background comes forward. The active tab's window turns
    /// active whenever the page is clicked, which needs nothing. Checked a
    /// moment later, so an activation cha caused while switching away is not
    /// taken for a request.
    func tabWantsToBeShown(_ tab: ChaTab) {
        DispatchQueue.main.async { [weak self, weak tab] in
            guard let self, let tab, tab.nativeWindow?.isKeyWindow == true,
                let id = self.tabIDsByObject[ObjectIdentifier(tab)], id != self.activeSpace.activeTabID
            else { return }
            self.bringForward(tab, why: "its window was made active")
        }
    }

    /// "Back to tab" when cha is not the active app: macOS may refuse
    /// Chromium's activation, so the window never turns active, but Chromium
    /// has put the hidden tab's window on screen. A tab whose floating window
    /// closed that way comes forward, with cha in front; one closed with its
    /// own close button stays hidden, and cha stays where it was.
    func tabFloatingWindowClosed(_ tab: ChaTab) {
        guard let id = tabIDsByObject[ObjectIdentifier(tab)] else { return }
        let active = id == activeSpace.activeTabID
        let shown = tab.nativeWindow?.isVisible == true && tab.nativeWindow?.parent == nil
        Diagnostics.tabLog("floating window closed: tab \(active ? "in front" : "behind")\(shown ? ", put on screen by Chromium" : ""), cha \(NSApp.isActive ? "active" : "in the background")")
        if !active && shown { bringForward(tab, why: "Back to tab") }
    }

    func bringForward(_ tab: ChaTab, why: String) {
        guard !isQuitting, let id = tabIDsByObject[ObjectIdentifier(tab)] else { return }
        Diagnostics.tabLog("tab comes forward (\(why))\(NSApp.isActive ? "" : ", cha to the front")")
        showTab(id)
        guard !Diagnostics.quiet, !NSApp.isActive else { return }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        tab.focus()
        // macOS may turn down an app activating itself; LaunchServices
        // opening cha's own bundle is not turned down (as with the launcher).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            guard !NSApp.isActive else { return }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, error in
                if let error { Diagnostics.tabLog("could not bring cha to the front: \(error.localizedDescription)") }
            }
        }
    }

    /// Switches to the tab, in whichever space has it.
    func showTab(_ id: UUID) {
        if let space = spaceContaining(id), space.id != activeSpaceID {
            selectSpace(space.id, animated: false)
        }
        if activeSpace.activeTabID != id { activateTab(id) }
    }

    func tabDidFinishLoad(_ tab: ChaTab) {
        Diagnostics.mark("first-load-end")
        applyBoost(to: tab)
        fillNote(tab)
        fillEasel(tab)
        guard let id = tabIDsByObject[ObjectIdentifier(tab)] else { return }
        indexTextAfterLoad(tab, id: id)
        guard activeSpace.activeTabID == id
        else { return }
        autofillVerificationCode(in: tab)
    }

    func tab(_ tab: ChaTab, requestsNewTabWithURL url: String) {
        NSLog("TAB opened in front: %@", inSecretSpace ? "(secret space)" : url)
        newTab(url: url)
    }

    // ⌘-click, Open Link in New Tab: the tab goes into today's list (at the
    // top, as new tabs do) and loads when opened; this page stays in front.
    func tab(_ tab: ChaTab, requestsBackgroundTabWithURL url: String) {
        var space = activeSpace
        let data = TabData(url: url)
        let firstToday = space.tabs.firstIndex { !$0.isPinned } ?? space.tabs.count
        space.tabs.insert(data, at: firstToday)
        replace(space)
        NSLog("TAB opened in the background: %@", inSecretSpace ? "(secret space)" : url)
    }

    func tabDidClose(_ tab: ChaTab) {
        if isQuitting {
            // The tab stays in the saved state; only its browser went away.
            store.closedWhileQuitting()
            return
        }
        // Unloading already forgot the tab; only a page closing itself
        // (window.close()) arrives here with the tab still known.
        guard let id = tabIDsByObject[ObjectIdentifier(tab)] else { return }
        store.liveTabs.removeValue(forKey: id)
        store.tabIDsByObject.removeValue(forKey: ObjectIdentifier(tab))
        forgetMedia(id)
        closeTab(id)
    }

    // MARK: - State helpers

    func tabData(_ id: UUID) -> TabData? {
        favorites.first { $0.id == id } ?? spaces.lazy.flatMap(\.tabs).first { $0.id == id }
    }

    func spaceContaining(_ id: UUID) -> SpaceData? {
        spaces.first { $0.tabs.contains { $0.id == id } }
    }

    func replace(_ space: SpaceData) {
        guard let index = spaces.firstIndex(where: { $0.id == space.id })
        else { return }
        spaces[index] = space
        scheduleSave()
    }

    func update(tabID: UUID, _ body: (inout TabData) -> Void) {
        if let index = favorites.firstIndex(where: { $0.id == tabID }) {
            body(&favorites[index])
            scheduleSave()
            return
        }
        for spaceIndex in spaces.indices {
            guard
                let tabIndex = spaces[spaceIndex].tabs.firstIndex(where: {
                    $0.id == tabID
                })
            else { continue }
            body(&spaces[spaceIndex].tabs[tabIndex])
            scheduleSave()
            return
        }
    }

    func scheduleSave() { store.scheduleSave() }

    func save() { store.save() }
}
