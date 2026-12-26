import MetalKit
import SwiftUI

// What the desktop window is doing, shared by its title bar and its cover.
@MainActor final class SessionModel: ObservableObject {
    enum Phase {
        case tuning(String), connecting
        case reconnecting(String, until: Date)
        case failed(ConnectionDiagnostic)
        case ended(String)
    }
    @Published var phase = Phase.connecting
    @Published var host: HostProfile?
    @Published var triedQUIC = false
    var name: String { host?.displayName ?? defaultRemoteHost }
    @Published var glimpse: Glimpse?
    @Published var toast = ""
    @Published var live = false
    @Published var muted = false
    @Published var captured = false
    @Published var hasAudio = false
    @Published var showHUD = false
}

// The app reports events as text. While a desktop is showing they appear as a
// brief toast, otherwise in the hub.
final class StatusLine {
    private(set) var text = ""
    var announce: ((String) -> Void)?
    var stringValue: String {
        get { text }
        set { text = newValue; announce?(newValue) }
    }
    func quietly(_ value: String) { text = value }
}

final class SessionHealth: ObservableObject {
    enum Rating: String { case excellent = "Excellent", fair = "Fair", degraded = "Degraded" }
    @Published private(set) var rating = Rating.excellent
    @Published private(set) var transport = ""
    @Published private(set) var codec = ""
    @Published private(set) var fps: Int?
    @Published private(set) var gap: Double?
    @Published private(set) var fallback = false
    private(set) var summary = "Disconnected"

    func reset() {
        rating = .excellent
        transport = ""; codec = ""
        fps = nil; gap = nil
        fallback = false
        summary = "Disconnected"
    }
    func reconnecting(_ reason: String) { summary = "Reconnecting · " + reason }

    // HUD report contains elapsed ms, presentation count and P95 gap in µs.
    func update(_ fields: [Int], canvas: Canvas, fallback: Bool) {
        func set<T: Equatable>(_ path: ReferenceWritableKeyPath<SessionHealth, T>, _ value: T) {
            if self[keyPath: path] != value { self[keyPath: path] = value }
        }
        set(\.transport, canvas.transport)
        set(\.codec, canvas.videoCodec)
        set(\.fallback, fallback)
        var details = "\(canvas.transport) · \(canvas.videoCodec) · Measuring…"
        if fields.count >= 7, fields[0] > 0 {
            let rate = Int((Double(fields[4]) * 1000 / Double(fields[0])).rounded())
            let late = Double(fields[6]) / 1000
            // A static desktop sends few or no frames. Keep the last reliable rating.
            if fields[4] >= 5 && late >= 0 { set(\.rating, late > 100 ? .degraded : late > 40 ? .fair : .excellent) }
            set(\.fps, rate)
            set(\.gap, late >= 0 ? late : nil)
            details = "\(canvas.transport) · \(canvas.videoCodec) · \(rate) FPS · P95 frame gap " +
                (late >= 0 ? String(format: "%.1f ms", late) : "—")
        }
        if fallback { details += "\n" + ConnectionDiagnostic.fallback.explanation }
        summary = rating.rawValue + " · " + details
    }
}

// MARK: Title bar

private struct BarButton: ButtonStyle {
    var active = false
    @State private var hovering = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 12, weight: .medium)).frame(width: 28, height: 22)
            .foregroundStyle(active ? Palette.mint : .white.opacity(hovering ? 0.95 : 0.55))
            .background(.white.opacity(configuration.isPressed ? 0.2 : hovering ? 0.12 : 0), in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
            .opacity(enabled ? 1 : 0.4)
            .onHover { hovering = $0 }
    }
}

