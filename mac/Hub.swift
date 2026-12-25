import AppKit

@MainActor private func stack(_ views: [NSView], vertical: Bool = false, spacing: CGFloat = 10) -> NSStackView {
    let row = NSStackView(views: views)
    row.orientation = vertical ? .vertical : .horizontal
    row.alignment = vertical ? .leading : .centerY
    row.distribution = .fill
    row.spacing = spacing
    return row
}

@MainActor private func label(_ text: String, size: CGFloat = 13, bold: Bool = false) -> NSTextField {
    let field = NSTextField(labelWithString: text)
    field.font = .systemFont(ofSize: size, weight: bold ? .semibold : .regular)
    field.textColor = bold ? .labelColor : .secondaryLabelColor
    field.lineBreakMode = .byTruncatingTail
    field.toolTip = text
    field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    return field
}

private func symbol(_ name: String, _ title: String) -> NSImage? {
    NSImage(systemSymbolName: name, accessibilityDescription: title)
}

@MainActor private func primary(_ title: String, _ target: AnyObject, _ action: Selector) -> NSButton {
    let button = NSButton(title: title, target: target, action: action)
    button.bezelColor = .controlAccentColor
    button.controlSize = .large
    return button
}

@MainActor private func badge(_ text: String) -> NSTextField {
    let field = label("  \(text)  ", size: 12, bold: true)
    field.wantsLayer = true
    field.layer?.cornerRadius = 9
    field.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.14).cgColor
    field.alignment = .center
    field.heightAnchor.constraint(equalToConstant: 19).isActive = true
    field.setContentCompressionResistancePriority(.required, for: .horizontal)
    return field
}

private extension NSView {
    func fill(with view: NSView, inset: CGFloat = 0) {
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            view.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset),
            view.topAnchor.constraint(equalTo: topAnchor, constant: inset),
            view.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -inset)
        ])
    }
}

