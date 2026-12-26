import SwiftUI

enum LinkState { case connecting, live, reconnecting }

@MainActor final class HubModel: ObservableObject {
    private let store: HostStore
    private let environment: DesktopEnvironment
    private let probe: (HostProfile, @escaping (HostProbeState) -> Void) -> Void
    @Published private(set) var hosts = [HostProfile]()
    @Published private(set) var states = [UUID: HostProbeState]()
    @Published private(set) var glimpses = [UUID: Glimpse]()
    // The machine in the desktop window, if any.
    @Published var link: (id: UUID, state: LinkState)?
    @Published private(set) var notice = ""
    @Published var editing: HostProfile?
    var dismissInactiveDesktop: ((UUID) -> Void)?
    private var noticeEnd: DispatchWorkItem?
    private var checked = 0.0, generation = UUID()
    private var ending = Set<UUID>()

    init(environment: DesktopEnvironment, store: HostStore? = nil,
         probe: @escaping (HostProfile, @escaping (HostProbeState) -> Void) -> Void = HostSSH.probe) {
        self.environment = environment
        self.store = store ?? HostStore(environment: environment)
        self.probe = probe
        reload()
        for host in hosts { glimpses[host.id] = Glimpse(saved: host.id) }
        if let error = self.store.loadError { notice = "Saved machines could not be read. " + error.localizedDescription }
    }
    private func reload() {
        hosts = store.profiles.sorted {
            if $0.pinned != $1.pinned { return $0.pinned }
            return ($0.lastConnectedAt ?? .distantPast) > ($1.lastConnectedAt ?? .distantPast)
        }
    }

    func say(_ text: String, for seconds: Double = 6) {
        guard store.loadError == nil else { return }
        noticeEnd?.cancel()
        notice = text
        let work = DispatchWorkItem { [weak self] in self?.notice = "" }
        noticeEnd = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }
    private func newHost(_ address: String, desktop: DesktopEnvironment) -> HostProfile {
        HostProfile(displayName: address, sshTarget: address, desktopEnvironment: desktop,
                    autoMode: AutoTuneSettings().autoMode)
    }
    func blank() -> HostProfile { newHost("", desktop: environment) }
    func isNew(_ host: HostProfile) -> Bool { !store.profiles.contains { $0.id == host.id } }
    func state(_ host: HostProfile) -> HostProbeState { states[host.id] ?? .unknown }
    func linkState(_ host: HostProfile) -> LinkState? { link?.id == host.id ? link?.state : nil }
    func verb(_ host: HostProfile) -> String {
        if linkState(host) != nil { return "Show" }
        if !host.isWindows, case .online(true) = state(host) { return "Resume" }
        return "Connect"
    }
    func reachable(_ host: HostProfile) -> Bool {
        if linkState(host) == nil, case .offline = state(host) { return false }
        return true
    }

