import AppKit
import MetalKit
import os

// Per-machine settings take precedence over this initial Linux desktop.
let plasma = (argValue("--desktop") ?? UserDefaults.standard.string(forKey: "RemoteDesktop") ?? "plasma") == "plasma"
let panelCheck = plasma && CommandLine.arguments.contains("--panel-check")
let latencyTest = plasma && CommandLine.arguments.contains("--latency-test")
// Presentation options for the timing test; see README.
let noSync = CommandLine.arguments.contains("--no-sync")
let testFullScreen = latencyTest && CommandLine.arguments.contains("--fullscreen")
let testLarge = latencyTest && CommandLine.arguments.contains("--large")
let useAudio = plasma && !panelCheck && !latencyTest
func argValue(_ flag: String) -> String? {
    guard let i = CommandLine.arguments.firstIndex(of: flag), i + 1 < CommandLine.arguments.count else { return nil }
    return CommandLine.arguments[i + 1]
}
let defaultRemoteHost = argValue("--host") ??
    UserDefaults.standard.string(forKey: "RemoteHost") ?? ""
let remoteScriptPath = argValue("--remote-path") ??
    UserDefaults.standard.string(forKey: "RemotePath")

func session(_ verify: Bool, host: String = defaultRemoteHost, av1: Bool = false, quic: Bool = false,
             width w: Int = defaultWidth, height h: Int = defaultHeight,
             desktop: DesktopEnvironment? = nil) -> Process {
    let bridge = desktop ?? (plasma ? .plasma : .icewm)
    let isPlasma = bridge == .plasma
    let useAudio = isPlasma && !panelCheck && !latencyTest
    let useHistory = useAudio && !CommandLine.arguments.contains("--window-test")
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
    let ssh = ["-T", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
               "-o", "ConnectTimeout=6", "-o", "ServerAliveInterval=5",
               "-o", "ServerAliveCountMax=2", "-o","IPQoS=lowdelay", "--", host]
    let script = verify ? ".local/share/dankrelay/preview1/stream.py" :
        (remoteScriptPath ?? bridge.script)
    task.arguments = ssh + ["python3", script]
    task.arguments! += verify ? ["--verify"] : (isPlasma ? ["--hybrid","--plasma"] : ["--hybrid"])
    if !verify { task.arguments! += ["--width", "\(w)", "--height", "\(h)"] }
    if panelCheck && !verify { task.arguments!.append("--panel-check") }
    if useAudio && !verify {
        task.arguments!.append("--audio")
        if !CommandLine.arguments.contains("--pcm") { task.arguments!.append("--opus") }
    }
    if !verify && !panelCheck && !latencyTest { task.arguments!.append("--adapt") }
    if useHistory && !verify { task.arguments!.append("--history") }
    if av1 && !verify && !latencyTest { task.arguments!.append("--av1") }
    if quic && !verify && !panelCheck && !latencyTest { task.arguments!.append("--quic") }
    if latencyTest && !verify {
        task.arguments = ssh + ["dbus-run-session","--","python3",
            ".local/share/dankrelay/plasma1/latency.py","--plasma"]
        if CommandLine.arguments.contains("--full") { task.arguments!.append("--full") }
        if CommandLine.arguments.contains("--motion") { task.arguments!.append("--motion") }
        if CommandLine.arguments.contains("--baseline") { task.arguments!.append("--baseline") }
    }
    task.standardInput = Pipe()
    task.standardOutput = Pipe()
    task.standardError = Pipe()
    return task
}

private func readBootstrap(_ handle: FileHandle, sshPrefix: inout [UInt8]) throws -> String {
    let marker = Array("quic".utf8)
    var bytes = [UInt8]()
    var b: UInt8 = 0
    while bytes.count < 256 {
        let n = Darwin.read(handle.fileDescriptor, &b, 1)
        if n < 0 && errno == EINTR { continue }
        guard n == 1 else { throw Failure("Stream interrupted") }
        // Older bridges can start SSH data immediately. Hand even a long
        // clipboard record to the regular buffered decoder from the first byte.
        if bytes.count < marker.count && b != marker[bytes.count] {
            sshPrefix = bytes + [b]
            return ""
        }
        if b == 10 { return String(decoding: bytes, as: UTF8.self) }
        bytes.append(b)
    }
    throw Failure("Oversized bootstrap header")
}

func run(_ task: Process, _ canvas: Canvas, tryQuic: Bool = false, log: StderrRingBuffer = StderrRingBuffer(),
         onTransport: ((QuicSession?) -> Void)? = nil, present: () throws -> Void) throws {
    let pipe = (task.standardOutput as! Pipe).fileHandleForReading
    try task.run()
    log.drain(task.standardError as! Pipe)
    var quic: QuicSession?
    defer {
        quic?.close()
        if task.isRunning { task.terminate() }
        try? pipe.close()
        task.waitUntilExit()
        log.recordExit(task)
    }
    var sshPrefix = [UInt8]()
    if tryQuic {
        let boot = try readBootstrap(pipe, sshPrefix: &sshPrefix)
        let parts = boot.split(separator: " ")
        if parts.count == 5, parts[0] == "quic", let port = UInt16(parts[2]),
           let q = QuicSession.connect(host: String(parts[1]), port: port,
                                       fingerprint: String(parts[3]), token: String(parts[4])) {
            quic = q
            canvas.transport = "QUIC"
            // QUIC audio arrives on a separate queue. Publish its codec on the receive thread.
            let audioLock = NSLock()
            var audioCodec:String?
            q.onAudio = { [weak canvas] time, data, isOpus in
                audioLock.lock()
                audioCodec = isOpus ? "Opus" : "PCM"
                audioLock.unlock()
                canvas?.audio?.receive(time, data, opus: isOpus)
            }
            q.onAudioOff = { [weak canvas] in canvas?.audio?.onError?() }
            q.onClipboard = { [weak canvas] text in canvas?.onClipboard?(text) }
            q.onClipboardError = { [weak canvas] in canvas?.clipboardError?() }
            onTransport?(q)
            do {
                try canvas.consume(read: q.readVideo) {
                    audioLock.lock()
                    canvas.audioCodec = audioCodec
                    audioLock.unlock()
                    try present()
                }
            } catch {
                if q.detached { throw Detached() }
                throw error
            }
            return
        }
    }
    canvas.transport = "SSH"
    onTransport?(nil)
    try canvas.consume(pipe, prefix: sshPrefix, present: present)
    task.waitUntilExit()
    if task.terminationStatus != 0 { throw Failure("SSH session failed") }
}

