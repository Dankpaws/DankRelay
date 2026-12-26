import AppKit
import CryptoKit
import Darwin

struct Release: Decodable {
    struct Asset: Decodable {
        let name: String
        let browser_download_url: URL
        let digest: String?
    }
    let tag_name: String
    let body: String?
    let tarball_url: URL
    let assets: [Asset]
    var version: String { tag_name.hasPrefix("v") ? String(tag_name.dropFirst()) : tag_name }

    func newer(than installed: String) -> Bool {
        func parts(_ value: String) -> [String] {
            let core = String(value.prefix { $0 != "+" })
            return core.split(separator: "-", maxSplits: 1).map(String.init)
        }
        let a = parts(version), b = parts(installed)
        guard let x = a.first, let y = b.first else { return false }
        if x != y { return x.compare(y, options: .numeric) == .orderedDescending }
        if a.count != b.count { return a.count == 1 }
        guard a.count == 2 else { return false }
        let left = a[1].split(separator: "."), right = b[1].split(separator: ".")
        for (l, r) in zip(left, right) where l != r {
            if let i = Int(l), let j = Int(r) { return i > j }
            if Int(l) != nil || Int(r) != nil { return Int(l) == nil }
            return l > r
        }
        return left.count > right.count
    }

    var macAsset: Asset? {
        // The viewer is shared by Windows, Plasma and IceWM. Never select a
        // host package or an older desktop-specific viewer for a Mac update.
        if let app = assets.first(where: { $0.name.lowercased() == "dankrelay-macos-arm64.zip" }) {
            return app
        }
        let candidates = assets.filter {
            let n = $0.name.lowercased()
            let words = n.split { !$0.isLetter && !$0.isNumber }
            return (n.hasSuffix(".zip") || n.hasSuffix(".tar.gz")) &&
                (["mac", "darwin", "osx", ".app"].contains(where: n.contains) || n == "dankrelay.zip") &&
                !["linux", "windows", "win32", "win64", "src", "source", "plasma", "icewm",
                  "desktop", "host", "x86", "intel"].contains(where: n.contains) &&
                !words.contains("win")
        }
        return candidates.first
    }
}

// All network and subprocess work runs on a background queue.
private final class Download {
    private var result: Result<Data, Error> = .failure(Failure("Download failed"))
    func read(_ url: URL) throws -> Data {
        guard url.scheme == "https" else { throw Failure("Updates require HTTPS") }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("DankRelay-updater", forHTTPHeaderField: "User-Agent")
        let done = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: request) { data, response, error in
            defer { done.signal() }
            if let error = error {
                self.result = .failure(error)
            } else if let http = response as? HTTPURLResponse, http.statusCode == 200,
                      http.url?.scheme == "https", let data = data {
                self.result = .success(data)
            } else {
                self.result = .failure(Failure("Could not download \(url.lastPathComponent)"))
            }
        }.resume()
        done.wait()
        return try result.get()
    }
}

final class UpdateManager: NSObject {
    static let shared = UpdateManager()
    private let defaults = UserDefaults.standard
    private let interval: TimeInterval = 43200
    private var timer: Timer?
    private var busy = false
    private let repo = ProcessInfo.processInfo.environment["DR_UPDATE_REPO"] ?? "Dankpaws/DankRelay"
    private let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
    var host: () -> HostProfile? = { nil }
    var automatic: Bool { defaults.object(forKey: "AutoCheckUpdates") as? Bool ?? true }

    func startSchedule() {
        timer?.invalidate()
        guard automatic else { return }
        let elapsed = Date().timeIntervalSince1970 - defaults.double(forKey: "LastUpdateCheck")
        let due = elapsed >= interval || elapsed < 0
        let next = Date(timeIntervalSinceNow: due ? interval : interval - elapsed)
        let scheduled = Timer(fire: next, interval: interval, repeats: true) { [weak self] _ in
            self?.check(manual: false)
        }
        timer = scheduled
        RunLoop.main.add(scheduled, forMode: .common)
        if due { check(manual: false) }
    }

    @objc func toggleAutomatic(_ item: NSMenuItem) {
        defaults.set(!automatic, forKey: "AutoCheckUpdates")
        item.state = automatic ? .on : .off
        startSchedule()
    }

    @objc func checkNow() { check(manual: true) }

