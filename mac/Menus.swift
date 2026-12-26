import AppKit
import SwiftUI

@MainActor extension Viewer: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(refreshDesktop), #selector(captureFromBar):
            return renderer != nil
        case #selector(toggleMute(_:)), #selector(toggleAV1(_:)), #selector(toggleQUIC(_:)),
             #selector(selectResolution(_:)), #selector(selectBitrate(_:)),
             #selector(toggleAuto), #selector(resetAuto), #selector(testLink):
            // The first frame attaches the writer. Until then these changes
            // would only update checkmarks, leaving the stream out of sync.
            return autoTune.sheet == nil && retry == nil && (active == nil || renderer != nil)
        default:
            return true
        }
    }

    @discardableResult private func add(_ menu: NSMenu, _ title: String, _ action: Selector?, _ key: String = "",
                                        _ mask: NSEvent.ModifierFlags = .command, target: AnyObject? = nil,
                                        on: Bool = false) -> NSMenuItem {
        let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = mask
        item.target = target
        item.state = on ? .on : .off
        return item
    }

    func installMenus() {
        let bar = NSMenu(), held: NSEvent.ModifierFlags = [.control, .option]
        func menu(_ title: String) -> NSMenu {
            let item = bar.addItem(withTitle: title, action: nil, keyEquivalent: "")
            let menu = NSMenu(title: title)
            item.submenu = menu
            return menu
        }
        if interactive {
            // Register before RemoteScreen forwards Command shortcuts to the desktop.
            hubShortcut = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.window?.isKeyWindow == true, self.renderer != nil,
                      event.charactersIgnoringModifiers == "0",
                      event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command else { return event }
                self.showHub()
                return nil
            }
        }

        let app = menu("DankRelay"), updates = UpdateManager.shared
        add(app, "About DankRelay", #selector(NSApplication.orderFrontStandardAboutPanel(_:)))
        add(app, "Check for Updates…", #selector(UpdateManager.checkNow), target: updates)
        add(app, "Check Automatically", #selector(UpdateManager.toggleAutomatic(_:)), target: updates, on: updates.automatic)
        app.addItem(.separator())
        add(app, "Hide DankRelay", #selector(NSApplication.hide(_:)), "h")
        add(app, "Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option])
        app.addItem(.separator())
        add(app, "Quit DankRelay", #selector(NSApplication.terminate(_:)), "q")

        let file = menu("File")
        add(file, "Add Machine…", #selector(addMachine), "n", target: self)
        let setup = add(file, "Set Up Linux Host…", #selector(setupHost), target: self)
        file.addItem(.separator())
        add(file, "Close Window", #selector(NSWindow.performClose(_:)), "w")
        let end = add(file, "End Linux Session…", #selector(endSession), target: self)
        let disconnect = add(file, "Disconnect", #selector(closeSession), target: self)

        // Text fields need these; the desktop forwards the same keys to the host.
        let edit = menu("Edit")
        add(edit, "Undo", Selector(("undo:")), "z")
        add(edit, "Redo", Selector(("redo:")), "z", [.command, .shift])
        edit.addItem(.separator())
        add(edit, "Cut", #selector(NSText.cut(_:)), "x")
        add(edit, "Copy", #selector(NSText.copy(_:)), "c")
        add(edit, "Paste", #selector(NSText.paste(_:)), "v")
        add(edit, "Select All", #selector(NSText.selectAll(_:)), "a")

        let view = menu("View")
        add(view, "Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", held)
        add(view, "Low-Latency Full Screen", #selector(toggleFast(_:)), target: self, on: fastFullScreen)
        if plasma || interactive {
            overlayItem = add(view, "Show Performance Overlay", #selector(toggleHUD(_:)), "h", held, target: self, on: showHUD)
            sessionUI.showHUD = showHUD
        }
        let refresh = add(view, "Refresh Picture", #selector(refreshDesktop), "r", held, target: self)

        let desk = menu("Desktop")
        if useAudio || interactive { muteItem = add(desk, "Mute Desktop Audio", #selector(toggleMute(_:)), target: self) }
        screen.installShortcuts()
        screen.notice = { [weak self] text in self?.status.stringValue = text }
        // RemoteScreen handles this key itself while the desktop has focus.
        add(desk, "Capture Mouse", #selector(captureFromBar), "g", held, target: self)
        let swap = add(desk, "Swap Command and Control", #selector(swapKeys(_:)), target: self, on: screen.swap)
        add(desk, "Natural Scrolling", #selector(toggleNaturalScroll(_:)), target: self, on: screen.naturalScroll)
        desk.addItem(.separator())
        let av1 = add(desk, "Use AV1 Video", #selector(toggleAV1(_:)), target: self, on: preferAV1)
        let quic = add(desk, "Use QUIC Transport", #selector(toggleQUIC(_:)), target: self, on: preferQUIC)
        let linuxSettings = installAutoMenu(desk, av1, quic)
        let sizes = NSMenu(title: "Resolution")
        for (title, mode) in [("Match Display", ResolutionMode.auto), ("Match Display, HiDPI", .hidpi),
                              ("3440 × 1440", .uwqhd), ("2560 × 1440", .qhd), ("1920 × 1080", .fhd)] {
            let item = add(sizes, title, #selector(selectResolution(_:)), target: self, on: mode == resolutionMode)
            item.representedObject = mode.rawValue
            resolutionItems.append(item)
        }
        add(desk, "Resolution", nil).submenu = sizes
        let rates = NSMenu(title: "Maximum Bitrate")
        for mbps in [15, 30, 60, 100] {
            let item = add(rates, "\(mbps) Mb/s", #selector(selectBitrate(_:)), target: self, on: mbps == maxBitrateMbps)
            item.tag = mbps
            bitrateItems.append(item)
        }
        add(desk, "Maximum Bitrate", nil).submenu = rates

        let windows = menu("Window")
        add(windows, "Minimize", #selector(NSWindow.performMiniaturize(_:)), "m")
        add(windows, "Zoom", #selector(NSWindow.performZoom(_:)))
        if interactive {
            windows.addItem(.separator())
            add(windows, "Machines", #selector(showHub), "0", target: self)
        }
        NSApp.windowsMenu = windows

        let help = menu("Help")
        add(help, "Keyboard Shortcuts", #selector(showShortcuts), target: self)
        installDiagnosticsMenu(help)
        NSApp.helpMenu = help
        NSApp.mainMenu = bar

        updateSessionMenus = { [weak self] in
            guard let self else { return }
            let host = self.currentHost
            let windows = host?.isWindows == true
            setup.isHidden = windows
            end.isHidden = host?.linuxDesktop == nil
            disconnect.isHidden = !windows
            refresh.isHidden = host?.bridge == .icewm
            self.muteItem?.isHidden = host?.bridge == .icewm
            swap.isHidden = host?.bridge == .icewm
            swap.state = self.screen.swap ? .on : .off
            for item in linuxSettings { item.isHidden = windows }
            let settings = self.overrides
            self.autoTune.modeItem?.state = (host?.autoMode ?? self.autoTune.settings.autoMode) ? .on : .off
            av1.state = !windows && (settings?.preferAV1 ?? self.preferAV1) ? .on : .off
            quic.state = (settings?.preferQUIC ?? self.preferQUIC) ? .on : .off
            for item in self.bitrateItems {
                item.state = item.tag == (settings?.maxBitrateMbps ?? self.maxBitrateMbps) ? .on : .off
            }
            for item in self.resolutionItems {
                item.state = (item.representedObject as? String) == (settings?.resolutionMode ?? self.resolutionMode.rawValue) ? .on : .off
            }
        }
        updateSessionMenus?()
    }

    @objc func addMachine() {
        showHub()
        if let hub, hub.editing == nil { hub.editing = hub.blank() }
    }

    @objc func showShortcuts() {
        let parent = front
        guard parent.attachedSheet == nil else { return }
        parent.beginSheet(shortcutsPanel())
    }

    func shortcutsPanel() -> NSWindow {
        let panel = NSWindow()
        let guide = ShortcutGuide(host: currentHost, swap: screen.swap,
                                  showWindows: currentHost?.isWindows ?? (hub?.hosts.contains(where: \.isWindows) == true)) {
            [weak panel] in
            if let panel { panel.sheetParent?.endSheet(panel) }
        }
        let controller = NSHostingController(rootView: guide)
        panel.contentViewController = controller
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.setContentSize(controller.view.fittingSize)
        return panel
    }
}

struct ShortcutGuide: View {
    let host: HostProfile?
    let swap: Bool
    let showWindows: Bool
    let close: () -> Void

    private func row(_ keys: String, _ action: String) -> some View {
        HStack {
            Text(action)
            Spacer()
            Text(keys).fontWeight(.medium).foregroundStyle(.secondary)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Keyboard Shortcuts").font(.system(size: 17, weight: .semibold))
                if let host {
                    HStack(spacing: 4) {
                        Text(host.displayName).lineLimit(1).truncationMode(.middle)
                        Text("· \(host.desktopTitle)").fixedSize()
                    }
                    .foregroundStyle(.secondary)
                }
            }
            if showWindows {
                VStack(alignment: .leading, spacing: 7) {
                    Text("Windows sign-in").fontWeight(.semibold)
                    Text("To sign in or unlock Windows, press Option+Control+Delete on your Mac to send Ctrl+Alt+Delete.")
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                .background(Palette.sky.opacity(0.13), in: RoundedRectangle(cornerRadius: 12))
            }
            VStack(spacing: 9) {
                row("⌘0", "Show machines")
                row("⌃⌥F", "Full screen")
                row("⌃⌥G", "Capture or release the mouse")
                row("⌃⌥H", "Performance overlay")
                if host?.bridge != .icewm { row("⌃⌥R", "Refresh the picture") }
                row("⌃⌥D", "Diagnostics")
                if let host, host.bridge == .plasma {
                    Divider()
                    row(swap ? "⌘C  /  ⌘V" : "⌃C  /  ⌃V", "Copy and paste text with \(host.isWindows ? "Windows" : "Linux")")
                }
            }
            if host?.linuxDesktop != nil {
                Text("Paired game controllers are forwarded automatically when the host supports them.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Done", action: close).keyboardShortcut(.defaultAction).controlSize(.large)
            }
        }
        .padding(24).frame(width: 400)
        .preferredColorScheme(.dark)
        .onExitCommand(perform: close)
    }
}