private final class HostCard: NSView {
    var connect: (() -> Void)?
    private let state = label("", size: 12, bold: true)
    private let dot = label("●", size: 11)
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { connect?() }
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return hit is NSButton ? hit : self
    }
    @objc func openHost() { connect?() }

    func configure(_ host: HostProfile, menu: NSMenu) {
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.borderWidth = 1
        let icon = NSImageView()
        icon.image = symbol(host.pinned ? "pin.fill" : "desktopcomputer", host.pinned ? "Pinned" : "Machine")
        icon.contentTintColor = .controlAccentColor
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.widthAnchor.constraint(equalToConstant: 28).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 28).isActive = true
        let name = label(host.displayName, size: 16, bold: true)
        let target = label(host.sshTarget)
        let identity = stack([name, target], vertical: true, spacing: 4)
        identity.setContentHuggingPriority(.init(1), for: .horizontal)
        let time = host.lastConnectedAt.map {
            "Connected " + RelativeDateTimeFormatter().localizedString(for: $0, relativeTo: Date())
        } ?? "Never connected"
        let details = stack([stack([dot, state], spacing: 5), label(time, size: 12)], vertical: true, spacing: 4)
        details.widthAnchor.constraint(equalToConstant: 155).isActive = true
        let more = NSPopUpButton(frame: .zero, pullsDown: true)
        more.isBordered = false
        more.toolTip = "Machine actions"
        menu.insertItem(withTitle: "•••", action: nil, keyEquivalent: "", at: 0)
        more.menu = menu
        more.widthAnchor.constraint(equalToConstant: 48).isActive = true
        let row = stack([icon, identity, badge(host.desktopEnvironment.title), details,
                         primary("Connect", self, #selector(openHost)), more], spacing: 16)
        fill(with: row, inset: 18)
        for field in [name, target] {
            field.widthAnchor.constraint(lessThanOrEqualTo: identity.widthAnchor).isActive = true
        }
        updateColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }
    private func updateColors() {
        layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        layer?.borderColor = NSColor.separatorColor.cgColor
    }
    func show(_ value: HostProbeState) {
        state.stringValue = value.title
        switch value {
        case .online(let running): dot.textColor = running ? .systemBlue : .systemGreen
        case .offline: dot.textColor = .systemRed
        case .checking: dot.textColor = .systemOrange
        case .unknown: dot.textColor = .secondaryLabelColor
        }
    }
}

@MainActor private final class HostEditorSheet: NSObject, NSTextFieldDelegate {
    private var profile: HostProfile
    private let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 460, height: 438),
                                styleMask: [.titled], backing: .buffered, defer: false)
    private let name = NSTextField(), target = NSTextField()
    private let desktop = NSPopUpButton(), video = NSPopUpButton(), transport = NSPopUpButton()
    private let resolution = NSPopUpButton(), rate = NSPopUpButton()
    private let defaults = NSButton(checkboxWithTitle: "Use global / auto defaults", target: nil, action: nil)
    private let result = label("")
    private let modes = ["auto", "hidpi", "3440x1440", "2560x1440", "1920x1080"]
    private let rates = [15, 30, 60, 100]
    private var testID = UUID()
    private let save: (HostProfile) throws -> Void

    init(_ host: HostProfile, adding: Bool, save: @escaping (HostProfile) throws -> Void) {
        profile = host
        self.save = save
        super.init()
        let title = adding ? "Add Machine" : "Edit Machine"
        name.stringValue = host.displayName
        name.placeholderString = "Use SSH target"
        target.stringValue = host.sshTarget
        target.placeholderString = "user@linux-host or SSH alias"
        target.delegate = self
        desktop.addItems(withTitles: ["Plasma", "IceWM"])
        desktop.selectItem(at: host.desktopEnvironment == .plasma ? 0 : 1)
        desktop.target = self
        desktop.action = #selector(clearTest)
        video.addItems(withTitles: ["Global", "AV1", "HEVC"])
        transport.addItems(withTitles: ["Global", "QUIC", "SSH"])
        video.selectItem(at: host.preferAV1.map { $0 ? 1 : 2 } ?? 0)
        transport.selectItem(at: host.preferQUIC.map { $0 ? 1 : 2 } ?? 0)
        resolution.addItems(withTitles: ["Global", "Match display", "HiDPI", "3440 × 1440", "2560 × 1440", "1920 × 1080"])
        rate.addItems(withTitles: ["Global"] + rates.map { "\($0) Mb/s" })
        resolution.selectItem(at: (modes.firstIndex(of: host.resolutionMode ?? "") ?? -1) + 1)
        rate.selectItem(at: (rates.firstIndex(of: host.maxBitrateMbps ?? 0) ?? -1) + 1)
        defaults.state = host.autoMode ? .on : .off
        defaults.target = self
        defaults.action = #selector(updateDefaults)
        updateDefaults()
        func row(_ title: String, _ control: NSView) -> NSStackView {
            let caption = label(title)
            caption.widthAnchor.constraint(equalToConstant: 102).isActive = true
            control.widthAnchor.constraint(equalToConstant: 298).isActive = true
            return stack([caption, control])
        }
        let test = NSButton(title: "Test SSH Connection", target: self, action: #selector(probe))
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(close))
        cancel.keyEquivalent = "\u{1b}"
        let done = primary(adding ? "Add Machine" : "Save", self, #selector(submit))
        done.keyEquivalent = "\r"
        let actions = stack([NSView(), cancel, done])
        actions.widthAnchor.constraint(equalToConstant: 412).isActive = true
        let form = stack([label(title, size: 19, bold: true), row("Display name", name),
                          row("SSH target", target), row("Desktop", desktop), stack([test, result]),
                          defaults, row("Video", video), row("Transport", transport),
                          row("Resolution", resolution), row("Max bitrate", rate), actions],
                         vertical: true, spacing: 9)
        panel.setContentSize(NSSize(width: 460, height: form.fittingSize.height + 48))
        panel.contentView!.fill(with: form, inset: 24)
    }

    func present(on parent: NSWindow) {
        parent.beginSheet(panel) { [self] _ in panel.orderOut(nil) }
        panel.makeFirstResponder(target)
    }
    func controlTextDidChange(_ obj: Notification) { clearTest() }
    @objc private func clearTest() {
        testID = UUID()
        result.stringValue = ""
    }
    @objc private func updateDefaults() {
        for field in [video, transport, resolution, rate] { field.isEnabled = defaults.state == .off }
    }
    @objc private func close() { panel.sheetParent?.endSheet(panel) }
    private func readTarget() -> Bool {
        let address = target.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let environment: DesktopEnvironment = desktop.indexOfSelectedItem == 0 ? .plasma : .icewm
        if address != profile.sshTarget || environment != profile.desktopEnvironment {
            profile.lastConnectedAt = nil
        }
        profile.sshTarget = address
        profile.desktopEnvironment = environment
        guard HostProfile.validTarget(profile.sshTarget) else {
            result.stringValue = "Enter user@host or an alias"
            return false
        }
        return true
    }
    @objc private func probe() {
        guard readTarget() else { return }
        clearTest()
        let id = testID
        result.stringValue = "Checking…"
        HostSSH.probe(profile) { [weak self] state in
            guard let self, self.testID == id else { return }
            self.result.stringValue = state.title
        }
    }
    @objc private func submit() {
        guard readTarget() else { return }
        let title = name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        profile.displayName = title.isEmpty ? profile.sshTarget : title
        profile.autoMode = defaults.state == .on
        func choice<T>(_ field: NSPopUpButton, _ values: [T]) -> T? {
            let i = field.indexOfSelectedItem - 1
            return values.indices.contains(i) ? values[i] : nil
        }
        profile.preferAV1 = choice(video, [true, false])
        profile.preferQUIC = choice(transport, [true, false])
        profile.resolutionMode = choice(resolution, modes)
        profile.maxBitrateMbps = choice(rate, rates)
        do { try save(profile); close() }
        catch { NSAlert(error: error).runModal() }
    }
}