final class Renderer {
    var frame:FrameUpdate?
    var probeCommand:MTLCommandBuffer?
    let canvas: Canvas
    let pipeline: MTLRenderPipelineState
    private let pass = MTLRenderPassDescriptor()
    init(_ canvas: Canvas) throws {
        self.canvas = canvas
        let source = """
        #include <metal_stdlib>
        using namespace metal;
        struct V { float4 pos [[position]]; float2 uv; };
        vertex V vertexMain(uint i [[vertex_id]]) {
            float2 uv = float2((i << 1) & 2, i & 2);
            return {float4(uv.x*2-1, 1-uv.y*2, 0, 1), uv};
        }
        fragment float4 fragmentMain(V v [[stage_in]], texture2d<float> tex [[texture(0)]]) {
            constexpr sampler s(filter::linear, address::clamp_to_edge);
            return float4(tex.sample(s,v.uv).rgb,1);
        }
        """
        let lib = try canvas.device.makeLibrary(source: source, options: nil)
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = lib.makeFunction(name: "vertexMain")
        desc.fragmentFunction = lib.makeFunction(name: "fragmentMain")
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        pipeline = try canvas.device.makeRenderPipelineState(descriptor: desc)
        let out = pass.colorAttachments[0]!
        out.loadAction = .clear
        out.storeAction = .store
        out.clearColor = MTLClearColorMake(0,0,0,1)
    }
    func draw(_ target: MTLTexture, drawable: CAMetalDrawable? = nil) throws {
        guard let command = canvas.queue.makeCommandBuffer() else { throw Failure("Display unavailable") }
        let source = canvas.displayTexture(for: command)
        let w = Double(target.width), h = Double(target.height)
        let cw = Double(source.width), ch = Double(source.height)
        let scale = latencyTest && !testFullScreen && !testLarge ? min(80.0/cw,h/ch) : min(w/cw, h/ch)
        let dw = cw*scale, dh = ch*scale
        let out = pass.colorAttachments[0]!
        out.texture = target
        out.loadAction = dw >= w - 0.5 && dh >= h - 0.5 ? .dontCare : .clear
        defer { out.texture = nil }
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass)
        else { throw Failure("Display unavailable") }
        encoder.setViewport(MTLViewport(originX: (w-dw)/2, originY: (h-dh)/2,
                                        width: dw, height: dh, znear: 0, zfar: 1))
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(source, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        if let drawable { command.present(drawable) }
        if latencyTest { probeCommand=command }
        command.commit()
        if drawable == nil {
            command.waitUntilCompleted()
            if let err = command.error { throw err }
        }
    }
}

// Run the same presentation shader offscreen; only this test reads pixels back.
func verify(stdin: Bool = false, tiles: Bool = false) throws {
    let canvas = try Canvas()
    let renderer = try Renderer(canvas)
    let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
        width: defaultWidth, height: defaultHeight, mipmapped: false)
    desc.storageMode = .shared; desc.usage = .renderTarget
    guard let target = canvas.device.makeTexture(descriptor: desc) else { throw Failure("No target") }
    if tiles {
        var panel=0, sidebar=0
        canvas.verifyTile = { region,bytes in
            var actual=[UInt8](repeating:0,count:bytes.count)
            target.getBytes(&actual,bytesPerRow:region.size.width*4,from:region,mipmapLevel:0)
            for i in bytes.indices where i%4 != 3 {
                if abs(Int(actual[i])-Int(bytes[i]))>1 { throw Failure("Incorrect tile pixel") }
            }
            if region.size.width==canvas.width { panel+=1 }
            else { sidebar+=1 }
        }
        try canvas.consume(.standardInput) { try renderer.draw(target) }
        print("Verified \(sidebar) partial-width and \(panel) full-width updates, \(canvas.frames) video frames")
        guard sidebar>0 && panel>0 else { throw Failure("Missing test regions") }
        return
    }
    func pixel(_ x: Int,_ y: Int) -> [UInt8] {
        var p = [UInt8](repeating: 0, count: 4)
        target.getBytes(&p, bytesPerRow: 4, from: MTLRegionMake2D(x,y,1,1), mipmapLevel: 0)
        return p
    }
    var red = false, small = false, restored = false, green = false
    var positions = Set<Int>(), previous = 0
    func inspect() throws {
        try renderer.draw(target)
        let marker = pixel(5,5)
        red = red || (marker[2]>175 && marker[1]<70)
        if red && canvas.patches>previous && !small {
            for x in stride(from: 45, through: 315, by: 54) where pixel(x,112)[0]>150 {
                positions.insert(x)
            }
        }
        previous = canvas.patches
        if red && pixel(3000,1000)[0]<6 { small = true }
        if small && pixel(3000,1000)[0]>12 { restored = true }
        green = marker[1]>150 && marker[2]<70
    }
    if stdin {
        try canvas.consume(.standardInput, present:inspect)
    } else {
        try run(session(true), canvas, present:inspect)
    }
    print("HEVC \(canvas.frames), tiles \(canvas.patches), cursor positions \(positions.count), red \(red), green \(green), shrunk \(small), restored \(restored)")
    guard red, green, small, restored, positions.count>=4 else { throw Failure("Display verification failed") }
}

