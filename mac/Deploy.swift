import SwiftUI

@MainActor extension Viewer {
    @objc func setupHost() {
        showHub()
        guard let hubWindow, hubWindow.attachedSheet == nil else { return }
        let assistant = DeployAssistant(viewer: self)
        let sheet = NSWindow(contentViewController: NSHostingController(rootView: DeployView(model: assistant)))
        sheet.appearance = NSAppearance(named: .darkAqua)
        assistant.close = { [weak hubWindow, weak sheet] in
            if let sheet { hubWindow?.endSheet(sheet) }
        }
        hubWindow.beginSheet(sheet)
    }
}

private struct HostProbe: Decodable {
    let gpu, nvenc, plasma, icewm, pipewire, aioquic, uinput, ready: Bool
    let missing, fixes: [String]
    let install_command: String?
}

@MainActor private final class DeployAssistant: ObservableObject {
    enum Mark { case waiting, ok, warning, failed }
    struct Row: Identifiable {
        let id: Int
        let title: String
        var mark = Mark.waiting
    }
    enum Step { case check, install, done }
    private static let labels = ["SSH sign-in", "NVIDIA graphics", "Desktop environment", "Audio", "QUIC", "Game controllers"]

    private let viewer: Viewer
    var close: () -> Void = {}
    @Published var address = "" { didSet { if address != oldValue { reset() } } }
    @Published var desktop = plasma ? DesktopEnvironment.plasma : .icewm { didSet { if desktop != oldValue { reset() } } }
    @Published var showLog = false
    @Published private(set) var rows = [Row]()
    @Published private(set) var step = Step.check
    @Published private(set) var message = ""
    @Published private(set) var log = ""
    @Published private(set) var busy = false
    private var saved: HostProfile?
    var target: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }

    init(viewer: Viewer) {
        self.viewer = viewer
        reset()
    }
    private func reset() {
        rows = Self.labels.enumerated().map { Row(id: $0.offset, title: $0.element) }
        step = .check
        message = "Uses your existing SSH key"
    }
    private func failure(_ text: String) {
        message = text
        showLog = true
    }
    private func append(_ text: String) { log += text }
    private func mark(_ index: Int, _ ok: Bool, optional: Bool = false) {
        rows[index].mark = ok ? .ok : optional ? .warning : .failed
    }
    func check() {
        reset()
        message = "Checking…"
        run(probing: true)
    }
    func install() {
        message = "Installing…"
        showLog = true
        run(probing: false)
    }
    private func run(probing: Bool) {
        guard let script = Bundle.main.url(forResource: "deploy", withExtension: "sh", subdirectory: "Host") else {
            failure("The host files are missing from this copy of the app. Rebuild it with mac/build.sh.")
            return
        }
        busy = true
        log = ""
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/bash")
        task.arguments = [script.path, target, "--de", desktop.rawValue, "--yes", "--no-mac"] +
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
        busy = false
        if probing {
            guard success, let r = report else {
                mark(0, false)
                failure("Check that SSH sign-in works and Python 3 is installed there.")
                return
            }
            mark(0, true)
            mark(1, r.gpu && r.nvenc)
            mark(2, desktop == .plasma ? r.plasma : r.icewm)
            mark(3, r.pipewire, optional: desktop == .icewm)
            mark(4, r.aioquic, optional: true)
            mark(5, r.uinput, optional: true)
            for fix in r.fixes { append(fix + "\n") }
            if r.ready {
                step = .install
                message = "Ready to install"
            } else {
                append("\nMissing: " + r.missing.joined(separator: ", ") + "\n")
                if let command = r.install_command { append(command + "\n") }
                failure("Something is missing on Linux. Fix it, then check again.")
            }
        } else if success {
            UserDefaults.standard.set(target, forKey: "RemoteHost")
            UserDefaults.standard.set(desktop.rawValue, forKey: "RemoteDesktop")
            saved = viewer.hub?.upsertDeployedHost(address: target, environment: desktop)
            mark(4, true)
            step = .done
            message = "Installed and saved"
        } else {
            failure("The installation failed. The log has the details.")
        }
    }

    func connect() {
        if (desktop == .plasma) == plasma {
            close()
            if let saved { viewer.open(saved) }
            return
        }
        guard !viewer.window.isVisible else {
            message = "Close the open desktop first"
            return
        }
        // Desktop-specific menus, input and audio are initialized at launch.
        let client = Process()
        client.executableURL = Bundle.main.executableURL
        client.arguments = ["--desktop", desktop.rawValue, "--host", target, "--connect-now"]
        do {
            try client.run()
            close()
            NSApp.terminate(nil)
        } catch {
            failure(error.localizedDescription)
        }
    }
}

private struct DeployView: View {
    @ObservedObject var model: DeployAssistant
    private func symbol(_ mark: DeployAssistant.Mark) -> some View {
        let (name, color): (String, Color) = switch mark {
        case .waiting: ("circle.dotted", .secondary)
        case .ok: ("checkmark.circle.fill", .green)
        case .warning: ("exclamationmark.circle.fill", .orange)
        case .failed: ("xmark.circle.fill", .red)
        }
        return Image(systemName: name).foregroundStyle(color)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Set Up a Linux Host").font(.system(size: 17, weight: .semibold)).padding(.horizontal, 26).padding(.top, 24)
            Form {
                Section {
                    TextField("SSH address", text: $model.address, prompt: Text("user@host or alias"))
                    Picker("Desktop", selection: $model.desktop) {
                        Text("Plasma").tag(DesktopEnvironment.plasma)
                        Text("IceWM").tag(DesktopEnvironment.icewm)
                    }
                    .pickerStyle(.segmented)
                }
                Section {
                    LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)], spacing: 12) {
                        ForEach(model.rows) { row in
                            HStack(spacing: 8) { symbol(row.mark); Text(row.title) }
                                .accessibilityElement(children: .combine)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            .formStyle(.grouped).scrollDisabled(true).scrollContentBackground(.hidden)
            .fixedSize(horizontal: false, vertical: true)
            .disabled(model.busy)
            if model.showLog {
                ScrollView {
                    Text(model.log.isEmpty ? " " : model.log).font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(12)
                }
                .defaultScrollAnchor(.bottom)
                .frame(height: 150).background(.black.opacity(0.3), in: RoundedRectangle(cornerRadius: 10))
                .padding(.horizontal, 20).padding(.bottom, 14)
            }
            HStack(spacing: 10) {
                if model.busy { ProgressView().controlSize(.small) }
                Text(model.message).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if !model.log.isEmpty {
                    Button(model.showLog ? "Hide Log" : "Show Log") { model.showLog.toggle() }.buttonStyle(.link).font(.system(size: 12))
                }
                Spacer(minLength: 12)
                Button("Close", role: .cancel) { model.close() }.keyboardShortcut(.cancelAction).disabled(model.busy)
                Group {
                    switch model.step {
                    case .check: Button("Check", action: model.check).disabled(!HostProfile.validTarget(model.target))
                    case .install: Button("Install", action: model.install)
                    case .done: Button("Connect", action: model.connect)
                    }
                }
                .keyboardShortcut(.defaultAction).disabled(model.busy)
            }
            .controlSize(.large).padding(.horizontal, 26).padding(.bottom, 22).padding(.top, 4)
        }
        .frame(width: 500)
        .preferredColorScheme(.dark)
    }
}