private final class HostList: NSView {
    override var isFlipped: Bool { true }
}

final class HubView: NSView, NSSearchFieldDelegate {
    private let store: HostStore
    private let environment: DesktopEnvironment
    private let search = NSSearchField()
    private let list = stack([], vertical: true, spacing: 12)
    private let notice = label("")
    private var browser: NSStackView!
    private var progress: NSStackView!
    private let spinner = NSProgressIndicator()
    private let progressTitle = label("", size: 16, bold: true)
    let cancel = NSButton(title: "Cancel", target: nil, action: nil)
    private var states = [UUID: HostProbeState]()
    private var cards = [UUID: HostCard]()
    private var generation = UUID()
    private var isEnding = false
    var onConnect: ((HostProfile) -> Void)?
    var onEnd: ((HostProfile) -> Void)?

    init(environment: DesktopEnvironment) {
        self.environment = environment
        store = HostStore(environment: environment)
        super.init(frame: .zero)
        wantsLayer = true
        let mark = NSImageView()
        mark.image = symbol("rectangle.connected.to.line.below", "DankRelay")
        mark.contentTintColor = .controlAccentColor
        search.placeholderString = "Search machines"
        search.delegate = self
        search.widthAnchor.constraint(equalToConstant: 220).isActive = true
        let header = stack([mark, label("DankRelay", size: 24, bold: true), NSView(), search])
        let refresh = NSButton(title: "Refresh Status", target: self, action: #selector(refreshStatus))
        let tools = stack([label("Machines", size: 18, bold: true), NSView(), refresh, importButton(), addButton()])
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        let document = HostList()
        document.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = document
        document.fill(with: list)
        let clip = scroll.contentView
        NSLayoutConstraint.activate([
            document.topAnchor.constraint(equalTo: clip.topAnchor),
            document.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            document.widthAnchor.constraint(equalTo: clip.widthAnchor)
        ])
        let layout = stack([header, tools, notice, scroll], vertical: true, spacing: 16)
        browser = layout
        spinner.style = .spinning
        spinner.controlSize = .small
        progress = stack([spinner, progressTitle, cancel], spacing: 14)
        progress.translatesAutoresizingMaskIntoConstraints = false
        addSubview(progress)
        NSLayoutConstraint.activate([
            progress.centerXAnchor.constraint(equalTo: centerXAnchor),
            progress.centerYAnchor.constraint(equalTo: centerYAnchor),
            progress.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -60)
        ])
        fill(with: layout, inset: 26)
        for view in [header, tools, scroll] {
            view.widthAnchor.constraint(equalTo: layout.widthAnchor).isActive = true
        }
        notice.widthAnchor.constraint(lessThanOrEqualTo: layout.widthAnchor).isActive = true
    }
    required init?(coder: NSCoder) { fatalError("Programmatic only") }

