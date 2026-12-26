import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

enum DesktopEnvironment: String, Codable {
    case plasma, icewm
    var title: String { self == .plasma ? "Plasma" : "IceWM" }
    var service: String { self == .plasma ? "dankrelay-plasma" : "dankrelay-desktop" }
    var installName: String { self == .plasma ? "plasma" : "desktop" }
    var script: String { ".local/share/dankrelay/\(installName)1/desktop.py" }
}

enum HostPlatform: String, Codable {
    case linux, windows
}

struct HostProfile: Codable, Equatable {
    var id = UUID()
    var displayName: String
    var sshTarget: String
    var desktopEnvironment: DesktopEnvironment
    // Older clients saved only the Linux desktop and can ignore this extra field.
    var platform: HostPlatform?
    var autoMode = true
    var preferAV1: Bool?
    var preferQUIC: Bool?
    var resolutionMode: String?
    var maxBitrateMbps: Int?
    var accentColorHex: String?
    var notes: String?
    var lastConnectedAt: Date?
    var pinned = false

    var system: HostPlatform {
        get { platform ?? .linux }
        set { platform = newValue }
    }
    var isWindows: Bool { system == .windows }
    var desktopTitle: String { isWindows ? "Windows" : "Linux · \(desktopEnvironment.title)" }
    // The Windows installer uses the Plasma bridge path and stream options.
    // Only a Linux desktop has a user service that the client can stop or update.
    var bridge: DesktopEnvironment { isWindows ? .plasma : desktopEnvironment }
    var linuxDesktop: DesktopEnvironment? { isWindows ? nil : desktopEnvironment }

    static func validTarget(_ value: String) -> Bool {
        guard !value.isEmpty, !value.hasPrefix("-"),
              value.range(of: #"^[a-zA-Z0-9._+%:@-]+$"#, options: .regularExpression) != nil,
              !value.contains(where: { $0.isWhitespace }) else { return false }
        let parts = value.components(separatedBy: "@")
        return parts.count <= 2 && parts.allSatisfy { !$0.isEmpty && !$0.hasPrefix("-") }
    }
}

enum SSHConfigDiscovery {
    static func aliases(in config: String) -> [String] {
        var seen = Set<String>(), result = [String]()
        // Only Host starts a new host section, including after a Match block.
        for line in config.split(whereSeparator: { $0.isNewline }) {
            let fields = line.prefix(while: { $0 != "#" }).split(whereSeparator: {
                $0.isWhitespace || $0 == "="
            })
            guard fields.first?.lowercased() == "host" else { continue }
            for field in fields.dropFirst() {
                let name = String(field).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                if HostProfile.validTarget(name), seen.insert(name.lowercased()).inserted {
                    result.append(name)
                }
            }
        }
        return result
    }

    static func discover() -> [String] {
        let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh/config")
        return aliases(in: (try? String(contentsOf: file, encoding: .utf8)) ?? "")
    }
}

// Main-thread model. Commit in memory only after an atomic save succeeds.
final class HostStore {
    private let file: URL
    private(set) var profiles = [HostProfile]()
    private(set) var loadError: Error?

    private struct ChangedElsewhere: LocalizedError {
        var errorDescription: String? {
            "This machine changed in another copy of DankRelay. Reopen the app to load the latest settings."
        }
    }

    init(environment: DesktopEnvironment, defaults: UserDefaults = .standard,
         directory: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/DankRelay")) {
        file = directory.appendingPathComponent("hosts.json")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            // A normal launch only reads the atomically replaced file. It can
            // proceed while another instance is committing a change.
            if defaults.bool(forKey: "MigratedHostProfiles") {
                profiles = try read()
                return
            }
            try withLock {
                var merged = try read()
                // The two preview apps shared hosts.json. Keep that file on upgrade.
                let legacy = [defaults.string(forKey: "RemoteHost") ?? ""] +
                    (defaults.stringArray(forKey: "RecentHosts") ?? [])
                for raw in legacy {
                    let target = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard HostProfile.validTarget(target),
                          !merged.contains(where: { $0.sshTarget == target && ($0.isWindows || $0.desktopEnvironment == environment) })
                    else { continue }
                    merged.append(HostProfile(displayName: target, sshTarget: target, desktopEnvironment: environment,
                                              autoMode: defaults.object(forKey: "AutoMode") as? Bool ?? true))
                }
                try write(merged)
                defaults.set(true, forKey: "MigratedHostProfiles")
                profiles = merged
            }
        } catch { loadError = error }
    }