    var canSearch: Bool { hosts.count > 6 }
    func matching(_ query: String) -> [HostProfile] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canSearch, !text.isEmpty else { return hosts }
        return hosts.filter {
            $0.displayName.localizedCaseInsensitiveContains(text) || $0.sshTarget.localizedCaseInsensitiveContains(text)
                || $0.desktopTitle.localizedCaseInsensitiveContains(text)
        }
    }
    func edit(_ host: HostProfile) {
        guard linkState(host) == nil else { return }
        dismissInactiveDesktop?(host.id)
        editing = host
    }
    func save(_ host: HostProfile) throws {
        let old = store.profiles.first { $0.id == host.id }
        try store.save(host)
        reload()
        if old?.sshTarget != host.sshTarget || old?.linuxDesktop != host.linuxDesktop {
            if old != nil { forget(host) }
            states[host.id] = .checking
            refresh(force: true)
        }
    }
    private func attempt(_ work: () throws -> Void) {
        do { try work() } catch { say(error.localizedDescription, for: 12) }
    }
    func pin(_ host: HostProfile) {
        var host = host
        host.pinned.toggle()
        attempt { try save(host) }
    }
    func duplicate(_ host: HostProfile) {
        var copy = host
        copy.id = UUID()
        copy.displayName += " Copy"
        copy.lastConnectedAt = nil
        copy.pinned = false
        attempt { try save(copy) }
    }
    func delete(_ host: HostProfile) {
        guard linkState(host) == nil else { return }
        attempt {
            try store.delete(host)
            dismissInactiveDesktop?(host.id)
            forget(host)
            states[host.id] = nil
            reload()
        }
    }
    private func forget(_ host: HostProfile) {
        glimpses[host.id] = nil
        Glimpse.forget(host.id)
    }
    var newAliases: [String] {
        let saved = Set(store.profiles.map { $0.sshTarget.lowercased() })
        return SSHConfigDiscovery.discover().filter { !saved.contains($0.lowercased()) }
    }
    func add(alias: String) {
        editing = newHost(alias, desktop: environment)
    }
    // Prefer the saved machine when one matches an address from the command line.
    func host(for address: String) -> HostProfile {
        let matches = hosts.filter { $0.sshTarget == address }
        return matches.first { $0.linuxDesktop == environment } ?? matches.first
            ?? newHost(address, desktop: environment)
    }
    func upsertDeployedHost(address: String, environment: DesktopEnvironment) throws -> HostProfile {
        if let existing = store.profiles.first(where: { $0.sshTarget == address && $0.linuxDesktop == environment }) {
            return existing
        }
        let host = newHost(address, desktop: environment)
        try save(host)
        return host
    }

    // Called whenever the window comes forward, so there is no refresh button.
    func refresh(force: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now - checked > 15 else { return }
        checked = now
        generation = UUID()
        let current = generation
        for host in hosts {
            // Keep showing the last answer while asking again.
            if states[host.id] == nil { states[host.id] = .checking }
            probe(host) { [weak self] state in
                guard let self, current == self.generation, !self.isNew(host), self.linkState(host) != .live else { return }
                self.states[host.id] = state
            }
        }
    }
    func connected(_ host: HostProfile) {
        var host = hosts.first(where: { $0.id == host.id }) ?? host
        host.lastConnectedAt = Date()
        states[host.id] = .online(sessionRunning: !host.isWindows)
        UserDefaults.standard.set(host.sshTarget, forKey: "RemoteHost")
        // A machine opened with --host is not in the list.
        if !isNew(host) { attempt { try save(host) } }
    }
    func remember(_ picture: CGImage?, of host: HostProfile) {
        guard let picture, !isNew(host), let glimpse = Glimpse(picture) else { return }
        glimpses[host.id] = glimpse
        glimpse.save(host.id)
    }
    func endSession(_ host: HostProfile) {
        guard !host.isWindows, ending.insert(host.id).inserted else { return }
        say("Ending the session on \(host.displayName)…", for: 20)
        HostSSH.stop(host) { [weak self] ok in
            guard let self else { return }
            self.ending.remove(host.id)
            self.say(ok ? "Session ended" : "Could not confirm that the session ended")
            self.refresh(force: true)
        }
    }
}

struct HubActions {
    let connect: (HostProfile) -> Void
    let disconnect: () -> Void
    let end: (HostProfile) -> Void
    let setup: () -> Void
}

private struct MachineStatus: View {
    let host: HostProfile
    let state: HostProbeState
    let link: LinkState?
    var compact = false
    private var current: (String, Color, Bool) {
        switch link {
        case .live: return ("Connected", Palette.mint, false)
        case .connecting: return ("Connecting…", Palette.sky, false)
        case .reconnecting: return ("Reconnecting…", .orange, false)
        case nil:
            switch state {
            case .online(let running): return (running ? "Session running" : "Online", Palette.mint, true)
            case .serviceUnavailable: return (state.title, .orange, false)
            case .offline(let reason): return (reason, .white.opacity(0.35), true)
            case .checking, .unknown: return ("Checking…", .white.opacity(0.35), false)
            }
        }
    }
    var body: some View {
        TimelineView(.everyMinute) { now in
            HStack(spacing: 8) {
                Circle().fill(current.1).frame(width: 7, height: 7).shadow(color: current.1.opacity(0.9), radius: 4)
                Text(line(now.date)).lineLimit(1).contentTransition(.opacity)
            }
        }
        .font(.system(size: compact ? 12 : 13)).foregroundStyle(.white.opacity(0.68))
        .accessibilityElement(children: .combine)
    }
    private func line(_ now: Date) -> String {
        var parts = [current.0]
        if current.2, let last = host.lastConnectedAt {
            let formatter = RelativeDateTimeFormatter()
            formatter.dateTimeStyle = .named
            parts.append(now.timeIntervalSince(last) < 60 ? "used just now"
                         : "used " + formatter.localizedString(for: last, relativeTo: now))
        }
        if !compact && host.sshTarget != host.displayName { parts.append(host.sshTarget) }
        return parts.joined(separator: "  ·  ")
    }
}