func verifyMotion() throws {
    let avTest=CommandLine.arguments.contains("--av-test")
    let task = session(false)
    task.arguments = ["-T","-o","BatchMode=yes","-o","StrictHostKeyChecking=yes",
        "-o","ConnectTimeout=6",defaultRemoteHost,"dbus-run-session","--","python3",
        avTest ? ".local/share/dankrelay/plasma1/desktop.py" : ".local/share/dankrelay/desktop1/desktop.py",
        avTest ? "--av-test" : "--motion"]
    let canvas = try Canvas()
    canvas.pipeline = plasma && !CommandLine.arguments.contains("--serial")
    if avTest {
        canvas.audio=DesktopAudio()
        canvas.audio?.prepare()
    }
    defer { canvas.audio?.stop() }
    let renderer = try Renderer(canvas)
    let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.bgra8Unorm,
        width:defaultWidth,height:defaultHeight,mipmapped:false)
    desc.usage = .renderTarget
    guard let target = canvas.device.makeTexture(descriptor:desc) else { throw Failure("No target") }
    var times = [Double]()
    var count = 0
    try run(task, canvas) {
        try renderer.draw(target)
        if let t=canvas.videoTime { canvas.audio?.presentation.displayed(t,at:CACurrentMediaTime()) }
        if canvas.frames != count {
            count = canvas.frames
            if (30...330).contains(count) { times.append(ProcessInfo.processInfo.systemUptime) }
        }
    }
    guard times.count==301 else { throw Failure("Incomplete motion: \(canvas.frames) frames") }
    let gaps = zip(times.dropFirst(),times).map { ($0-$1)*1000 }.sorted()
    print("video \(canvas.frames) tiles \(canvas.patches) fps \(300/(times[300]-times[0])) p95 gap \(gaps[284]) ms max \(gaps[299]) ms")
    if let sound=canvas.audio {
        print("Audio blocks",sound.packets,"starts",sound.starts,"late after startup",sound.steadyDrops,"rendered",sound.rendered)
        guard sound.rendered && sound.packets>500 else { throw Failure("Incomplete audio") }
    }
}

final class LatencyProbe {
    var sent=0.0, pending=false, armed=false
    var ready=[Double](), shown=[Double](), host=[Double](), decode=[Double]()
    var gpu=[Double](), displayWait=[Double]()
    var receipt=[Double](), residual=[Double](), local=[Double]()
    var video=0
    func submit(_ canvas:Canvas,_ drawable:CAMetalDrawable,_ screen:RemoteScreen,
                draw:() throws -> MTLCommandBuffer?) throws {
        let start=sent
        var matched=false
        var command:MTLCommandBuffer?
        drawable.addPresentedHandler { frame in
            let timestamp=frame.presentedTime
            DispatchQueue.main.async {
                guard matched && timestamp>start else { return }
                self.shown.append((timestamp-start)*1000)
                if let end=command?.gpuEndTime,end>=start,end<=timestamp {
                    self.gpu.append((end-start)*1000)
                    self.displayWait.append((timestamp-end)*1000)
                }
            }
        }
        command=try draw()
        let texture = try canvas.readableTexture()
        var p=[UInt8](repeating:0,count:4)
        texture.getBytes(&p,bytesPerRow:4,
            from:MTLRegionMake2D(canvas.width/2,canvas.height/2,1,1),mipmapLevel:0)
        let green=p[1]>155 && p[0]<95 && p[2]<95
        let magenta=p[0]>155 && p[2]>155 && p[1]<95
        func trigger() {
            self.sent=CACurrentMediaTime()
            self.pending=true
            screen.probeKey()
        }
        if !armed && green {
            armed=true
            let motion=CommandLine.arguments.contains("--motion")
            if motion {
                DispatchQueue.main.asyncAfter(deadline:.now()+2.2) { screen.probeCapture() }
            }
            DispatchQueue.main.asyncAfter(deadline:.now()+(motion ? 2.6 : 0.75)) { trigger() }
        }
        guard pending && (ready.count%2 == 0 ? magenta : green) else { return }
        pending=false
        matched=true
        let elapsed=(CACurrentMediaTime()-start)*1000
        let received=(canvas.receivedAt-start)*1000
        receipt.append(received)
        residual.append(received-canvas.hostElapsed)
        local.append(elapsed-received)
        ready.append(elapsed)
        host.append(canvas.hostElapsed)
        decode.append(canvas.updateMS)
        if canvas.lastVideo { video+=1 }
        if ready.count<33 {
            let gap=0.12+Double((ready.count*7)%19)/1000
            DispatchQueue.main.asyncAfter(deadline:.now()+gap) { trigger() }
        } else {
            DispatchQueue.main.asyncAfter(deadline:.now()+0.5) {
                print("Matched video frames",self.video,"of",self.ready.count)
                for (label,values) in [("host",self.host),("update",self.decode),("canvas",self.ready),
                                       ("input-to-record",self.receipt),("outside-host-to-record",self.residual),
                                       ("record-to-canvas",self.local),
                                       ("input-to-GPU-end",self.gpu),("GPU-end-to-present",self.displayWait),
                                       ("presented",self.shown)] {
                    let sorted=values.dropFirst(3).sorted()
                    if sorted.count==30 {
                        print(label,"n=30 ms median",(sorted[14]+sorted[15])/2,"p95",sorted[28],"max",sorted[29])
                    } else { print(label,"incomplete",values.count) }
                }
                NSApp.terminate(nil)
            }
        }
    }
}

// Snapshot mutable canvas state before the decoder advances or replaces the texture.
// Blits and draws still use the same Metal command queue.
struct FrameUpdate: Sendable {
    let width:Int, height:Int
    let videoTime:Double?, receivedAt:Double
    let videoCodec:String, audioCodec:String?, transport:String
    var bytes:Int, video:Int, patches:Int

    init(_ canvas:Canvas) {
        width=canvas.width
        height=canvas.height
        videoTime=canvas.videoTime
        receivedAt=canvas.receivedAt
        videoCodec=canvas.videoCodec
        audioCodec=canvas.audioCodec
        transport=canvas.transport
        bytes=canvas.payloadSize
        video=canvas.lastVideo ? 1 : 0
        patches=1-video
    }
}

// One pending slot and at most two unpresented drawables in CoreAnimation's FIFO:
// 1 misses WindowServer's composition deadline (30 Hz), while 3 lets bursts pile
// up to 55-60 ms of swapchain latency.
final class FramePresenter: Sendable {
    private struct State: Sendable {
        var pending: FrameUpdate?
        var scheduled = false
        var inFlight = [UInt64: Double]()
        var nextToken: UInt64 = 0
        var cancelled = false
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let maxInFlight = 2
    private let draw: @MainActor @Sendable (FrameUpdate) -> Void

    init(draw: @escaping @MainActor @Sendable (FrameUpdate) -> Void) { self.draw = draw }

    private func scheduleLocked(_ s: inout State) {
        guard !s.cancelled, !s.scheduled, s.inFlight.count < maxInFlight, s.pending != nil else { return }
        s.scheduled = true
        DispatchQueue.main.async { [weak self] in self?.drain() }
    }

