import Foundation
import Sentry

/// Crash and hang reports via Sentry. Privacy first: no audio (ever), no screenshots, no view
/// hierarchy, no user, no hostname, no performance tracing. Users can turn it off in Settings.
/// Disabled entirely when the build has no DSN (`SentryDSN` in Info.plist, from app/sentry-dsn).
enum CrashReporting {
    static let enabledKey = "crashReportsEnabled"

    static var dsn: String? {
        guard let s = Bundle.main.object(forInfoDictionaryKey: "SentryDSN") as? String, !s.isEmpty else { return nil }
        return s
    }

    static var isAvailable: Bool { dsn != nil }

    /// The user's choice (default on). Takes effect immediately.
    static var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: enabledKey)
            newValue ? start() : SentrySDK.close()
        }
    }

    static func start() {
        guard let dsn, isEnabled, !SentrySDK.isEnabled else { return }
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "0.0.0"
        let build = info["CFBundleVersion"] as? String ?? "0"
        SentrySDK.start { o in
            o.dsn = dsn
            o.releaseName = "voxat@\(version)+\(build)"
            o.dist = build
            // Local builds are 0.0.0 (no tag); keep them apart from real releases.
            o.environment = version == "0.0.0" ? "development" : "production"
            o.sendDefaultPii = false
            o.tracesSampleRate = 0
            o.enableAppHangTracking = true
            o.appHangTimeoutInterval = 3
            o.enableAutoSessionTracking = true      // crash-free rate
            o.enableNetworkBreadcrumbs = false
            o.beforeSend = { event in
                event.serverName = nil              // the Mac's name
                event.user = nil
                return event
            }
        }
    }

    /// Local development builds only (version 0.0.0): `--args -crashTest YES` crashes 3 s after
    /// launch, to check that reports arrive symbolicated.
    static func scheduleTestCrashIfRequested() {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        guard version == "0.0.0", UserDefaults.standard.bool(forKey: "crashTest") else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { crashForTesting() }
    }

    @inline(never) private static func crashForTesting() {
        fatalError("Voxat test crash (development build, -crashTest)")
    }

    /// Non-identifying context that helps reproduce audio bugs: which effects and sample rates.
    static func setContext(effects: [String], inputRate: Double, outputRate: Double) {
        guard SentrySDK.isEnabled else { return }
        SentrySDK.configureScope { scope in
            scope.setTag(value: effects.isEmpty ? "none" : effects.joined(separator: ", "), key: "effects")
            scope.setContext(value: ["input_rate": inputRate, "output_rate": outputRate], key: "audio")
        }
    }
}
