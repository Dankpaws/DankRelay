import AppKit
import SwiftUI

@MainActor private final class TestWindow: NSWindow {
    var key = false
    var raised = 0
    override var isKeyWindow: Bool { key }
    override func makeKeyAndOrderFront(_ sender: Any?) { raised += 1 }
}

private func checkUpdateAssets() {
    let base = URL(string: "https://example.invalid/")!
    func release(_ names: [String]) -> Release {
        let assets = names.map { Release.Asset(name: $0, browser_download_url: base, digest: nil) }
        return Release(tag_name: "v1.1.0", body: nil, tarball_url: base, assets: assets)
    }
    let others = ["DankRelay-Windows-x64.zip", "DankRelay-win-x64.zip", "DankRelay-linux.zip",
                  "DankRelay-source.zip", "DankRelay-source.tar.gz", "DankRelay-Mac-Plasma.zip",
                  "DankRelay-Mac-IceWM.zip", "DankRelay-macOS-x86_64.zip", "SHA256SUMS"]
    let mac = "DankRelay-macOS-arm64.zip"
    precondition(release(others).macAsset == nil)
    let both = release(others + ["DankRelay-darwin-arm64.zip", mac])
    precondition(both.macAsset?.name == mac)
    precondition(release(["DankRelay-darwin-arm64.zip"]).macAsset?.name == "DankRelay-darwin-arm64.zip")
    precondition(both.newer(than: "1.0.0") && !both.newer(than: "1.1.0"))
}

private func checkSSHFallback() throws {
    let sample = String(repeating: "✦ sample ", count: 256)
    let clip = Data(sample.utf8).base64EncodedString()
    for (tryQUIC, prefix) in [(false, ""), (true, "quic-fallback\n"), (true, "")] {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/printf")
        task.arguments = ["%s", prefix + "clip \(clip)\ndetached\n"]
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = Pipe()
        task.standardError = Pipe()
        let canvas = try Canvas()
        var received = [String]()
        canvas.onClipboard = { received.append($0) }
        do {
            try run(task, canvas, tryQuic: tryQUIC) { preconditionFailure("Unexpected video frame") }
            preconditionFailure("Expected detach")
        } catch is Detached {}
        precondition(canvas.transport == "SSH" && received == [sample])
    }
    print("Passed direct SSH, explicit fallback and first-record handling on older bridges.")
}

@MainActor private func checkStreamCallbacks() throws {
    let clock = PresentationClock()
    clock.displayed(1, at: 0)
    precondition(clock.delay == nil)
    clock.displayed(1, at: 1.02)
    clock.displayed(2, at: 2.04)
    precondition(abs(clock.delay! - 0.022) < 1e-9)
    clock.displayed(3, at: 3.5)
    precondition(clock.delay == 0.5)

    let log = StderrRingBuffer(limit: 12)
    let task = Process(), pipe = Pipe()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/printf")
    task.arguments = ["%s", String(repeating: "x", count: 32_768) + "last message"]
    task.standardOutput = pipe
    try task.run()
    log.drain(pipe)
    task.waitUntilExit()
    log.recordExit(task)
    precondition(log.snapshot(afterExit: true) == "last message" && log.exitCode == 0)

    var delivered = [FrameUpdate]()
    let presenter = FramePresenter { delivered.append($0) }
    var value = FrameUpdate(try Canvas())
    value.bytes = 4
    value.video = 1
    value.patches = 2
    let sample = value
    // Keep the main queue busy until all writers have submitted their frames.
    DispatchQueue.concurrentPerform(iterations: 2_000) { _ in try! presenter.submit(sample) }
    let end = Date().addingTimeInterval(2)
    while delivered.isEmpty && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    precondition(delivered.count == 1 && delivered[0].bytes == 8_000)
    precondition(delivered[0].video == 2_000 && delivered[0].patches == 4_000)
    try presenter.submit(sample)
    presenter.cancel()
    do { try presenter.submit(sample); preconditionFailure("Accepted frame after cancellation") } catch is Failure {}
    RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    precondition(delivered.count == 1)
    print("Passed audio timing, bounded diagnostics, concurrent frame delivery and cancellation.")
}