    // Lock a stable sibling, since an atomic write replaces the hosts.json inode.
    private func withLock(_ body: () throws -> Void) throws {
        let fd = open(file.appendingPathExtension("lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        try body()
    }

    private func read() throws -> [HostProfile] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        let values = try JSONDecoder().decode([HostProfile].self, from: Data(contentsOf: file))
        guard Set(values.map(\.id)).count == values.count,
              values.allSatisfy({ HostProfile.validTarget($0.sshTarget) }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return values
    }

    private func write(_ values: [HostProfile]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(values).write(to: file, options: .atomic)
    }

    // Preserve other machines edited by a second client. Reject conflicting
    // edits to this machine instead of saving a stale address or reviving it.
    private func change(_ id: UUID, to replacement: HostProfile?) throws {
        if let error = loadError { throw error }
        func apply(to values: inout [HostProfile]) {
            if let index = values.firstIndex(where: { $0.id == id }) {
                if let replacement { values[index] = replacement }
                else { values.remove(at: index) }
            } else if let replacement { values.append(replacement) }
        }
        try withLock {
            var latest = try read()
            guard latest.first(where: { $0.id == id }) == profiles.first(where: { $0.id == id })
            else { throw ChangedElsewhere() }
            apply(to: &latest)
            try write(latest)
            // Keep the snapshot the user actually saw for unrelated machines.
            apply(to: &profiles)
        }
    }

    func save(_ profile: HostProfile) throws {
        guard HostProfile.validTarget(profile.sshTarget) else { throw CocoaError(.fileWriteInvalidFileName) }
        try change(profile.id, to: profile)
    }

    func delete(_ profile: HostProfile) throws {
        try change(profile.id, to: nil)
    }
}

enum HostProbeState {
    case unknown, checking, online(sessionRunning: Bool), serviceUnavailable, offline(String)

    var title: String {
        switch self {
        case .unknown: return "Unknown"
        case .checking: return "Checking…"
        case .online(let running): return running ? "Session Active" : "Online"
        case .serviceUnavailable: return "Check host service"
        case .offline(let reason): return reason
        }
    }
}

enum HostSSH {
    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 4
        queue.qualityOfService = .utility
        return queue
    }()

    private static func run(_ profile: HostProfile, command: String, completion: @escaping (Int32) -> Void) {
        guard HostProfile.validTarget(profile.sshTarget) else { completion(-1); return }
        queue.addOperation {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            task.arguments = ["-T", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
                              "-o", "ConnectTimeout=3", profile.sshTarget, command]
            task.standardInput = FileHandle.nullDevice
            task.standardOutput = FileHandle.nullDevice
            task.standardError = FileHandle.nullDevice
            let code: Int32
            do {
                try task.run()
                DispatchQueue.global().asyncAfter(deadline: .now() + 10) {
                    if task.isRunning { task.terminate() }
                }
                task.waitUntilExit()
                code = task.terminationReason == .exit ? task.terminationStatus : -1
            } catch { code = -1 }
            DispatchQueue.main.async { completion(code) }
        }
    }

    static func probeCommand(_ profile: HostProfile) -> String {
        if let desktop = profile.linuxDesktop {
            return "systemctl --user is-active --quiet \(desktop.service)"
        }
        return #"powershell.exe -NoProfile -NonInteractive -Command "if ((Get-Service DankRelayHost -ErrorAction SilentlyContinue).Status -eq 'Running') { exit 0 } else { exit 1 }""#
    }

    static func probe(_ profile: HostProfile, completion: @escaping (HostProbeState) -> Void) {
        run(profile, command: probeCommand(profile)) { code in
            switch code {
            // A running Windows service says nothing about who is signed in.
            case 0: completion(.online(sessionRunning: !profile.isWindows))
            case 1...254: completion(profile.isWindows ? .serviceUnavailable : .online(sessionRunning: false))
            default: completion(.offline("Offline"))
            }
        }
    }

    static func stop(_ profile: HostProfile, completion: @escaping (Bool) -> Void) {
        guard let desktop = profile.linuxDesktop else { completion(false); return }
        run(profile, command: "systemctl --user stop \(desktop.service)") { completion($0 == 0) }
    }
}
