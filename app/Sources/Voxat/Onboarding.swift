import AVFoundation
import AppKit
import Combine
import SwiftUI

/// First-run setup: mic access → driver → try it → use Voxat Mic in apps. Every step checks itself
/// off live (polling the real state), so it never asks for something that's already done.
enum Onboarding {
    static let doneKey = "onboardingDone"
    static var isDone: Bool {
        get { UserDefaults.standard.bool(forKey: doneKey) }
        set { UserDefaults.standard.set(newValue, forKey: doneKey) }
    }

    /// Shown on first launch, unless this Mac is already set up (existing users skip it).
    @MainActor static var isNeeded: Bool {
        if UserDefaults.standard.bool(forKey: "showOnboarding") { return true }   // testing
        if isDone { return false }
        let ready = AppModel.shared.driverState == .installed
            && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        if ready { isDone = true }
        return !ready
    }
}

@MainActor
final class OnboardingModel: ObservableObject {
    enum Step: Int, CaseIterable { case mic, driver, tryIt, apps }

    @Published private(set) var micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    @Published private(set) var heardVoice = false
    @Published private(set) var voxatIsDefault = false
    @Published private(set) var users: [String] = []
    private var loudFrames = 0
    private var timer: Timer?
    private var bag: Set<AnyCancellable> = []
    let model = AppModel.shared

    init() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
            MainActor.assumeIsolated { OnboardingWindow.shared.model?.refresh() }
        }
        model.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &bag)
    }

    func stop() { timer?.invalidate(); timer = nil }

    func refresh() {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        if status != micStatus {
            micStatus = status
            if status == .authorized {
                SettingsGuide.shared.close()
                model.restart()     // reopen the mic now that we may
            }
        }
        // "Heard you": a few frames of clear voice on what apps receive.
        if isDone(.driver), !heardVoice, model.running, let level = MeterModel.shared.outHistory.last {
            loudFrames = level > 0.5 ? loudFrames + 1 : max(0, loudFrames - 1)
            if loudFrames >= 4 { heardVoice = true }
        }
        let isDefault = model.voxatMicIsDefault
        if isDefault != voxatIsDefault { voxatIsDefault = isDefault }
        let names = MicWatcher.shared.voxatUsers.map(\.name)
        if names != users { users = names }
    }

    func isDone(_ step: Step) -> Bool {
        switch step {
        case .mic: return micStatus == .authorized
        case .driver: return model.driverState == .installed
        case .tryIt: return heardVoice
        case .apps: return voxatIsDefault || !users.isEmpty
        }
    }

    /// The first step that isn't done yet; nil when everything is.
    var current: Step? { Step.allCases.first { !isDone($0) } }

    func requestMic() {
        if micStatus == .notDetermined {
            Task {
                _ = await AVCaptureDevice.requestAccess(for: .audio)
                refresh()
            }
        } else {
            SettingsGuide.shared.show(title: "Turn on Voxat",
                                      detail: "In Microphone, switch on Voxat. Setup continues by itself.")
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
        }
    }

    func skipTry() { heardVoice = true }
}

// MARK: - Window

@MainActor
final class OnboardingWindow: NSObject, NSWindowDelegate {
    static let shared = OnboardingWindow()
    private var window: NSWindow?
    private(set) var model: OnboardingModel?
    var onFinish: (() -> Void)?

    func show() {
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let m = OnboardingModel()
        model = m
        let host = NSHostingController(rootView: OnboardingView(onboarding: m) { [weak self] in self?.finish() })
        host.sizingOptions = [.preferredContentSize]
        let w = NSWindow(contentViewController: host)
        w.styleMask = [.titled, .closable, .fullSizeContentView]
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.isMovableByWindowBackground = true
        w.title = "Set Up Voxat"
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.center()
        window = w
        AppModel.shared.setPreview("onboarding", visible: true)   // live waveform needs the mic open
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func finish() {
        Onboarding.isDone = true
        window?.close()
        onFinish?()
    }

    func windowWillClose(_ notification: Notification) {
        AppModel.shared.setPreview("onboarding", visible: false)
        SettingsGuide.shared.close()
        model?.stop()
        model = nil
        window = nil
    }
}

// MARK: - View

struct OnboardingView: View {
    @ObservedObject var onboarding: OnboardingModel
    @AppStorage(CrashReporting.enabledKey) private var crashReports = true
    let finish: () -> Void

    var body: some View {
        let model = onboarding.model
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                AppIconView(size: 84)
                    .shadow(color: .black.opacity(0.25), radius: 10, y: 4)
                Text("Welcome to Voxat").font(.largeTitle.weight(.semibold))
                Text("Clean up your microphone in every app. A few quick steps and you’re set.")
                    .font(.title3).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.top, 34)
            .padding(.bottom, 24)