@MainActor private func checkHubTransitions(_ viewer: Viewer, _ store: HostStore,
                                            windows: HostProfile, linux: HostProfile) throws {
    var replies = [UUID: (HostProbeState) -> Void]()
    let hub = HubModel(environment: .plasma, store: store) { host, reply in replies[host.id] = reply }
    let window = TestWindow(), machines = TestWindow()
    window.isReleasedWhenClosed = false
    machines.isReleasedWhenClosed = false
    window.delegate = viewer
    viewer.window = window
    viewer.hubWindow = machines
    viewer.coverView = NSView()
    viewer.hub = hub
    hub.dismissInactiveDesktop = { [weak viewer] id in viewer?.dismissInactiveDesktop(for: id) }
    machines.key = true
    precondition(viewer.front === machines)
    viewer.selectHost(linux)
    viewer.active = Process()
    viewer.linkChanged(.connecting)
    precondition(!viewer.validateMenuItem(viewer.muteItem!) && !viewer.validateMenuItem(viewer.autoTune.transportItem!))
    viewer.open(windows)
    precondition(window.raised == 0 && hub.notice.contains(linux.displayName))
    viewer.open(linux)
    precondition(window.raised == 1)
    hub.edit(linux)
    hub.delete(linux)
    precondition(hub.editing == nil && !hub.isNew(linux))
    viewer.active = nil
    viewer.handleFailure(.init("auth", "Test error", "Test"))
    viewer.autoTune.sheet = LinkProbeWindowController()
    hub.edit(linux)
    precondition(viewer.currentHost == nil && viewer.autoTune.sheet == nil)
    precondition(hub.editing?.id == linux.id && viewer.lastIssue == nil)
    let oldReply = replies[linux.id]
    var changed = linux
    changed.sshTarget = "edited"
    changed.system = .windows
    try hub.save(changed)
    hub.editing = nil
    oldReply?(.online(sessionRunning: true))
    precondition(hub.state(changed).title == "Checking…")
    replies[linux.id]?(.serviceUnavailable)
    precondition(hub.state(changed).title == "Check host service")
    let newHost = hub.host(for: "edited")
    precondition(newHost.isWindows && newHost.id == linux.id)
    // A second unopened NSWindow won't emit a second close notification.
    // Use a new hidden window so no desktop is ever ordered onto the screen.
    viewer.window = TestWindow()
    viewer.window.isReleasedWhenClosed = false
    viewer.window.delegate = viewer
    viewer.selectHost(newHost)
    viewer.linkChanged(nil)
    viewer.cover(.ended("Test ended"))
    hub.delete(newHost)
    precondition(viewer.currentHost == nil && hub.isNew(newHost))
    replies[linux.id]?(.online(sessionRunning: false))
    precondition(hub.states[linux.id] == nil)
    for n in 1...6 {
        try hub.save(HostProfile(displayName: "Lab \(n)", sshTarget: "lab-\(n)", desktopEnvironment: .icewm))
    }
    precondition(hub.canSearch && hub.matching(" wINdows ").map(\.id) == [windows.id])
    hub.delete(windows)
    precondition(!hub.canSearch && hub.matching("Windows").count == 6)
    print("Passed failed and ended sessions, switching, late probes, removal and search.")
}

