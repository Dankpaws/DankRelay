import AppKit
import Metal
import QuartzCore

// Drain independently of the video pipe, including while SSH is starting up.
final class StderrRingBuffer {
    private let lock = NSLock()
    private let finished = DispatchGroup()
    private var tail = Data()
    private let limit: Int

    init(limit: Int = 16 * 1024) { self.limit = limit }

    func drain(_ pipe: Pipe) {
        finished.enter()
        DispatchQueue.global(qos: .utility).async { [self] in
            defer { finished.leave() }
            let reader = pipe.fileHandleForReading
            while let chunk = try? reader.read(upToCount: 8192), !chunk.isEmpty {
                lock.lock()
                tail.append(chunk)
                if tail.count > limit { tail.removeFirst(tail.count - limit) }
                lock.unlock()
            }
        }
    }

    // Only query terminationStatus after a successful launch and waitUntilExit.
    private(set) var exitCode: Int32 = -1

    func recordExit(_ task: Process) {
        exitCode = task.terminationStatus
    }

    func snapshot(afterExit: Bool = false) -> String {
        if afterExit { _ = finished.wait(timeout: .now() + 0.5) }
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: tail, as: UTF8.self)
    }
}

private func shellQuote(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

private func copyText(_ value: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(value, forType: .string)
}

struct ConnectionDiagnostic {
    let category: String
    let title: String
    let explanation: String
    let suggestedCommand: String?
    var primaryAction: String { suggestedCommand == nil ? "Retry via SSH" : "Copy Fix Command" }
    let secondaryAction = "Open Diagnostics"

    init(_ category: String, _ title: String, _ explanation: String, _ command: String? = nil) {
        self.category = category
        self.title = title
        self.explanation = explanation
        suggestedCommand = command
    }

    static let fallback = ConnectionDiagnostic("quic_fallback", "Switched to SSH",
        "DankRelay automatically switched to SSH. UDP may be blocked or QUIC unavailable. For QUIC, check aioquic and set DR_QUIC_HOST to a reachable Linux address.")

    static func classify(_ stderr: String, exitCode: Int32, host: String) -> ConnectionDiagnostic {
        let text = stderr.lowercased()
        func matches(_ keys: String...) -> Bool { keys.contains { text.contains($0) } }
        let target = shellQuote(host)
        if matches("host key verification failed", "host identification has changed") {
            return .init("host_key", "Verify the Linux host",
                "In Terminal, compare the fingerprint with one you trust before accepting the key. If it changed unexpectedly, contact the administrator.", "ssh -- \(target)")
        }
        if matches("systemd --user", "xdg_runtime_dir", "dbus_session_bus_address",
                   "failed to connect to bus", "failed to connect to user scope bus") {
            return .init("systemd", "Linux user session unavailable",
                "Enable linger on Linux to keep your user services running, then sign in again.", "loginctl enable-linger $USER")
        }
        if matches("/dev/dri/renderd", "nvenc", "libnvidia-encode") {
            return .init("gpu", "Check Linux GPU access",
                "Check the NVIDIA driver and render node permissions. On Linux, verify that your account belongs to the video and render groups. Sign in again after group changes.", "id -nG")
        }
        if text.components(separatedBy: .newlines).contains(where: {
            $0.contains("no such file or directory") && ($0.contains("desktop.py") || $0.contains("host_diag.py"))
        }) {
            return .init("missing_host", "Install or update DankRelay on Linux",
                "The host script is missing. Check the remote path or run this from the built DankRelay source directory on Linux.",
                "bash ./install-desktop.sh" + (plasma ? " --plasma" : ""))
        }
        if matches("permission denied", "authentication failed") {
            return .init("auth", "SSH needs a working key",
                "Check the Linux username. Set up passwordless access from Terminal with your SSH public key, then reconnect.", "ssh-copy-id \(target)")
        }
        if matches("could not resolve hostname", "timed out", "no route to host", "network is unreachable", "connection refused") {
            return .init("network", "Cannot reach the Linux host",
                "Check the host name, DNS, and Tailscale or VPN connection. Make sure the Linux machine is awake and SSH is running.", "ssh -- \(target)")
        }
        if matches("quic-fallback", "quic fallback") { return fallback }
        if exitCode == 255 {
            return .init("ssh", "SSH connection ended", "Check your network and try signing in from Terminal.", "ssh -- \(target)")
        }
        return .init("generic", "The desktop stopped streaming",
                     "Try an SSH-only connection or open Diagnostics to check Linux services and recent errors.")
    }

    func present(in viewer: Viewer) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = explanation + (suggestedCommand.map { "\n\n" + $0 } ?? "")
        alert.addButton(withTitle: primaryAction)
        alert.addButton(withTitle: secondaryAction)
        alert.addButton(withTitle: "Close")
        alert.beginSheetModal(for: viewer.window) { response in
            if response == .alertFirstButtonReturn {
                if let command = self.suggestedCommand { copyText(command) }
                else { viewer.connect(sshOnly: true) }
            } else if response == .alertSecondButtonReturn { viewer.openDiagnostics() }
        }
    }
}