    func submit(_ frame: FrameUpdate) throws {
        try state.withLock { s in
            guard !s.cancelled else { throw Failure("Disconnected") }
            var latest = frame
            if let previous = s.pending {
                latest.bytes += previous.bytes
                latest.video += previous.video
                latest.patches += previous.patches
            }
            s.pending = latest
            if !s.inFlight.isEmpty {
                let now = CACurrentMediaTime()
                s.inFlight = s.inFlight.filter { now - $0.value <= 0.1 }
            }
            scheduleLocked(&s)
        }
    }

    @MainActor private func drain() {
        let frame = state.withLock { s -> FrameUpdate? in
            guard !s.cancelled, let pending = s.pending else {
                s.scheduled = false
                return nil
            }
            s.pending = nil
            return pending
        }
        guard let frame else { return }
        // Drawing can call trackPresented, so it must run outside the lock.
        draw(frame)
        state.withLock { s in
            s.scheduled = false
            scheduleLocked(&s)
        }
    }

    func trackPresented(_ drawable: CAMetalDrawable) {
        let token = state.withLock { s -> UInt64? in
            guard !s.cancelled else { return nil }
            s.nextToken &+= 1
            if s.nextToken == 0 { s.nextToken = 1 }
            s.inFlight[s.nextToken] = CACurrentMediaTime()
            return s.nextToken
        }
        guard let token else { return }
        drawable.addPresentedHandler { [weak self] _ in
            self?.didPresent(token)
        }
    }

    private func didPresent(_ token: UInt64) {
        state.withLock { s in
            s.inFlight.removeValue(forKey: token)
            scheduleLocked(&s)
        }
    }

    func cancel() {
        state.withLock { s in
            s.cancelled = true
            s.pending = nil
            s.inFlight.removeAll()
        }
    }
}

// One sample per stream update. AppKit redraws must not inflate the rate.
final class PerformanceHUD: NSTextField {
    override func hitTest(_ point:NSPoint) -> NSView? { nil }
    private var since=0.0, previous=0.0
    private var bytes=0, video=0, patches=0
    private var delays=[Double](), gaps=[Double]()
    private var codec=""
    private var lastVideoCodec:String?, lastAudioCodec:String?, lastTransport:String?
    private var timer:Timer?
    private var generation=0
    var report:(([Int])->Void)?

