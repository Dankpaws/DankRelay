import Foundation

enum DesktopEnvironment: String, Codable {
    case plasma, icewm
    var title: String { self == .plasma ? "Plasma" : "IceWM" }
    var service: String { self == .plasma ? "dankrelay-plasma" : "dankrelay-desktop" }
}

struct HostProfile: Codable {
    var id = UUID()
    var displayName: String
    var sshTarget: String
    var desktopEnvironment: DesktopEnvironment
    var autoMode = true
    var preferAV1: Bool?
    var preferQUIC: Bool?
    var resolutionMode: String?
    var maxBitrateMbps: Int?
    var accentColorHex: String?
    var notes: String?
    var lastConnectedAt: Date?
    var pinned = false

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

    init(environment: DesktopEnvironment, defaults: UserDefaults = .standard,
         directory: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/DankRelay")) {
        file = directory.appendingPathComponent("hosts.json")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: file.path) {
                profiles = try JSONDecoder().decode([HostProfile].self, from: Data(contentsOf: file))
                guard Set(profiles.map(\.id)).count == profiles.count,
                      profiles.allSatisfy({ HostProfile.validTarget($0.sshTarget) }) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
            }
            // Plasma and IceWM builds have separate defaults domains but share hosts.json.
            guard !defaults.bool(forKey: "MigratedHostProfiles") else { return }
            var merged = profiles
            let legacy = [defaults.string(forKey: "RemoteHost") ?? ""] +
                (defaults.stringArray(forKey: "RecentHosts") ?? [])
            for raw in legacy {
                let target = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard HostProfile.validTarget(target),
                      !merged.contains(where: { $0.sshTarget == target && $0.desktopEnvironment == environment })
                else { continue }
                merged.append(HostProfile(displayName: target, sshTarget: target, desktopEnvironment: environment))
            }
            try write(merged)
            defaults.set(true, forKey: "MigratedHostProfiles")
        } catch { loadError = error }
    }

    private func write(_ values: [HostProfile]) throws {
        if let error = loadError { throw error }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(values).write(to: file, options: .atomic)
        profiles = values
    }

    func save(_ profile: HostProfile) throws {
        guard HostProfile.validTarget(profile.sshTarget) else { throw CocoaError(.fileWriteInvalidFileName) }
        var values = profiles
        if let index = values.firstIndex(where: { $0.id == profile.id }) {
            values[index] = profile
        } else { values.append(profile) }
        try write(values)
    }

    func delete(_ profile: HostProfile) throws {
        try write(profiles.filter { $0.id != profile.id })
    }
}

enum HostProbeState {
    case unknown, checking, online(sessionRunning: Bool), offline(String)

    var title: String {
        switch self {
        case .unknown: return "Unknown"
        case .checking: return "Checking…"
        case .online(let running): return running ? "Session Active" : "Online"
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

    static func probe(_ profile: HostProfile, completion: @escaping (HostProbeState) -> Void) {
        run(profile, command: "systemctl --user is-active --quiet \(profile.desktopEnvironment.service)") { code in
            switch code {
            case 0: completion(.online(sessionRunning: true))
            case 1...254: completion(.online(sessionRunning: false))
            default: completion(.offline("Offline"))
            }
        }
    }

    static func stop(_ profile: HostProfile, completion: @escaping (Bool) -> Void) {
        run(profile, command: "systemctl --user stop \(profile.desktopEnvironment.service)") { completion($0 == 0) }
    }
}