private struct MachineMenu: View {
    @ObservedObject var model: HubModel
    let host: HostProfile
    let actions: HubActions
    let remove: () -> Void
    var body: some View {
        let busy = model.linkState(host) != nil
        Button(busy ? "Show Desktop" : model.verb(host)) { actions.connect(host) }
        Divider()
        Button("Edit…") { model.edit(host) }.disabled(busy)
        Button("Duplicate") { model.duplicate(host) }
        Button(host.pinned ? "Unpin" : "Pin to Top") { model.pin(host) }
        Divider()
        if host.isWindows {
            if busy { Button("Disconnect", action: actions.disconnect) }
        } else {
            Button("End Linux Session…") { actions.end(host) }
        }
        Button("Remove…", role: .destructive, action: remove).disabled(busy)
    }
}

private struct DesktopBadge: View {
    let host: HostProfile

    var body: some View {
        Text(host.desktopTitle)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.white.opacity(0.85))
            .padding(.horizontal, 9).padding(.vertical, 3)
            .background(.white.opacity(0.10), in: Capsule())
            .fixedSize()
    }
}

// One machine fills the window.
private struct Stage: View {
    @ObservedObject var model: HubModel
    let host: HostProfile
    let actions: HubActions
    let remove: () -> Void
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        let glimpse = model.glimpses[host.id]
        let aspect = glimpse?.aspect ?? 3440.0 / 1440
        GeometryReader { g in
            let width = max(260, min(g.size.width - 144, (g.size.height - 236) * aspect, 1180))
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                Button { actions.connect(host) } label: {
                    MiniDisplay(glimpse: glimpse, lit: model.reachable(host), bezel: 7)
                        .frame(width: width, height: width / aspect)
                }
                .buttonStyle(.plain)
                .shadow(color: .black.opacity(0.55), radius: 34, y: 22)
                .scaleEffect(hovering && !reduceMotion ? 1.012 : 1)
                .animation(.spring(duration: 0.4), value: hovering)
                .onHover { hovering = $0 }
                .contextMenu { MachineMenu(model: model, host: host, actions: actions, remove: remove) }
                .accessibilityLabel("\(model.verb(host)) \(host.displayName), \(host.desktopTitle)")
                Text(host.displayName).font(.system(size: 30, weight: .semibold)).tracking(-0.4)
                    .foregroundStyle(.white).lineLimit(1).padding(.top, 30)
                HStack(spacing: 12) {
                    DesktopBadge(host: host)
                    MachineStatus(host: host, state: model.state(host), link: model.linkState(host))
                }.padding(.top, 7)
                HStack(spacing: 10) {
                    Button(model.verb(host)) { actions.connect(host) }
                        .buttonStyle(PillStyle(prominent: true)).controlSize(.extraLarge)
                        .keyboardShortcut(.defaultAction)
                    Menu { MachineMenu(model: model, host: host, actions: actions, remove: remove) } label: {
                        Image(systemName: "ellipsis")
                    }
                    .menuStyle(.button).buttonStyle(RoundStyle(diameter: 38)).menuIndicator(.hidden)
                    .fixedSize().accessibilityLabel("More actions")
                }
                .padding(.top, 22)
                Spacer(minLength: 0)
            }
            .frame(width: g.size.width, height: g.size.height)
        }
        .padding(.horizontal, 24)
    }
}

