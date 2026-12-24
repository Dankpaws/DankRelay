import MetalKit

// Physical macOS virtual key -> Linux evdev (US layout). Command stays on macOS.
let evdev: [UInt16:Int] = [
    0:30,1:31,2:32,3:33,4:35,5:34,6:44,7:45,8:46,9:47,11:48,
    12:16,13:17,14:18,15:19,16:21,17:20,18:2,19:3,20:4,21:5,22:7,23:6,
    24:13,25:10,26:8,27:12,28:9,29:11,30:27,31:24,32:22,33:26,34:23,
    35:25,36:28,37:38,38:36,39:40,40:37,41:39,42:43,43:51,44:53,45:49,
    46:50,47:52,48:15,49:57,50:41,51:14,53:1,56:42,57:58,58:56,59:29,
    60:54,61:100,62:97,65:83,67:55,69:78,71:69,75:98,76:96,78:74,82:82,
    83:79,84:80,85:81,86:75,87:76,88:77,89:71,91:72,92:73,
    96:63,97:64,98:65,99:61,100:66,101:67,103:87,109:68,111:88,114:110,
    115:102,116:104,117:111,118:62,119:107,120:60,121:109,122:59,
    123:105,124:106,125:108,126:103
]

final class RemoteScreen: MTKView {
    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }
    private let writer = DispatchQueue(label:"DankRelay.input",qos:.userInteractive)
    var swap = plasma
    var naturalScroll = UserDefaults.standard.object(forKey: "NaturalScroll") as? Bool ?? true
    var notice: ((String)->Void)?
    private var linuxCopy: Int?
    private var board = NSPasteboard.general
    func receiveClipboard(_ text: String) {
        board.clearContents()
        board.setString(text, forType: .string)
        linuxCopy = board.changeCount
    }
    private var monitor: Any?
    func installShortcuts() {
        guard plasma, monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching:[.keyDown,.keyUp,.flagsChanged]) {
            [weak self] e in
            guard let self, self.sink != nil, self.window?.isKeyWindow == true,
                  self.window?.firstResponder === self else { return e }
            if e.type == .flagsChanged { self.flagsChanged(with:e); return nil }
            if e.type == .keyUp {
                if self.held.contains(e.keyCode) { self.keyUp(with:e); return nil }
                return e
            }
            if e.modifierFlags.contains(.command) {
                if !self.swap || [12,48,49].contains(e.keyCode) { return e }
                self.keyDown(with:e)
                return nil
            }
            return e
        }
    }
    func refresh() {
        reset()
        send("F")
    }
    func sendPanelSample(_ sample:String) { send(sample) }
    func sendCodec(_ av1:Bool) { send(av1 ? "V1" : "V0") }
    func sendGeometry(_ w:Int, _ h:Int) { send("G\(w) \(h)") }
    func sendBitrate(_ bps:Int) { send("M\(bps)") }
    func sendGamepad(_ line:String) { send(line) }
    func sendHistory(_ fields:[Int]) {
        send("H "+fields.map(String.init).joined(separator:" "))
    }
    func probeKey() { send("K17 1\nK17 0") }
    func probeCapture() { send("R0 0") }
    func modifier(_ key:UInt16) -> Int? {
        if swap {
            switch key {
            case 55: return 29
            case 54: return 97
            case 59: return 125
            case 62: return 126
            default: break
            }
        }
        return evdev[key]
    }
    private var sink: ((Data) -> Void)?
    private var tracking: NSTrackingArea?
    private var held = Set<UInt16>()
    private var wheel = [0.0,0.0]
    private(set) var captured = false
    var captureChanged: ((Bool)->Void)?

    func attach(_ handle: FileHandle?) {
        if let handle {
            attachWriter { try? handle.write(contentsOf: $0) }
        } else {
            attachWriter(nil)
        }
    }
    func attachWriter(_ write: ((Data) -> Void)?) {
        reset()
        sink = write
    }
    // Safe off the main thread: the serial writer keeps lines whole.
    func echo(_ stamp:UInt64,to handle:FileHandle) {
        writer.async { try? handle.write(contentsOf:Data("E\(stamp)\n".utf8)) }
    }
    func echo(_ stamp:UInt64,via write:@escaping (Data)->Void) {
        writer.async { write(Data("E\(stamp)\n".utf8)) }
    }
    private func send(_ line: String) {
        guard let sink else { return }
        writer.async { sink(Data((line+"\n").utf8)) }
    }
    func reset() {
        if captured {
            CGAssociateMouseAndMouseCursorPosition(1)
            NSCursor.unhide()
            captured = false
            captureChanged?(false)
        }
        held.removeAll()
        wheel = [0,0]
        send("U")
    }
    func toggleCapture() {
        if captured { reset(); return }
        guard sink != nil, window?.isKeyWindow == true else { return }
        window?.makeFirstResponder(self)
        reset()
        if CGAssociateMouseAndMouseCursorPosition(0) == .success {
            NSCursor.hide()
            captured = true
            captureChanged?(true)
        }
    }
    override func resignFirstResponder() -> Bool { reset(); return true }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect:.zero,options:[.activeInKeyWindow,.mouseMoved,.inVisibleRect],
                                  owner:self,userInfo:nil)
        addTrackingArea(area)
        tracking = area
    }
    var canvasSize = CGSize(width: defaultWidth, height: defaultHeight)
    static func position(_ p: CGPoint, _ size: CGSize,
                         canvas: CGSize = CGSize(width: defaultWidth, height: defaultHeight)) -> (Int,Int)? {
        let scale = min(size.width/canvas.width,size.height/canvas.height)
        guard scale>0 else { return nil }
        let x = (p.x-size.width/2)/scale+canvas.width/2
        let y = (p.y-size.height/2)/scale+canvas.height/2
        guard x>=0 && y>=0 && x<canvas.width && y<canvas.height else { return nil }
        return (Int(x),Int(y))
    }
    @discardableResult private func move(_ e:NSEvent) -> Bool {
        if captured {
            if e.deltaX != 0 || e.deltaY != 0 { send("R\(e.deltaX) \(e.deltaY)") }
        } else {
            guard let (x,y) = Self.position(convert(e.locationInWindow,from:nil),bounds.size,canvas:canvasSize)
            else { return false }
            send("A\(x) \(y)")
        }
        return true
    }
    override func mouseMoved(with e:NSEvent) { move(e) }
    override func mouseDragged(with e:NSEvent) { move(e) }
    override func rightMouseDragged(with e:NSEvent) { move(e) }
    override func otherMouseDragged(with e:NSEvent) { move(e) }
    private func button(_ e:NSEvent,_ press:Bool) {
        if press { window?.makeFirstResponder(self) }
        if move(e) || !press { send("B\(e.buttonNumber) \(press ? 1 : 0)") }
    }
    override func mouseDown(with e:NSEvent) { button(e,true) }
    override func mouseUp(with e:NSEvent) { button(e,false) }
    override func rightMouseDown(with e:NSEvent) { button(e,true) }
    override func rightMouseUp(with e:NSEvent) { button(e,false) }
    override func otherMouseDown(with e:NSEvent) { button(e,true) }
    override func otherMouseUp(with e:NSEvent) { button(e,false) }
    override func scrollWheel(with e:NSEvent) {
        let sign = naturalScroll ? -1.0 : 1.0
        if e.hasPreciseScrollingDeltas {
            for (i,d) in [e.scrollingDeltaY,e.scrollingDeltaX].enumerated() {
                let v = Double(d) * sign
                if abs(v) >= 0.05 { send(String(format: "P%d %.2f", i, v)) }
            }
            return
        }
        for (i,d) in [e.scrollingDeltaY,e.scrollingDeltaX].enumerated() {
            wheel[i] += Double(d) * sign
            let steps = Int(wheel[i])
            wheel[i] -= Double(steps)
            if steps != 0 { send("W\(i) \(steps)") }
        }
    }
    override func flagsChanged(with e:NSEvent) {
        let flags: [UInt16:NSEvent.ModifierFlags] =
            [56:.shift,60:.shift,58:.option,61:.option,59:.control,62:.control,55:.command,54:.command]
        guard let code = modifier(e.keyCode) else { return }
        if code==58 { send("K58 1\nK58 0"); return }
        guard let flag = flags[e.keyCode] else { return }
        let press = e.modifierFlags.contains(flag) && !held.contains(e.keyCode)
        if press { held.insert(e.keyCode) } else { held.remove(e.keyCode) }
        send("K\(code) \(press ? 1 : 0)")
    }
    override func keyDown(with e:NSEvent) {
        if e.isARepeat || (!swap && e.modifierFlags.contains(.command)) { return }
        if e.keyCode==5 && e.modifierFlags.contains([.control,.option]) {
            toggleCapture()
            return
        }
        guard let code=evdev[e.keyCode] else { return }
        if plasma && e.modifierFlags.contains(swap ? .command : .control)
            && !e.modifierFlags.contains(.option) && [7,8,9].contains(e.keyCode) {
            // Never send a paste as a bare V if focus changed with a modifier down.
            guard held.contains(where:{ [29,97].contains(modifier($0) ?? 0) }) else { return }
            if code==46 || code==45 { linuxCopy=board.changeCount }
            if code==47 && linuxCopy != board.changeCount {
                guard let text=board.string(forType:.string), !text.isEmpty,
                      text.utf8.count<=262144, !text.utf8.contains(0) else {
                    notice?("Paste requires Mac text up to 256 KiB")
                    return
                }
                send("C"+Data(text.utf8).base64EncodedString())
                return
            }
        }
        held.insert(e.keyCode)
        send("K\(code) 1")
    }
    override func keyUp(with e:NSEvent) {
        if held.remove(e.keyCode) != nil, let code=evdev[e.keyCode] { send("K\(code) 0") }
    }
    // In-process test events go only to the throwaway SDL session.
    func testShortcuts() throws {
        let output=Pipe()
        attach(output.fileHandleForWriting)
        board=NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); board = .general; attach(nil) }
        let text="relay ✓\nsecond line"
        board.setString(text,forType:.string)
        func event(_ type:NSEvent.EventType,_ key:UInt16,_ flags:NSEvent.ModifierFlags) throws {
            guard let e=NSEvent.keyEvent(with:type,location:.zero,modifierFlags:flags,timestamp:0,
                windowNumber:0,context:nil,characters:"",charactersIgnoringModifiers:"",
                isARepeat:false,keyCode:key) else { throw Failure("No shortcut event") }
            if type == .flagsChanged { flagsChanged(with:e) }
            else if type == .keyDown { keyDown(with:e) }
            else { keyUp(with:e) }
        }
        try event(.flagsChanged,55,.command)
        for key:UInt16 in [9,8,9] {
            try event(.keyDown,key,.command)
            try event(.keyUp,key,.command)
        }
        try event(.flagsChanged,55,[])
        try event(.flagsChanged,59,.control)
        try event(.flagsChanged,59,[])
        writer.sync {}
        try output.fileHandleForWriting.close()
        let expected="K29 1\nC"+Data(text.utf8).base64EncodedString()+"\nK46 1\nK46 0\nK47 1\nK47 0\nK29 0\nK125 1\nK125 0\n"
        guard output.fileHandleForReading.readDataToEndOfFile()==Data(expected.utf8)
        else { throw Failure("Unexpected shortcut output") }
        print("Verified Command, Control, Mac paste and Linux copy/paste")
    }
    func exercise(_ phase:String) throws {
        if phase=="ready" {
            guard let (x,y)=Self.position(CGPoint(x:600,y:390),CGSize(width:1720,height:1000)),
                  x==1200 && y==500,
                  Self.position(.zero,CGSize(width:1720,height:1000)) == nil
            else { throw Failure("Letterbox mapping failed") }
            send("A\(x) \(y)")
            send("B0 1\nB0 0")
            for type in [NSEvent.EventType.keyDown,.keyUp] {
                guard let event=NSEvent.keyEvent(with:type,location:.zero,modifierFlags:[],timestamp:0,
                    windowNumber:0,context:nil,characters:"w",charactersIgnoringModifiers:"w",
                    isARepeat:false,keyCode:13) else { throw Failure("Test event unavailable") }
                if type == .keyDown { keyDown(with:event) } else { keyUp(with:event) }
            }
            send("W0 -1\nW0 -1\nW0 -1")
        } else {
            send("R30 -10\nR30 -10")
        }
        send(".")
        writer.sync {}
    }
}

func verifyInput() throws {
    _ = NSApplication.shared
    let screen=RemoteScreen()
    if plasma { try screen.testShortcuts() }
    let task=Process(), input=Pipe(), reply=Pipe()
    task.executableURL=URL(fileURLWithPath:"/usr/bin/ssh")
    task.arguments=["-T","-o","BatchMode=yes","-o","StrictHostKeyChecking=yes",
        "-o","ConnectTimeout=6",defaultRemoteHost,"dbus-run-session","--","python3",
        ".local/share/dankrelay/desktop1/input_test.py","--remote"]
    task.standardInput=input
    task.standardOutput=reply
    task.standardError=FileHandle.nullDevice
    try task.run()
    defer { if task.isRunning { task.terminate() } }
    screen.attach(input.fileHandleForWriting)
    var text=""
    while let part=try reply.fileHandleForReading.read(upToCount:1), !part.isEmpty {
        if part.first==10 {
            print(text)
            if text=="ready" || text=="locked" {
                Thread.sleep(forTimeInterval:0.35)
                try screen.exercise(text)
            }
            text=""
        } else { text += String(decoding:part,as:UTF8.self) }
    }
    task.waitUntilExit()
    guard task.terminationStatus==0 else { throw Failure("Remote SDL test failed") }
}
