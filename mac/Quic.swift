import CryptoKit
import Foundation
import Network
import Security

// Authenticated, cert-pinned QUIC transport using Apple's Network.framework.
// Splits traffic across 3 independent QUIC streams (control bidi, audio uni,
// video uni) so packet loss on video never head-of-line blocks audio or input.
final class QuicSession {
    private let queue = DispatchQueue(label: "dankrelay.quic")
    private let videoQueue = DispatchQueue(label: "dankrelay.quic.video")
    private let audioQueue = DispatchQueue(label: "dankrelay.quic.audio")
    private let group: NWConnectionGroup
    private var ctrl: NWConnection?
    private let videoPipe = Pipe()
    private let lock = NSLock()
    private var closed = false
    private var _detached = false

    var detached: Bool {
        lock.lock(); defer { lock.unlock() }
        return _detached
    }
    var videoHandle: FileHandle { videoPipe.fileHandleForReading }
    var onAudio: ((Double, Data, Bool) -> Void)?
    var onAudioOff: (() -> Void)?
    var onClipboard: ((String) -> Void)?
    var onClipboardError: (() -> Void)?

    private init(_ group: NWConnectionGroup) {
        self.group = group
    }

    private static let hexDigits = Array("0123456789abcdef".utf8)

    private static func hex(_ digest: SHA256.Digest) -> String {
        String(unsafeUninitializedCapacity: 64) { bytes in
            var i = 0
            for byte in digest {
                bytes[i] = hexDigits[Int(byte >> 4)]
                bytes[i + 1] = hexDigits[Int(byte & 15)]
                i += 2
            }
            return i
        }
    }

    static func connect(host: String, port: UInt16, fingerprint: String, token: String,
                        timeout: Double = 1.8) -> QuicSession? {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return nil }
        let quic = NWProtocolQUIC.Options(alpn: ["dankrelay-1"])
        quic.direction = .bidirectional
        quic.initialMaxStreamsBidirectional = 8
        quic.initialMaxStreamsUnidirectional = 8
        quic.initialMaxData = 16 * 1024 * 1024
        quic.initialMaxStreamDataBidirectionalLocal = 4 * 1024 * 1024
        quic.initialMaxStreamDataBidirectionalRemote = 4 * 1024 * 1024
        quic.initialMaxStreamDataUnidirectional = 8 * 1024 * 1024

        let verifyQueue = DispatchQueue(label: "dankrelay.quic.tls")
        sec_protocol_options_set_verify_block(quic.securityProtocolOptions, { _, trust, complete in
            let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
            guard let chain = SecTrustCopyCertificateChain(secTrust) as? [SecCertificate],
                  let leaf = chain.first else { complete(false); return }
            let der = SecCertificateCopyData(leaf) as Data
            let fp = hex(SHA256.hash(data: der))
            complete(fp == fingerprint)
        }, verifyQueue)

