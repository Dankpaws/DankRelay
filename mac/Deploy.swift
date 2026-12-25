import AppKit

extension Viewer {
    @objc func setupHost() {
        guard window.attachedSheet == nil else { return }
        guard active == nil, retry == nil else {
            let alert = NSAlert()
            alert.messageText = "Disconnect before setting up another host."
            alert.beginSheetModal(for: window, completionHandler: nil)
            return
        }
        DeployAssistant(viewer: self).present()
    }
}

private struct HostProbe: Decodable {
    let gpu, nvenc, plasma, icewm, pipewire, aioquic, uinput, ready: Bool
    let missing, fixes: [String]
    let install_command: String?
}

private final class DeployAssistant: NSObject, NSTextFieldDelegate {
    private let viewer: Viewer
    private let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 530, height: 400),
                                 styleMask: [.titled], backing: .buffered, defer: false)
    private let host = NSTextField(string: "")
    private let desktop = NSPopUpButton(frame: .zero, pullsDown: false)
    private let status = NSTextField(wrappingLabelWithString: "1. Check your Linux host over SSH.")
    private let labels = ["SSH Auth", "NVIDIA GPU / NVENC", "Desktop Environment",
                          "PipeWire Audio", "QUIC (aioquic)", "Gamepad (/dev/uinput)"]
    private lazy var rows = labels.map { NSTextField(labelWithString: "–  " + $0) }
    private let check = NSButton(title: "Check Machine", target: nil, action: nil)
    private let install = NSButton(title: "Install / Update Host", target: nil, action: nil)
    private let connect = NSButton(title: "Connect Now", target: nil, action: nil)
    private let close = NSButton(title: "Close", target: nil, action: nil)
    private let disclosure = NSButton(checkboxWithTitle: "Show log", target: nil, action: nil)
    private let log = NSTextView.scrollableTextView()
    private var output: NSTextView { log.documentView as! NSTextView }
    private var selectedDE: String { desktop.indexOfSelectedItem == 0 ? "plasma" : "icewm" }
    private var address: String { host.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }

    init(viewer: Viewer) {
        self.viewer = viewer
        super.init()
    }

    func present() {
        host.placeholderString = "user@linux-host"
        host.stringValue = viewer.activeHostTarget
        host.delegate = self
        desktop.addItems(withTitles: ["KDE Plasma (Recommended)", "IceWM (Lightweight)"])
        desktop.selectItem(at: plasma ? 0 : 1)
        desktop.target = self
        desktop.action = #selector(reset)
        check.action = #selector(checkMachine)
        install.action = #selector(installHost)
        connect.action = #selector(connectNow)
        close.action = #selector(dismiss)
        disclosure.action = #selector(toggleLog)
        for button in [check, install, connect, close, disclosure] { button.target = self }
        install.isEnabled = false
        connect.isHidden = true
        output.isEditable = false
        output.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        log.isHidden = true
        let title = NSTextField(labelWithString: "Setup New Linux Host")
        title.font = .boldSystemFont(ofSize: 17)
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 9
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 18, right: 20)
        for view in [title, host, desktop] as [NSView] { stack.addArrangedSubview(view) }
        for row in rows { stack.addArrangedSubview(row) }
        let actions = NSStackView(views: [check, install, connect, close])
        for view in [status, disclosure, log, actions] as [NSView] { stack.addArrangedSubview(view) }
        NSLayoutConstraint.activate([
            host.widthAnchor.constraint(equalToConstant: 490),
            status.widthAnchor.constraint(equalTo: host.widthAnchor),
            log.widthAnchor.constraint(equalTo: host.widthAnchor),
            log.heightAnchor.constraint(equalToConstant: 160)
        ])
        sheet.contentView = stack
        sheet.setContentSize(stack.fittingSize)
        // The completion handler retains the assistant for the sheet's lifetime.
        viewer.window.beginSheet(sheet) { [self] _ in sheet.orderOut(nil) }
    }

    @objc private func dismiss() { viewer.window.endSheet(sheet) }

    @objc private func toggleLog() {
        log.isHidden = disclosure.state != .on
        if let content = sheet.contentView {
            content.layoutSubtreeIfNeeded()
            sheet.setContentSize(content.fittingSize)
        }
    }

    private func append(_ text: String) {
        output.textStorage?.append(NSAttributedString(string: text, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: NSColor.textColor
        ]))
        output.scrollToEndOfDocument(nil)
    }

    private func failure(_ message: String) {
        status.stringValue = message
        disclosure.state = .on
        toggleLog()
    }

    func controlTextDidChange(_ notification: Notification) { reset() }

    @objc private func reset() {
        install.isEnabled = false
        connect.isHidden = true
        install.isHidden = false
        status.stringValue = "1. Check your Linux host over SSH."
        for (row, label) in zip(rows, labels) {
            row.stringValue = "–  " + label
            row.textColor = .labelColor
        }
    }

    private func mark(_ index: Int, _ ok: Bool, optional: Bool = false) {
        rows[index].stringValue = (ok ? "✓  " : optional ? "⚠  " : "✗  ") + labels[index]
        rows[index].textColor = ok ? .systemGreen : optional ? .systemOrange : .systemRed
    }

    @objc private func checkMachine() {
        reset()
        guard !address.isEmpty else { status.stringValue = "Enter an SSH host first."; return }
        status.stringValue = "Checking machine…"
        run(probing: true)
    }

    @objc private func installHost() {
        status.stringValue = "2. Installing host…"
        disclosure.state = .on
        toggleLog()
        run(probing: false)
    }

    private func run(probing: Bool) {
        guard let script = Bundle.main.url(forResource: "deploy", withExtension: "sh", subdirectory: "Host") else {
            failure("Missing host sources. Rebuild the app with mac/build.sh.")
            return
        }
        for control in [host, desktop, check, install, close] as [NSControl] { control.isEnabled = false }
        output.string = ""
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/bash")
        task.arguments = [script.path, address, "--de", selectedDE, "--yes", "--no-mac"] +
            (probing ? ["--probe", "--json"] : [])
        task.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try task.run()
                var data = Data()
                while true {
                    let chunk = pipe.fileHandleForReading.availableData
                    if chunk.isEmpty { break }
                    if probing {
                        data.append(chunk)
                    } else {
                        DispatchQueue.main.async { self.append(String(decoding: chunk, as: UTF8.self)) }
                    }
                }
                task.waitUntilExit()
                // SSH may print a banner before the single JSON line.
                let report = data.split(separator: 10).last.flatMap {
                    try? JSONDecoder().decode(HostProbe.self, from: Data($0))
                }
                let diagnostics = String(decoding: data, as: UTF8.self)
                DispatchQueue.main.async {
                    if probing && report == nil { self.append(diagnostics) }
                    self.finish(probing: probing, success: task.terminationStatus == 0, report: report)
                }
            } catch {
                DispatchQueue.main.async {
                    self.append(error.localizedDescription)
                    self.finish(probing: probing, success: false, report: nil)
                }
            }
        }
    }

    private func finish(probing: Bool, success: Bool, report: HostProbe?) {
        for control in [host, desktop, check, close] as [NSControl] { control.isEnabled = true }
        if probing {
            guard success, let r = report else {
                mark(0, false)
                failure("Check SSH access and Python 3 on the host. See log.")
                return
            }
            mark(0, true)
            mark(1, r.gpu && r.nvenc)
            mark(2, selectedDE == "plasma" ? r.plasma : r.icewm)
            mark(3, r.pipewire, optional: selectedDE == "icewm")
            mark(4, r.aioquic, optional: true)
            mark(5, r.uinput, optional: true)
            for fix in r.fixes { append(fix + "\n") }
            install.isEnabled = r.ready
            if r.ready {
                status.stringValue = "2. Ready to install. QUIC will be installed automatically."
            } else {
                append("\nMissing: " + r.missing.joined(separator: ", ") + "\n")
                if let command = r.install_command { append(command + "\n") }
                failure("Resolve missing requirements on Linux, then check again.")
            }
        } else if success {
            UserDefaults.standard.set(address, forKey: "RemoteHost")
            UserDefaults.standard.set(selectedDE, forKey: "RemoteDesktop")
            let env: DesktopEnvironment = selectedDE == "plasma" ? .plasma : .icewm
            if let existing = viewer.hub?.store.hosts.first(where: { $0.sshTarget == address && $0.desktopEnvironment == env }) {
                viewer.currentHost = existing
            } else {
                let profile = HostProfile(displayName: address, sshTarget: address, desktopEnvironment: env)
                viewer.hub?.store.save(profile)
                viewer.hub?.reload()
                viewer.currentHost = profile
            }
            mark(4, true)
            status.stringValue = "3. Done. Host saved."
            install.isHidden = true
            connect.isHidden = false
        } else {
            failure("Installation failed. Review the log and check again.")
        }
    }

    @objc private func connectNow() {
        if (selectedDE == "plasma") == plasma {
            dismiss()
            viewer.toggle()
            return
        }
        // Desktop-specific menus, input and audio are initialized at launch.
        let client = Process()
        client.executableURL = Bundle.main.executableURL
        client.arguments = ["--desktop", selectedDE, "--host", address, "--connect-now"]
        do {
            try client.run()
            dismiss()
            NSApp.terminate(nil)
        } catch {
            failure(error.localizedDescription)
        }
    }
}
