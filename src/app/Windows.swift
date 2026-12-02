import AppKit
import Combine

// More than one window, as in Arc. Each window (a BrowserController) has its
// own sidebar and shows one space and that space's tab in front; everything
// else is shared by all of them through one BrowserStore: the spaces and
// their tabs, the favourites, the archive, profiles, history, pages' text,
// favicons, what plays, and the pages themselves (one ChaTab per tab,
// app-wide, never two browsers for one tab).
//
// The rules:
// - A space is shown in one window at most (SpaceData.activeTabID stays per
//   space for that reason). Asking for a space another window shows (its
//   icon, ⌃1…⌃9, a link routed to it, a tab of it) brings that window
//   forward instead; the swipe and ⌥⌘←/→ skip such spaces.
// - A page lives in the window that shows it (its ChaTab's delegate is that
//   window's controller). A favourite opened in a second window moves its
//   page there; the window that had it moves on to its next tab.
// - Closing a window unloads its pages (the tabs stay in their spaces);
//   closing the last one quits, as ⌘Q does, which ends every page.
final class BrowserStore: ObservableObject {
    static private(set) var shared: BrowserStore?

    @Published var spaces: [SpaceData] {
        didSet {
            Diagnostics.secretProfileID = spaces.first(where: \.isSecret)?.profileID?.uuidString
            scheduleOrphanSweep()
        }
    }
    // Favourites are shared by every space, as in Arc.
    @Published var favorites: [TabData] { didSet { scheduleOrphanSweep() } }
    @Published var archive: [ArchivedTab]
    @Published var profiles: [ProfileData]
    @Published var favicons: [UUID: NSImage] = [:]
    @Published var loadingTabs: Set<UUID> = []
    @Published var claudeTabs: Set<UUID> = []
    @Published var media: [UUID: MediaState] = [:]
    @Published var lastPlayedTab: UUID?
    @Published var miniPlayerDismissed: Set<UUID> = []

    var liveTabs: [UUID: ChaTab] = [:]
    var tabIDsByObject: [ObjectIdentifier: UUID] = [:]
    let history = History()
    let tabText = TabTextStore()
    var visitedURL: [UUID: String] = [:]
    var pageTextRequests: [String: (String) -> Void] = [:]
    var recentlyClosed: [BrowserController.ClosedTab] = [] {
        didSet { if recentlyClosed.count > 50 { recentlyClosed.removeFirst() } }
    }
    #if CHA_SYNC
    var sync: ChaSync?
    #endif

    /// The state read at launch: the first window's space and sidebar, and
    /// the other windows to open again.
    let launchState: BrowserState

    /// Every open window, the first one opened first.
    private(set) var windows: [BrowserController] = []
    /// The window last in front (key), for when no window of ours is key.
    weak var lastFront: BrowserController?