private struct Tile: View {
    @ObservedObject var model: HubModel
    let host: HostProfile
    let actions: HubActions
    let remove: () -> Void
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        Button { actions.connect(host) } label: {
            VStack(alignment: .leading, spacing: 0) {
                MiniDisplay(glimpse: model.glimpses[host.id], lit: model.reachable(host), bezel: 5)
                    .aspectRatio(16.0 / 9, contentMode: .fit)
                    .overlay {
                        if hovering {
                            Text(model.verb(host)).font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.ink)
                                .padding(.horizontal, 20).padding(.vertical, 9)
                                .background(.white.opacity(0.95), in: Capsule())
                                .shadow(color: .black.opacity(0.4), radius: 14, y: 5)
                                .transition(.opacity)
                        }
                    }
                    .shadow(color: .black.opacity(0.45), radius: hovering ? 24 : 16, y: 11)
                HStack(spacing: 6) {
                    Text(host.displayName).font(.system(size: 15, weight: .semibold)).foregroundStyle(.white).lineLimit(1)
                    if host.pinned {
                        Image(systemName: "pin.fill").font(.system(size: 9)).foregroundStyle(.white.opacity(0.45))
                            .accessibilityLabel("Pinned")
                    }
                    Spacer(minLength: 2)
                    DesktopBadge(host: host)
                }
                .padding(.top, 15).padding(.horizontal, 6)
                MachineStatus(host: host, state: model.state(host), link: model.linkState(host), compact: true)
                    .padding(.top, 4).padding(.leading, 6)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .scaleEffect(hovering && !reduceMotion ? 1.012 : 1)
        .animation(.spring(duration: 0.35), value: hovering)
        .onHover { hovering = $0 }
        .contextMenu { MachineMenu(model: model, host: host, actions: actions, remove: remove) }
        .accessibilityLabel("\(model.verb(host)) \(host.displayName), \(host.desktopTitle)")
    }
}

struct HubView: View {
    @ObservedObject var model: HubModel
    let actions: HubActions
    @State private var query = ""
    @State private var removing: HostProfile?
    @State private var aliases = [String]()