    func show(_ visible:Bool) {
        timer?.invalidate()
        timer=nil
        generation+=1
        previous=0
        reset(CACurrentMediaTime())
        isHidden = !visible
        guard visible || report != nil else { return }
        stringValue="Measuring…"
        let tick=Timer(timeInterval:1,repeats:true) { [weak self] _ in
            self?.refresh(CACurrentMediaTime())
        }
        timer=tick
        RunLoop.main.add(tick,forMode:.common)
    }
    func disconnect() {
        report=nil
        codec=""
        lastVideoCodec=nil; lastAudioCodec=nil; lastTransport=nil
        show(false)
    }
    private func reset(_ now:Double) {
        since=now
        bytes=0; video=0; patches=0
        delays.removeAll(keepingCapacity:true)
        gaps.removeAll(keepingCapacity:true)
    }
    func record(_ frame:FrameUpdate) {
        bytes+=frame.bytes
        video+=frame.video
        patches+=frame.patches
        guard lastVideoCodec != frame.videoCodec || lastAudioCodec != frame.audioCodec ||
              lastTransport != frame.transport else { return }
        lastVideoCodec=frame.videoCodec
        lastAudioCodec=frame.audioCodec
        lastTransport=frame.transport
        var parts = [frame.videoCodec]
        if let a = frame.audioCodec { parts.append(a) }
        parts.append(frame.transport)
        codec = parts.joined(separator: " · ")
    }
    func track(_ drawable:CAMetalDrawable, received:Double) {
        let id=generation
        drawable.addPresentedHandler { [weak self] frame in
            let time=frame.presentedTime
            DispatchQueue.main.async {
                guard let self, self.generation==id, time>=received else { return }
                self.presented(time,received:received)
            }
        }
    }
    private func presented(_ time:Double,received:Double) {
        guard time>previous else { return }
        if previous>0 { gaps.append((time-previous)*1000) }
        previous=time
        delays.append((time-received)*1000)
    }
    private func refresh(_ now:Double) {
        let dt=now-since
        guard dt>0 else { return }
        func percentiles(_ values:[Double])->[Int] {
            guard !values.isEmpty else { return [-1,-1,-1] }
            let sorted=values.sorted()
            return [0.5,0.95,0.99].map { p in
                let i=Int(ceil(p*Double(sorted.count)))-1
                return Int((sorted[i]*1000).rounded())
            }
        }
        let gap=percentiles(gaps), mac=percentiles(delays)
        report?([Int((dt*1000).rounded()),video,patches,bytes,delays.count]+gap+mac)
        defer {
            if delays.isEmpty { previous=0 }
            reset(now)
        }
        guard !isHidden else { return }
        func ms(_ us:Int)->String {
            guard us>=0 else { return "—" }
            return String(format:"%.1f ms",locale:Locale(identifier:"en_US_POSIX"),Double(us)/1000)
        }
        let rates=String(format:"%.1f video FPS   %.0f patches/s   %.1f Mb/s",locale:Locale(identifier:"en_US_POSIX"),
                         Double(video)/dt,Double(patches)/dt,Double(bytes)*8e-6/dt)
        let tag = codec.isEmpty ? "" : "   " + codec
        stringValue=rates+"\nP95 gap  "+ms(gap[1])+"   Mac P50  "+ms(mac[0])+tag
        if latencyTest { print("HUD",stringValue.replacingOccurrences(of:"\n",with:" | ")) }
    }
    func verify() {
        var sample=[Int]()
        report={ sample=$0 }
        show(true)
        reset(1)
        video=60; patches=3; bytes=7500000
        for i in 1...60 {
            let t=1+Double(i)/60
            presented(t,received:t-0.025)
        }
        refresh(2)
        precondition(sample == [1000,60,3,7500000,60,16667,16667,16667,25000,25000,25000])
        print("HUD fixture",stringValue)
        precondition(stringValue.contains("60.0 video FPS   3 patches/s   60.0 Mb/s"))
        precondition(stringValue.contains("16.7 ms") && stringValue.contains("25.0 ms"))
        refresh(3)
        precondition(stringValue.contains("0.0 video FPS") && stringValue.contains("Mac P50  —"))
        show(false)
        reset(3)
        refresh(4)
        precondition(sample == [1000,0,0,0,0,-1,-1,-1,-1,-1,-1])
        disconnect()
        print("History passed: interval counts, percentiles, hidden and idle")
    }
}

private extension PerformanceHUD {
    var latestVideoCodec: String? { codec.isEmpty ? nil : codec.components(separatedBy: " · ").first }
}

@MainActor final class Viewer: NSObject, NSApplicationDelegate, MTKViewDelegate, NSWindowDelegate {
    let health = SessionHealth()
    let sessionUI = SessionModel()
    let status = StatusLine()
    var sessionLog = StderrRingBuffer()
    var sessionMessage = ""
    var lastIssue: ConnectionDiagnostic?
    var diagnostics: DiagnosticsWindowController?
    let hud=PerformanceHUD(labelWithString:"")
    var showHUD=CommandLine.arguments.contains("--hud")
    private var presenter:FramePresenter?
    var pendingReceipt:Double?
    @objc func toggleHUD(_ item:NSMenuItem) {
        showHUD.toggle()
        sessionUI.showHUD = showHUD
        item.state=showHUD ? .on : .off
        if hud.report != nil { hud.isHidden = !showHUD }
        else { hud.show(showHUD && renderer != nil) }
    }
    var muted=false
    @objc func toggleMute(_ item:NSMenuItem) {
        muted.toggle()
        sessionUI.muted = muted
        item.state=muted ? .on : .off
        renderer?.canvas.audio?.setMuted(muted)
    }
    let latency=latencyTest ? LatencyProbe() : nil
    var window: NSWindow!
    let screen = RemoteScreen()
    let gamepad = GamepadBridge()
    var hub: HubModel?
    var hubWindow: NSWindow?
    var hubObserver: Any?
    var coverView: NSView?
    var toastView: NSView?
    var toastEnd: DispatchWorkItem?
    var muteItem: NSMenuItem?
    var overlayItem: NSMenuItem?
    var updateSessionMenus: (() -> Void)?
    // The last picture of a dropped connection, shown dimmed while reconnecting.
    var frozen: Renderer?
    var quitting = false
    var sessionCodec: String? { hud.latestVideoCodec }
    var hubShortcut: Any?
    var active: Process?
    var renderer: Renderer?
    let testing = CommandLine.arguments.contains("--window-test")
    private(set) lazy var interactive = !testing && !latencyTest && !CommandLine.arguments.contains("--hud-test")
    var attempts = 0, draws = 0
    var retry: DispatchWorkItem?
    var failures = 0, connectedAt = 0.0
    var fullScreen = false
    // With nothing over the opaque Metal layer, macOS can scan it out directly
    // in full screen instead of compositing it first. Sync off only helps, and
    // is only used, when the layer owns the screen.
    func updateSync() {
        guard !latencyTest, let layer=screen.layer as? CAMetalLayer else { return }
        layer.displaySyncEnabled = !(noSync || (fullScreen && renderer != nil && fastFullScreen))
    }
    var fastFullScreen = UserDefaults.standard.object(forKey:"FastFullScreen") as? Bool ?? false
    let autoTune = AutoTuneManager()
    var preferAV1 = CommandLine.arguments.contains("--av1") ||
        (UserDefaults.standard.object(forKey:"PreferAV1") as? Bool ?? false)
    var preferQUIC = !CommandLine.arguments.contains("--ssh") &&
        (CommandLine.arguments.contains("--quic") ||
         (UserDefaults.standard.object(forKey:"PreferQUIC") as? Bool ?? true))
    @objc func toggleAV1(_ item:NSMenuItem) {
        guard currentHost?.isWindows != true else { return }
        let useAV1 = !(overrides?.preferAV1 ?? preferAV1)
        if customizeStream({ $0.preferAV1 = useAV1 }) {
            screen.sendCodec(useAV1)
            return
        }
        useCustomSettings()
        preferAV1.toggle()
        UserDefaults.standard.set(preferAV1,forKey:"PreferAV1")
        item.state=preferAV1 ? .on : .off
        screen.sendCodec(preferAV1)
    }
    @objc func toggleQUIC(_ item:NSMenuItem) {
        if customizeStream({ $0.preferQUIC = !($0.preferQUIC ?? preferQUIC) }) { return }
        useCustomSettings()
        preferQUIC.toggle()
        UserDefaults.standard.set(preferQUIC,forKey:"PreferQUIC")
        item.state=preferQUIC ? .on : .off
    }
    enum ResolutionMode: String {
        case auto = "auto"
        case hidpi = "hidpi"
        case uwqhd = "3440x1440"
        case qhd = "2560x1440"
        case fhd = "1920x1080"
    }
    var resolutionMode = ResolutionMode(rawValue: UserDefaults.standard.string(forKey: "ResolutionMode") ?? "") ?? .auto
    var resolutionItems = [NSMenuItem]()
    func targetResolution(_ requestedMode: String? = nil) -> (Int, Int) {
        let resolutionMode = requestedMode.flatMap(ResolutionMode.init(rawValue:)) ?? self.resolutionMode
        func align(_ v: Double, _ lo: Int, _ hi: Int) -> Int {
            max(lo, min(hi, Int(v.rounded()))) & ~15
        }
        switch resolutionMode {
        case .uwqhd: return (3440, 1440)
        case .qhd: return (2560, 1440)
        case .fhd: return (1920, 1080)
        case .auto, .hidpi:
            let s = window?.screen ?? NSScreen.main
            let f = s?.frame.size ?? CGSize(width: defaultWidth, height: defaultHeight)
            let scale = resolutionMode == .hidpi ? (s?.backingScaleFactor ?? 1.0) : 1.0
            return (align(f.width * scale, 640, 7680), align(f.height * scale, 480, 4320))
        }
    }
    var maxBitrateMbps = UserDefaults.standard.object(forKey: "MaxBitrateMbps") as? Int ?? 60
    var bitrateItems = [NSMenuItem]()
    @objc func selectBitrate(_ item: NSMenuItem) {
        let mbps = item.tag
        guard [15, 30, 60, 100].contains(mbps) else { return }
        if customizeStream({ $0.maxBitrateMbps = mbps }) {
            screen.sendBitrate(mbps * 1_000_000)
            return
        }
        useCustomSettings()
        maxBitrateMbps = mbps
        UserDefaults.standard.set(mbps, forKey: "MaxBitrateMbps")
        for m in bitrateItems { m.state = (m === item) ? .on : .off }
        screen.sendBitrate(mbps * 1_000_000)
    }
    @objc func selectResolution(_ item: NSMenuItem) {
        guard let raw = item.representedObject as? String, let mode = ResolutionMode(rawValue: raw) else { return }
        if customizeStream({ $0.resolutionMode = raw }) {
            let (w, h) = targetResolution(raw)
            screen.sendGeometry(w, h)
            return
        }
        useCustomSettings()
        resolutionMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: "ResolutionMode")
        for m in resolutionItems { m.state = (m === item) ? .on : .off }
        let (w, h) = targetResolution()
        screen.sendGeometry(w, h)
    }
    @objc func toggleFast(_ item:NSMenuItem) {
        fastFullScreen.toggle()
        UserDefaults.standard.set(fastFullScreen,forKey:"FastFullScreen")
        item.state=fastFullScreen ? .on : .off
        updateSync()
    }
    func windowDidEnterFullScreen(_ notification: Notification) { fullScreen=true; updateSync() }
    func windowWillExitFullScreen(_ notification: Notification) { fullScreen=false; updateSync() }
    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenus()
        window = NSWindow(contentRect: NSRect(x:0,y:0,width:1100,height:516),
            styleMask:[.titled,.resizable,.closable,.miniaturizable], backing:.buffered, defer:false)
        window.title = "DankRelay"
        if panelCheck { window.title = "DankRelay · Panel check" }
        window.delegate = self
        window.acceptsMouseMovedEvents = true
        screen.captureChanged = { [weak self] captured in
            self?.sessionUI.captured = captured
            self?.status.stringValue = captured ? "Mouse captured  ·  ⌃⌥G to release" : "Mouse released"
        }
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width:520,height:300)
        window.collectionBehavior = .fullScreenPrimary
        screen.device = MTLCreateSystemDefaultDevice()
        screen.isPaused = true
        screen.enableSetNeedsDisplay = true
        screen.delegate = self
        screen.wantsLayer = true
        screen.layer?.backgroundColor = NSColor.black.cgColor
        if let layer = screen.layer as? CAMetalLayer {
            layer.maximumDrawableCount = 3
            if noSync { layer.displaySyncEnabled = false }
        }
        gamepad.onLine = { [weak self] line in
            guard let self, self.currentHost?.isWindows != true else { return }
            self.screen.sendGamepad(line)
        }
        gamepad.start()
        let root = window.contentView!
        hud.isHidden=true
        hud.font = .monospacedDigitSystemFont(ofSize:12,weight:.medium)
        hud.textColor = .white
        hud.usesSingleLineMode=false
        hud.lineBreakMode = .byWordWrapping
        hud.maximumNumberOfLines=2
        hud.toolTip="Video and lossless updates received · image payload bitrate\nP95 time between presentations · median time from complete update to presentation"
        hud.wantsLayer=true
        hud.layer?.backgroundColor=NSColor.black.withAlphaComponent(0.78).cgColor
        hud.layer?.cornerRadius=6
        hud.alignment = .center
        screen.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(screen)
        root.addSubview(hud)
        hud.translatesAutoresizingMaskIntoConstraints=false
        NSLayoutConstraint.activate([
            hud.topAnchor.constraint(equalTo:screen.topAnchor,constant:10),
            hud.trailingAnchor.constraint(equalTo:screen.trailingAnchor,constant:-10),
            hud.widthAnchor.constraint(equalToConstant:340),
            hud.heightAnchor.constraint(equalToConstant:38),
            screen.topAnchor.constraint(equalTo:root.topAnchor),
            screen.leadingAnchor.constraint(equalTo:root.leadingAnchor),
            screen.trailingAnchor.constraint(equalTo:root.trailingAnchor),
            screen.bottomAnchor.constraint(equalTo:root.bottomAnchor)])
        if interactive {
            installSession(in: root)
            installHub()
        }
        window.center()
        if interactive {
            UpdateManager.shared.host = { [weak self] in self?.currentHost }
            UpdateManager.shared.startSchedule()
        }
        if CommandLine.arguments.contains("--hud-test") {
            hud.verify()
            if let item=overlayItem {
                toggleHUD(item)
                hud.show(true)
                root.layoutSubtreeIfNeeded()
                let point=NSPoint(x:hud.frame.midX,y:hud.frame.midY)
                precondition(item.state == .on && root.hitTest(point) === screen)
                toggleHUD(item)
                precondition(hud.isHidden && item.state == .off)
            }
            print("HUD passed: counters, idle, hit testing and menu")
            exit(0)
        }
        if latencyTest {
            window.title="DankRelay · Input timing"
            window.minSize=NSSize(width:310,height:180)
            window.setContentSize(testLarge ? NSSize(width:1720,height:772) : NSSize(width:360,height:200))
            window.alphaValue=1
            if testLarge || testFullScreen {
                window.center()
                window.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps:true)
            } else {
                window.level = .floating
                window.orderFrontRegardless()
            }
            if testFullScreen { window.toggleFullScreen(nil) }
            if let layer=screen.layer as? CAMetalLayer {
                print("Presentation sync",layer.displaySyncEnabled,"opaque",layer.isOpaque,
                      "fullscreen",testFullScreen,"large",testLarge,
                      "Hz",window.screen?.maximumFramesPerSecond ?? -1)
            } else { print("No Metal layer") }
            toggle()
            DispatchQueue.main.asyncAfter(deadline:.now()+25) {
                print("Latency timeout",self.latency!.ready.count,self.status.stringValue)
                self.applicationWillTerminate(Notification(name:NSApplication.willTerminateNotification))
                exit(1)
            }
        } else if testing {
            window.orderBack(nil)
            testConnection()
        } else {
            showHub()
            NSApp.activate(ignoringOtherApps:true)
            if CommandLine.arguments.contains("--connect-now"), HostProfile.validTarget(defaultRemoteHost), let hub {
                open(hub.host(for: defaultRemoteHost))
            }
        }
    }
    func testConnection() {
        attempts += 1
        draws = 0
        toggle()
        if plasma {
            DispatchQueue.main.asyncAfter(deadline:.now()+5) { self.refreshDesktop() }
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+8) {
            print("Window session \(self.attempts): \(self.draws) draws, \(self.status.stringValue)")
            if let sound=self.renderer?.canvas.audio {
                print("Audio blocks",sound.packets,"starts",sound.starts,"dropped",sound.dropped,
                      "after first second",sound.steadyDrops,"rendered",sound.rendered)
                if sound.packets<200 || !sound.rendered || sound.starts>20 { exit(1) }
            }
            guard self.active?.isRunning == true, self.draws >= 1,
                  let canvas = self.renderer?.canvas, canvas.frames >= 1,
                  !plasma || (canvas.resets>=1 && canvas.frames>=2)
            else { self.applicationWillTerminate(Notification(name:NSApplication.willTerminateNotification)); exit(1) }
            self.toggle()
            if self.attempts == 2 { NSApp.terminate(nil) }
            else { self.testConnection() }
        }
    }
    private func present(_ frame:FrameUpdate) {
        renderer?.frame=frame
        let size=CGSize(width:frame.width,height:frame.height)
        if screen.canvasSize != size {
            screen.canvasSize=size
            fitWindow()
        }
        let tracking=showHUD || hud.report != nil
        if tracking {
            hud.record(frame)
            pendingReceipt=frame.receivedAt
        }
        screen.draw()
        if tracking { pendingReceipt=nil }
    }
    func draw(in view: MTKView) {
        guard let renderer=renderer ?? frozen, let drawable = view.currentDrawable else { return }
        do {
            if showHUD || hud.report != nil, let receipt=pendingReceipt {
                hud.track(drawable,received:receipt)
            }
            if !panelCheck && !latencyTest && !testing {
                presenter?.trackPresented(drawable)
            }
            if let timing=renderer.canvas.audio?.presentation,let stamp=renderer.frame?.videoTime {
                drawable.addPresentedHandler { frame in
                    timing.displayed(stamp,at:frame.presentedTime)
                }
            }
            if let latency {
                try latency.submit(renderer.canvas,drawable,screen) {
                    try renderer.draw(drawable.texture,drawable:drawable)
                    return renderer.probeCommand
                }
            } else { try renderer.draw(drawable.texture,drawable:drawable) }
            draws += 1
        }
        catch { status.stringValue = error.localizedDescription }
    }
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { view.needsDisplay = true }
    func windowDidResignKey(_ notification: Notification) { screen.reset(); gamepad.reset() }
    func windowDidBecomeKey(_ notification: Notification) {
        if renderer != nil { window.makeFirstResponder(screen) }
    }
    @objc func swapKeys(_ sender:NSMenuItem) {
        screen.reset()
        screen.swap.toggle()
        sender.state = screen.swap ? .on : .off
    }
    @objc func toggleNaturalScroll(_ sender:NSMenuItem) {
        screen.naturalScroll.toggle()
        UserDefaults.standard.set(screen.naturalScroll, forKey: "NaturalScroll")
        sender.state = screen.naturalScroll ? .on : .off
    }
    @objc func refreshDesktop() { screen.refresh() }
    @objc func endSession() {
        if let currentHost { confirmEnd(currentHost) }
    }
    // After a drop, try again with growing pauses for about five minutes.
    func reconnect(_ reason:String) -> Bool {
        if connectedAt>0 && ProcessInfo.processInfo.systemUptime-connectedAt>10 { failures=0 }
        guard !testing, !latencyTest, !panelCheck, connectedAt>0 || failures>0, failures<32 else { return false }
        let delay=min(10.0,pow(2.0,Double(failures)))
        failures+=1
        let work=DispatchWorkItem { [weak self] in
            self?.retry=nil
            self?.connect()
        }
        retry=work
        showRecovery(reason, delay: delay)
        DispatchQueue.main.asyncAfter(deadline:.now()+delay,execute:work)
        return true
    }
    @objc func toggle() {
        if active != nil || retry != nil { stop(); return }
        failures=0
        connect()
    }
    func stop() {
        retry?.cancel()
        retry=nil
        autoTune.sheet?.dismissProbe()
        autoTune.sheet = nil
        failures=0
        gamepad.reset()
        screen.attach(nil)
        presenter?.cancel()
        presenter=nil
        if let task=active, task.isRunning { task.terminate() }
        active=nil; renderer=nil; frozen=nil
        hud.disconnect()
        health.reset()
        screen.isHidden=true
        status.quietly("Disconnected")
        cover(nil)
        linkChanged(nil)
        updateSync()
    }
    func connect(afterProbe: Bool = false, sshOnly: Bool = false) {
        connectedAt=0
        presentWindow()
        if failures == 0 { cover(.connecting) }
        linkChanged(failures == 0 ? .connecting : .reconnecting)
        let remoteHost = currentHost?.sshTarget ?? defaultRemoteHost
        guard !remoteHost.isEmpty else {
            status.quietly("Enter a valid SSH host")
            return
        }
        if let host = currentHost, !host.isWindows, host.autoMode,
           !testing && !latencyTest && !panelCheck {
            if let profile = cachedProfile(remoteHost) {
                applyProfile(profile)
            } else if !afterProbe && failures == 0 {
                runProbe(host, automatic: true, sshOnly: sshOnly)
                return
            } else {
                applyProfile(.fallback)
            }
        }
        let (targetW, targetH) = targetResolution(overrides?.resolutionMode)
        if interactive {
            // Take the desktop's shape now rather than when its first frame lands.
            screen.canvasSize = CGSize(width: targetW, height: targetH)
            fitWindow()
        }
        let host = currentHost
        let useAV1 = host?.isWindows != true && (overrides?.preferAV1 ?? preferAV1)
        let useQuic = !sshOnly && (overrides?.preferQUIC ?? preferQUIC) && !panelCheck && !latencyTest &&
            !CommandLine.arguments.contains("--ssh")
        sessionUI.triedQUIC = useQuic
        let maxBitrateMbps = min(100, max(1, overrides?.maxBitrateMbps ?? self.maxBitrateMbps))
        let desktop = host?.bridge
        let isPlasma = desktop.map { $0 == .plasma } ?? plasma
        let useAudio = isPlasma && !panelCheck && !latencyTest
        let task = session(false, host: remoteHost, av1: useAV1, quic: useQuic,
                           width: targetW, height: targetH, desktop: desktop)
        let log = StderrRingBuffer()
        sessionLog = log
        sessionMessage = ""
        lastIssue = nil
        let initiallyMuted=muted
        let buffered = !panelCheck && !latencyTest && !testing
        let frames=FramePresenter { [weak self] frame in
            guard let self, self.active === task else { return }
            self.present(frame)
        }
        presenter=frames
        active = task
        status.quietly("Connecting to \(remoteHost)…")
        DispatchQueue.global(qos:.userInitiated).async { [self] in
            var result = "Desktop session ended"
            var dropped=false
            do {
                let canvas = try Canvas()
                canvas.pipeline = isPlasma && !CommandLine.arguments.contains("--serial")
                if useAudio {
                    let sound=DesktopAudio()
                    sound.setMuted(initiallyMuted)
                    sound.onError = { [weak self] in
                        DispatchQueue.main.async {
                            if self?.active === task { self?.status.stringValue="Desktop audio unavailable" }
                        }
                    }
                    canvas.audio=sound
                    if !initiallyMuted { sound.prepare() }
                }
                defer { canvas.audio?.stop() }
                let display = try Renderer(canvas)
                guard DispatchQueue.main.sync(execute: { self.active === task }) else { return }
                canvas.clipboardError = { [weak self] in
                    DispatchQueue.main.async {
                        if self?.active === task { self?.status.stringValue="Clipboard transfer failed" }
                    }
                }
                canvas.onClipboard = { [weak self] text in
                    DispatchQueue.main.async {
                        if self?.active === task { self?.screen.receiveClipboard(text) }
                    }
                }
                let input=(task.standardInput as! Pipe).fileHandleForWriting
                var activeQuic: QuicSession?
                var attached=false
                let until=ProcessInfo.processInfo.systemUptime+180
                let initialCmd = "\(useAV1 ? "V1" : "V0")\nG\(targetW) \(targetH)\nM\(maxBitrateMbps * 1_000_000)\n"
                try run(task, canvas, tryQuic: useQuic, log: log, onTransport: { q in
                    activeQuic = q
                    let view = self.screen
                    if let q {
                        canvas.echo = { view.echo($0, via: q.sendControl) }
                        q.sendControl(Data(initialCmd.utf8))
                    } else {
                        canvas.echo = { view.echo($0, to: input) }
                        try? input.write(contentsOf: Data(initialCmd.utf8))
                    }
                }) {
                    let frame=FrameUpdate(canvas)
                    if attached && buffered {
                        try frames.submit(frame)
                        return
                    }
                    let sample = panelCheck && ProcessInfo.processInfo.systemUptime < until
                        ? try canvas.panelSample() : nil
                    try DispatchQueue.main.sync {
                        guard self.active === task else { throw Failure("Disconnected") }
                        if !attached {
                            self.renderer = display
                            self.frozen = nil
                            self.connectedAt=ProcessInfo.processInfo.systemUptime
                            let fallback = useQuic && activeQuic == nil
                            self.monitorHealth(canvas, fallback: fallback)
                            self.hud.show(self.showHUD)
                            self.screen.isHidden = false
                            self.updateSync()
                            self.sessionUI.hasAudio = useAudio
                            self.cover(nil)
                            self.linkChanged(.live)
                            if let host = self.currentHost { self.hub?.connected(host) }
                            if let q = activeQuic {
                                self.screen.attachWriter(q.sendControl)
                            } else {
                                self.screen.attach(input)
                            }
                            self.window.makeFirstResponder(self.screen)
                            self.status.quietly("Connected")
                            if fallback { self.status.stringValue = "QUIC unavailable, using SSH" }
                        }
                        if let sample { self.screen.sendPanelSample(sample) }
                        self.present(frame)
                    }
                    attached=true
                }
            } catch {
                result=error.localizedDescription
                dropped = !(error is Detached)
            }
            frames.cancel()
            let message = result, lost = dropped
            let issue = ConnectionDiagnostic.classify(log.snapshot(afterExit: true) + "\n" + message,
                                                      exitCode: log.exitCode, host: remoteHost, profile: host)
            DispatchQueue.main.async {
                guard self.active === task else { return }
                self.screen.attach(nil)
                self.presenter=nil
                // Keep the last picture for the hub and behind the reconnect message.
                if self.interactive, self.renderer != nil {
                    self.frozen = self.renderer
                    if let host = self.currentHost {
                        self.hub?.remember(self.snapshot(), of: host)
                        self.sessionUI.glimpse = self.hub?.glimpses[host.id]
                    }
                }
                self.renderer = nil
                self.hud.disconnect()
                self.health.reset()
                self.screen.isHidden = self.frozen == nil
                self.active = nil
                self.status.quietly(message)
                self.updateSync()
                guard lost else {
                    self.linkChanged(nil)
                    self.cover(.ended(message))
                    return
                }
                guard !self.testing, !panelCheck, !latencyTest else { return }
                self.sessionMessage = message
                self.handleFailure(issue)
            }
        }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) {
        if interactive, let currentHost { hub?.remember(snapshot(), of: currentHost) }
        quitting = true
        presenter?.cancel()
        if let hubShortcut { NSEvent.removeMonitor(hubShortcut) }
        screen.reset()
        if let task = active, task.isRunning { task.terminate() }
    }
}

signal(SIGPIPE,SIG_IGN)
#if CONNECTION_UI_TESTS
try MainActor.assumeIsolated { try testConnectionUI() }
#else
if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--swap-update" {
    UpdateManager.swapBundle(at: CommandLine.arguments[2])
} else if CommandLine.arguments.contains("--tile-test") {
    do { try verify(stdin:true,tiles:true) } catch { print(error.localizedDescription); exit(1) }
} else if CommandLine.arguments.contains("--replay-test") {
    do { try verify(stdin:true) } catch { print(error.localizedDescription); exit(1) }
} else if CommandLine.arguments.contains("--motion-test") || CommandLine.arguments.contains("--av-test") {
    do { try verifyMotion() } catch { print(error.localizedDescription); exit(1) }
} else if CommandLine.arguments.contains("--input-test") {
    do { try verifyInput() } catch { print(error.localizedDescription); exit(1) }
} else if CommandLine.arguments.contains("--verify") {
    do { try verify() } catch { print(error.localizedDescription); exit(1) }
} else {
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        let delegate = Viewer()
        app.setActivationPolicy(.regular)
        app.delegate = delegate
        app.run()
    }
}
#endif