    init() {
        let state = Persistence.load()
        launchState = state
        spaces = state.spaces
        Diagnostics.secretProfileID = state.spaces.first(where: \.isSecret)?.profileID?.uuidString
        favorites = state.favorites ?? []
        archive = state.archive ?? []
        profiles = state.profiles ?? []
        loadSavedFavicons()
        // The app's one store (a check may make a throwaway one: it stays apart).
        if Self.shared == nil { Self.shared = self }
        // Whichever of our windows turns key (its page's window counts) is
        // the one in front.
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didBecomeMainNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) {
                [weak self] note in
                guard let self, let window = note.object as? NSWindow,
                    let controller = self.controller(of: window)
                else { return }
                self.lastFront = controller
            }
        }
    }

    func add(_ controller: BrowserController) { windows.append(controller) }
    func remove(_ controller: BrowserController) {
        windows.removeAll { $0 === controller }
        if lastFront === controller { lastFront = nil }
    }

    /// The window a window belongs to: itself, or the browser window it is a
    /// child of (a tab's page, the command bar, the find bar).
    func controller(of window: NSWindow?) -> BrowserController? {
        var top = window
        while let parent = top?.parent { top = parent }
        guard let top else { return nil }
        return windows.first { $0.window === top }
    }

    /// The window menu keys, links and Claude act on: the key one, else the
    /// last one in front, else the first.
    var front: BrowserController? {
        controller(of: NSApp.keyWindow) ?? controller(of: NSApp.mainWindow) ?? lastFront ?? windows.first
    }

    /// The window showing a space, if any does.
    func window(showing spaceID: UUID) -> BrowserController? {
        windows.first { $0.activeSpaceID == spaceID }
    }

    private func loadSavedFavicons() {
        var cache: [String: NSImage] = [:]
        for tab in favorites + spaces.flatMap(\.tabs) {
            guard let host = tab.host else { continue }
            if cache[host] == nil { cache[host] = FaviconStore.load(host: host) }
            if let icon = cache[host] { favicons[tab.id] = icon }
        }
    }

    // A page whose tab has left the model (no space or favourite has it)
    // would run on unseen, sound and all, with no tab to close it from:
    // it is closed, and noted in tabs.log. Checked once the change is
    // over, so a tab moving between places is never caught halfway.
    private var orphanSweepScheduled = false
    private func scheduleOrphanSweep() {
        guard !orphanSweepScheduled else { return }
        orphanSweepScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.orphanSweepScheduled = false
            self?.windows.first?.closeOrphanPages()
        }
    }

    // MARK: Saving

    private var saveScheduled = false

    func scheduleSave() {
        guard !saveScheduled, !isQuitting else { return }
        saveScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            self?.saveScheduled = false
            self?.save()
        }
    }

    // The first window keeps the fields the state always had; the others
    // are listed with their space and frame.
    func save() {
        guard let main = windows.first else { return }
        #if CHA_SYNC
        sync?.schedulePush()
        #endif
        Persistence.save(
            BrowserState(
                spaces: spaces, activeSpaceID: main.activeSpaceID,
                sidebarWidth: Double(main.sidebarWidth), sidebarFraction: Double(main.sidebarFraction),
                favorites: favorites,
                archive: archive, profiles: profiles,
                windows: windows.dropFirst().map(\.savedWindow)))
    }

    // MARK: Quitting

    private(set) var isQuitting = false
    var pendingCloses = 0
    private var quitCompletion: (() -> Void)?

    // Quitting looks instant: the state is saved and every window disappears
    // at once, then the browsers close behind the scenes. Chromium only lets
    // the message loop end once they have; a tab that never answers gets a
    // couple of seconds.
    func prepareToQuit(_ completion: @escaping () -> Void) {
        guard !isQuitting else { return }
        isQuitting = true
        save()
        history.save(wait: true)
        tabText.save(wait: true)
        for controller in windows { controller.closeCommandBar() }
        for tab in liveTabs.values {
            if let native = tab.nativeWindow {
                native.parent?.removeChildWindow(native)
                native.orderOut(nil)
            }
        }
        for controller in windows { controller.window?.orderOut(nil) }
        // Leaving the Dock says to other apps that cha is on its way out: the
        // launcher (hop, Dock) waits for it to end instead of bringing forward
        // a cha with nothing left to show.
        if !Diagnostics.headless { NSApp.setActivationPolicy(.accessory) }
        Diagnostics.mark("windows-hidden")

        quitCompletion = completion
        let little = LittleWindowController.open
        for item in little { item.window.orderOut(nil) }
        let peekTabs = windows.compactMap { $0.peek.flatMap { $0.closed ? nil : $0.tab } }
        pendingCloses = liveTabs.count + little.count + peekTabs.count
        let tabs = Array(liveTabs.values) + little.compactMap(\.tab) + peekTabs
        if tabs.isEmpty { finishQuit() }
        for tab in tabs { tab.close() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            self?.finishQuit()
        }
    }

    /// A page closed while quitting counts towards the wait.
    func closedWhileQuitting() {
        guard isQuitting else { return }
        pendingCloses -= 1
        if pendingCloses <= 0 { finishQuit() }
    }

    func finishQuit() {
        guard let completion = quitCompletion else { return }
        quitCompletion = nil
        Diagnostics.mark("browsers-closed")
        completion()
    }
}

/// A window other than the first, as saved: its space and where it was.
struct SavedWindow: Codable, Equatable {
    var spaceID: UUID
    var frame: CGRect?
}

extension BrowserController {
    /// The window in front (see BrowserStore.front).
    static var front: BrowserController? { BrowserStore.shared?.front }
    static var all: [BrowserController] { BrowserStore.shared?.windows ?? [] }

    /// The tabs whose pages this window holds.
    var ownTabs: [UUID: ChaTab] { liveTabs.filter { $0.value.delegate === self } }

    var savedWindow: SavedWindow {
        // The secret space never opens by itself: the space before it does.
        let space = activeSpace.isSecret ? (lastVisibleSpaceID ?? activeSpaceID) : activeSpaceID
        return SavedWindow(spaceID: space, frame: window?.frame)
    }

    /// The window showing a space, when it is another one than this.
    func otherWindow(showing spaceID: UUID) -> BrowserController? {
        guard spaceID != activeSpaceID, let other = store.window(showing: spaceID), other !== self
        else { return nil }
        return other
    }

    /// Visible spaces this window may switch to: its own and those no other
    /// window shows (the swipe and ⌥⌘←/→ go through these).
    var switchableSpaces: [SpaceData] {
        visibleSpaces.filter { $0.id == activeSpaceID || store.window(showing: $0.id) == nil }
    }