    private var shown: [HostProfile] { model.matching(query) }
    private func add() { model.editing = model.blank() }
    @ViewBuilder private var addItems: some View {
        Button("Add Machine…", action: add)
        Menu("Import from SSH Config") {
            ForEach(aliases, id: \.self) { alias in Button(alias) { model.add(alias: alias) } }
        }
        .disabled(aliases.isEmpty)
        Divider()
        Button("Set Up Linux Host…", action: actions.setup)
    }
    private var bar: some View {
        HStack(spacing: 10) {
            Spacer()
            // Worth its space only once there is something to search through.
            if model.canSearch {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.white.opacity(0.5))
                    TextField("Search", text: $query).textFieldStyle(.plain).foregroundStyle(.white)
                }
                .font(.system(size: 12)).padding(.horizontal, 11).frame(width: 180, height: 28)
                .background(.white.opacity(0.10), in: Capsule())
                .overlay { Capsule().strokeBorder(.white.opacity(0.12)) }
            }
            Menu { addItems } label: { Image(systemName: "plus") }
                .menuStyle(.button).buttonStyle(RoundStyle(diameter: 28)).menuIndicator(.hidden)
                .fixedSize().help("Add a machine").accessibilityLabel("Add a machine")
        }
        .frame(height: 52).padding(.horizontal, 16)
    }
    private var empty: some View {
        VStack(spacing: 0) {
            Mark().frame(width: 84, height: 84).shadow(color: Palette.blue.opacity(0.6), radius: 40)
            Text("Your desktops, right here").font(.system(size: 28, weight: .semibold)).tracking(-0.4)
                .foregroundStyle(.white).padding(.top, 30)
            Text("Add a Windows or Linux machine you can reach over SSH.")
                .font(.system(size: 14)).foregroundStyle(.white.opacity(0.62)).padding(.top, 9)
            HStack(spacing: 10) {
                Button("Add Machine", action: add).buttonStyle(PillStyle(prominent: true)).keyboardShortcut(.defaultAction)
                Button("Set Up Linux Host", action: actions.setup).buttonStyle(PillStyle())
            }
            .controlSize(.extraLarge).padding(.top, 28)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity).padding(.bottom, 30)
    }
    var body: some View {
        VStack(spacing: 0) {
            bar
            if model.hosts.isEmpty {
                empty
            } else if model.hosts.count == 1 {
                Stage(model: model, host: model.hosts[0], actions: actions) { removing = model.hosts[0] }
                    .padding(.bottom, 26)
            } else if shown.isEmpty {
                Text("No machines match “\(query)”").font(.system(size: 15)).foregroundStyle(.white.opacity(0.6))
                    .frame(maxWidth: .infinity, maxHeight: .infinity).padding(.bottom, 52)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 270, maximum: 440), spacing: 30, alignment: .top)], spacing: 34) {
                        ForEach(shown, id: \.id) { host in
                            Tile(model: model, host: host, actions: actions) { removing = host }
                        }
                    }
                    .padding(.horizontal, 36).padding(.top, 14).padding(.bottom, 40)
                }
                .scrollIndicators(.never)
            }
        }
        .overlay(alignment: .bottom) {
            if !model.notice.isEmpty {
                Text(model.notice).font(.system(size: 13, weight: .medium)).foregroundStyle(.white)
                    .padding(.horizontal, 16).padding(.vertical, 9)
                    .background(Color(white: 0.09).opacity(0.94), in: Capsule())
                    .overlay { Capsule().strokeBorder(.white.opacity(0.14)) }
                    .padding(18).transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.2), value: model.notice)
        .background { Backdrop(glimpse: model.hosts.first.flatMap { model.glimpses[$0.id] }) }
        .ignoresSafeArea()
        .preferredColorScheme(.dark)
        .onAppear { aliases = model.newAliases }
        .onChange(of: model.canSearch) { if !model.canSearch { query = "" } }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            aliases = model.newAliases
        }
        .sheet(item: $model.editing) { host in MachineEditor(host, isNew: model.isNew(host), save: model.save) }
        .confirmationDialog("Remove “\(removing?.displayName ?? "")”?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { host in
                Button("Remove", role: .destructive) { model.delete(host) }
        } message: { host in
            Text(host.isWindows
                 ? "This removes the PC from DankRelay on this Mac. Your Windows apps stay open."
                 : "This removes the machine from DankRelay on this Mac. The Linux session keeps running.")
        }
    }
}

extension HostProfile: Identifiable {}

// Keep each platform's selection when switching back and forth in the editor.
struct DraftTuning {
    private var linux, windows: Bool
    init(_ host: HostProfile, isNew: Bool) {
        linux = host.autoMode
        windows = isNew && !host.isWindows ? true : host.autoMode
    }
    subscript(platform: HostPlatform) -> Bool {
        get { platform == .windows ? windows : linux }
        set {
            if platform == .windows { windows = newValue }
            else { linux = newValue }
        }
    }
}

struct MachineEditor: View {
    @State private var host: HostProfile
    @State private var result: (text: String, color: Color)?
    @State private var testing = UUID()
    @State private var tuning: DraftTuning
    private let original: HostProfile
    private let isNew: Bool
    private let save: (HostProfile) throws -> Void
    @Environment(\.dismiss) private var dismiss

