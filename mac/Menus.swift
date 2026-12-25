import AppKit

@MainActor extension Viewer {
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
            // Register before RemoteScreen forwards Command shortcuts to Linux.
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
        add(file, "Setup New Linux Host…", #selector(setupHost), target: self)
        file.addItem(.separator())
        add(file, "Close Window", #selector(NSWindow.performClose(_:)), "w")
        add(file, "End Linux Session…", #selector(endSession), target: self)

        // Text fields need these; the desktop forwards the same keys to Linux.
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
        if plasma { add(view, "Refresh Picture", #selector(refreshDesktop), "r", held, target: self) }

        let desk = menu("Desktop")
        if useAudio || interactive { muteItem = add(desk, "Mute Desktop Audio", #selector(toggleMute(_:)), target: self) }
        if plasma {
            screen.installShortcuts()
            screen.notice = { [weak self] text in self?.status.stringValue = text }
            // RemoteScreen handles this key itself while the desktop has focus.
            add(desk, "Capture Mouse", #selector(captureFromBar), "g", held, target: self)
            add(desk, "Swap Command and Control", #selector(swapKeys(_:)), target: self, on: screen.swap)
            add(desk, "Natural Scrolling", #selector(toggleNaturalScroll(_:)), target: self, on: screen.naturalScroll)
        }
        desk.addItem(.separator())
        let av1 = add(desk, "Use AV1 Video", #selector(toggleAV1(_:)), target: self, on: preferAV1)
        let quic = add(desk, "Use QUIC Transport", #selector(toggleQUIC(_:)), target: self, on: preferQUIC)
        installAutoMenu(desk, av1, quic)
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
    }

    @objc func addMachine() {
        showHub()
        if let hub, hub.editing == nil { hub.editing = hub.blank() }
    }
}
