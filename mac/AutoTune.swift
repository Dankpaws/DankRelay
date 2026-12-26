import Network
import SwiftUI
import VideoToolbox

struct AutoTuneSettings {
    var autoMode: Bool {
        get { UserDefaults.standard.object(forKey: "AutoMode") as? Bool ?? true }
        nonmutating set { UserDefaults.standard.set(newValue, forKey: "AutoMode") }
    }
}

struct AutoProfile: Codable {
    let transport, codec: String
    let maxBitrateMbps: Int
    let resolutionMode, qualityTier, summary: String
    let reasons: [String]

    static let fallback = AutoProfile(transport: "ssh", codec: "hevc", maxBitrateMbps: 15,
        resolutionMode: "1920x1080", qualityTier: "Low-Bandwidth", summary: "Safe defaults", reasons: [])
}

struct LinkProbeResult: Codable {
    let date: Date
    let scale: Double
    let gpuName: String
    let mbps, rttMs, jitterMs: Double
    let profile: AutoProfile
}

final class AutoTuneManager {
    let settings = AutoTuneSettings()
    var applied: AutoProfile?
    var sheet: LinkProbeWindowController?
    var modeItem: NSMenuItem?
    var codecItem: NSMenuItem?
    var transportItem: NSMenuItem?

    func cached(_ host: String, scale: Double) -> AutoProfile? {
        guard let data = UserDefaults.standard.data(forKey: "LinkProbe." + host),
              let result = try? JSONDecoder().decode(LinkProbeResult.self, from: data),
              result.scale == scale, (0..<86400).contains(-result.date.timeIntervalSinceNow)
        else { return nil }
        return result.profile
    }

    func save(_ result: LinkProbeResult, host: String) {
        UserDefaults.standard.set(try? JSONEncoder().encode(result), forKey: "LinkProbe." + host)
    }
}

// All measurements use the client's monotonic clock. SSH setup and capability
// detection are outside both the echo samples and the download interval.
private struct LinkProbe {
    let width, height: Int
    let scale: Double
    let clientAV1 = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)
    private struct Host: Decodable { let gpuName: String }
    private struct Offer: Decodable {
        let host, token: String?
        let port: UInt16?
    }

    private func reachable(_ offer: Offer) -> Bool {
        guard let host = offer.host, let token = offer.token, let number = offer.port,
              let port = NWEndpoint.Port(rawValue: number) else { return false }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .udp)
        defer { connection.cancel() }
        let received = DispatchSemaphore(value: 0)
        let challenge = Data(token.utf8)
        connection.start(queue: DispatchQueue.global())
        connection.receiveMessage { data, _, _, _ in
            if data == challenge { received.signal() }
        }
        connection.send(content: challenge, completion: .idempotent)
        return received.wait(timeout: .now() + 0.5) == .success
    }

    func run(_ task: Process, progress: (String) -> Void) throws -> LinkProbeResult {
        let input = (task.standardInput as! Pipe).fileHandleForWriting
        let output = (task.standardOutput as! Pipe).fileHandleForReading
        defer {
            try? input.close()
            try? output.close()
            if task.isRunning { task.terminate() }
        }
        func read(_ count: Int) throws -> Data {
            var bytes = Data()
            while bytes.count < count {
                guard let part = try output.read(upToCount: count - bytes.count), !part.isEmpty
                else { throw Failure("Check SSH access and install probe_link.py beside desktop.py.") }
                bytes.append(part)
            }
            return bytes
        }
        func line() throws -> Data {
            var data = Data()
            while data.count < 8192 {
                let byte = try read(1)[0]
                if byte == 10 { return data }
                data.append(byte)
            }
            throw Failure("Invalid probe response")
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let caps = try decoder.decode(Host.self, from: line())
        progress("Measuring latency…")
        func now() -> Double { ProcessInfo.processInfo.systemUptime }
        var samples = [Double]()
        let start = now()
        // Warm up once. Limit round trips on high-latency WAN connections.
        for i in 0...20 {
            let sent = now()
            try input.write(contentsOf: Data("ping\n".utf8))
            guard try line() == Data("pong".utf8) else { throw Failure("Invalid echo") }
            if i > 0 { samples.append((now() - sent) * 1000) }
            if i >= 5 && now() - start > 0.45 { break }
        }
        samples.sort()
        let rtt = samples[samples.count / 2]
        let deviations = samples.map { abs($0 - rtt) }.sorted()
        let jitter = deviations[Int(ceil(Double(samples.count) * 0.95)) - 1]

        progress("Measuring bandwidth…")
        try input.write(contentsOf: Data("download\n".utf8))
        var bytes = 0
        var first: Double?
        while true {
            let header = try read(12)
            let size = header.suffix(4).reduce(0) { $0 * 256 + Int($1) }
            if size == 0 { break }
            guard size <= 65536 else { throw Failure("Invalid bandwidth frame") }
            if first == nil { first = now() }
            _ = try read(size)
            bytes += size
        }
        guard let first, now() > first else { throw Failure("Empty bandwidth test") }
        let mbps = Double(bytes) * 8e-6 / (now() - first)
        progress("Looking for the fastest route…")
        try input.write(contentsOf: Data("udp\n".utf8))
        let offer = try decoder.decode(Offer.self, from: line())
        let metrics: [String: Any] = [
            "rtt_ms": rtt, "jitter_ms": jitter, "mbps": mbps, "quic_ok": reachable(offer),
            "client_av1": clientAV1, "display_w": width, "display_h": height, "scale": scale
        ]
        var request = try JSONSerialization.data(withJSONObject: metrics)
        request.append(10)
        try input.write(contentsOf: request)
        let profile = try decoder.decode(AutoProfile.self, from: line())
        guard [15, 30, 60, 100].contains(profile.maxBitrateMbps) else { throw Failure("Invalid profile") }
        return LinkProbeResult(date: Date(), scale: scale, gpuName: caps.gpuName,
                               mbps: mbps, rttMs: rtt, jitterMs: jitter, profile: profile)
    }
}

