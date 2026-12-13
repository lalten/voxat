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
            showWindow()
        }
    }

    /// Opening the app again (Finder, Spotlight, `open`) brings the window back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainActor.assumeIsolated { showWindow() }
        return true
    }

    /// voxat://profile?name=Calls  (or ?id=<uuid>) switches profiles; voxat://toggle, voxat://bypass.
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
        iconSubscription = model.$running.combineLatest(model.$bypassAll)
            .receive(on: RunLoop.main)
            .sink { [weak self] running, bypass in
                let name = running ? (bypass ? "mic" : "waveform.and.mic") : "mic.slash"
                let image = NSImage(systemSymbolName: name, accessibilityDescription: "Voxat")
                image?.isTemplate = true
                self?.statusItem?.button?.image = image
            }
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