struct SessionControls: View {
    @ObservedObject var model: SessionModel
    @ObservedObject var health: SessionHealth
    weak var viewer: Viewer?
    @State private var details = false
    private var color: Color {
        switch health.rating {
        case .excellent: return .white
        case .fair: return .yellow
        case .degraded: return .orange
        }
    }
    private var level: Double { health.rating == .excellent ? 1 : health.rating == .fair ? 0.6 : 0.3 }
    var body: some View {
        HStack(spacing: 2) {
            Button { details.toggle() } label: {
                Image(systemName: "cellularbars", variableValue: level)
                    .foregroundStyle(color.opacity(health.rating == .excellent ? 0.55 : 1))
            }
            .buttonStyle(BarButton()).help("Connection: \(health.rating.rawValue)")
            .accessibilityLabel("Connection: \(health.rating.rawValue)")
            .popover(isPresented: $details, arrowEdge: .bottom) { panel }
            Button { viewer?.muteFromBar() } label: { Image(systemName: model.muted ? "speaker.slash.fill" : "speaker.wave.2.fill") }
                .buttonStyle(BarButton(active: model.muted)).disabled(!model.hasAudio)
                .help(model.muted ? "Unmute" : "Mute").accessibilityLabel(model.muted ? "Unmute" : "Mute")
            Button { viewer?.captureFromBar() } label: { Image(systemName: model.captured ? "cursorarrow.motionlines" : "cursorarrow") }
                .buttonStyle(BarButton(active: model.captured)).help("Capture the mouse for games (⌃⌥G)")
                .accessibilityLabel("Capture mouse")
            Button { viewer?.fullFromBar() } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                .buttonStyle(BarButton()).help("Full screen (⌃⌥F)").accessibilityLabel("Full screen")
        }
        .padding(.trailing, 8)
        .opacity(model.live ? 1 : 0).disabled(!model.live)
        .animation(.easeOut(duration: 0.25), value: model.live)
    }
    private func row(_ title: String, _ value: String) -> some View {
        HStack { Text(title).foregroundStyle(.secondary); Spacer(minLength: 28); Text(value).monospacedDigit() }
    }
    private var panel: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(health.rating.rawValue).font(.system(size: 15, weight: .semibold))
            if let host = model.host { row("Desktop", host.desktopTitle) }
            row("Video", health.codec)
            row("Transport", health.transport)
            row("Frame rate", health.fps.map { "\($0) fps" } ?? "—")
            row("Slowest frames", health.gap.map { String(format: "%.0f ms", $0) } ?? "—")
            if health.fallback {
                Text("QUIC was unavailable, so this session uses SSH.").foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider().padding(.vertical, 2)
            Toggle("Performance overlay", isOn: Binding(get: { model.showHUD }, set: { _ in viewer?.overlayFromBar() }))
                .toggleStyle(.switch).controlSize(.mini)
            Button("Diagnostics…") { details = false; viewer?.openDiagnostics() }.buttonStyle(.link)
        }
        .font(.system(size: 12)).padding(16).frame(width: 242)
        .preferredColorScheme(.dark)
    }
}

// MARK: Cover

struct SessionCover: View {
    @ObservedObject var model: SessionModel
    weak var viewer: Viewer?
    @State private var copied = false