            VStack(spacing: 0) {
                stepRow(.mic, "Allow microphone access",
                        "Voxat cleans up your mic. It only opens it while an app is using Voxat Mic.") {
                    if onboarding.micStatus == .denied || onboarding.micStatus == .restricted {
                        Button("Open System Settings") { onboarding.requestMic() }
                            .buttonStyle(.borderedProminent)
                    } else {
                        Button("Allow Access") { onboarding.requestMic() }
                            .buttonStyle(.borderedProminent)
                    }
                }
                Divider().padding(.leading, 58)
                stepRow(.driver, "Install the Voxat Mic driver",
                        "Adds “Voxat Mic” to your Mac’s inputs. macOS asks for your password once.") {
                    if model.driverBusy {
                        ProgressView().controlSize(.small)
                    } else {
                        Button(model.driverState == .outdated ? "Update" : "Install") { model.installDriver() }
                            .buttonStyle(.borderedProminent)
                            .disabled(model.driverState == .notBundled)
                    }
                }
                Divider().padding(.leading, 58)
                stepRow(.tryIt, "Hear the difference",
                        onboarding.isDone(.tryIt) ? "Heard you. Grey is your mic, mint is what apps hear."
                                                  : "Say something. Grey is your mic, mint is what apps hear.") {
                    Button("Skip") { onboarding.skipTry() }
                }
                Divider().padding(.leading, 58)
                stepRow(.apps, "Choose “Voxat Mic” in your apps",
                        appsSubtitle) {
                    Button("Make It the Default") { model.makeVoxatMicDefault(); onboarding.refresh() }
                        .buttonStyle(.borderedProminent)
                }
            }
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.primary.opacity(0.05)))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.primary.opacity(0.07)))
            .padding(.horizontal, 28)
            .animation(.snappy(duration: 0.3), value: onboarding.current)

            HStack {
                Toggle("Open at login", isOn: Binding(get: { model.launchAtLogin }, set: { model.launchAtLogin = $0 }))
                    .toggleStyle(.checkbox)
                if CrashReporting.isAvailable {
                    Toggle("Send crash reports", isOn: Binding(get: { crashReports }, set: { CrashReporting.isEnabled = $0 }))
                        .toggleStyle(.checkbox)
                        .help("Anonymous crash and hang reports. Never any audio.")
                        .padding(.leading, 14)
                }
                Spacer()
                if onboarding.current == nil {
                    Button("Done") { finish() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Finish Later") { finish() }
                }
            }
            .controlSize(.large)
            .padding(.horizontal, 30)
            .padding(.vertical, 22)
        }
        .frame(width: 620)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var appsSubtitle: String {
        if !onboarding.users.isEmpty {
            return "\(ListFormatter.localizedString(byJoining: onboarding.users)) \(onboarding.users.count == 1 ? "is" : "are") using Voxat Mic."
        }
        if onboarding.voxatIsDefault {
            return "Voxat Mic is your Mac’s default input. When Voxat is off, your real mic takes over."
        }
        return "Pick it as the microphone in Zoom, Meet, Discord… or make it the Mac’s default input."
    }

    @ViewBuilder
    private func stepRow<Actions: View>(_ step: OnboardingModel.Step, _ title: String, _ subtitle: String,
                                        @ViewBuilder actions: () -> Actions) -> some View {
        let done = onboarding.isDone(step)
        let current = onboarding.current == step
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 14) {
                StepBadge(number: step.rawValue + 1, done: done, current: current)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                        .foregroundStyle(done || current ? .primary : .secondary)
                    Text(subtitle).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                if current { actions() }
            }
            // Step 3's live check: the waveform, as soon as the driver is in.
            if step == .tryIt, (current || done), onboarding.isDone(.driver) {
                LiveWaveform(active: onboarding.model.running)
                    .frame(height: 54)
                    .padding(.leading, 44)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(current ? Color.accentColor.opacity(0.06) : .clear)
    }
}

struct StepBadge: View {
    let number: Int
    let done: Bool
    let current: Bool

    var body: some View {
        ZStack {
            Circle()
                .fill(done ? mint : current ? Color.accentColor : Color.primary.opacity(0.08))
            if done {
                Image(systemName: "checkmark").font(.system(size: 13, weight: .bold)).foregroundStyle(.black.opacity(0.75))
                    .transition(.scale.combined(with: .opacity))
            } else {
                Text("\(number)").font(.system(size: 14, weight: .semibold, design: .rounded))
                    .foregroundStyle(current ? .white : .secondary)
            }
        }
        .frame(width: 30, height: 30)
        .animation(.spring(duration: 0.35, bounce: 0.4), value: done)
    }
}

// MARK: - System Settings guide

/// A small floating card docked beside System Settings while the user flips a switch there,
/// with the app icon so they know what to look for. Closes itself once the permission arrives.
@MainActor
final class SettingsGuide {
    static let shared = SettingsGuide()
    private var panel: NSPanel?

    func show(title: String, detail: String) {
        close()
        let view = NSHostingView(rootView: SettingsGuideView(title: title, detail: detail) { [weak self] in self?.close() })
        let size = view.fittingSize
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                        styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        p.isFloatingPanel = true
        p.level = .floating
        p.backgroundColor = .clear
        p.hasShadow = true
        p.isOpaque = false
        p.contentView = view
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        if let screen = NSScreen.main?.visibleFrame {
            // Bottom-right, out of the way of System Settings (which opens centered).
            p.setFrameOrigin(NSPoint(x: screen.maxX - size.width - 24, y: screen.minY + 24))
        }
        p.orderFrontRegardless()
        panel = p
    }

    func close() {
        panel?.close()
        panel = nil
    }
}

struct SettingsGuideView: View {
    let title: String
    let detail: String
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            AppIconView(size: 52)
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.headline)
                Text(detail).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    Image(systemName: "arrow.left")
                    Text("Privacy & Security → Microphone → Voxat")
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(mint)
            }
            .frame(width: 230, alignment: .leading)
            Button(action: dismiss) {
                Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(16)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
        .padding(1)
    }
}
