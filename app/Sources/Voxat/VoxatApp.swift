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

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    @MainActor static weak var shared: AppDelegate?
    private var window: NSWindow?
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var iconSubscription: AnyCancellable?
    private var titleSubscription: AnyCancellable?

    static let statusAutosaveName = "VoxatStatus"

    private var launchedAtLogin = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        LegacyMigration.run()
        CrashReporting.start()
        CrashReporting.scheduleTestCrashIfRequested()
        launchedAtLogin = Self.isLoginLaunch()
    }

    /// Started by "Open at login"? Then stay in the menu bar: showing the window would open the
    /// mic (for the live waveform) and light macOS's recording indicator at every login.
    private static func isLoginLaunch() -> Bool {
        // For testing: open build/Voxat.app --args -simulateLoginLaunch YES
        if UserDefaults.standard.bool(forKey: "simulateLoginLaunch") { return true }
        // Login items get this flag on the launch event…
        if let event = NSAppleEventManager.shared().currentAppleEvent,
           event.eventID == kAEOpenApplication,
           event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem {
            return true
        }
        // …but not reliably for SMAppService, so also treat "within 90 s of logging in" as a login launch.
        guard let login = consoleLoginTime() else { return false }
        return Date().timeIntervalSince(login) < 90
    }

    /// When the current user logged in at the console (from the utmpx login records).
    private static func consoleLoginTime() -> Date? {
        let user = NSUserName()
        var latest: Date?
        setutxent()
        defer { endutxent() }
        while let entry = getutxent() {
            var e = entry.pointee
            guard e.ut_type == USER_PROCESS else { continue }
            let name = withUnsafeBytes(of: &e.ut_user) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
            let line = withUnsafeBytes(of: &e.ut_line) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
            guard name == user, line == "console" else { continue }
            let t = Date(timeIntervalSince1970: TimeInterval(e.ut_tv.tv_sec))
            if latest == nil || t > latest! { latest = t }
        }
        return latest
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated {
            AppDelegate.shared = self
            // Dev: `-forceAppearance light|dark` to check both looks without changing the system setting.
            switch UserDefaults.standard.string(forKey: "forceAppearance") {
            case "light": NSApp.appearance = NSAppearance(named: .aqua)
            case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
            default: break
            }
            Updates.shared.start()
            setUpStatusItem()
            MicWatcher.shared.start()
            if Onboarding.isNeeded {
                showSetup()
            } else if !launchedAtLogin {
                showWindow()
            }
        }
    }

    /// Opening the app again (Finder, Spotlight, `open`) brings the window back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainActor.assumeIsolated { showWindow() }
        return true
    }

    /// voxat://profile?name=Calls  (or ?id=<uuid>) switches profiles; voxat://toggle, voxat://bypass;
    /// voxat://menu opens the menu bar panel; voxat://test records a 10 s test sample.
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
                case "test":
                    UIState.shared.selection = .pane(.test)
                    showWindow()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { AppModel.shared.startTest() }
                case "setup":
                    showSetup()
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
        pop.delegate = self
        let host = NSHostingController(rootView: MenuPanel().environmentObject(AppModel.shared))
        host.sizingOptions = .preferredContentSize
        pop.contentViewController = host
        popover = pop

        let model = AppModel.shared
        iconSubscription = Publishers.CombineLatest4(model.$enabled.combineLatest(model.$running), model.$starting,
                                                     model.$bypassAll, MicWatcher.shared.$clients)
            .receive(on: RunLoop.main)
            .sink { [weak self] onRunning, starting, bypass, clients in
                MainActor.assumeIsolated {
                    self?.statusInputs = (onRunning.0, onRunning.1, starting, bypass, clients)
                    self?.updateStatusIcon()
                }
            }
    }

    // MARK: Menu bar icon (see StatusGlyph for the visual language)

    private var statusInputs: (enabled: Bool, running: Bool, starting: Bool, bypass: Bool, clients: [MicWatcher.Client])
        = (false, false, true, false, [])
    private var knownWarningIDs: Set<String> = []
    private var blinkUntil = Date.distantPast
    private var animationTimer: Timer?
    private var phase: CGFloat = 0
    private var smoothedLevel: CGFloat = 0
    private var lastGlyph: StatusGlyph?

    @MainActor
    private func updateStatusIcon() {
        let (enabled, running, starting, bypass, clients) = statusInputs
        let warnings = clients.filter { $0.problem != nil }
        let users = clients.filter(\.usesVoxat)

        // A newly affected app makes the badge blink for a few seconds before it holds steady.
        let ids = Set(warnings.map(\.id))
        if !ids.subtracting(knownWarningIDs).isEmpty { blinkUntil = Date().addingTimeInterval(4) }
        knownWarningIDs = ids

        let live = running && !users.isEmpty
        let blinking = !warnings.isEmpty && Date() < blinkUntil
        let needsTimer = live || blinking
        if needsTimer, animationTimer == nil {
            animationTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 20, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.animationTick() }
            }
        } else if !needsTimer {
            animationTimer?.invalidate(); animationTimer = nil
        }

        var glyph = StatusGlyph()
        // Off = flat; on (mic closed until an app needs it, or open) = wave; live = mint and moving.
        glyph.shape = !enabled ? .flat : bypass ? .raw : .wave
        glyph.faded = starting && enabled
        glyph.live = live
        glyph.phase = phase
        glyph.level = smoothedLevel
        glyph.badge = !warnings.isEmpty && (!blinking || Int(Date().timeIntervalSinceReferenceDate / 0.45) % 2 == 0)

        let tip: String
        if let w = warnings.first {
            switch w.problem {
            case .bypassing(let device)?: tip = "\(w.name) is recording from \(device), not Voxat Mic"
            default: tip = "\(w.name) is listening to Voxat Mic, but Voxat is off"
            }
        } else if live {
            tip = "Voxat is live in " + ListFormatter.localizedString(byJoining: users.map(\.name))
        } else if starting && enabled {
            tip = "Voxat is starting"
        } else if enabled {
            tip = "Voxat is ready. The mic opens when an app uses Voxat Mic."
        } else {
            tip = "Voxat is off"
        }
        let fullTip = bypass && enabled ? tip + " (bypass: apps hear your raw mic)" : tip

        guard let button = statusItem?.button else { return }
        if glyph != lastGlyph {
            button.image = glyph.image(accessibility: fullTip)
            lastGlyph = glyph
        }
        if button.toolTip != fullTip { button.toolTip = fullTip }
    }

    /// 20 fps while live (the wave flows and swells with your voice) or while the badge blinks.
    @MainActor
    private func animationTick() {
        phase = (phase + 0.55 / 20).truncatingRemainder(dividingBy: 1)
        let out = MeterModel.shared.outLevel
        let target = CGFloat(max(0, min(1, (20 * log10(max(out, 1e-5)) + 54) / 44)))
        smoothedLevel += (target - smoothedLevel) * (target > smoothedLevel ? 0.45 : 0.12)
        updateStatusIcon()
    }

    // The menu bar panel shows live audio too, so it keeps the mic open while shown.
    func popoverWillShow(_ notification: Notification) {
        MainActor.assumeIsolated { AppModel.shared.setPreview("panel", visible: true) }
    }

    func popoverDidClose(_ notification: Notification) {
        MainActor.assumeIsolated { AppModel.shared.setPreview("panel", visible: false) }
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

    /// The first-run setup window; finishing it opens the main window.
    @MainActor
    func showSetup() {
        popover?.performClose(nil)
        OnboardingWindow.shared.onFinish = { [weak self] in self?.showWindow() }
        OnboardingWindow.shared.show()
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
            // The mic opens for the live waveform only while the window is actually on screen.
            NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification,
                                                   object: w, queue: .main) { [weak w] _ in
                MainActor.assumeIsolated {
                    AppModel.shared.setPreview("window", visible: w?.occlusionState.contains(.visible) == true)
                }
            }
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { _ in
                MainActor.assumeIsolated { AppModel.shared.setPreview("window", visible: false) }
            }
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            AppModel.shared.saveChain()
            AppModel.shared.handBackDefaultInput()   // don't leave apps on a silent Voxat Mic
            AppModel.shared.stop()
        }
    }
}

