import AppKit
import SwiftUI

import Combine

@main
struct VoxatApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    var body: some Scene {
        Settings { EmptyView() }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor static weak var shared: AppDelegate?
    private var window: NSWindow?
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var iconSubscription: AnyCancellable?
    private var titleSubscription: AnyCancellable?

    static let statusAutosaveName = "VoxatStatus"

    func applicationWillFinishLaunching(_ notification: Notification) {
        LegacyMigration.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated {
            AppDelegate.shared = self
            Updates.shared.start()
            setUpStatusItem()
            MicWatcher.shared.start()
            showWindow()
        }
    }

    /// Opening the app again (Finder, Spotlight, `open`) brings the window back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainActor.assumeIsolated { showWindow() }
        return true
    }

    /// voxat://profile?name=Calls  (or ?id=<uuid>) switches profiles; voxat://toggle, voxat://bypass;
    /// voxat://menu opens the menu bar panel.
    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated {
            let model = AppModel.shared
            for url in urls where url.scheme == "voxat" {
                let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                func q(_ k: String) -> String? { items.first { $0.name == k }?.value }
                switch url.host {
                case "profile":
                    let target = model.profiles.first {
                        $0.id.uuidString == q("id") || $0.name.localizedCaseInsensitiveCompare(q("name") ?? "") == .orderedSame
                    }
                    if let target { model.activateProfile(target.id) }
                case "toggle":
                    model.toggle()
                case "bypass":
                    model.bypassAll.toggle()
                case "menu":
                    if popover?.isShown != true { togglePopover(nil) }
                default:
                    showWindow()
                }
            }
        }
    }

    @MainActor
    private func setUpStatusItem() {
        // New status items land on the far left, where a crowded menu bar hides them behind the notch.
        // Seed a position next to the clock; if the user later Cmd-drags it, macOS keeps their choice.
        let key = "NSStatusItem Preferred Position \(Self.statusAutosaveName)"
        if UserDefaults.standard.object(forKey: key) == nil {
            UserDefaults.standard.set(200, forKey: key)
        }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.autosaveName = Self.statusAutosaveName
        item.behavior = []   // can't be removed by dragging out of the menu bar
        item.isVisible = true
        item.button?.target = self
        item.button?.action = #selector(togglePopover(_:))
        statusItem = item

        let pop = NSPopover()
        pop.behavior = .transient
        let host = NSHostingController(rootView: MenuPanel().environmentObject(AppModel.shared))
        host.sizingOptions = .preferredContentSize
        pop.contentViewController = host
        popover = pop

        let model = AppModel.shared
        iconSubscription = model.$running.combineLatest(model.$bypassAll, MicWatcher.shared.$warnings)
            .receive(on: RunLoop.main)
            .sink { [weak self] running, bypass, warnings in
                self?.updateStatusIcon(running: running, bypass: bypass, warnings: warnings)
            }
    }

    private var lastWarningIDs: Set<String> = []
    private var blinkTimer: Timer?
    private var blinkOn = false

    /// Normal icon reflects run state. While an app records without Voxat Mic (or into a silent
    /// Voxat Mic), it becomes an orange warning; a newly affected app makes it blink a few times first.
    @MainActor
    private func updateStatusIcon(running: Bool, bypass: Bool, warnings: [MicWatcher.Warning]) {
        guard let button = statusItem?.button else { return }
        let normalName = running ? (bypass ? "mic" : "waveform.and.mic") : "mic.slash"
        let normal = NSImage(systemSymbolName: normalName, accessibilityDescription: "Voxat")
        normal?.isTemplate = true

        let ids = Set(warnings.map(\.id))
        let isNew = !ids.subtracting(lastWarningIDs).isEmpty
        lastWarningIDs = ids

        guard let first = warnings.first else {
            blinkTimer?.invalidate(); blinkTimer = nil
            button.image = normal
            button.toolTip = "Voxat"
            return
        }
        let warn = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Microphone warning")?
            .withSymbolConfiguration(.init(paletteColors: [.black, .systemOrange]))
        switch first.problem {
        case .bypassing(let device): button.toolTip = "\(first.appName) is recording from \(device), not Voxat Mic"
        case .silent: button.toolTip = "\(first.appName) is listening to Voxat Mic, but Voxat is off"
        }
        guard isNew else {
            if blinkTimer == nil { button.image = warn }
            return
        }
        blinkTimer?.invalidate()
        var flips = 0
        blinkTimer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, let button = self.statusItem?.button else { timer.invalidate(); return }
                flips += 1
                self.blinkOn.toggle()
                button.image = self.blinkOn ? warn : normal
                if flips >= 9 {   // ends on the warning icon
                    timer.invalidate(); self.blinkTimer = nil
                    button.image = warn
                }
            }
        }
        button.image = warn
        blinkOn = true
    }

    @objc private func togglePopover(_ sender: Any?) {
        MainActor.assumeIsolated {
            guard let pop = popover, let button = statusItem?.button else { return }
            if pop.isShown {
                pop.performClose(sender)
            } else {
                pop.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
                pop.contentViewController?.view.window?.makeKey()
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }

    @MainActor
    func showWindow() {
        popover?.performClose(nil)
        if window == nil {
            // Native AppKit split view so the sidebar gets the system (floating, translucent) treatment.
            let split = NSSplitViewController()
            let sidebarHost = NSHostingController(rootView: SidebarView().environmentObject(AppModel.shared))
            sidebarHost.sizingOptions = []
            let sidebar = NSSplitViewItem(sidebarWithViewController: sidebarHost)
            sidebar.minimumThickness = 210
            sidebar.maximumThickness = 280
            sidebar.canCollapse = false
            let detailHost = NSHostingController(rootView: DetailView().environmentObject(AppModel.shared))
            detailHost.sizingOptions = []
            split.addSplitViewItem(sidebar)
            split.addSplitViewItem(NSSplitViewItem(viewController: detailHost))

            let w = NSWindow(contentViewController: split)
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            let toolbar = NSToolbar(identifier: "main")
            toolbar.displayMode = .iconOnly
            w.toolbar = toolbar
            w.toolbarStyle = .unified
            w.titlebarSeparatorStyle = .none
            titleSubscription = UIState.shared.$selection.combineLatest(AppModel.shared.$profiles)
                .receive(on: RunLoop.main)
                .sink { [weak w] _, _ in w?.title = UIState.shared.title(model: AppModel.shared) }
            w.setContentSize(NSSize(width: 780, height: 560))
            w.contentMinSize = NSSize(width: 660, height: 440)
            w.setFrameAutosaveName("VoxatMain")
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            AppModel.shared.saveChain()
            AppModel.shared.stop()
        }
    }
}

