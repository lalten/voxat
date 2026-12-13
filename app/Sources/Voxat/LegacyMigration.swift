import Foundation

/// One-time carry-over from when the app was called Denoise (bundle ID local.denoise.app):
/// profiles and plugin settings in Application Support, and preferences (active profile,
/// microphone, last pane, window frame). The old files are left in place.
enum LegacyMigration {
    private static let oldDomain = "local.denoise.app"
    private static let doneKey = "migratedFromDenoise"

    static func run() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: doneKey) else { return }
        defaults.set(true, forKey: doneKey)

        if let old = defaults.persistentDomain(forName: oldDomain) {
            for (key, value) in old where !key.hasPrefix("SU") {   // Sparkle state starts fresh
                let newKey = key.replacingOccurrences(of: "Denoise", with: "Voxat")
                if defaults.object(forKey: newKey) == nil { defaults.set(value, forKey: newKey) }
            }
        }

        let fm = FileManager.default
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let oldDir = support.appendingPathComponent("Denoise", isDirectory: true)
        let newDir = support.appendingPathComponent("Voxat", isDirectory: true)
        if fm.fileExists(atPath: oldDir.path), !fm.fileExists(atPath: newDir.path) {
            do { try fm.copyItem(at: oldDir, to: newDir) }
            catch { NSLog("Voxat: couldn't copy settings from Denoise: \(error)") }
        }
    }
}