private struct LinkReport: View {
    @ObservedObject var test: LinkProbeWindowController
    let host: String
    private func fact(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 12)).foregroundStyle(.secondary)
            Text(value).font(.system(size: 20, weight: .semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    private func size(_ mode: String) -> String {
        ["auto": "Match display", "hidpi": "HiDPI"][mode] ?? mode.replacingOccurrences(of: "x", with: " × ")
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Connection Test").font(.system(size: 17, weight: .semibold))
            Text(host).font(.system(size: 12)).foregroundStyle(.secondary).padding(.top, 3)
            Group {
                if let value = test.result {
                    let p = value.profile
                    VStack(spacing: 22) {
                        HStack(alignment: .top) {
                            fact("Bandwidth", "\(Int(value.mbps.rounded())) Mb/s")
                            fact("Latency", String(format: "%.1f ms", value.rttMs))
                            fact("Jitter", String(format: "%.1f ms", value.jitterMs))
                        }
                        Divider()
                        HStack(alignment: .top) {
                            fact("Video", p.codec.uppercased())
                            fact("Transport", p.transport.uppercased())
                            fact("Bitrate", "\(p.maxBitrateMbps) Mb/s")
                        }
                        HStack { fact("Resolution", size(p.resolutionMode)) }
                    }
                    .help(p.reasons.joined(separator: "\n"))
                } else {
                    VStack(spacing: 14) {
                        if test.problem == nil { ProgressView().controlSize(.small) }
                        Text(test.problem ?? test.step).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .frame(height: 210)
            HStack {
                Spacer()
                Button("Close", role: .cancel) { test.dismissProbe() }.keyboardShortcut(.cancelAction)
                if test.result != nil {
                    Button("Use These Settings") { test.acceptProfile() }.keyboardShortcut(.defaultAction)
                }
            }
            .controlSize(.large)
        }
        .padding(24).frame(width: 440)
        .preferredColorScheme(.dark)
    }
}

// Runs the link test. Asked for from the menu it shows a sheet; before a first
// connection the desktop window shows its progress instead.
final class LinkProbeWindowController: ObservableObject {
    private let task = Process()
    private var sheet: NSWindow?
    @Published fileprivate var step = "Checking the machine…"
    @Published fileprivate var problem: String?
    @Published fileprivate var result: LinkProbeResult?
    private var completion: ((Bool, LinkProbeResult?) -> Void)?

    func begin(on parent: NSWindow, host: String, desktop: DesktopEnvironment, automatic: Bool, progress: @escaping (String) -> Void,
               completion: @escaping (Bool, LinkProbeResult?) -> Void) {
        self.completion = completion
        if automatic { progress(step) }
        else {
            let panel = NSWindow(contentViewController: NSHostingController(rootView: LinkReport(test: self, host: host)))
            panel.appearance = NSAppearance(named: .darkAqua)
            sheet = panel
            parent.beginSheet(panel)
        }
        let display = parent.screen ?? NSScreen.main
        let probe = LinkProbe(width: Int(display?.frame.width ?? 1920),
                              height: Int(display?.frame.height ?? 1080),
                              scale: Double(display?.backingScaleFactor ?? 1))
        let directory = ((remoteScriptPath ?? desktop.script) as NSString).deletingLastPathComponent
        let path = directory.isEmpty ? "probe_link.py" : (directory as NSString).appendingPathComponent("probe_link.py")
        let relative = path.hasPrefix("~/") ? String(path.dropFirst(2)) : path
        let quoted = relative.replacingOccurrences(of: "'", with: "'\\''")
        task.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        task.arguments = ["-T", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
                          "-o", "ConnectTimeout=4", "-o", "Compression=no", "--", host,
                          "python3 '\(quoted)' --interactive --duration 1.7"]
        task.standardInput = Pipe()
        task.standardOutput = Pipe()
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch {
            failed(error, automatic: automatic)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self, self.task.isRunning else { return }
            self.task.terminate()
        }
        let process = task
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let value = try probe.run(process) { message in
                    DispatchQueue.main.async { [weak self] in self?.report(message, automatic ? progress : nil) }
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.completion != nil else { return }
                    self.result = value
                    if automatic { self.acceptProfile() }
                }
            } catch {
                DispatchQueue.main.async { [weak self] in self?.failed(error, automatic: automatic) }
            }
        }
    }

    private func report(_ message: String, _ progress: ((String) -> Void)?) {
        guard completion != nil else { return }
        step = message
        progress?(message)
    }
    private func failed(_ error: Error, automatic: Bool) {
        if automatic { acceptProfile() }
        else { problem = "The test could not run. " + error.localizedDescription }
    }

    @objc func dismissProbe() { finish(false) }
    @objc func acceptProfile() { finish(true) }

    private func finish(_ accepted: Bool) {
        if task.isRunning { task.terminate() }
        if let sheet { sheet.sheetParent?.endSheet(sheet) }
        let callback = completion
        completion = nil
        callback?(accepted, result)
    }
}

@MainActor extension Viewer {
    var overrides: HostProfile? {
        guard var host = currentHost else { return nil }
        if !host.autoMode { return host }
        // A link test belongs only to the selected Linux machine. Windows
        // has no probe_link.py and uses the recommended preset.
        guard let settings = host.isWindows ? .fallback : autoTune.applied else { return nil }
        let args = CommandLine.arguments
        host.preferAV1 = !host.isWindows && (args.contains("--av1") || settings.codec == "av1")
        host.preferQUIC = !args.contains("--ssh") && (args.contains("--quic") || settings.transport == "quic")
        host.resolutionMode = settings.resolutionMode
        host.maxBitrateMbps = settings.maxBitrateMbps
        return host
    }

    private func saveSettings(_ value: HostProfile) {
        var host = value
        if let hub, let saved = hub.hosts.first(where: { $0.id == host.id }) {
            host.lastConnectedAt = saved.lastConnectedAt
            host.pinned = saved.pinned
            do { try hub.save(host) }
            catch {
                let message = "Settings apply to this session only. " + error.localizedDescription
                if renderer != nil { status.stringValue = message }
                else { hub.say(message, for: 12) }
            }
        }
        sessionUI.host = host
        updateSessionMenus?()
    }

    // While a machine is selected, change only its profile. Freeze the other
    // effective settings when leaving automatic mode.
    func customizeStream(_ change: (inout HostProfile) -> Void) -> Bool {
        guard var host = currentHost else { return false }
        if host.autoMode {
            let current = overrides
            if !host.isWindows { host.preferAV1 = current?.preferAV1 ?? preferAV1 }
            host.preferQUIC = current?.preferQUIC ?? preferQUIC
            host.resolutionMode = current?.resolutionMode ?? resolutionMode.rawValue
            host.maxBitrateMbps = current?.maxBitrateMbps ?? maxBitrateMbps
            host.autoMode = false
        }
        change(&host)
        saveSettings(host)
        return true
    }

    func installAutoMenu(_ menu: NSMenu, _ codec: NSMenuItem, _ transport: NSMenuItem) -> [NSMenuItem] {
        autoTune.codecItem = codec
        autoTune.transportItem = transport
        let index = menu.index(of: codec)
        let mode = menu.insertItem(withTitle: "Tune Automatically", action: #selector(toggleAuto),
                                   keyEquivalent: "", at: index)
        mode.target = self
        mode.state = autoTune.settings.autoMode ? .on : .off
        autoTune.modeItem = mode
        let reset = menu.insertItem(withTitle: "Reset to Automatic", action: #selector(resetAuto),
                                    keyEquivalent: "", at: index + 1)
        reset.target = self
        let test = menu.insertItem(withTitle: "Run Connection Test…", action: #selector(testLink),
                                   keyEquivalent: "t", at: index + 2)
        test.target = self
        test.keyEquivalentModifierMask = [.control, .option]
        let separator = NSMenuItem.separator()
        menu.insertItem(separator, at: index + 3)
        return [mode, reset, test, separator, codec]
    }

    func useCustomSettings() {
        guard autoTune.settings.autoMode else { return }
        autoTune.settings.autoMode = false
        autoTune.modeItem?.state = .off
        // Freeze the other three effective knobs when changing one.
        let defaults = UserDefaults.standard
        defaults.set(preferAV1, forKey: "PreferAV1")
        defaults.set(preferQUIC, forKey: "PreferQUIC")
        defaults.set(resolutionMode.rawValue, forKey: "ResolutionMode")
        defaults.set(maxBitrateMbps, forKey: "MaxBitrateMbps")
    }

    func cachedProfile(_ host: String) -> AutoProfile? {
        autoTune.cached(host, scale: Double((window.screen ?? NSScreen.main)?.backingScaleFactor ?? 1))
    }

    @objc func toggleAuto() {
        guard currentHost?.isWindows != true else { return }
        if currentHost?.autoMode ?? autoTune.settings.autoMode {
            if !customizeStream({ _ in }) { useCustomSettings() }
        } else { resetAuto() }
    }

    private func enableAutomatic() {
        if var host = currentHost {
            guard !host.isWindows, !host.autoMode else { return }
            host.autoMode = true
            autoTune.applied = nil
            saveSettings(host)
        } else {
            autoTune.settings.autoMode = true
            autoTune.modeItem?.state = .on
        }
    }

    @objc func resetAuto() {
        guard currentHost?.isWindows != true else { return }
        enableAutomatic()
        if let host = currentHost, let profile = cachedProfile(host.sshTarget) {
            applyProfile(profile, live: true)
        } else if let host = currentHost, active != nil {
            runProbe(host, automatic: true)
        } else {
            status.stringValue = currentHost == nil ? "New Linux machines will use automatic tuning"
                : "The connection will be tested the next time you connect"
        }
    }

    @objc func testLink() {
        guard let host = currentHost else {
            status.stringValue = "Open a desktop to test its connection"
            return
        }
        runProbe(host, automatic: false)
    }

    func runProbe(_ profile: HostProfile, automatic: Bool, sshOnly: Bool = false) {
        guard let desktop = profile.linuxDesktop else { return }
        let host = profile.sshTarget
        let connecting = automatic && active == nil
        guard autoTune.sheet == nil, automatic || front.attachedSheet == nil else {
            if connecting { connect(afterProbe: true, sshOnly: sshOnly) }
            return
        }
        if automatic && !connecting { status.stringValue = "Testing the connection…" }
        let test = LinkProbeWindowController()
        autoTune.sheet = test
        test.begin(on: automatic ? window : front, host: host, desktop: desktop, automatic: automatic, progress: { [weak self] step in
            if connecting { self?.cover(.tuning(step)) }
        }) { [weak self] accepted, result in
            guard let self else { return }
            self.autoTune.sheet = nil
            guard accepted, self.currentHost?.id == profile.id else { return }
            if let result { self.autoTune.save(result, host: host) }
            self.enableAutomatic()
            if connecting { self.connect(afterProbe: true, sshOnly: sshOnly) }
            else { self.applyProfile(result?.profile ?? .fallback, live: true) }
        }
    }

    func applyProfile(_ profile: AutoProfile, live: Bool = false) {
        guard let host = currentHost, !host.isWindows, host.autoMode else { return }
        autoTune.applied = profile
        updateSessionMenus?()
        guard live, active != nil, let settings = overrides else { return }
        // Transport is negotiated once at startup. Disconnect preserves the Linux desktop.
        guard let renderer, (renderer.canvas.transport == "QUIC") == settings.preferQUIC else {
            toggle()
            connect(afterProbe: true)
            return
        }
        screen.sendCodec(settings.preferAV1 ?? preferAV1)
        screen.sendBitrate(min(100, max(1, profile.maxBitrateMbps)) * 1_000_000)
        let (width, height) = targetResolution(settings.resolutionMode)
        screen.sendGeometry(width, height)
    }
}