    /// This window in front, its page focused.
    func bringToFront() {
        store.lastFront = self
        guard !isQuitting, let window else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        if Diagnostics.quiet {
            window.orderFront(nil)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            activeTab?.focus()
        }
        NSLog("WINDOW in front: space %@", activeSpace.isSecret ? "(secret)" : activeSpace.name)
    }

    // MARK: Pages between windows

    /// A page another window holds comes here: a favourite that window
    /// shows (it moves on to its next tab), or a tab of a space it showed
    /// before. Only the window showing a page may hold it, so one page
    /// never sits in two windows.
    func takeOver(_ id: UUID) {
        guard let tab = liveTabs[id], tab.delegate !== self else { return }
        let previous = tab.delegate as? BrowserController
        tab.delegate = self
        tab.setCornerRadius(pageCornerRadius)
        if let native = tab.nativeWindow {
            native.parent?.removeChildWindow(native)
            native.orderOut(nil)
        }
        previous?.lostTab(id)
    }

    /// Another window took this window's page: it shows its next tab.
    func lostTab(_ id: UUID) {
        if pageFullscreen?.tab == id { pageFullscreen = nil }
        guard activeSpace.activeTabID == id else { return }
        Diagnostics.tabLog("a page moved to another window: this one shows its next tab")
        activateNeighbor(of: id, in: activeSpace)
    }

    // MARK: New, closed and restored windows

    /// ⌘N. With no window on screen (all hidden), the first one hidden comes
    /// back, as ⌘N always did. Otherwise a new window opens on the first
    /// visible space after this window's that no window shows. When every
    /// space is shown, nothing new is made: the window showing the next
    /// space comes forward, as asking for that space would do.
    func openNewWindow() {
        guard !isQuitting else { return }
        let windows = store.windows
        if !windows.contains(where: { $0.window?.isVisible == true }) {
            (windows.first { $0.window?.isVisible != true } ?? self).showMainWindow()
            return
        }
        let visible = visibleSpaces
        let start = visible.firstIndex { $0.id == activeSpaceID } ?? -1
        let order = (1...max(visible.count, 1)).map { visible[(start + $0 + visible.count) % visible.count] }
        if let free = order.first(where: { store.window(showing: $0.id) == nil }) {
            var frame = window?.frame
            frame = frame?.offsetBy(dx: 28, dy: -28)
            openWindow(on: free.id, frame: frame)
        } else if let next = order.first(where: { $0.id != activeSpaceID }), let other = otherWindow(showing: next.id) {
            NSLog("WINDOW every space is shown: %@ comes forward", next.name)
            other.bringToFront()
        } else {
            NSSound.beep()
        }
    }

    /// A new window on a space no window shows.
    @discardableResult
    func openWindow(on spaceID: UUID, frame: NSRect?) -> BrowserController {
        let controller = BrowserController(store: store, spaceID: spaceID)
        controller.sidebarFraction = sidebarFraction
        controller.sidebarWidth = sidebarWidth
        controller.showWindow(frame: frame)
        controller.bringToFront()
        store.scheduleSave()
        NSLog("WINDOW opened: %d windows", store.windows.count)
        return controller
    }

    /// At launch: the other windows open again on their spaces, where they
    /// were. A space gone, secret or already shown is skipped.
    func restoreWindows(_ saved: [SavedWindow]) {
        for item in saved {
            guard let space = space(item.spaceID), !space.isSecret, store.window(showing: space.id) == nil
            else { continue }
            let controller = BrowserController(store: store, spaceID: space.id)
            controller.sidebarFraction = sidebarFraction
            controller.sidebarWidth = sidebarWidth
            controller.showWindow(frame: item.frame)
        }
        if store.windows.count > 1 {
            NSLog("WINDOW restored: %d windows", store.windows.count)
            if !Diagnostics.quiet { window?.makeKeyAndOrderFront(nil) }
        }
        store.lastFront = self
    }

    /// The red button or ⌘⇧W with other windows open: this one goes, its
    /// pages are unloaded (their tabs stay in their spaces) and nothing else
    /// changes.
    func closeThisWindow() {
        Diagnostics.tabLog("a window closed: \(ownTabs.count) pages unloaded")
        endPageFullscreen()
        closeCommandBar()
        closeFindBar()
        peek?.close()
        stopSidebarPeekWatch()
        for panel in [boostPanel, routingPanel, extensionsPanel, syncPanel, toastPanel, sidebarPeek] {
            panel?.orderOut(nil)
        }
        for id in ownTabs.keys { unload(id) }
        for monitor in [swipeMonitor, recentTabsMonitor, commandKeyMonitor, peekKeyMonitor].compactMap({ $0 }) {
            NSEvent.removeMonitor(monitor)
        }
        swipeMonitor = nil
        recentTabsMonitor = nil
        commandKeyMonitor = nil
        peekKeyMonitor = nil
        store.remove(self)
        store.save()
        NSLog("WINDOW closed: %d windows left", store.windows.count)
    }
}
