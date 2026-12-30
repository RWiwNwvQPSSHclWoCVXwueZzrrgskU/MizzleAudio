// Mizzle Audio: the music player, as an app of its own.
// Everything about the player itself is in Music.swift. This file is only the app around it:
// the menu bar item that shows or hides the player, the menus, and the start-up and shut-down steps.

import Cocoa
import SwiftUI
import Combine

final class AudioAppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var bag = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ notification: Notification) {
        migrateSettingsFromMizzle()                    // before the player reads its settings
        MusicLibraryFile.migrateFromMizzleIfNeeded()   // and its library
        buildMainMenu()
        let music = MusicPlayer.shared
        setUpStatusItem()
        MusicAlarmCenter.shared.start()
        MacRemote.shared.start()                       // only listens if it is turned on in Options
        if UserDefaults.standard.object(forKey: "miniPlayerHotKey") as? Bool ?? true {
            QuickMiniHotKey.shared.setEnabled(true)
        }
        music.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshStatusItem() }
            .store(in: &bag)
        // When a drive is connected, its songs can be played again. A moment later, once the Mac has it ready.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { MusicPlayer.shared.recheckMissing() }
        }
        MusicWindowController.shared.show()
        NSApp.activate(ignoringOtherApps: true)
        if MusicLibraryFile.unreadable {
            // After start-up has finished, so the window is there behind the question.
            RunLoop.main.perform { MusicPlayer.shared.askAboutUnreadableLibrary() }
        }
    }

    /// First launch only: copies the music settings (volume, equaliser, shuffle and so on) from the Mizzle app.
    private func migrateSettingsFromMizzle() {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: "audioSettingsImported") == nil else { return }
        defaults.set(true, forKey: "audioSettingsImported")
        guard let old = UserDefaults(suiteName: "com.example.Mizzle") else { return }
        let skip: Set<String> = ["musicLibrary", "musicLibraryEnc", "musicPlaylist", "musicCurrentPath",
                                 "musicInVault", "musicPauseOnLock", "musicHideWhenLocked"]
        for (key, value) in old.dictionaryRepresentation()
        where (key.hasPrefix("music") || key.hasPrefix("mini") || key.hasPrefix("eq")) && !skip.contains(key) {
            if defaults.object(forKey: key) == nil { defaults.set(value, forKey: key) }
        }
    }

    // Party mode has to be unlocked before the app can quit.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        PartyMode.shared.isOn ? .terminateCancel : .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        MusicPlayer.shared.shutdown()
    }

    // Closing the window leaves the app running in the menu bar, with the music playing.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MusicWindowController.shared.show()
        return true
    }

    // MARK: Menu bar item

    private func setUpStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(statusItemClicked(_:))
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        statusItem = item
        refreshStatusItem()
    }

    private func refreshStatusItem() {
        guard let button = statusItem?.button else { return }
        let playing = MusicPlayer.shared.isPlaying
        let image = NSImage(systemSymbolName: playing ? "music.note.list" : "music.note",
                            accessibilityDescription: "Mizzle Audio")
        image?.isTemplate = true
        button.image = image
        if let title = MusicPlayer.shared.menuBarTitle {
            button.title = " " + title
            button.imagePosition = .imageLeft
        } else {
            button.title = ""
            button.imagePosition = .imageOnly
        }
    }

    /// Click: show or hide the player. Right-click (or control-click): a small menu of controls.
    @objc private func statusItemClicked(_ sender: Any?) {
        let event = NSApp.currentEvent
        let wantsMenu = event?.type == .rightMouseUp || (event?.modifierFlags.contains(.control) ?? false)
        if wantsMenu {
            showControlMenu()
        } else {
            MusicWindowController.shared.toggle()
        }
    }

    private func showControlMenu() {
        let music = MusicPlayer.shared
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector, key: String = "") {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.target = self
            menu.addItem(item)
        }
        add("Show or hide the music player" + (music.isPlaying ? "  \u{2713}" : ""), #selector(togglePlayer))
        add("Show or hide the mini player", #selector(toggleMini))
        if music.nowPlaying != nil || !music.tracks.isEmpty {
            menu.addItem(.separator())
            add(music.currentName, #selector(togglePlayer))
            add(music.isPlaying ? "Pause" : "Play", #selector(playPause))
            add("Next track", #selector(nextTrack))
            add("Previous track", #selector(previousTrack))
            add(music.muted ? "Unmute" : "Mute", #selector(toggleMute))
        }
        menu.addItem(.separator())
        // How long the app has been running (like Mizzle). A button rather than plain text so it shows bright; it does nothing.
        add(uptimeText, #selector(doNothing))
        add("Quit Mizzle Audio", #selector(quit))
        statusItem?.menu = menu
        statusItem?.button?.performClick(nil)
        statusItem?.menu = nil          // so the next left-click toggles the player again
    }

    @objc private func togglePlayer() { MusicWindowController.shared.toggle() }
    @objc private func toggleMini() { MiniPlayerController.shared.toggle() }
    @objc private func playPause() { MusicPlayer.shared.togglePlay() }
    @objc private func nextTrack() { MusicPlayer.shared.next() }
    @objc private func previousTrack() { MusicPlayer.shared.previous() }
    @objc private func toggleMute() { MusicPlayer.shared.muted.toggle() }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func doNothing() {}

    private let started = Date()
    /// "Uptime 3h 12 min", "Uptime 2d 4h 5 min", "Uptime 7 min". Worked out each time the menu opens.
    private var uptimeText: String {
        let minutes = max(0, Int(Date().timeIntervalSince(started) / 60))
        let days = minutes / 1440, hours = (minutes % 1440) / 60, mins = minutes % 60
        if days > 0 { return "Uptime \(days)d \(hours)h \(mins) min" }
        if hours > 0 { return "Uptime \(hours)h \(mins) min" }
        return "Uptime \(mins) min"
    }
    @objc private func showAbout() { MusicAboutWindow.shared.show(tab: 0) }
    @objc private func showHelp() { MusicAboutWindow.shared.show(tab: 1) }

    // MARK: Main menu

    private func buildMainMenu() {
        let main = NSMenu()

        // App menu
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About Mizzle Audio", action: #selector(showAbout), keyEquivalent: "").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Mizzle Audio", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: "Hide Others",
                                         action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Mizzle Audio", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        // Edit menu (so copy and paste work in the text fields)
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)

        // Player menu: the same shortcuts the player had inside Mizzle
        let playerItem = NSMenuItem()
        let player = NSMenu(title: "Player")
        let show = NSMenuItem(title: "Show or hide the music player", action: #selector(togglePlayer), keyEquivalent: "u")
        show.keyEquivalentModifierMask = [.command, .option]
        show.target = self
        player.addItem(show)
        let mini = NSMenuItem(title: "Show or hide the mini player", action: #selector(toggleMini), keyEquivalent: "i")
        mini.keyEquivalentModifierMask = [.command, .option, .control]
        mini.target = self
        player.addItem(mini)
        playerItem.submenu = player
        main.addItem(playerItem)

        // Window menu
        let windowItem = NSMenuItem()
        let window = NSMenu(title: "Window")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        window.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowItem.submenu = window
        main.addItem(windowItem)
        NSApp.windowsMenu = window

        // Help menu: opens the About window on its Shortcuts page
        let helpItem = NSMenuItem()
        let help = NSMenu(title: "Help")
        help.addItem(withTitle: "Mizzle Audio Help and Shortcuts", action: #selector(showHelp), keyEquivalent: "?").target = self
        helpItem.submenu = help
        main.addItem(helpItem)
        NSApp.helpMenu = help

        NSApp.mainMenu = main
    }
}

let app = NSApplication.shared
let delegate = AudioAppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