    func upsertDeployedHost(address: String, environment: DesktopEnvironment) -> HostProfile {
        if let existing = store.profiles.first(where: { $0.sshTarget == address && $0.desktopEnvironment == environment }) {
            return existing
        }
        let profile = HostProfile(displayName: address, sshTarget: address, desktopEnvironment: environment)
        try? store.save(profile)
        refreshStatus()
        return profile
    }

    private func addButton() -> NSButton { primary("+ Add Machine", self, #selector(add)) }
    private func importButton() -> NSButton {
        NSButton(title: "Import from ~/.ssh/config", target: self, action: #selector(showImports(_:)))
    }
    func message(_ text: String) {
        notice.stringValue = store.loadError?.localizedDescription ?? text
        notice.toolTip = notice.stringValue
        notice.isHidden = notice.stringValue.isEmpty
    }
    func waiting(_ text: String) {
        alphaValue = 1
        isHidden = false
        browser.isHidden = true
        progress.isHidden = false
        progressTitle.stringValue = text
        spinner.startAnimation(nil)
    }
    func revealDesktop(animated: Bool) {
        spinner.stopAnimation(nil)
        guard animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            isHidden = true
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            animator().alphaValue = 0
        } completionHandler: { [weak self] in
            guard let self, self.alphaValue == 0 else { return }
            self.isHidden = true
        }
    }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        dirtyRect.fill()
    }
    func show(_ text: String = "") {
        spinner.stopAnimation(nil)
        progress.isHidden = true
        browser.isHidden = false
        alphaValue = 1
        message(text)
        isHidden = false
        refreshStatus()
    }
    func endSession(_ host: HostProfile) {
        isEnding = true
        message("Ending session…")
        HostSSH.stop(host) { [weak self] ok in
            guard let self else { return }
            self.isEnding = false
            self.message(ok ? "Session ended" : "Could not confirm session shutdown")
            self.refreshStatus()
        }
    }
    func connected(_ profile: HostProfile) {
        var host = profile
        host.lastConnectedAt = Date()
        DispatchQueue.main.async { [weak self] in
            UserDefaults.standard.set(host.sshTarget, forKey: "RemoteHost")
            do { try self?.store.save(host) }
            catch { NSAlert(error: error).runModal() }
        }
    }
    func controlTextDidChange(_ obj: Notification) { rebuild() }
    @objc func refreshStatus() {
        generation = UUID()
        let current = generation
        states.removeAll()
        for host in store.profiles {
            states[host.id] = .checking
            HostSSH.probe(host) { [weak self] state in
                guard let self, current == self.generation else { return }
                self.states[host.id] = state
                self.cards[host.id]?.show(state)
            }
        }
        rebuild()
    }
    private func rebuild() {
        for view in list.arrangedSubviews {
            list.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        cards.removeAll()
        let query = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let hosts = store.profiles.filter {
            query.isEmpty || $0.displayName.localizedCaseInsensitiveContains(query) ||
                $0.sshTarget.localizedCaseInsensitiveContains(query)
        }.sorted {
            if $0.pinned != $1.pinned { return $0.pinned }
            return ($0.lastConnectedAt ?? .distantPast) > ($1.lastConnectedAt ?? .distantPast)
        }
        if hosts.isEmpty {
            let empty = store.profiles.isEmpty
            let title = empty ? "Connect your first Linux machine" : "No matching machines"
            let hint = empty ? "Add a user@host or import an SSH alias. Verify the host key in Terminal first." :
                               "Try a different name or SSH target."
            let content = stack([label(title, size: 19, bold: true), label(hint)], vertical: true, spacing: 14)
            if empty { content.addArrangedSubview(stack([addButton(), importButton()])) }
            let box = NSBox()
            box.titlePosition = .noTitle
            box.contentView!.fill(with: content, inset: 24)
            list.addArrangedSubview(box)
            box.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
        }
        for host in hosts {
            let card = HostCard()
            let menu = NSMenu()
            let actions: [(String, Selector)] = [
                ("Edit…", #selector(edit(_:))), ("End Linux Session…", #selector(end(_:))),
                ("Duplicate", #selector(duplicate(_:))), (host.pinned ? "Unpin" : "Pin", #selector(pin(_:))),
                ("Delete…", #selector(deleteHost(_:)))
            ]
            for (title, action) in actions {
                let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
                item.target = self
                item.representedObject = host
            }
            card.configure(host, menu: menu)
            card.connect = { [weak self] in
                guard let self, !self.isEnding else { return }
                self.onConnect?(host)
            }
            card.show(states[host.id] ?? .unknown)
            list.addArrangedSubview(card)
            card.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
            cards[host.id] = card
        }
    }

    private func newHost(_ target: String) -> HostProfile {
        HostProfile(displayName: target, sshTarget: target, desktopEnvironment: environment)
    }
    private func save(_ host: HostProfile) throws {
        try store.save(host)
        search.stringValue = ""
        message("")
        refreshStatus()
    }
    private func editor(_ host: HostProfile, adding: Bool) {
        guard let window else { return }
        HostEditorSheet(host, adding: adding) { [weak self] in try self?.save($0) }.present(on: window)
    }
    @objc private func add() { editor(newHost(""), adding: true) }
    @objc private func edit(_ item: NSMenuItem) {
        if let host = item.representedObject as? HostProfile { editor(host, adding: false) }
    }
    @objc private func end(_ item: NSMenuItem) {
        guard !isEnding else { return }
        if let host = item.representedObject as? HostProfile { onEnd?(host) }
    }
    @objc private func pin(_ item: NSMenuItem) {
        guard var host = item.representedObject as? HostProfile else { return }
        host.pinned.toggle()
        do { try store.save(host); rebuild() } catch { NSAlert(error: error).runModal() }
    }
    @objc private func duplicate(_ item: NSMenuItem) {
        guard var host = item.representedObject as? HostProfile else { return }
        host.id = UUID()
        host.displayName += " Copy"
        host.lastConnectedAt = nil
        host.pinned = false
        do { try save(host) } catch { NSAlert(error: error).runModal() }
    }
    @objc private func deleteHost(_ item: NSMenuItem) {
        guard let host = item.representedObject as? HostProfile else { return }
        let alert = NSAlert()
        alert.messageText = "Delete \(host.displayName) from the Hub?"
        alert.informativeText = "The Linux session will keep running."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        do { try store.delete(host); refreshStatus() } catch { NSAlert(error: error).runModal() }
    }
    @objc private func showImports(_ sender: NSButton) {
        let menu = NSMenu()
        let saved = Set(store.profiles.map { $0.sshTarget.lowercased() })
        for alias in SSHConfigDiscovery.discover() where !saved.contains(alias.lowercased()) {
            let item = menu.addItem(withTitle: alias, action: #selector(importAlias(_:)), keyEquivalent: "")
            item.target = self
        }
        if menu.items.isEmpty { menu.addItem(withTitle: "No new SSH aliases", action: nil, keyEquivalent: "") }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.minY), in: sender)
    }
    @objc private func importAlias(_ item: NSMenuItem) {
        do { try save(newHost(item.title)) } catch { NSAlert(error: error).runModal() }
    }
}

final class SessionBar: NSView {
    private let disconnect = NSButton(title: "Disconnect", target: nil, action: nil)
    let status = label("", size: 12)
    private let name = label("", size: 14, bold: true)
    private let stream = badge("")
    private var mute: NSButton!, capture: NSButton!, overlay: NSButton!
    private var timer: Timer?
    var started: Bool { timer != nil }
    weak var muteItem: NSMenuItem?
    weak var overlayItem: NSMenuItem?

    func configure(_ viewer: Viewer) {
        disconnect.target = viewer
        disconnect.action = #selector(Viewer.toggle)
        disconnect.image = symbol("chevron.backward", "Back to Hub")
        disconnect.imagePosition = .imageLeading
        func tool(_ image: String, _ title: String, _ action: Selector) -> NSButton {
            let button = NSButton(image: symbol(image, title) ?? NSImage(size: .zero), target: viewer, action: action)
            button.bezelStyle = .texturedRounded
            button.toolTip = title
            return button
        }
        mute = tool("speaker.slash", "Mute", #selector(Viewer.muteFromBar))
        capture = tool("cursorarrow", "Capture mouse (⌃⌥G)", #selector(Viewer.captureFromBar))
        overlay = tool("gauge", "Performance overlay (⌃⌥H)", #selector(Viewer.overlayFromBar))
        let full = tool("arrow.up.left.and.arrow.down.right", "Full screen (⌃⌥F)", #selector(Viewer.fullFromBar))
        let row = stack([disconnect, name, stream, status, mute, capture, full, overlay], spacing: 8)
        status.setContentHuggingPriority(.init(1), for: .horizontal)
        status.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        fill(with: row, inset: 9)
    }

    func sync(_ viewer: Viewer) {
        guard mute != nil else { return }
        mute.contentTintColor = viewer.muted ? .controlAccentColor : .secondaryLabelColor
        capture.contentTintColor = viewer.screen.captured ? .controlAccentColor : .secondaryLabelColor
        overlay.contentTintColor = viewer.showHUD ? .controlAccentColor : .secondaryLabelColor
    }

    func start(_ viewer: Viewer, host: HostProfile, canvas: Canvas) {
        name.stringValue = host.displayName
        name.toolTip = host.sshTarget
        mute.isEnabled = canvas.audio != nil
        capture.isEnabled = true
        stream.isHidden = false
        sync(viewer)
        let transport = canvas.transport
        let initial = canvas.videoCodec
        stream.stringValue = "  \(transport) · \(initial)  "
        // Read the main-thread HUD snapshot, never poll the decoder across threads.
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self, weak viewer] timer in
            guard let self, let viewer else { timer.invalidate(); return }
            guard !self.isHidden, let codec = viewer.sessionCodec else { return }
            let value = "  \(transport) · \(codec)  "
            if self.stream.stringValue != value { self.stream.stringValue = value }
        }
    }

    func reset() {
        timer?.invalidate()
        timer = nil
        stream.isHidden = true
        name.stringValue = ""
        mute?.isEnabled = false
        capture?.isEnabled = false
    }
}

extension Viewer {
    var overrides: HostProfile? { currentHost?.autoMode == false ? currentHost : nil }

    func installHub(in root: NSView) {
        let view = HubView(environment: plasma ? .plasma : .icewm)
        hub = view
        root.fill(with: view)
        window.minSize = NSSize(width: 760, height: 400)
        view.cancel.target = self
        view.cancel.action = #selector(showHub)
        view.onConnect = { [weak self] host in
            guard let self, self.active == nil, self.retry == nil else { return }
            self.currentHost = host
            self.window.makeFirstResponder(nil)
            self.toggle()
        }
        view.onEnd = { [weak self] host in self?.confirmEnd(host) }
        showHub()
    }

    @objc func showHub() {
        guard let hub, window.attachedSheet == nil else { return }
        if active != nil || retry != nil { toggle(); return }
        currentHost = nil
        screen.isHidden = true
        sessionBar.isHidden = true
        sessionBar.reset()
        window.makeFirstResponder(nil)
        hub.show(status.stringValue)
    }

    func updateSessionChrome() {
        guard let hub else { return }
        if active == nil && retry == nil {
            sessionBar.isHidden = true
            if currentHost != nil { showHub() }
            return
        }
        guard let renderer, let host = currentHost else {
            sessionBar.isHidden = true
            sessionBar.reset()
            hub.waiting(status.stringValue)
            return
        }
        guard !sessionBar.started else { return }
        hub.connected(host)
        sessionBar.start(self, host: host, canvas: renderer.canvas)
        hub.revealDesktop(animated: !fullScreen)
    }

    func confirmEnd(_ host: HostProfile) {
        screen.reset()
        let alert = NSAlert()
        alert.messageText = "End the \(host.desktopEnvironment.title) session on \(host.sshTarget)?"
        alert.informativeText = "This closes all Linux apps and discards unsaved work. Disconnect keeps apps running."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "End Session").hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        if active != nil || retry != nil { toggle() }
        hub?.endSession(host)
    }

    @objc func captureFromBar() { screen.toggleCapture() }
    @objc func fullFromBar() { window.toggleFullScreen(nil) }
    @objc func muteFromBar() {
        if let item = sessionBar.muteItem {
            toggleMute(item)
        }
    }
    @objc func overlayFromBar() {
        if let item = sessionBar.overlayItem {
            toggleHUD(item)
        }
    }
}