// Compiled only by test_hub_config.py. No network, real desktops or general pasteboard.
@MainActor private func checkSignInKeys(_ screen: RemoteScreen, swap: Bool, delete: UInt16,
                                       option: UInt16, control: UInt16) throws {
    screen.swap = swap
    var sent = Data()
    let done = DispatchSemaphore(value: 0)
    screen.attachWriter { bytes in
        if bytes == Data("U\n".utf8) { done.signal() }
        else { sent.append(bytes) }
    }
    func event(_ type: NSEvent.EventType, _ code: UInt16, _ flags: NSEvent.ModifierFlags) throws {
        guard let key = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0,
                                         windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                                         isARepeat: false, keyCode: code) else { throw Failure("Missing key event") }
        switch type {
        case .flagsChanged: screen.flagsChanged(with: key)
        case .keyDown: screen.keyDown(with: key)
        default: screen.keyUp(with: key)
        }
    }
    try event(.flagsChanged, option, .option)
    try event(.flagsChanged, control, [.option, .control])
    try event(.keyDown, delete, [.option, .control])
    try event(.keyUp, delete, [.option, .control])
    try event(.flagsChanged, control, .option)
    try event(.flagsChanged, option, [])
    screen.attachWriter(nil)
    precondition(done.wait(timeout: .now() + 2) == .success)
    let ctrl = control == 59 ? (swap ? 125 : 29) : (swap ? 126 : 97)
    let alt = option == 58 ? 56 : 100, key = delete == 51 ? 14 : 111
    precondition(String(decoding: sent, as: UTF8.self) ==
                 "K\(alt) 1\nK\(ctrl) 1\nK\(key) 1\nK\(key) 0\nK\(ctrl) 0\nK\(alt) 0\n")
}

