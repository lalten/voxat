import Foundation

/// Installs the bundled VoxatMic.driver into the system HAL plug-ins folder,
/// using the standard macOS administrator prompt.
enum DriverInstaller {
    enum State: Equatable {
        case notInstalled
        case outdated      // installed, but differs from the copy bundled in the app
        case installed
        case notBundled    // dev build without the driver inside the app
    }

    static let installedURL = URL(fileURLWithPath: "/Library/Audio/Plug-Ins/HAL/VoxatMic.driver")
    /// The driver from when the app was called Denoise; removed on install so only one virtual mic shows up.
    static let legacyURL = URL(fileURLWithPath: "/Library/Audio/Plug-Ins/HAL/DenoiseMic.driver")

    static var bundledURL: URL? {
        guard let url = Bundle.main.resourceURL?.appendingPathComponent("VoxatMic.driver"),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    private static func binary(_ driver: URL) -> Data? {
        try? Data(contentsOf: driver.appendingPathComponent("Contents/MacOS/VoxatMic"))
    }

    static var state: State {
        let installed = FileManager.default.fileExists(atPath: installedURL.path)
        guard let bundled = bundledURL else { return installed ? .installed : .notBundled }
        guard installed else { return .notInstalled }
        return binary(bundled) == binary(installedURL) ? .installed : .outdated
    }

    static func install() async throws {
        guard let src = bundledURL else { throw InstallError.notBundled }
        let dest = installedURL.path
        try await runAsAdmin("""
            rm -rf \(q(legacyURL.path)) \(q(dest)) && cp -R \(q(src.path)) \(q(dest)) && chown -R root:wheel \(q(dest)) && killall coreaudiod
            """, prompt: "Voxat wants to install its virtual microphone driver.")
    }

    static func uninstall() async throws {
        try await runAsAdmin("rm -rf \(q(installedURL.path)) \(q(legacyURL.path)) && killall coreaudiod",
                             prompt: "Voxat wants to remove its virtual microphone driver.")
    }

    enum InstallError: LocalizedError {
        case notBundled
        case cancelled
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .notBundled: return "This build doesn't include the driver. Rebuild with scripts/build-app.sh."
            case .cancelled: return "Driver install cancelled."
            case .failed(let msg): return "Driver install failed: \(msg)"
            }
        }
    }

    /// Single-quotes a path for the shell.
    private static func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    private static func runAsAdmin(_ shell: String, prompt: String) async throws {
        func asString(_ s: String) -> String {
            "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        let script = "do shell script \(asString(shell)) with prompt \(asString(prompt)) with administrator privileges"
        let (status, stderr) = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<(Int32, String), Error>) in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", script]
            let err = Pipe()
            p.standardError = err
            p.standardOutput = Pipe()
            p.terminationHandler = { proc in
                let msg = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                cont.resume(returning: (proc.terminationStatus, msg))
            }
            do { try p.run() } catch { cont.resume(throwing: error) }
        }
        guard status == 0 else {
            if stderr.contains("-128") { throw InstallError.cancelled }
            throw InstallError.failed(stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
}