    private func check(manual: Bool) {
        guard !busy, manual || automatic else { return }
        busy = true
        // Capture one target for both the version check and any subsequent update.
        let profile = host()
        let remote = profile?.sshTarget ?? ""
        DispatchQueue.global(qos: .utility).async {
            let installed: String? = profile?.linuxDesktop.flatMap { desktop in
                let path = ".local/share/dankrelay/\(desktop.installName)1"
                let query = "cd \(path) && { cat VERSION 2>/dev/null || { test -f desktop.py && echo legacy; }; }"
                return (try? self.ssh(remote, query))?.split(separator: "\n").last.map(String.init)
            }
            do {
                guard self.repo.range(of: #"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$"#, options: .regularExpression) != nil,
                      let url = URL(string: "https://api.github.com/repos/\(self.repo)/releases/latest")
                else { throw Failure("Invalid DR_UPDATE_REPO") }
                let release = try JSONDecoder().decode(Release.self, from: Download().read(url))
                guard release.version.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+([-+][A-Za-z0-9.+-]+)?$"#,
                                            options: .regularExpression) != nil else { throw Failure("Invalid release tag") }
                DispatchQueue.main.async {
                    self.defaults.set(Date().timeIntervalSince1970, forKey: "LastUpdateCheck")
                    self.startSchedule()
                    let sameHost = self.host()?.id == profile?.id
                    self.present(release, sameHost ? profile : nil, sameHost ? installed : nil, manual)
                }
            } catch {
                DispatchQueue.main.async {
                    self.busy = false
                    if self.host()?.id == profile?.id, let version = installed, version != self.current,
                       manual || (self.automatic && self.defaults.string(forKey: "SkippedUpdateVersion") == nil) {
                        let alert = NSAlert()
                        alert.messageText = "DankRelay versions differ"
                        alert.informativeText = "Mac · \(self.current)\n\(remote) · \(version)\nCould not check releases. \(error.localizedDescription)"
                        alert.runModal()
                    } else if manual { NSAlert(error: error).runModal() }
                }
            }
        }
    }