@MainActor func testConnectionUI() throws {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    checkUpdateAssets()
    try checkSSHFallback()
    try checkStreamCallbacks()
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    let store = HostStore(environment: .plasma, defaults: defaults, directory: dir)
    let windows = HostProfile(displayName: "Office PC", sshTarget: "office", desktopEnvironment: .plasma, platform: .windows)
    let linux = HostProfile(displayName: "Studio", sshTarget: "studio", desktopEnvironment: .plasma)
    let ice = HostProfile(displayName: "Lab", sshTarget: "lab", desktopEnvironment: .icewm)
    var draft = linux
    draft.autoMode = false
    var tuning = DraftTuning(draft, isNew: true)
    precondition(!tuning[.linux] && tuning[.windows])
    tuning[.linux] = true
    tuning[.windows] = false
    precondition(tuning[.linux] && !tuning[.windows])
    draft.system = .windows
    precondition(!DraftTuning(draft, isNew: false)[.windows])
    try store.save(windows)
    try store.save(linux)
    let hub = HubModel(environment: .plasma, store: store) { _, _ in preconditionFailure("Unexpected probe") }
    let viewer = Viewer()
    viewer.window = TestWindow()
    viewer.window.isReleasedWhenClosed = false
    viewer.hub = hub
    viewer.installMenus()
    func visible(_ title: String) -> Bool {
        app.mainMenu!.items.contains { menu in
            menu.submenu?.items.contains { !$0.isHidden && $0.title == title } == true
        }
    }
    precondition(hub.host(for: "office").isWindows)
    precondition(!visible("End Linux Session…") && !visible("Disconnect"))
    viewer.selectHost(windows)
    precondition(visible("Disconnect") && !visible("End Linux Session…") && !visible("Set Up Linux Host…"))
    precondition(!visible("Use AV1 Video") && !visible("Tune Automatically") && !visible("Run Connection Test…"))
    let panel = viewer.shortcutsPanel()
    let guide = panel.contentView!
    precondition(guide.frame.width >= guide.fittingSize.width && guide.frame.height >= guide.fittingSize.height)
    precondition(viewer.overrides?.resolutionMode == AutoProfile.fallback.resolutionMode)
    let args = session(false, host: windows.sshTarget, desktop: windows.bridge).arguments!
    precondition(args.contains(".local/share/dankrelay/plasma1/desktop.py") && args.contains("--audio"))
    for swap in [false, true] {
        for key: UInt16 in [51, 117] {
            for option: UInt16 in [58, 61] {
                for control: UInt16 in [59, 62] {
                    try checkSignInKeys(viewer.screen, swap: swap, delete: key, option: option, control: control)
                }
            }
        }
    }
    try viewer.screen.testShortcuts()
    let original = viewer.autoTune.settings.autoMode
    viewer.toggleQUIC(viewer.autoTune.transportItem!)
    precondition(viewer.autoTune.settings.autoMode == original)
    precondition(viewer.overrides?.preferQUIC == true && !hub.host(for: "office").autoMode)
    precondition(hub.host(for: "studio").autoMode && hub.host(for: "studio").preferQUIC == nil)
    for error in ["Host key verification failed", "Permission denied", "Connection refused", "WinError 10061",
                  "Windows host authentication failed", "desktop.py: No such file or directory",
                  "systemd --user", "NVENC", "quic-fallback", "Stream interrupted"] {
        let issue = ConnectionDiagnostic.classify(error, exitCode: 1, host: windows.sshTarget, profile: windows)
        let text = [issue.title, issue.explanation, issue.suggestedCommand ?? ""].joined(separator: " ").lowercased()
        for bad in ["linux", "plasma", "icewm", "ssh-copy-id", "loginctl", "install-desktop.sh"] {
            precondition(!text.contains(bad), text)
        }
    }
    viewer.selectHost(nil)
    viewer.selectHost(ice)
    precondition(visible("End Linux Session…") && !visible("Disconnect") && !visible("Refresh Picture"))
    precondition(!viewer.screen.desktopKeys)
    viewer.selectHost(linux)
    precondition(visible("Run Connection Test…") && visible("Use AV1 Video") && visible("Refresh Picture"))
    precondition(viewer.screen.desktopKeys)
    viewer.preferAV1 = true
    viewer.preferQUIC = true
    viewer.maxBitrateMbps = 60
    viewer.resolutionMode = .qhd
    viewer.applyProfile(.fallback)
    precondition(viewer.autoTune.modeItem?.state == .on && viewer.autoTune.codecItem?.state == .off)
    precondition(viewer.autoTune.transportItem?.state == .off && viewer.overrides?.maxBitrateMbps == 15)
    viewer.toggleAuto()
    precondition(viewer.autoTune.modeItem?.state == .off && !hub.host(for: "studio").autoMode)
    precondition(viewer.overrides?.resolutionMode == "1920x1080")
    viewer.toggleAV1(viewer.autoTune.codecItem!)
    viewer.toggleQUIC(viewer.autoTune.transportItem!)
    viewer.selectBitrate(viewer.bitrateItems.first { $0.tag == 30 }!)
    viewer.selectResolution(viewer.resolutionItems.first { $0.representedObject as? String == "3440x1440" }!)
    let reopened = HostStore(environment: .icewm, defaults: defaults, directory: dir)
    let profile = reopened.profiles.first { $0.id == linux.id }!
    precondition(profile.preferAV1 == true && profile.preferQUIC == true && !profile.autoMode)
    precondition(profile.resolutionMode == "3440x1440" && profile.maxBitrateMbps == 30)
    precondition(reopened.profiles.first { $0.id == windows.id }?.maxBitrateMbps == 15)
    viewer.selectHost(nil)
    var custom = windows
    custom.autoMode = false
    viewer.selectHost(custom)
    precondition(viewer.autoTune.applied == nil && viewer.preferAV1 && viewer.preferQUIC)
    precondition(viewer.maxBitrateMbps == 60 && viewer.resolutionMode == .qhd)
    precondition(viewer.bitrateItems.first { $0.state == .on }?.tag == 60)
    viewer.selectHost(profile)
    precondition(viewer.autoTune.modeItem?.state == .off && viewer.autoTune.codecItem?.state == .on)
    precondition(viewer.bitrateItems.first { $0.state == .on }?.tag == 30)
    viewer.resetAuto()
    precondition(hub.host(for: "studio").autoMode && viewer.autoTune.settings.autoMode == original)
    print("Passed per-machine stream changes, automatic settings, app defaults and update assets.")
    for desktop in [linux, ice] {
        let issue = ConnectionDiagnostic.classify("desktop.py: No such file or directory", exitCode: 2,
                                                  host: desktop.sshTarget, profile: desktop)
        precondition(issue.suggestedCommand == "bash ./install-desktop.sh" + (desktop.bridge == .plasma ? " --plasma" : ""))
    }
    viewer.selectHost(windows)
    precondition(visible("Disconnect") && !visible("End Linux Session…"))
    print("Passed mixed desktop menus, profile selection, diagnostics and Windows sign-in keys.")
    try checkHubTransitions(viewer, store, windows: windows, linux: linux)
}