final class HealthPillView: NSTextField {
    private(set) var summary = "Disconnected"
    private var lastRating = "Excellent"
    private var lastColor = NSColor.systemGreen

    func reset() {
        isHidden = true
        stringValue = ""
        summary = "Disconnected"
        lastRating = "Excellent"
        lastColor = .systemGreen
    }

    private func display(_ label: String, _ color: NSColor, _ details: String) {
        stringValue = "  " + label + "  "
        textColor = color
        layer?.backgroundColor = color.withAlphaComponent(0.14).cgColor
        toolTip = details
        summary = label + " · " + details
    }

    func reconnecting(_ reason: String) {
        isHidden = false
        display("Reconnecting", .systemRed, reason)
    }

    // HUD report contains elapsed ms, presentation count and P95 gap in µs.
    func update(_ fields: [Int], canvas: Canvas, fallback: Bool) {
        var details = "\(canvas.transport) · \(canvas.videoCodec) · Measuring…"
        if fields.count >= 7, fields[0] > 0 {
            let fps = Double(fields[4]) * 1000 / Double(fields[0])
            let gap = Double(fields[6]) / 1000
            // A static desktop sends few or no frames. Keep the last reliable rating.
            if fields[4] >= 5 && gap >= 0 {
                if gap > 100 { lastRating = "Degraded"; lastColor = .systemRed }
                else if gap > 40 { lastRating = "Fair"; lastColor = .systemYellow }
                else { lastRating = "Excellent"; lastColor = .systemGreen }
            }
            let timing = gap >= 0 ? String(format: "%.1f ms", gap) : "—"
            details = "\(canvas.transport) · \(canvas.videoCodec) · \(Int(fps.rounded())) FPS · P95 frame gap \(timing)"
        }
        if fallback { details += "\n" + ConnectionDiagnostic.fallback.explanation }
        display(lastRating, lastColor, details)
    }
}

private struct HostReport: Decodable {
    struct Check: Decodable {
        let id, label, status, detail, fix_hint: String
    }
    let checks: [Check]
    let recent_journal: [String]
}

