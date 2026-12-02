import AppKit

// More than one window (Windows.swift): ⌘N, a space in one window at most,
// a favourite moving its page between windows, shared tabs, closing a window,
// and the windows saved and opened again.
extension TestScenarios {
    static func runWindows(_ a: BrowserController) {
        func page(_ name: String) -> String { "data:text/html,<title>\(name)</title>\(name)" }
        func shows(_ c: BrowserController, _ id: UUID?) -> Bool {
            guard let id, let native = c.liveTabs[id]?.nativeWindow else { return false }
            return native.parent === c.window && native.isVisible
        }
        func newWindowItem() -> NSMenuItem? {
            NSApp.mainMenu?.items.compactMap(\.submenu).flatMap(\.items).first { $0.title == "New Window" }
        }
        func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
            SpaceChecks.check(name, ok, detail())
        }
        var two = UUID(), three = UUID(), favorite = UUID(), a1 = UUID()
        var b: BrowserController!
        var saved: [SavedWindow] = []

        at(1) {
            a.navigate(to: page("A1"))
            a1 = a.activeTabID ?? UUID()
            var s2 = SpaceData(name: "Two", symbol: "star", theme: .presets[1], tabs: [TabData(url: page("B1"))])
            s2.activeTabID = s2.tabs[0].id
            var s3 = SpaceData(name: "Three", symbol: "book", theme: .presets[2], tabs: [TabData(url: page("C1"))])
            s3.activeTabID = s3.tabs[0].id
            two = s2.id
            three = s3.id
            a.spaces += [s2, s3]
            let fav = TabData(url: page("F"), isPinned: true)
            favorite = fav.id
            a.favorites.append(fav)
            a.activateTab(favorite)
        }
        at(2.5) {
            guard let item = newWindowItem() else { return check("New Window in the menu", false) }
            NSApp.sendAction(item.action!, to: item.target, from: item)
            check("⌘N opens a second window", BrowserController.all.count == 2, "\(BrowserController.all.count)")
            guard BrowserController.all.count == 2 else { return }
            b = BrowserController.all[1]
            check("it is a browser window", b.window is BrowserWindow && b.window.isVisible)
            check("on another space than the first window's", b.activeSpaceID != a.activeSpaceID)
            check("the first free space after the first window's", b.activeSpaceID == two)
        }
        at(5) {
            guard b != nil else { return }
            check("first window shows its page", shows(a, favorite))
            check("second window shows its page", shows(b, b.activeTabID))
            check("pages are not in each other's window",
                !shows(b, favorite) && !shows(a, b.activeTabID)
                    && !(b.window.childWindows ?? []).contains { $0 === a.activeTab?.nativeWindow })
            check("each window holds its own page", a.activeTab?.delegate === a && b.activeTab?.delegate === b)

            // A space the other window shows: that window comes forward.
            b.selectSpace(a.activeSpaceID, animated: false)
            check("a space shown elsewhere leaves this window as it is", b.activeSpaceID == two)
            check("and brings the window showing it forward", BrowserController.front === a)
            check("menu keys go to the window in front", MenuTarget.shared.controller === a)
            b.bringToFront()
            check("menu keys follow the window in front", MenuTarget.shared.controller === b)
            // A tab of that space asked for here opens there.
            b.activateTab(a1)
            check("a tab of a space shown elsewhere opens there", a.activeTabID == a1 && b.activeSpaceID == two)
            a.activateTab(favorite)
            b.bringToFront()
        }
        at(6) {
            guard b != nil else { return }
            // The favourite the first window shows, opened in the second.
            b.activateTab(favorite)
        }
        at(7.5) {
            guard b != nil else { return }
            check("a favourite moves its page to the window that opens it", shows(b, favorite))
            check("the page is held by that window", a.liveTabs[favorite]?.delegate === b)
            check("the other window no longer has it in front",
                a.activeTabID != favorite && !shows(a, favorite), a.activeTabID?.uuidString ?? "nil")
            check("the other window shows its next tab", a.activeTabID == a1 && shows(a, a1))
            let native = a.liveTabs[favorite]?.nativeWindow
            check("its page is in one window only",
                native != nil && BrowserController.all.filter { ($0.window.childWindows ?? []).contains { $0 === native } }.count == 1)

            // A new tab in the second window: its space, seen from both.
            b.newTab(url: page("B2"))
            let id = b.activeTabID
            check("a new tab goes to the second window's space", b.spaceContaining(id ?? UUID())?.id == two)
            check("and is in the first window's model too",
                a.space(two)?.tabs.contains { $0.id == id } == true && a.activeSpaceID != two)
        }
        at(9) {
            guard b != nil else { return }
            check("the new tab's page is in the second window", shows(b, b.activeTabID))
            // ⌥⌘→ and the swipe skip the space the other window shows.
            check("spaces shown elsewhere are not switched to",
                !b.switchableSpaces.contains { $0.id == a.activeSpaceID } && b.switchableSpaces.count == 2)
            b.cycleSpace(by: 1)
        }
        at(10) {
            guard b != nil else { return }
            check("⌥⌘→ skips to a free space", b.activeSpaceID == three, b.activeSpace.name)
            b.cycleSpace(by: 1)
        }
        at(11) {
            guard b != nil else { return }
            check("and back, past the first window's space", b.activeSpaceID == two, b.activeSpace.name)
            // A third window takes the last free space; a fourth has none.
            guard let item = newWindowItem() else { return }
            NSApp.sendAction(item.action!, to: item.target, from: item)
            check("⌘N opens a third window on the last free space",
                BrowserController.all.count == 3 && BrowserController.all.last?.activeSpaceID == three)
            NSApp.sendAction(item.action!, to: item.target, from: item)
            check("with every space shown ⌘N makes no window", BrowserController.all.count == 3)
            BrowserController.all.last?.window.performClose(nil)
            check("closing the third window leaves two", BrowserController.all.count == 2)
        }
        at(12.5) {
            guard b != nil else { return }
            a.save()
            let state = (try? Data(contentsOf: Persistence.fileURL)).flatMap { try? JSONDecoder().decode(BrowserState.self, from: $0) }
            saved = state?.windows ?? []
            check("the saved state lists the second window",
                saved.count == 1 && saved.first?.spaceID == two && saved.first?.frame != nil,
                "\(saved)")
            check("and the first window's space", state?.activeSpaceID == a.activeSpaceID)
        }
        var bTabs: [UUID] = []
        at(13) {
            guard b != nil else { return }
            bTabs = Array(b.ownTabs.keys)
            check("the second window holds pages", !bTabs.isEmpty)
            b.window.performClose(nil)
        }
        at(14) {
            guard b != nil else { return }
            check("closing a window with another open does not quit", !a.isQuitting && BrowserController.all.count == 1)
            check("the closed window is gone", !b.window.isVisible)
            check("its pages are unloaded", bTabs.allSatisfy { !a.isLoaded($0) })
            check("its tabs stay in their spaces",
                bTabs.allSatisfy { id in a.tabData(id) != nil } && a.space(two)?.tabs.count == 2)
            check("the first window still shows its page", shows(a, a.activeTabID))
            a.save()
            let state = (try? Data(contentsOf: Persistence.fileURL)).flatMap { try? JSONDecoder().decode(BrowserState.self, from: $0) }
            check("the saved state no longer lists it", state?.windows?.isEmpty == true)
            // What a launch does with the saved windows.
            a.restoreWindows(saved)
            check("a saved window opens again", BrowserController.all.count == 2)
            check("on its space", BrowserController.all.last?.activeSpaceID == two)
            check("its size kept",
                BrowserController.all.last?.window.frame.size == saved.first?.frame?.size,
                "\(String(describing: BrowserController.all.last?.window.frame)) vs \(String(describing: saved.first?.frame))")
        }
        at(16) {
            guard let restored = BrowserController.all.last, restored !== a else { return }
            check("the reopened window shows its space's page", shows(restored, restored.activeTabID))
            // Quit with both open: windows-relaunch reads the same profile.
            NSLog("CHECKS passed=%d failed=%d", SpaceChecks.passed, SpaceChecks.failed)
            NSApp.terminate(nil)
        }
        at(25) {
            NSLog("CHECKS passed=%d failed=%d", SpaceChecks.passed, SpaceChecks.failed)
            NSApp.terminate(nil)
        }
    }

    // The same profile as "windows", started again: its second window is back.
    static func runWindowsRelaunch(_ a: BrowserController) {
        func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
            SpaceChecks.check(name, ok, detail())
        }
        at(3) {
            let all = BrowserController.all
            check("a relaunch opens the saved windows", all.count == 2, "\(all.count)")
            if all.count == 2 {
                let b = all[1]
                check("the second window is on its saved space", b.activeSpace.name == "Two", b.activeSpace.name)
                check("not the first window's space", a.activeSpaceID != b.activeSpaceID)
                let native = b.activeTab?.nativeWindow
                check("with its page", native?.parent === b.window && native?.isVisible == true)
            }
            NSLog("CHECKS passed=%d failed=%d", SpaceChecks.passed, SpaceChecks.failed)
            NSApp.terminate(nil)
        }
    }
}
