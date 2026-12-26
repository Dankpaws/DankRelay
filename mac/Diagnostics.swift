import AppKit
import Metal
import QuartzCore
import SwiftUI
import os

// Drain independently of the video pipe, including while SSH is starting up.
final class StderrRingBuffer: Sendable {
    private struct State: Sendable {
        var tail = Data()
        var exitCode: Int32 = -1
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let finished = DispatchGroup()
    private let limit: Int

    init(limit: Int = 16 * 1024) { self.limit = limit }

    func drain(_ pipe: Pipe) {
        finished.enter()
        DispatchQueue.global(qos: .utility).async { [self] in
            defer { finished.leave() }
            let reader = pipe.fileHandleForReading
            while let chunk = try? reader.read(upToCount: 8192), !chunk.isEmpty {
                state.withLock { value in
                    value.tail.append(chunk)
                    if value.tail.count > limit { value.tail.removeFirst(value.tail.count - limit) }
                }
            }
        }
    }

    // Only query terminationStatus after a successful launch and waitUntilExit.
    var exitCode: Int32 { state.withLock { $0.exitCode } }

    func recordExit(_ task: Process) {
        let code = task.terminationStatus
        state.withLock { $0.exitCode = code }
    }

    func snapshot(afterExit: Bool = false) -> String {
        if afterExit { _ = finished.wait(timeout: .now() + 0.5) }
        return String(decoding: state.withLock { $0.tail }, as: UTF8.self)
    }
}

private func shellQuote(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

func copyText(_ value: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(value, forType: .string)
}

struct ConnectionDiagnostic {
    let category: String
    let title: String
    let explanation: String
    let suggestedCommand: String?

    init(_ category: String, _ title: String, _ explanation: String, _ command: String? = nil) {
        self.category = category
        self.title = title
        self.explanation = explanation
        suggestedCommand = command
    }

    static let fallback = ConnectionDiagnostic("quic_fallback", "Switched to SSH",
        "DankRelay switched to SSH. For QUIC, check that the host has aioquic installed and that UDP can reach it.")

    static func classify(_ stderr: String, exitCode: Int32, host: String, profile: HostProfile? = nil) -> ConnectionDiagnostic {
        let text = stderr.lowercased()
        func matches(_ keys: String...) -> Bool { keys.contains { text.contains($0) } }
        let target = shellQuote(host)
        let windows = profile?.isWindows == true
        let system = windows ? "Windows" : "Linux"
        if matches("host key verification failed", "host identification has changed") {
            return .init("host_key", "Verify the \(system) host",
                "In Terminal, compare the fingerprint with one you trust before accepting the key. If it changed unexpectedly, contact the administrator.", "ssh -- \(target)")
        }
        if windows && matches("windows host authentication failed", "host.token", "winerror 10061") {
            return .init("windows_host", "Can’t reach the Windows desktop",
                "SSH reached the PC. Check that the DankRelayHost service is running and that the Windows account has access to the installed bridge.")
        }
        if !windows && matches("systemd --user", "xdg_runtime_dir", "dbus_session_bus_address",
                   "failed to connect to bus", "failed to connect to user scope bus") {
            return .init("systemd", "Linux user session unavailable",
                "Enable linger on Linux to keep your user services running, then sign in again.", "loginctl enable-linger $USER")
        }
        if !windows && matches("/dev/dri/renderd", "nvenc", "libnvidia-encode") {
            return .init("gpu", "Check Linux GPU access",
                "Check the NVIDIA driver and render node permissions. On Linux, verify that your account belongs to the video and render groups. Sign in again after group changes.", "id -nG")
        }
        if windows && (matches("python3 is not recognized", "'python3' is not recognized", "python was not found") ||
                       (matches("desktop.py") && matches("no such file", "cannot find the file", "can't open file"))) {
            return .init("missing_host", "Check the Windows installation",
                "Make sure Python 3 and the DankRelay Windows bridge are installed for the account you use over SSH.")
        }
        if !windows && text.components(separatedBy: .newlines).contains(where: {
            $0.contains("no such file or directory") && ($0.contains("desktop.py") || $0.contains("host_diag.py"))
        }) {
            return .init("missing_host", "Install or update DankRelay on Linux",
                "The host script is missing. Check the remote path or run this from the built DankRelay source directory on Linux.",
                "bash ./install-desktop.sh" + ((profile?.desktopEnvironment == .plasma) ? " --plasma" : ""))
        }
        if matches("permission denied", "authentication failed") {
            if windows {
                return .init("auth", "Check Windows SSH access",
                    "Check the Windows account name and make sure OpenSSH accepts your Mac’s public key.", "ssh -- \(target)")
            }
            return .init("auth", "SSH needs a working key",
                "Check the Linux username. Set up passwordless access from Terminal with your SSH public key, then reconnect.", "ssh-copy-id \(target)")
        }
        if matches("could not resolve hostname", "timed out", "no route to host", "network is unreachable", "connection refused") {
            return .init("network", "Cannot reach the \(system) host",
                "Check the address and your network connection. Make sure the \(system) machine is awake and SSH is running.", "ssh -- \(target)")
        }
        if matches("quic-fallback", "quic fallback") { return fallback }
        if exitCode == 255 {
            return .init("ssh", "SSH connection ended", "Check your network and try signing in from Terminal.", "ssh -- \(target)")
        }
        return .init("generic", "The desktop stopped streaming",
                     "Open Diagnostics to check the \(system) host and recent errors.")
    }
}

private struct HostReport: Decodable {
    struct Check: Decodable {
        let id, label, status, detail, fix_hint: String
    }
    let checks: [Check]
    let recent_journal: [String]
}

private func checkLinuxHost(_ profile: HostProfile) -> (HostReport?, String) {
    guard let desktop = profile.linuxDesktop else { return (nil, "") }
    let host = profile.sshTarget
    let script = remoteScriptPath ?? desktop.script
    let path = ((script as NSString).deletingLastPathComponent as NSString).appendingPathComponent("host_diag.py")
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
    let remote = path.hasPrefix("~/") ? "\"$HOME\"/" + shellQuote(String(path.dropFirst(2))) : shellQuote(path)
    task.arguments = ["-T", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
                      "-o", "ConnectTimeout=6", "--", host, "python3 " + remote + " --json"]
    task.standardInput = FileHandle.nullDevice
    let output = Pipe(), errors = Pipe()
    task.standardOutput = output
    task.standardError = errors
    let json = StderrRingBuffer(limit: 128 * 1024), log = StderrRingBuffer()
    do { try task.run() } catch { return (nil, "Could not start SSH on this Mac.") }
    json.drain(output)
    log.drain(errors)
    DispatchQueue.global().asyncAfter(deadline: .now() + 18) {
        if task.isRunning { task.terminate() }
    }
    task.waitUntilExit()
    let stderr = log.snapshot(afterExit: true)
    guard task.terminationStatus == 0 else {
        let issue = ConnectionDiagnostic.classify(stderr, exitCode: task.terminationStatus, host: host, profile: profile)
        return (nil, issue.title + "\n" + issue.explanation + "\n" + stderr)
    }
    let data = Data(json.snapshot(afterExit: true).utf8)
    guard let report = try? JSONDecoder().decode(HostReport.self, from: data) else {
        return (nil, "Invalid self-check output. Update the Linux installation and check SSH login scripts.")
    }
    return (report, stderr)
}

final class DiagnosticsWindowController: NSWindowController {
    private let log = NSTextView()
    private let copyButton = NSButton(title: "Copy Redacted Support Bundle", target: nil, action: nil)
    private let refresh = NSButton(title: "Run Again", target: nil, action: nil)
    private var bundle = [String]()
    private var checkID = UUID()
    private weak var viewer: Viewer?

    init(viewer: Viewer) {
        self.viewer = viewer
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 650, height: 560),
                             styleMask: [.titled, .resizable, .closable], backing: .buffered, defer: false)
        super.init(window: panel)
        panel.title = "Diagnostics"
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.titlebarAppearsTransparent = true
        panel.backgroundColor = NSColor(Palette.ink)
        panel.isReleasedWhenClosed = false
        panel.minSize = NSSize(width: 450, height: 280)
        panel.collectionBehavior = .fullScreenAuxiliary
        panel.center()
        let root = panel.contentView!
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        log.drawsBackground = false
        log.frame = root.bounds
        log.isEditable = false
        log.textContainerInset = NSSize(width: 14, height: 12)
        log.isVerticallyResizable = true
        log.autoresizingMask = [.width]
        log.textContainer?.widthTracksTextView = true
        scroll.documentView = log
        copyButton.target = self
        copyButton.action = #selector(copyBundle)
        copyButton.toolTip = "Includes health and check results. Omits host names, commands and raw logs."
        refresh.target = self
        refresh.action = #selector(runChecks)
        for view in [scroll, refresh, copyButton] as [NSView] {
            root.addSubview(view)
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: root.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: refresh.topAnchor, constant: -12),
            refresh.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            refresh.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
            copyButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            copyButton.centerYAnchor.constraint(equalTo: refresh.centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { fatalError("No storyboard") }

    private func line(_ text: String, _ color: NSColor = .labelColor) {
        log.textStorage?.append(NSAttributedString(string: text + "\n", attributes: [
            .foregroundColor: color, .font: NSFont.systemFont(ofSize: 13)
        ]))
    }

    @objc private func copyBundle() {
        copyText(bundle.joined(separator: "\n"))
        copyButton.title = "Copied"
    }

    private func finishChecks() {
        refresh.title = "Run Again"
        refresh.isEnabled = true
        copyButton.isEnabled = true
        log.scrollToBeginningOfDocument(nil)
    }

    @objc func runChecks() {
        guard let viewer, refresh.isEnabled else { return }
        let profile = viewer.currentHost
        window?.title = profile.map { "Diagnostics — \($0.displayName) · \($0.desktopTitle)" } ?? "Diagnostics"
        let id = UUID()
        checkID = id
        let stderr = viewer.sessionLog.snapshot()
        let session = [viewer.sessionMessage, stderr].filter { !$0.isEmpty }.joined(separator: "\n")
        let health = viewer.health.summary
        log.string = ""
        copyButton.title = "Copy Redacted Support Bundle"
        copyButton.isEnabled = false
        refresh.isEnabled = false
        line(health)
        bundle = ["DankRelay · " + ProcessInfo.processInfo.operatingSystemVersionString, health]
        for (name, ok, hint) in [
            ("Mac SSH", FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh"), "Restore the macOS SSH client."),
            ("Metal", MTLCreateSystemDefaultDevice() != nil, "Use a Mac with Metal support.")
        ] {
            let result = name + (ok ? " · OK" : " · Failed · " + hint)
            line(result, ok ? .systemGreen : .systemRed)
            bundle.append(result)
        }
        if let issue = viewer.lastIssue {
            line("\n" + issue.title + " · " + issue.explanation, .systemOrange)
            bundle.append(issue.category)
        }
        line("\nRecent session log (excluded from copy)\n" + (session.isEmpty ? "No SSH messages" : session))
        guard let profile else {
            line("\nOpen a desktop to check a remote machine.")
            finishChecks()
            return
        }
        line("\n\(profile.desktopTitle) host check")
        refresh.title = "Checking…"
        if profile.isWindows {
            HostSSH.probe(profile) { [weak self] state in
                guard let self, self.checkID == id else { return }
                switch state {
                case .online:
                    self.line("Windows service · DankRelayHost is running", .systemGreen)
                    self.bundle.append("DankRelayHost ok")
                case .serviceUnavailable:
                    self.line("SSH connected. Check that DankRelayHost is running in Windows Services.", .systemOrange)
                    self.bundle.append("DankRelayHost unavailable")
                default:
                    self.line("Couldn’t reach the PC over SSH. Check the address and Windows OpenSSH service.", .systemOrange)
                    self.bundle.append("Windows SSH unavailable")
                }
                self.finishChecks()
            }
            return
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = checkLinuxHost(profile)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.checkID == id else { return }
                let (report, message) = result
                if let report {
                    // Only export known identifiers and statuses, never remote free text.
                    let known = ["render", "nvenc", "runtime", "systemd", "linger", "dankrelay-plasma",
                                 "dankrelay-desktop", "pipewire", "clipboard", "opus", "aioquic", "gamepad"]
                    for row in report.checks {
                        if row.id.hasPrefix("dankrelay-") && row.id != profile.desktopEnvironment.service { continue }
                        if profile.desktopEnvironment == .icewm && ["pipewire", "opus", "clipboard"].contains(row.id) { continue }
                        let color: NSColor = row.status == "ok" ? .systemGreen : (row.status == "warn" ? .systemOrange : .systemRed)
                        self.line("\(row.status.uppercased()) · \(row.label) · \(row.detail)", color)
                        if !row.fix_hint.isEmpty { self.line("    " + row.fix_hint) }
                        if known.contains(row.id), ["ok", "warn", "fail"].contains(row.status) {
                            self.bundle.append(row.id + " " + row.status)
                        }
                    }
                    if profile.desktopEnvironment == .plasma {
                        self.line("\nRecent Plasma journal (excluded from copy)")
                        self.line(report.recent_journal.suffix(20).joined(separator: "\n"))
                    }
                } else { self.bundle.append("Linux self-check unavailable") }
                if !message.isEmpty { self.line(message, .systemOrange) }
                self.finishChecks()
            }
        }
    }
}

@MainActor extension Viewer {
    @objc func openDiagnostics() {
        if diagnostics == nil { diagnostics = DiagnosticsWindowController(viewer: self) }
        guard let diagnostics else { return }
        diagnostics.showWindow(nil)
        diagnostics.runChecks()
    }

    func installDiagnosticsMenu(_ menu: NSMenu) {
        let item = menu.addItem(withTitle: "Diagnostics…", action: #selector(openDiagnostics), keyEquivalent: "d")
        item.keyEquivalentModifierMask = [.control, .option]
        item.target = self
    }

    func monitorHealth(_ canvas: Canvas, fallback: Bool) {
        guard !latencyTest, !panelCheck, !testing else { return }
        if fallback { lastIssue = .fallback }
        health.update([], canvas: canvas, fallback: fallback)
        let reportHistory = currentHost?.linuxDesktop == .plasma
        hud.report = { [weak self, weak canvas] fields in
            guard let self, let canvas else { return }
            self.health.update(fields, canvas: canvas, fallback: fallback)
            if reportHistory { self.screen.sendHistory(fields + [canvas.audio?.takeDrops() ?? 0]) }
        }
    }

    func handleFailure(_ issue: ConnectionDiagnostic) {
        lastIssue = issue
        // Further automatic attempts cannot resolve these setup problems.
        if !["host_key", "auth", "missing_host", "systemd", "gpu"].contains(issue.category),
           reconnect(issue.title) { return }
        failures = 0
        linkChanged(nil)
        status.quietly(issue.title)
        cover(.failed(issue))
    }

    func showRecovery(_ reason: String, delay: Double) {
        health.reconnecting(reason)
        linkChanged(.reconnecting)
        cover(.reconnecting(reason, until: Date(timeIntervalSinceNow: delay)))
    }

    func retryImmediately() {
        guard let retry else { return }
        retry.cancel()
        self.retry = nil
        cover(.reconnecting(lastIssue?.title ?? "Connection lost", until: Date()))
        connect()
    }
}