    private var working: Bool {
        switch model.phase { case .failed, .ended: return false; default: return true }
    }
    private var title: String {
        switch model.phase {
        case .tuning, .connecting: return "Connecting to \(model.name)"
        case .reconnecting: return "Reconnecting to \(model.name)"
        case .failed(let issue): return issue.title
        case .ended(let reason): return reason
        }
    }
    @ViewBuilder private var detail: some View {
        switch model.phase {
        case .connecting: Text(model.host?.desktopTitle ?? "")
        case .tuning(let step): Text(step)
        case .reconnecting(let reason, let until):
            TimelineView(.periodic(from: .now, by: 0.5)) { now in
                let left = Int(until.timeIntervalSince(now.date).rounded(.up))
                Text(reason + (left > 0 ? "  ·  trying again in \(left) s" : "  ·  trying again…")).monospacedDigit()
            }
        case .failed(let issue): Text(issue.explanation)
        case .ended:
            Text(model.host?.isWindows == true
                 ? "Disconnecting leaves the Windows desktop and its apps open."
                 : "Your Linux apps keep running until you end the session.")
        }
    }
    private func command(_ text: String) -> some View {
        HStack(spacing: 12) {
            Text(text).font(.system(size: 12, design: .monospaced)).foregroundStyle(.white.opacity(0.9))
                .textSelection(.enabled).lineLimit(2)
            Button(copied ? "Copied" : "Copy") { copyText(text); copied = true }.buttonStyle(PillStyle()).controlSize(.small)
        }
        .padding(.leading, 16).padding(.trailing, 8).padding(.vertical, 8)
        .background(.black.opacity(0.4), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.white.opacity(0.12)) }
    }
    @ViewBuilder private var buttons: some View {
        switch model.phase {
        case .connecting:
            Button("Cancel") { viewer?.closeSession() }.buttonStyle(PillStyle()).keyboardShortcut(.cancelAction)
        case .tuning:
            Button("Cancel") { viewer?.closeSession() }.buttonStyle(PillStyle()).keyboardShortcut(.cancelAction)
            Button("Skip Test") { viewer?.skipTuning() }.buttonStyle(PillStyle())
        case .reconnecting:
            Button("Close") { viewer?.closeSession() }.buttonStyle(PillStyle()).keyboardShortcut(.cancelAction)
            Button("Try Now") { viewer?.retryImmediately() }.buttonStyle(PillStyle(prominent: true)).keyboardShortcut(.defaultAction)
        case .failed(let issue):
            Button("Close") { viewer?.closeSession() }.buttonStyle(PillStyle()).keyboardShortcut(.cancelAction)
            Button("Diagnostics") { viewer?.openDiagnostics() }.buttonStyle(PillStyle())
            if model.triedQUIC && issue.suggestedCommand == nil {
                Button("Try over SSH") { viewer?.reopen(sshOnly: true) }.buttonStyle(PillStyle())
            }
            Button("Try Again") { viewer?.reopen() }.buttonStyle(PillStyle(prominent: true)).keyboardShortcut(.defaultAction)
        case .ended:
            Button("Close") { viewer?.closeSession() }.buttonStyle(PillStyle()).keyboardShortcut(.cancelAction)
            Button("Reconnect") { viewer?.reopen() }.buttonStyle(PillStyle(prominent: true)).keyboardShortcut(.defaultAction)
        }
    }
    var body: some View {
        GeometryReader { space in
            let compact = space.size.height < 380
            VStack(spacing: 0) {
                if !compact {
                    Mark(pulsing: working).frame(width: 72, height: 72).opacity(working ? 1 : 0.6)
                        .shadow(color: .black.opacity(0.35), radius: 18, y: 8).padding(.bottom, 26)
                }
                Text(title).font(.system(size: 22, weight: .semibold)).tracking(-0.2).foregroundStyle(.white)
                    .multilineTextAlignment(.center).lineLimit(2)
                detail.font(.system(size: 13)).foregroundStyle(.white.opacity(0.72)).lineSpacing(2)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 460).padding(.top, 8)
                if case .failed(let issue) = model.phase, let text = issue.suggestedCommand {
                    command(text).padding(.top, compact ? 12 : 20)
                }
                HStack(spacing: 10) { buttons }
                    .controlSize(space.size.width < 620 ? .regular : .large).padding(.top, compact ? 18 : 26)
            }
            .padding(compact ? 16 : 30)
            .frame(width: space.size.width, height: space.size.height)
        }
        .background {
            // While reconnecting, the last frame stays visible underneath.
            if case .reconnecting = model.phase { Color.black.opacity(0.8).ignoresSafeArea() }
            else { Backdrop(glimpse: model.glimpse).ignoresSafeArea() }
        }
        .preferredColorScheme(.dark)
        .onChange(of: title) { copied = false }
    }
}

struct ToastView: View {
    @ObservedObject var model: SessionModel
    var body: some View {
        Text(model.toast).font(.system(size: 13, weight: .medium)).foregroundStyle(.white)
            .padding(.horizontal, 16).padding(.vertical, 9)
            .background(.black.opacity(0.78), in: Capsule())
            .overlay { Capsule().strokeBorder(.white.opacity(0.16)) }
            .fixedSize()
            .padding(.top, model.showHUD ? 40 : 0)
    }
}
final class PassthroughView<Content: View>: NSHostingView<Content> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

// MARK: Windows

@MainActor extension Viewer {
    var currentHost: HostProfile? { sessionUI.host }

    func selectHost(_ host: HostProfile?) {
        autoTune.applied = nil
        sessionUI.host = host
        screen.desktopKeys = host.map { $0.bridge == .plasma } ?? plasma
        updateSessionMenus?()
        // An open diagnostics panel must never show a previous machine's results.
        diagnostics?.close()
        diagnostics = nil
        sessionLog = StderrRingBuffer()
        sessionMessage = ""
        lastIssue = nil
    }
    // Sheets belong on whichever window the person is looking at.
    var front: NSWindow {
        if let hubWindow, hubWindow.isKeyWindow || hubWindow.attachedSheet?.isKeyWindow == true ||
            !window.isVisible || window.isMiniaturized { return hubWindow }
        return window
    }