private func checkHost(_ host: String) -> (HostReport?, String) {
    let script = remoteScriptPath ?? ".local/share/dankrelay/\(plasma ? "plasma1" : "desktop1")/desktop.py"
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
        let issue = ConnectionDiagnostic.classify(stderr, exitCode: task.terminationStatus, host: host)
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
    private weak var viewer: Viewer?

    init(viewer: Viewer) {
        self.viewer = viewer
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 650, height: 560),
                             styleMask: [.titled, .resizable, .closable], backing: .buffered, defer: false)
        super.init(window: panel)
        panel.title = "Diagnostics & Health"
        panel.isReleasedWhenClosed = false
        panel.minSize = NSSize(width: 450, height: 280)
        panel.collectionBehavior = .fullScreenAuxiliary
        panel.center()
        let root = panel.contentView!
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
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

    @objc func runChecks() {
        guard let viewer, refresh.isEnabled else { return }
        let host = viewer.activeHostTarget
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
        line("\nLinux self-check")
        refresh.title = "Checking…"
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result: (HostReport?, String) = host.isEmpty ? (nil, "Enter an SSH host and run again.") : checkHost(host)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let (report, message) = result
                if let report {
                    // Only export known identifiers and statuses, never remote free text.
                    let known = ["render", "nvenc", "runtime", "systemd", "linger", "dankrelay-plasma",
                                 "dankrelay-desktop", "pipewire", "clipboard", "opus", "aioquic", "gamepad"]
                    for row in report.checks {
                        let color: NSColor = row.status == "ok" ? .systemGreen : (row.status == "warn" ? .systemOrange : .systemRed)
                        self.line("\(row.status.uppercased()) · \(row.label) · \(row.detail)", color)
                        if !row.fix_hint.isEmpty { self.line("    " + row.fix_hint) }
                        if known.contains(row.id), ["ok", "warn", "fail"].contains(row.status) {
                            self.bundle.append(row.id + " " + row.status)
                        }
                    }
                    self.line("\nRecent Plasma journal (excluded from copy)")
                    self.line(report.recent_journal.suffix(20).joined(separator: "\n"))
                } else { self.bundle.append("Linux self-check unavailable") }
                if !message.isEmpty { self.line(message, .systemOrange) }
                self.refresh.title = "Run Again"
                self.refresh.isEnabled = true
                self.copyButton.isEnabled = true
                self.log.scrollToBeginningOfDocument(nil)
            }
        }
    }
}

extension Viewer {
    @objc func openDiagnostics() {
        diagnostics.showWindow(nil)
        diagnostics.runChecks()
    }

    func installDiagnosticsMenu(_ menu: NSMenu) {
        let item = menu.addItem(withTitle: "Diagnostics & Health…", action: #selector(openDiagnostics), keyEquivalent: "d")
        item.keyEquivalentModifierMask = [.control, .option]
        item.target = self
    }

    func installHealthPill() {
        health.font = .systemFont(ofSize: 12, weight: .semibold)
        health.alignment = .center
        health.wantsLayer = true
        health.layer?.cornerRadius = 8
        health.reset()
        retryNowButton.isHidden = true
        retryNowButton.target = self
        retryNowButton.action = #selector(retryImmediately)
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let root = window.contentView!
        for view in [health, retryNowButton] as [NSView] {
            root.addSubview(view)
            view.translatesAutoresizingMaskIntoConstraints = false
            view.centerYAnchor.constraint(equalTo: sessionBar.centerYAnchor).isActive = true
        }
        retryNowButton.trailingAnchor.constraint(equalTo: sessionBar.trailingAnchor, constant: -160).isActive = true
        health.trailingAnchor.constraint(equalTo: retryNowButton.leadingAnchor, constant: -8).isActive = true
    }

    func monitorHealth(_ canvas: Canvas, fallback: Bool) {
        guard !latencyTest, !panelCheck, !testing else { return }
        if fallback { lastIssue = .fallback }
        health.update([], canvas: canvas, fallback: fallback)
        let reportHistory = (currentHost?.desktopEnvironment ?? (plasma ? .plasma : .icewm)) == .plasma && !panelCheck && !latencyTest && !testing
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
        status.stringValue = issue.title
        issue.present(in: self)
    }

    func showRecovery(_ reason: String, delay: Double) {
        updateBar()
        health.reconnecting(reason)
        let deadline = ProcessInfo.processInfo.systemUptime + delay
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] timer in
            guard let self, self.retry != nil else { timer.invalidate(); return }
            let seconds = max(1, Int(ceil(deadline - ProcessInfo.processInfo.systemUptime)))
            self.status.stringValue = "Retry in \(seconds)s · " + reason
        }
        countdown = timer
        RunLoop.main.add(timer, forMode: .common)
        timer.fire()
    }

    func clearRecovery() {
        countdown?.invalidate()
        countdown = nil
        retry = nil
        health.reset()
    }

    @objc private func retryImmediately() {
        retry?.cancel()
        clearRecovery()
        connect()
    }
}