        let params = NWParameters(quic: quic)
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: nwPort)
        let group = NWConnectionGroup(with: NWMultiplexGroup(to: endpoint), using: params)
        let session = QuicSession(group)

        let readySem = DispatchSemaphore(value: 0)
        var authed = false, videoReady = false, finished = false
        let gate = NSLock()
        func checkDone(_ failed: Bool = false) {
            gate.lock()
            let signal = !finished && (failed || (authed && videoReady))
            if signal { finished = true }
            gate.unlock()
            if signal { readySem.signal() }
        }

        group.newConnectionHandler = { conn in
            conn.start(queue: session.queue)
            session.classifyStream(conn) {
                gate.lock(); videoReady = true; gate.unlock()
                checkDone()
            }
        }

        group.stateUpdateHandler = { state in
            switch state {
            case .ready:
                guard let ctrl = NWConnection(from: group) else { checkDone(true); return }
                session.ctrl = ctrl
                ctrl.start(queue: session.queue)
                ctrl.send(content: Data("AUTH \(token)\n".utf8), completion: .contentProcessed { err in
                    if err != nil { checkDone(true); return }
                    session.readControlHandshake(ctrl) { ok in
                        if ok {
                            gate.lock(); authed = true; gate.unlock()
                            checkDone()
                        } else {
                            checkDone(true)
                        }
                    }
                })
            case .failed, .cancelled:
                checkDone(true)
                session.close()
            default:
                break
            }
        }

        group.start(queue: session.queue)
        if readySem.wait(timeout: .now() + timeout) == .success {
            gate.lock()
            let ok = authed && videoReady
            gate.unlock()
            if ok { return session }
        }
        session.close()
        return nil
    }

    private func readControlHandshake(_ conn: NWConnection, _ done: @escaping (Bool) -> Void) {
        var buf = Data()
        func step() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, err in
                guard let self, err == nil else { done(false); return }
                if let data { buf.append(data) }
                if let nl = buf.firstIndex(of: 10) {
                    let line = String(decoding: buf[..<nl], as: UTF8.self)
                    buf.removeSubrange(...nl)
                    guard line == "OK" else { done(false); return }
                    done(true)
                    self.readControlLoop(conn, initial: buf)
                    return
                }
                if isComplete || buf.count > 128 { done(false); return }
                step()
            }
        }
        step()
    }

    private static func compact(_ buffer: inout Data, _ readPos: inout Int) {
        let consumed = readPos - buffer.startIndex
        if readPos == buffer.endIndex {
            buffer = Data()
        } else if consumed >= 65536 && consumed * 2 >= buffer.count {
            buffer.removeSubrange(buffer.startIndex..<readPos)
        } else {
            return
        }
        readPos = buffer.startIndex
    }

    private func readControlLoop(_ conn: NWConnection, initial: Data) {
        var buf = initial
        var readPos = buf.startIndex
        func drain() {
            defer { Self.compact(&buf, &readPos) }
            while let nl = buf[readPos...].firstIndex(of: 10) {
                let line = buf[readPos..<nl]
                readPos = nl + 1
                let isClip = line.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                    bytes.starts(with: "clip ".utf8)
                }
                if isClip {
                    if let data = Data(base64Encoded: line.dropFirst(5)),
                       let text = String(data: data, encoding: .utf8) {
                        onClipboard?(text)
                    }
                    continue
                }
                switch String(decoding: line, as: UTF8.self) {
                case "detached":
                    lock.lock(); _detached = true; lock.unlock()
                    close()
                    return
                case "audio-off":
                    onAudioOff?()
                case "clipboard-error":
                    onClipboardError?()
                default:
                    break
                }
            }
        }
        drain()
        func step() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, err in
                guard let self else { return }
                if let data, !data.isEmpty {
                    buf.append(data)
                    drain()
                }
                if err != nil || isComplete {
                    self.close()
                    return
                }
                step()
            }
        }
        step()
    }

    private func classifyStream(_ conn: NWConnection, onVideo: @escaping () -> Void) {
        var buf = Data()
        func step() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, err in
                guard let self, err == nil else { return }
                if let data { buf.append(data) }
                if let nl = buf.firstIndex(of: 10) {
                    let kind = String(decoding: buf[..<nl], as: UTF8.self)
                    buf.removeSubrange(...nl)
                    if kind == "video" {
                        onVideo()
                        self.pumpVideo(conn, initial: buf)
                    } else if kind == "audio" {
                        self.audioQueue.async { self.pumpAudio(conn, initial: buf) }
                    }
                    return
                }
                if isComplete || buf.count > 64 { return }
                step()
            }
        }
        step()
    }

    private func pumpVideo(_ conn: NWConnection, initial: Data) {
        let writer = videoPipe.fileHandleForWriting
        func writeAsync(_ data: Data, completion: @escaping (Bool) -> Void) {
            if data.isEmpty { completion(true); return }
            videoQueue.async { [weak self] in
                guard let self else { completion(false); return }
                self.lock.lock()
                let isClosed = self.closed
                self.lock.unlock()
                if isClosed { completion(false); return }
                do { try writer.write(contentsOf: data); completion(true) }
                catch { completion(false) }
            }
        }
        func step() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, err in
                guard let self else { return }
                if let data, !data.isEmpty {
                    writeAsync(data) { ok in
                        if !ok { self.close(); return }
                        if err != nil || isComplete { self.close(); return }
                        self.queue.async { step() }
                    }
                    return
                }
                if err != nil || isComplete {
                    self.close()
                    return
                }
                step()
            }
        }
        writeAsync(initial) { ok in
            if !ok { self.close(); return }
            self.queue.async { step() }
        }
    }

    private static let silence = Data()
    private typealias AudioHeader = (stamp: UInt64, length: Int, isOpus: Bool)

    private static func audioHeader(_ bytes: Slice<UnsafeRawBufferPointer>) -> AudioHeader? {
        var i = bytes.startIndex
        func skipSpaces() {
            while i < bytes.endIndex && bytes[i] == 32 { i += 1 }
        }
        // Match split(separator: " ") and Swift integer parsing, including + and -0.
        func number() -> UInt64? {
            skipSpaces()
            guard i < bytes.endIndex else { return nil }
            let negative = bytes[i] == 45
            if negative || bytes[i] == 43 { i += 1 }
            let start = i
            var value: UInt64 = 0
            while i < bytes.endIndex && bytes[i] != 32 {
                let digit = bytes[i] &- 48
                guard digit < 10 else { return nil }
                let (product, overflow) = value.multipliedReportingOverflow(by: 10)
                let (sum, carry) = product.addingReportingOverflow(UInt64(digit))
                guard !overflow && !carry else { return nil }
                value = sum
                i += 1
            }
            guard i > start, !negative || value == 0 else { return nil }
            return value
        }

        skipSpaces()
        let isOpus = bytes[i...].starts(with: "opus ".utf8)
        guard isOpus || bytes[i...].starts(with: "pcm ".utf8) else { return nil }
        i += isOpus ? 5 : 4
        guard let stamp = number(), let n = number(),
              isOpus ? n <= 1275 : (n == 0 || n == 1920) else { return nil }
        skipSpaces()
        guard i == bytes.endIndex else { return nil }
        return (stamp, Int(n), isOpus)
    }

    private func pumpAudio(_ conn: NWConnection, initial: Data) {
        var pending = initial
        var readPos = pending.startIndex
        var header: AudioHeader?
        func drain() {
            defer { Self.compact(&pending, &readPos) }
            while readPos < pending.endIndex {
                if header == nil {
                    guard let nl = pending[readPos...].firstIndex(of: 10) else { return }
                    let start = pending.startIndex
                    header = pending.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                        Self.audioHeader(bytes[(readPos - start)..<(nl - start)])
                    }
                    readPos = nl + 1
                }
                guard let (stamp, n, isOpus) = header else { continue }
                guard pending.endIndex - readPos >= n else { return }
                let payload = n == 0 ? Self.silence : pending[readPos..<(readPos + n)]
                readPos += n
                header = nil
                autoreleasepool { onAudio?(Double(stamp) / 1e9, payload, isOpus) }
            }
        }
        drain()
        func step() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, isComplete, err in
                guard self != nil else { return }
                if let data, !data.isEmpty {
                    pending.append(data)
                    drain()
                }
                if err != nil || isComplete { return }
                step()
            }
        }
        step()
    }

    func sendControl(_ data: Data) {
        queue.async { [weak self] in
            guard let self, !self.closed, let ctrl = self.ctrl else { return }
            ctrl.send(content: data, completion: .idempotent)
        }
    }

    func close() {
        lock.lock()
        if closed { lock.unlock(); return }
        closed = true
        lock.unlock()
        try? videoPipe.fileHandleForWriting.close()
        group.cancel()
    }
}