    func installHub() {
        let model = HubModel(environment: plasma ? .plasma : .icewm)
        hub = model
        model.dismissInactiveDesktop = { [weak self] id in self?.dismissInactiveDesktop(for: id) }
        let view = HubView(model: model, actions: HubActions(
            connect: { [weak self] in self?.open($0) },
            disconnect: { [weak self] in self?.closeSession() },
            end: { [weak self] in self?.confirmEnd($0) },
            setup: { [weak self] in self?.setupHost() }))
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 610),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        panel.title = "DankRelay"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        // An empty toolbar centers the window buttons on the same line as ours.
        panel.toolbar = NSToolbar()
        panel.toolbarStyle = .unified
        panel.titlebarSeparatorStyle = .none
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.backgroundColor = NSColor(Palette.ink)
        panel.tabbingMode = .disallowed
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        panel.contentView = host
        panel.setContentSize(NSSize(width: 900, height: 610))
        panel.contentMinSize = NSSize(width: 620, height: 470)
        panel.center()
        panel.setFrameAutosaveName("Hub")
        hubWindow = panel
        hubObserver = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: panel, queue: .main) {
            [weak self] _ in MainActor.assumeIsolated { self?.hub?.refresh() }
        }
        status.announce = { [weak self] in self?.announce($0) }
    }

    func installSession(in root: NSView) {
        window.titlebarAppearsTransparent = true
        window.backgroundColor = .black
        window.appearance = NSAppearance(named: .darkAqua)
        window.tabbingMode = .disallowed
        let bar = NSTitlebarAccessoryViewController()
        let controls = NSHostingView(rootView: SessionControls(model: sessionUI, health: health, viewer: self))
        controls.frame.size = controls.fittingSize
        bar.view = controls
        bar.layoutAttribute = .right
        window.addTitlebarAccessoryViewController(bar)
        let cover = NSHostingView(rootView: SessionCover(model: sessionUI, viewer: self))
        cover.sizingOptions = []
        cover.isHidden = true
        let pill = PassthroughView(rootView: ToastView(model: sessionUI))
        pill.isHidden = true
        coverView = cover
        toastView = pill
        for view in [cover, pill] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        NSLayoutConstraint.activate([
            cover.topAnchor.constraint(equalTo: root.topAnchor),
            cover.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            cover.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            cover.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            pill.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            pill.topAnchor.constraint(equalTo: root.topAnchor, constant: 18)
        ])
    }

    @objc func showHub() {
        // Leave a fresh picture of the open desktop in the hub.
        if let host = currentHost, renderer != nil { hub?.remember(snapshot(), of: host) }
        hubWindow?.makeKeyAndOrderFront(nil)
        hub?.refresh()
    }
    // A failure or end screen can still offer Retry after the link is gone.
    // Retire that window before an edit, removal or new connection.
    private var hasConnection: Bool { active != nil || retry != nil || hub?.link != nil }
    func dismissInactiveDesktop(for id: UUID) {
        guard currentHost?.id == id, !hasConnection else { return }
        autoTune.sheet?.dismissProbe()
        closeSession()
    }
    func open(_ host: HostProfile) {
        if let currentHost {
            if hasConnection {
                guard currentHost.id == host.id else {
                    hub?.say("Close \(currentHost.displayName) before opening another machine")
                    return
                }
                if window.isMiniaturized { window.deminiaturize(nil) }
                window.makeKeyAndOrderFront(nil)
                return
            }
            dismissInactiveDesktop(for: currentHost.id)
        }
        selectHost(host)
        failures = 0
        connect()
    }
    func reopen(sshOnly: Bool = false) {
        guard currentHost != nil, active == nil, retry == nil, autoTune.sheet == nil else { return }
        failures = 0
        connect(sshOnly: sshOnly)
    }
    @objc func closeSession() { window.close() }
    func skipTuning() { autoTune.sheet?.acceptProfile() }

    // The desktop's own window, shaped like the desktop so it has no black bands.
    func presentWindow() {
        guard interactive, !window.isVisible else { return }
        let host = currentHost
        let name = host?.displayName ?? defaultRemoteHost
        sessionUI.glimpse = host.flatMap { hub?.glimpses[$0.id] }
        window.title = host.map { "\(name) — \($0.desktopTitle)" } ?? name
        let (w, h) = targetResolution(overrides?.resolutionMode)
        screen.canvasSize = CGSize(width: w, height: h)
        let saved = "Desktop-\(host?.id.uuidString ?? "default")"
        window.setFrameAutosaveName("")
        if !window.setFrameUsingName(saved) {
            let area = (hubWindow?.screen ?? NSScreen.main)?.visibleFrame ?? window.frame
            window.setFrame(area.insetBy(dx: area.width * 0.06, dy: area.height * 0.06), display: false)
            fitWindow()
            window.center()
        }
        window.setFrameAutosaveName(saved)
        window.makeKeyAndOrderFront(nil)
    }
    func windowWillClose(_ notification: Notification) {
        guard interactive else { return }
        let host = currentHost, picture = snapshot()
        stop()
        if let host { hub?.remember(picture, of: host) }
        sessionUI.glimpse = nil
        selectHost(nil)
        guard !quitting else { return }
        showHub()
    }
    func linkChanged(_ state: LinkState?) {
        sessionUI.live = state == .live
        hub?.link = state.flatMap { state in currentHost.map { ($0.id, state) } }
    }

    private var titleHeight: CGFloat {
        window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: 100, height: 100)).height - 100
    }
    private var aspect: CGFloat { max(0.2, screen.canvasSize.width / max(1, screen.canvasSize.height)) }
    private var resizesFreely: Bool { !interactive || fullScreen || window.styleMask.contains(.fullScreen) }
    private func fitted(_ size: NSSize, within limit: NSSize) -> NSSize {
        var width = min(size.width, limit.width)
        var height = (width / aspect).rounded()
        if height > limit.height - titleHeight {
            height = limit.height - titleHeight
            width = (height * aspect).rounded()
        }
        return NSSize(width: width, height: height + titleHeight)
    }
    func fitWindow() {
        guard !resizesFreely else { return }
        let limit = (window.screen ?? NSScreen.main)?.visibleFrame ?? window.frame
        var frame = window.frame
        let size = fitted(frame.size, within: limit.size)
        frame.origin.x += (frame.width - size.width) / 2
        frame.origin.y += frame.height - size.height
        frame.size = size
        frame.origin.x = max(limit.minX, min(frame.origin.x, limit.maxX - size.width))
        frame.origin.y = max(limit.minY, min(frame.origin.y, limit.maxY - size.height))
        window.setFrame(frame, display: true, animate: false)
    }
    func windowWillResize(_ sender: NSWindow, to size: NSSize) -> NSSize {
        guard !resizesFreely else { return size }
        // Dragging the top or bottom edge changes only the height.
        if abs(size.width - sender.frame.width) < 0.5 {
            return NSSize(width: ((size.height - titleHeight) * aspect).rounded(), height: size.height)
        }
        return NSSize(width: size.width, height: (size.width / aspect).rounded() + titleHeight)
    }
    func windowWillUseStandardFrame(_ window: NSWindow, defaultFrame frame: NSRect) -> NSRect {
        guard !resizesFreely else { return frame }
        let size = fitted(frame.size, within: frame.size)
        return NSRect(x: frame.midX - size.width / 2, y: frame.maxY - size.height, width: size.width, height: size.height)
    }

    // Nothing may sit above the opaque Metal layer while streaming, so that
    // macOS can scan it out directly in full screen. Hide, never just fade.
    func cover(_ phase: SessionModel.Phase?) {
        guard interactive, let coverView else { return }
        guard let phase else { coverView.isHidden = true; return }
        sessionUI.phase = phase
        toastView?.isHidden = true
        if coverView.isHidden {
            coverView.isHidden = false
            window.makeFirstResponder(coverView)
        }
    }
    private func announce(_ text: String) {
        guard !text.isEmpty else { return }
        guard renderer != nil, let toastView, coverView?.isHidden == true else {
            if !window.isVisible { hub?.say(text) }
            return
        }
        toastEnd?.cancel()
        sessionUI.toast = text
        toastView.isHidden = false
        let work = DispatchWorkItem { [weak self] in self?.toastView?.isHidden = true }
        toastEnd = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    // A half-size copy of the current frame for the hub.
    func snapshot() -> CGImage? {
        guard let renderer = renderer ?? frozen else { return nil }
        let w = renderer.canvas.width / 2, h = renderer.canvas.height / 2
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        desc.storageMode = .shared
        desc.usage = .renderTarget
        guard let target = renderer.canvas.device.makeTexture(descriptor: desc),
              (try? renderer.draw(target)) != nil else { return nil }
        var pixels = Data(count: w * h * 4)
        pixels.withUnsafeMutableBytes {
            target.getBytes($0.baseAddress!, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        }
        guard let provider = CGDataProvider(data: pixels as CFData) else { return nil }
        let info = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: info),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    func confirmEnd(_ host: HostProfile) {
        guard let desktop = host.linuxDesktop else { return }
        screen.reset()
        let alert = NSAlert()
        alert.messageText = "End the \(desktop.title) session on \(host.displayName)?"
        alert.informativeText = "Apps in this session will close and unsaved work will be lost. To keep your apps running, close the desktop window."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "End Session").hasDestructiveAction = true
        alert.beginSheetModal(for: front) { [weak self] answer in
            guard let self, answer == .alertSecondButtonReturn else { return }
            if self.currentHost?.id == host.id, self.window.isVisible { self.window.close() }
            self.hub?.endSession(host)
        }
    }
    @objc func captureFromBar() { screen.toggleCapture(); window.makeFirstResponder(screen) }
    func fullFromBar() { window.toggleFullScreen(nil) }
    func muteFromBar() { if let item = muteItem { toggleMute(item) }; window.makeFirstResponder(screen) }
    func overlayFromBar() { if let item = overlayItem { toggleHUD(item) } }
}