    init(_ host: HostProfile, isNew: Bool, save: @escaping (HostProfile) throws -> Void) {
        _host = State(initialValue: host)
        _tuning = State(initialValue: DraftTuning(host, isNew: isNew))
        original = host
        self.isNew = isNew
        self.save = save
    }
    private var target: String { host.sshTarget.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var valid: Bool { HostProfile.validTarget(target) }

    var body: some View {
        VStack(spacing: 0) {
            Text(isNew ? "Add Machine" : "Edit Machine").font(.system(size: 17, weight: .semibold))
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 26).padding(.top, 24)
            Form {
                Section {
                    TextField("SSH address", text: $host.sshTarget, prompt: Text("user@host or alias"))
                    TextField("Name", text: $host.displayName, prompt: Text(target.isEmpty ? "Optional" : target))
                    Picker("Operating system", selection: $host.system) {
                        Text("Linux").tag(HostPlatform.linux)
                        Text("Windows").tag(HostPlatform.windows)
                    }
                    .pickerStyle(.segmented)
                    if !host.isWindows {
                        Picker("Desktop", selection: $host.desktopEnvironment) {
                            Text("Plasma").tag(DesktopEnvironment.plasma)
                            Text("IceWM").tag(DesktopEnvironment.icewm)
                        }
                        .pickerStyle(.segmented)
                    }
                    HStack {
                        Text(result?.text ?? "Uses your existing SSH key")
                            .foregroundStyle(result?.color ?? .secondary)
                        Spacer()
                        Button("Test Connection", action: test).disabled(!valid)
                    }
                }
                Section {
                    Toggle(isOn: Binding(get: { tuning[host.system] }, set: { tuning[host.system] = $0 })) {
                        Text(host.isWindows ? "Use recommended settings" : "Tune the stream automatically")
                        if tuning[host.system] {
                            Text(host.isWindows ? "HEVC over SSH · 1920 × 1080 · 15 Mb/s" : "Measures your network and picks the best quality")
                        }
                    }
                    if !tuning[host.system] {
                        if host.isWindows {
                            LabeledContent("Video", value: "HEVC")
                        } else {
                            Picker("Video", selection: $host.preferAV1) {
                                Text("App setting").tag(Bool?.none)
                                Text("AV1").tag(Bool?.some(true))
                                Text("HEVC").tag(Bool?.some(false))
                            }
                        }
                        Picker("Transport", selection: $host.preferQUIC) {
                            Text("App setting").tag(Bool?.none)
                            Text("QUIC").tag(Bool?.some(true))
                            Text("SSH").tag(Bool?.some(false))
                        }
                        Picker("Resolution", selection: $host.resolutionMode) {
                            Text("App setting").tag(String?.none)
                            Text("Match display").tag(String?.some("auto"))
                            Text("Match display, HiDPI").tag(String?.some("hidpi"))
                            Text("3440 × 1440").tag(String?.some("3440x1440"))
                            Text("2560 × 1440").tag(String?.some("2560x1440"))
                            Text("1920 × 1080").tag(String?.some("1920x1080"))
                        }
                        Picker("Maximum bitrate", selection: $host.maxBitrateMbps) {
                            Text("App setting").tag(Int?.none)
                            ForEach([15, 30, 60, 100], id: \.self) { Text("\($0) Mb/s").tag(Int?.some($0)) }
                        }
                    }
                }
            }
            .formStyle(.grouped).scrollDisabled(true).scrollContentBackground(.hidden)
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isNew ? "Add" : "Save", action: submit).keyboardShortcut(.defaultAction).disabled(!valid)
            }
            .controlSize(.large).padding(.horizontal, 26).padding(.bottom, 22).padding(.top, 4)
        }
        .frame(width: 470)
        .preferredColorScheme(.dark)
        .onChange(of: host.sshTarget) { clear() }
        .onChange(of: host.desktopEnvironment) { clear() }
        .onChange(of: host.system) { clear() }
    }
    private func clear() { testing = UUID(); result = nil }
    private func test() {
        clear()
        let id = testing
        var candidate = host
        candidate.sshTarget = target
        result = ("Checking…", .secondary)
        HostSSH.probe(candidate) { state in
            guard id == testing else { return }
            switch state {
            case .online(let running): result = (running ? "Connected. A session is running." : "Connected", .green)
            case .serviceUnavailable: result = ("SSH works. Check DankRelayHost.", .orange)
            default: result = ("Can’t sign in over SSH", .orange)
            }
        }
    }
    private func submit() {
        clear()
        var value = host
        value.sshTarget = target
        let name = host.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let usedAddress = original.displayName == original.sshTarget && name == original.displayName
        value.displayName = name.isEmpty || usedAddress ? target : name
        value.autoMode = tuning[host.system]
        if target != original.sshTarget || host.linuxDesktop != original.linuxDesktop {
            value.lastConnectedAt = nil
        }
        do { try save(value); dismiss() }
        catch { result = (error.localizedDescription, .orange) }
    }
}