    private func present(_ release: Release, _ profile: HostProfile?, _ installed: String?, _ manual: Bool) {
        defer { busy = false }
        let mac = release.newer(than: current)
        let linux = installed.map { $0 == "legacy" || release.newer(than: $0) } ?? false
        let skew = installed.map { $0 != current } ?? false
        guard manual || (automatic && (mac || linux || skew) &&
            defaults.string(forKey: "SkippedUpdateVersion") != release.version) else { return }

        let alert = NSAlert()
        alert.messageText = mac || linux ? "DankRelay \(release.version) is available" :
            (skew ? "DankRelay versions differ" : (installed == nil ? "DankRelay for Mac is up to date" : "DankRelay is up to date"))
        var lines = ["Mac · \(current)", "Latest release · \(release.version)"]
        if let profile {
            lines.append(profile.isWindows ? "Windows host updates are managed on \(profile.displayName)."
                         : "\(profile.displayName) · \(profile.desktopTitle) · \(installed ?? "unavailable")")
        }
        alert.informativeText = lines.joined(separator: "\n")
        if let notes = release.body, !notes.isEmpty {
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 370, height: 135))
            scroll.hasVerticalScroller = true
            let text = NSTextView(frame: scroll.contentView.bounds)
            text.isEditable = false
            text.isVerticallyResizable = true
            text.autoresizingMask = [.width]
            text.string = notes
            scroll.documentView = text
            alert.accessoryView = scroll
        }
        enum Choice { case both, host, mac, skip, later }
        var choices = [Choice]()
        func add(_ title: String, _ choice: Choice) {
            alert.addButton(withTitle: title)
            choices.append(choice)
        }
        if mac && linux { add("Update Mac & Remote Host", .both) }
        if linux { add("Update Remote Host Only", .host) }
        if mac { add("Update Mac Only", .mac) }
        if mac || linux || skew { add("Skip This Version", .skip) }
        add(choices.isEmpty ? "OK" : "Later", .later)
        alert.buttons.last?.keyEquivalent = "\u{1b}"
        let index = alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        guard choices.indices.contains(index) else { return }
        let choice = choices[index]
        switch choice {
        case .skip: defaults.set(release.version, forKey: "SkippedUpdateVersion")
        case .later: break
        default: update(release, mac: choice != .host, host: choice == .mac ? nil : profile)
        }
    }

    @discardableResult
    private func run(_ executable: String, _ arguments: [String], input: URL? = nil,
                     progress: ((String) -> Void)? = nil) throws -> String {
        let task = Process(), pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = arguments
        task.standardOutput = pipe
        task.standardError = pipe
        task.standardInput = try input.map { try FileHandle(forReadingFrom: $0) } ?? FileHandle.nullDevice
        try task.run()
        var output = ""
        while true {
            let data = pipe.fileHandleForReading.availableData
            if data.isEmpty { break }
            let chunk = String(decoding: data, as: UTF8.self)
            output = String((output + chunk).suffix(2048))
            if let line = chunk.split(separator: "\n").last { progress?(String(line.prefix(100))) }
        }
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { throw Failure("\(executable) failed\n\(output)") }
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func ssh(_ host: String, _ command: String, input: URL? = nil,
                     progress: ((String) -> Void)? = nil) throws -> String {
        guard !host.hasPrefix("-") else { throw Failure("Invalid SSH host") }
        return try run("/usr/bin/ssh", ["-T", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
            "-o", "ConnectTimeout=6", "-o", "ServerAliveInterval=10", "-o", "ServerAliveCountMax=3",
            host, command], input: input, progress: progress)
    }

    private func update(_ release: Release, mac: Bool, host: HostProfile?) {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 86),
                            styleMask: [.titled], backing: .buffered, defer: false)
        panel.title = "Updating DankRelay to \(release.version)"
        let label = NSTextField(labelWithString: "Preparing update…")
        label.frame = NSRect(x: 20, y: 44, width: 380, height: 22)
        label.lineBreakMode = .byTruncatingTail
        let bar = NSProgressIndicator(frame: NSRect(x: 20, y: 16, width: 380, height: 18))
        bar.isIndeterminate = true
        bar.startAnimation(nil)
        panel.contentView?.addSubview(label)
        panel.contentView?.addSubview(bar)
        panel.center()
        let progress: (String) -> Void = { message in
            DispatchQueue.main.async { label.stringValue = message }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let work = Bundle.main.bundleURL.deletingLastPathComponent()
                .appendingPathComponent(".dankrelay-\(UUID().uuidString)")
            do {
                let staged: URL? = mac ? (try self.stage(release, work, progress)) : nil
                if let host, let de = host.linuxDesktop?.installName {
                    let remote = host.sshTarget
                    progress("Updating \(remote)…")
                    guard let script = Bundle.main.url(forResource: "updater", withExtension: "py")
                    else { throw Failure("Missing bundled host updater") }
                    let path = ".local/share/dankrelay/\(de)1/updater.py"
                    let args = "apply --de \(de) --target-version \(release.version) --restart-if-idle"
                    let command = "export DR_UPDATE_REPO=\(self.repo); " +
                        "if test -f \(path); then python3 \(path) \(args); else python3 - \(args); fi"
                    _ = try self.ssh(remote, command, input: script, progress: progress)
                }
                if let app = staged { try self.relaunch(app, work) }
                DispatchQueue.main.async {
                    NSApp.stopModal()
                    panel.orderOut(nil)
                    if mac {
                        NSApp.terminate(nil)
                    } else {
                        let alert = NSAlert()
                        alert.messageText = "Remote host updated"
                        alert.informativeText = "Running desktops are preserved. The new version takes effect with the next desktop session."
                        alert.runModal()
                    }
                }
            } catch {
                if mac { try? FileManager.default.removeItem(at: work) }
                DispatchQueue.main.async {
                    NSApp.stopModal()
                    panel.orderOut(nil)
                    NSAlert(error: error).runModal()
                }
            }
        }
        NSApp.runModal(for: panel)
    }

    private func stage(_ release: Release, _ work: URL, _ progress: (String) -> Void,
                       fromSource: Bool = false) throws -> URL {
        let files = FileManager.default
        let contents = work.appendingPathComponent("contents")
        try files.createDirectory(at: contents, withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        let asset = fromSource ? nil : release.macAsset
        progress(asset == nil ? "Downloading source…" : "Downloading Mac app…")
        let data = try Download().read(asset?.browser_download_url ?? release.tarball_url)
        if let asset = asset {
            progress("Verifying download…")
            let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            if let digest = asset.digest, digest.lowercased() != "sha256:" + actual {
                throw Failure("Mac download failed SHA-256 verification")
            }
            let sidecar = release.assets.first {
                [asset.name + ".sha256", asset.name + ".sha256.txt"].contains($0.name)
            }
            let manifest = release.assets.first { ["sha256sums", "sha256sums.txt", "checksums.txt", "sha256.txt"].contains($0.name.lowercased()) }
            if let checksum = sidecar ?? manifest {
                let sums = String(decoding: try Download().read(checksum.browser_download_url), as: UTF8.self)
                let lines = sums.split(separator: "\n").map { $0.split(maxSplits: 1, whereSeparator: { $0.isWhitespace }) }
                let match = lines.first { fields in
                    sidecar != nil || (fields.count == 2 && fields[1].trimmingCharacters(in: CharacterSet(charactersIn: " *")) == asset.name)
                }
                guard match?.first?.lowercased() == actual else { throw Failure("Mac checksum mismatch") }
            }
        }
        let archive = work.appendingPathComponent("download")
        try data.write(to: archive)
        // macOS bsdtar supports both zip and tar.gz and rejects escaping paths.
        try run("/usr/bin/tar", ["-xf", archive.path, "-C", contents.path])
        let name = "DankRelay.app"
        let roots = try files.contentsOfDirectory(at: contents, includingPropertiesForKeys: nil,
                                                   options: [.skipsHiddenFiles])
        let app: URL
        if asset == nil {
            progress("Building DankRelay with Xcode tools…")
            guard let root = roots.first(where: { files.fileExists(atPath: $0.appendingPathComponent("mac/build.sh").path) })
            else { throw Failure("Missing Mac build script") }
            let mac = root.appendingPathComponent("mac")
            try run("/bin/sh", [mac.appendingPathComponent("build.sh").path])
            app = mac.appendingPathComponent(name)
        } else {
            let candidates = ([contents] + roots).map { $0.appendingPathComponent(name) }
            guard let bundle = candidates.first(where: { files.fileExists(atPath: $0.path) })
            else {
                // A generic archive may not contain the Mac viewer.
                return try stage(release, work.appendingPathComponent("source"), progress, fromSource: true)
            }
            app = bundle
        }
        guard app.resolvingSymlinksInPath().path.hasPrefix(contents.resolvingSymlinksInPath().path + "/"),
              let bundle = Bundle(url: app), bundle.bundleIdentifier == Bundle.main.bundleIdentifier,
              bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String == release.version,
              files.isExecutableFile(atPath: app.appendingPathComponent("Contents/MacOS/DankRelay").path)
        else { throw Failure("Unexpected app identity or version") }
        try run("/usr/bin/codesign", ["--verify", "--strict", "--deep", app.path])
        return app
    }

    // Executed by the old binary after the viewer exits. Both bundles are on
    // the same volume, so there is never a missing app at the launch path.
    static func swapBundle(at path: String) -> Never {
        let current = Bundle.main.bundleURL.path
        guard current.hasSuffix(".app"), path.hasSuffix(".app"),
              let other = Bundle(path: path), other.bundleIdentifier == Bundle.main.bundleIdentifier,
              renamex_np(current, path, UInt32(RENAME_SWAP)) == 0 else { exit(1) }
        exit(0)
    }

    private func relaunch(_ app: URL, _ work: URL) throws {
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        let script = """
        (
          trap '' HUP
          while kill -0 "$1" 2>/dev/null; do sleep 0.2; done
          if "$2/Contents/MacOS/DankRelay" --swap-update "$3"; then
            if /usr/bin/open "$2"; then
              /bin/rm -rf "$4"
              exit 0
            fi
            "$3/Contents/MacOS/DankRelay" --swap-update "$2" || exit 1
          fi
          /usr/bin/open "$2"
          /usr/bin/osascript -e 'display alert "DankRelay could not install the update."'
        ) &
        """
        helper.arguments = ["-c", script, "dankrelay-update", String(getpid()),
                            Bundle.main.bundleURL.path, app.path, work.path]
        helper.standardInput = FileHandle.nullDevice
        helper.standardOutput = FileHandle.nullDevice
        helper.standardError = FileHandle.nullDevice
        try helper.run()
        helper.waitUntilExit()
        guard helper.terminationStatus == 0 else { throw Failure("Unable to launch update helper") }
    }
}
