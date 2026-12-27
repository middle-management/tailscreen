import Foundation
import TailscreenAudio
import TailscreenProtocol

/// What `scripts/e2e-calls.sh` asked this app instance to do. Linked only into
/// builds made with `TAILSCREEN_E2E_HOOKS=1`: it answers the guest approval
/// gate by itself, which no shipped build may do.
public struct ScriptedCall: Sendable {
    /// Where `mark` writes and where the script asks for the end. Files rather
    /// than output and signals, because a Windows GUI app has neither.
    public let controlDirectory: URL
    public let relayMapURL: String?
    public let sharesLink: Bool
    public let joinToken: String?
    public let speaks: Bool

    /// Nil unless a script is driving.
    public init?(environment: [String: String] = ProcessInfo.processInfo.environment) {
        func value(_ name: String) -> String? {
            environment[name].flatMap { $0.isEmpty ? nil : $0 }
        }
        guard let directory = value("TAILSCREEN_E2E_CONTROL_DIR") else { return nil }
        controlDirectory = URL(fileURLWithPath: directory)
        relayMapURL = value("TAILSCREEN_E2E_RELAY_MAP_URL")
        sharesLink = value("TAILSCREEN_AUTOSTART_SHARE") == "link"
        joinToken = value("TAILSCREEN_AUTOJOIN_LINK")
        speaks = value("TAILSCREEN_AUTOSTART_MIC") == "1"
    }

    /// Report a milestone. Atomic, so the script never reads half a token.
    public func mark(_ name: String, _ text: String = "") {
        do {
            try FileManager.default.createDirectory(
                at: controlDirectory, withIntermediateDirectories: true)
            try Data(text.utf8).write(
                to: controlDirectory.appendingPathComponent(name), options: .atomic)
        } catch {
            FileHandle.standardError.write(Data("scripted call: \(name): \(error)\n".utf8))
        }
    }

    public var shouldEnd: Bool {
        FileManager.default.fileExists(atPath: controlDirectory.appendingPathComponent("end").path)
    }

    /// Save the diagnostics while the call is still up, then exit.
    public func end() -> Never {
        do {
            _ = try DiagnosticsHost.exportIfRequested()
            mark("ended")
            exit(0)
        } catch {
            FileHandle.standardError.write(Data("scripted call: export: \(error)\n".utf8))
            exit(1)
        }
    }

    public func makeMicrophone() -> MicrophoneCapturing {
        ThreadedMicrophone(source: ToneSource())
    }
}
