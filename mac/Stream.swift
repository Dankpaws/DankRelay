import Darwin
import Foundation
import VideoToolbox
import Metal
import QuartzCore
import zlib

let defaultWidth = 3440, defaultHeight = 1440
struct Failure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
// The host closed this viewer on purpose. Do not reconnect.
struct Detached: LocalizedError {
    var errorDescription: String? { "Desktop ended or opened in another viewer" }
}
private func check(_ status: OSStatus) throws {
    if status != noErr { throw Failure("VideoToolbox error \(status)") }
}

// Ranges borrow the access unit only during decode.
private func units(_ bytes: UnsafeBufferPointer<UInt8>) throws -> [Range<Int>] {
    var result = [Range<Int>](), start: Int?, zeros = 0
    for (i, byte) in bytes.enumerated() {
        if byte == 1 && zeros >= 2 {
            if let start { result.append(start..<(i - zeros)) }
            start = i + 1
        }
        zeros = byte == 0 ? zeros + 1 : 0
    }
    guard let start, start < bytes.count else { throw Failure("Invalid HEVC access unit") }
    result.append(start..<bytes.count)
    guard result.allSatisfy({ $0.count >= 2 }) else { throw Failure("Truncated HEVC unit") }
    return result
}

// Minimal big-endian bitreader for AV1 Sequence Header OBUs.
private struct BitReader {
    let bytes: UnsafeBufferPointer<UInt8>
    var bit = 0
    mutating func read(_ count: Int) throws -> Int {
        guard count >= 0 && bit + count <= bytes.count * 8 else { throw Failure("Truncated AV1 header") }
        var value = 0
        for _ in 0..<count {
            value = (value << 1) | Int((bytes[bit >> 3] >> (7 - (bit & 7))) & 1)
            bit += 1
        }
        return value
    }
    mutating func skip(_ count: Int) throws {
        guard count >= 0 && bit + count <= bytes.count * 8 else { throw Failure("Truncated AV1 header") }
        bit += count
    }
    mutating func skipUVLC() throws {
        var zeros = 0
        while try read(1) == 0 {
            zeros += 1
            if zeros >= 32 { return }
        }
        try skip(zeros)
    }
}

// Parse one AV1 temporal unit into ISO BMFF sample bytes (no temporal delimiter)
// and an optional av1C configuration record when a Sequence Header OBU is present.
private func parseAV1(_ bytes: UnsafeBufferPointer<UInt8>, sample: inout Data) throws -> Data? {
    var seqObu: Range<Int>?
    var seqPayload: Range<Int>?
    var i = 0
    while i < bytes.count {
        let hdr = bytes[i]
        let obuType = (hdr >> 3) & 0x0F
        let hasExt = (hdr & 0x04) != 0
        let hasSize = (hdr & 0x02) != 0
        var j = i + 1 + (hasExt ? 1 : 0)
        guard j <= bytes.count else { throw Failure("Truncated AV1 OBU header") }
        let end: Int
        if hasSize {
            var size = 0, shift = 0
            while true {
                guard j < bytes.count, shift < 32 else { throw Failure("Invalid AV1 OBU size") }
                let b = bytes[j]; j += 1
                size |= Int(b & 0x7F) << shift
                if (b & 0x80) == 0 { break }
                shift += 7
            }
            end = j + size
            guard end <= bytes.count else { throw Failure("Truncated AV1 OBU payload") }
        } else {
            end = bytes.count
        }
        if obuType == 1 && seqObu == nil {
            seqObu = i..<end
            seqPayload = j..<end
        }
        if obuType != 2 { // Strip Temporal Delimiter OBU for ISO BMFF / VideoToolbox.
            sample.append(bytes.baseAddress!.advanced(by: i), count: end - i)
        }
        i = end
    }
    guard !sample.isEmpty else { throw Failure("Empty AV1 sample") }
    guard let seqObu, let seqPayload else { return nil }
    var r = BitReader(bytes: UnsafeBufferPointer(rebasing: bytes[seqPayload]))
    let profile = try r.read(3)
    _ = try r.read(1) // still_picture
    let reduced = try r.read(1)
    var level0 = 0, tier0 = 0
    if reduced == 1 {
        level0 = try r.read(5)
    } else {
        var decModel = 0, bufDelayLen = 0
        if try r.read(1) == 1 { // timing_info_present_flag
            try r.skip(64)
            if try r.read(1) == 1 { try r.skipUVLC() }
            decModel = try r.read(1)
            if decModel == 1 {
                bufDelayLen = try r.read(5)
                try r.skip(42)
            }
        }
        let initDelay = try r.read(1)
        let opCount = try r.read(5)
        for op in 0...opCount {
            try r.skip(12)
            let level = try r.read(5)
            let tier = level > 7 ? try r.read(1) : 0
            if op == 0 { level0 = level; tier0 = tier }
            if decModel == 1, try r.read(1) == 1 { try r.skip(2 * (bufDelayLen + 1) + 1) }
            if initDelay == 1, try r.read(1) == 1 { try r.skip(4) }
        }
    }
    let wBits = try r.read(4)
    let hBits = try r.read(4)
    try r.skip(wBits + 1 + hBits + 1)
    if reduced == 0, try r.read(1) == 1 { try r.skip(7) }
    try r.skip(3)
    if reduced == 0 {
        try r.skip(4)
        let orderHint = try r.read(1)
        if orderHint == 1 { try r.skip(2) }
        let chooseScreen = try r.read(1)
        let forceScreen = chooseScreen == 1 ? 2 : try r.read(1)
        if forceScreen > 0, try r.read(1) == 0 { try r.skip(1) }
        if orderHint == 1 { try r.skip(3) }
    }
    try r.skip(3)
    let highBit = try r.read(1)
    let twelveBit = (profile == 2 && highBit == 1) ? try r.read(1) : 0
    let mono = (profile == 1) ? 0 : try r.read(1)
    var cp = 2, tc = 2, mc = 2
    if try r.read(1) == 1 {
        cp = try r.read(8); tc = try r.read(8); mc = try r.read(8)
    }
    let subX: Int, subY: Int, pos: Int
    if mono == 1 {
        try r.skip(1)
        (subX, subY, pos) = (1, 1, 0)
    } else if cp == 1 && tc == 13 && mc == 0 {
        (subX, subY, pos) = (0, 0, 0)
    } else {
        try r.skip(1)
        if profile == 0 { (subX, subY) = (1, 1) }
        else if profile == 1 { (subX, subY) = (0, 0) }
        else if twelveBit == 1 {
            subX = try r.read(1)
            subY = subX == 1 ? try r.read(1) : 0
        } else { (subX, subY) = (1, 0) }
        pos = (subX == 1 && subY == 1) ? try r.read(2) : 0
    }
    var av1C = Data([
        0x81,
        UInt8((profile << 5) | level0),
        UInt8((tier0 << 7) | (highBit << 6) | (twelveBit << 5) | (mono << 4) | (subX << 3) | (subY << 2) | pos),
        0x00,
    ])
    av1C.append(contentsOf: bytes[seqObu])
    return av1C
}

final class Decoder {
    private var format: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var codec: String?
    private var decWidth = 0, decHeight = 0
    private(set) var bitDepth = 8
    deinit { if let session { VTDecompressionSessionInvalidate(session) } }

    private func openSession(_ format: CMVideoFormatDescription, width: Int, height: Int) throws {
        guard CMVideoFormatDescriptionGetDimensions(format).width == width,
              CMVideoFormatDescriptionGetDimensions(format).height == height else {
            throw Failure("Unexpected stream size")
        }
        let spec = [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true] as CFDictionary
        let attrs: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary]
        try check(VTDecompressionSessionCreate(allocator: nil, formatDescription: format,
            decoderSpecification: spec, imageBufferAttributes: attrs as CFDictionary,
            outputCallback: nil, decompressionSessionOut: &session))
        if let session {
            VTSessionSetProperty(session,key:kVTDecompressionPropertyKey_RealTime,value:kCFBooleanTrue)
        }
        decWidth = width; decHeight = height
    }

    private func configureHEVC(_ bytes: UnsafeBufferPointer<UInt8>, _ nals: [Range<Int>],
                               width: Int, height: Int) throws {
        let sets = try (32...34).map { type -> Range<Int> in
            guard let set = nals.first(where: { Int((bytes[$0.lowerBound] >> 1) & 63) == type }) else {
                throw Failure("Missing HEVC parameter set")
            }
            return set
        }
        let ptrs = sets.map { bytes.baseAddress!.advanced(by: $0.lowerBound) }
        try check(CMVideoFormatDescriptionCreateFromHEVCParameterSets(
            allocator: nil, parameterSetCount: 3, parameterSetPointers: ptrs,
            parameterSetSizes: sets.map { $0.count }, nalUnitHeaderLength: 4,
            extensions: nil, formatDescriptionOut: &format))
        guard let format else { throw Failure("No HEVC format") }
        try openSession(format, width: width, height: height)
    }

    private func configureAV1(_ av1C: Data, width: Int, height: Int) throws {
        let ext = [kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: ["av1C": av1C]] as CFDictionary
        try check(CMVideoFormatDescriptionCreate(allocator: nil, codecType: kCMVideoCodecType_AV1,
            width: Int32(width), height: Int32(height), extensions: ext, formatDescriptionOut: &format))
        guard let format else { throw Failure("No AV1 format") }
        try openSession(format, width: width, height: height)
    }

    // CoreMedia gets its own copy below, so this storage can be reused immediately.
    private var sample = Data()
    func decode(_ kind: String, width: Int, height: Int, _ bytes: UnsafeBufferPointer<UInt8>) throws -> CVPixelBuffer {
        if codec != kind || decWidth != width || decHeight != height {
            if let session { VTDecompressionSessionInvalidate(session) }
            session = nil; format = nil
        }
        codec = kind
        sample.removeAll(keepingCapacity: true)
        sample.reserveCapacity(bytes.count)
        if kind == "A" {
            let config = try parseAV1(bytes, sample: &sample)
            if session == nil {
                guard let av1C = config else { throw Failure("Missing AV1 sequence header") }
                bitDepth = (av1C.count > 2 && (av1C[2] & 0x40) != 0) ? 10 : 8
                try configureAV1(av1C, width: width, height: height)
            }
        } else {
            let nals = try units(bytes)
            if session == nil {
                bitDepth = 8
                try configureHEVC(bytes, nals, width: width, height: height)
            }
            for nal in nals where !(32...34).contains((bytes[nal.lowerBound] >> 1) & 63) {
                var size = UInt32(nal.count).bigEndian
                withUnsafeBytes(of: &size) { sample.append(contentsOf: $0) }
                sample.append(bytes.baseAddress!.advanced(by: nal.lowerBound), count: nal.count)
            }
        }
        guard !sample.isEmpty else { throw Failure("Empty sample") }
        guard let session, let format else { throw Failure("No video decoder") }
        var block: CMBlockBuffer?
        try check(CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil,
            blockLength: sample.count, blockAllocator: nil, customBlockSource: nil,
            offsetToData: 0, dataLength: sample.count, flags: 0, blockBufferOut: &block))
        guard let block else { throw Failure("Empty sample") }
        try sample.withUnsafeBytes { p in
            try check(CMBlockBufferReplaceDataBytes(with: p.baseAddress!, blockBuffer: block,
                                                     offsetIntoDestination: 0, dataLength: p.count))
        }
        var buffer: CMSampleBuffer?
        try check(CMSampleBufferCreateReady(allocator: nil, dataBuffer: block,
            formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 0,
            sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: [sample.count],
            sampleBufferOut: &buffer))
        guard let buffer else { throw Failure("Invalid sample") }
        var image: CVPixelBuffer?
        var status: OSStatus = 0
        // Synchronous output: the next patch must apply to this exact reference.
        try check(VTDecompressionSessionDecodeFrame(session, sampleBuffer: buffer, flags: [],
            infoFlagsOut: nil) { code, _, frame, _, _ in
                status = code
                image = frame
            })
        try check(status)
        guard let image else { throw Failure("Decoder did not return a frame") }
        return image
    }
}

final class Canvas {
    let device: MTLDevice
    let queue: MTLCommandQueue
    private(set) var texture: MTLTexture
    private(set) var width: Int
    private(set) var height: Int
    private var cache: CVMetalTextureCache?
    private var decoder = Decoder()
    private(set) var frames = 0, patches = 0
    private(set) var resets = 0

    private static func makeTexture(_ device: MTLDevice, _ w: Int, _ h: Int) throws -> MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: w, height: h, mipmapped: false)
        desc.storageMode = .shared
        desc.usage = .shaderRead
        guard let t = device.makeTexture(descriptor: desc) else { throw Failure("Metal texture failed") }
        return t
    }

    init(width w: Int = defaultWidth, height h: Int = defaultHeight) throws {
        guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue() else {
            throw Failure("Metal unavailable")
        }
        device = d; queue = q; width = w; height = h
        texture = try Self.makeTexture(d, w, h)
        try check(CVMetalTextureCacheCreate(nil, nil, device, nil, &cache))
    }

    private func resize(_ w: Int, _ h: Int) throws {
        guard w != width || h != height else { return }
        waitForReadback()
        texture = try Self.makeTexture(device, w, h)
        width = w; height = h
    }

    // One producer. Only the completion handler for this slot can release it
    // after submission, even when video and tile commands alternate.
    private final class Slot {
        let available = DispatchSemaphore(value: 1)
        var upload: MTLBuffer?
    }
    private let slots = [Slot(), Slot()]
    private var nextSlot = 0

    private func update(_ kind: String, _ rect: MTLRegion, _ bytes: UnsafeBufferPointer<UInt8>) throws {
        var image: CVPixelBuffer?
        var wrapped: CVMetalTexture?
        var source: MTLTexture?
        if kind == "V" || kind == "A" {
            try resize(rect.size.width, rect.size.height)
            let frame = try decoder.decode(kind, width: width, height: height, bytes)
            image = frame
            guard let cache else { throw Failure("No decoder texture cache") }
            if frames > 0 && frames % 120 == 0 { CVMetalTextureCacheFlush(cache, 0) }
            try check(CVMetalTextureCacheCreateTextureFromImage(nil, cache, frame, nil,
                .bgra8Unorm, width, height, 0, &wrapped))
            guard let wrapped, let src = CVMetalTextureGetTexture(wrapped) else {
                throw Failure("No decoder texture")
            }
            source = src
        }

        let slot = slots[nextSlot]
        let available = slot.available
        available.wait()
        var submitted = false
        defer { if !submitted { available.signal() } }
        errorLock.lock()
        let previous = renderError
        errorLock.unlock()
        if let previous { throw previous }
        if source == nil && (slot.upload?.length ?? 0) < bytes.count {
            slot.upload = device.makeBuffer(length: bytes.count, options: .storageModeShared)
            guard slot.upload != nil else { throw Failure("Tile upload failed") }
        }
        guard let cmd = queue.makeCommandBuffer(), let blit = cmd.makeBlitCommandEncoder()
        else { throw Failure("Metal command failed") }
        if let source {
            blit.copy(from: source, to: texture)
            frames += 1
        } else {
            let src = slot.upload!
            memcpy(src.contents(), bytes.baseAddress!, bytes.count)
            blit.copy(from: src, sourceOffset: 0, sourceBytesPerRow: rect.size.width*4,
                sourceBytesPerImage: bytes.count, sourceSize: rect.size, to: texture,
                destinationSlice: 0, destinationLevel: 0, destinationOrigin: rect.origin)
            patches += 1
        }
        blit.endEncoding()
        if pipeline {
            let keep = (image, wrapped)
            cmd.addCompletedHandler { [weak self] result in
                withExtendedLifetime(keep) {}
                if let error = result.error, let self {
                    self.errorLock.lock()
                    self.renderError = error
                    self.errorLock.unlock()
                }
                available.signal()
            }
            nextSlot = (nextSlot + 1) % slots.count
            submitted = true
            lastUpdate = cmd
            cmd.commit()
            return
        }
        cmd.commit()
        withExtendedLifetime((image, wrapped)) { cmd.waitUntilCompleted() }
        if let error = cmd.error { throw error }
    }

    var clipboardError: (() -> Void)?
    var onClipboard: ((String) -> Void)?
    var audio:DesktopAudio?
    var videoTime:Double?
    private var stamp:UInt64?
    // Return each record's host timestamp on arrival so the host can fit its bitrate.
    var echo:((UInt64)->Void)?
    var receivedAt=0.0, payloadSize=0
    var hostElapsed=0.0, updateMS=0.0
    var pipeline=false
    private let errorLock=NSLock()
    private var renderError:Error?
    private var lastUpdate:MTLCommandBuffer?
    func waitForReadback() { lastUpdate?.waitUntilCompleted() }
    var lastVideo=false
    private(set) var videoCodec="HEVC"
    var audioCodec:String?
    var transport="SSH"
    // Diagnostic only: count sharp horizontal changes and dark pixels, never save pixels.
    func panelSample() -> String {
        waitForReadback()
        var pixels=[UInt8](repeating:0,count:width*32*4)
        texture.getBytes(&pixels,bytesPerRow:width*4,
            from:MTLRegionMake2D(0,height-32,width,32),mipmapLevel:0)
        var edges=0, dark=0, previous=0
        for i in stride(from:0,to:pixels.count,by:4) {
            let y = 16+((47*Int(pixels[i+2])+157*Int(pixels[i+1])+16*Int(pixels[i]))>>8)
            if i%(width*4) != 0 && abs(y-previous)>38 { edges+=1 }
            if y<72 { dark+=1 }
            previous=y
        }
        return "P\(frames+patches) \(edges) \(dark*100/(32*width))"
    }
    var verifyTile: ((MTLRegion, UnsafeBufferPointer<UInt8>) throws -> Void)?
    func consume(_ input: FileHandle, present: () throws -> Void) throws {
        try consume(read: { dst in
            var count: Int
            repeat {
                count = Darwin.read(input.fileDescriptor, dst.baseAddress, dst.count)
            } while count < 0 && errno == EINTR
            return count
        }, present: present)
    }

    func consume(read: (UnsafeMutableRawBufferPointer) throws -> Int, present: () throws -> Void) throws {
        let chunk = 262144, maxPayload = 16777216
        var pending = [UInt8](repeating: 0, count: chunk)
        var pixels = [UInt8]()
        var offset = 0, limit = 0, seq = 0
        // Only [offset, limit) is live. Read directly into the unused tail.
        func refill() throws {
            if offset == limit {
                offset = 0
                limit = 0
            } else if offset >= chunk {
                limit -= offset
                pending.withUnsafeMutableBytes { dst in
                    let base = dst.baseAddress!
                    memmove(base, base.advanced(by: offset), limit)
                }
                offset = 0
            }
            if limit == pending.count {
                // A maximum-size record may start just below the compaction threshold.
                let growth = min(limit, maxPayload + chunk - limit)
                guard growth > 0 else { throw Failure("Oversized record") }
                pending.append(contentsOf: repeatElement(UInt8(0), count: growth))
            }
            let end = min(pending.count, limit + chunk)
            let count = try pending.withUnsafeMutableBytes { dst in
                try read(UnsafeMutableRawBufferPointer(rebasing: dst[limit..<end]))
            }
            guard count > 0 && count <= end - limit else { throw Failure("Stream interrupted") }
            limit += count
        }
        func readHeader() throws -> String {
            var scanned = 0
            while true {
                if let end = pending[(offset + scanned)..<limit].firstIndex(of: 10) {
                    guard end - offset <= 360000 else { throw Failure("Invalid header") }
                    let line = String(decoding: pending[offset..<end], as: UTF8.self)
                    offset = end + 1
                    return line
                }
                scanned = limit - offset
                if scanned > 360000 { throw Failure("Oversized header") }
                try refill()
            }
        }
        while true {
            let line = try readHeader()
            if line.hasPrefix("clip ") {
                if let data = Data(base64Encoded: String(line.dropFirst(5))),
                   let text = String(data: data, encoding: .utf8) {
                    onClipboard?(text)
                }
                continue
            }
            guard line.count <= 128 else { throw Failure("Invalid header") }
            if line=="detached" { throw Detached() }
            if line=="quic-fallback" { continue }
            if line=="audio-off" { audio?.onError?(); continue }
            if line.hasPrefix("measure "),let value=Double(line.dropFirst(8)) {
                hostElapsed=value/1e6
                continue
            }
            if line.hasPrefix("clock ") || line.hasPrefix("pcm ") || line.hasPrefix("opus ") {
                let parts=line.split(separator:" ")
                guard parts.count>=2, let stamp=UInt64(parts[1]) else { throw Failure("Invalid clock") }
                let time=Double(stamp)/1e9
                if parts[0]=="clock" { videoTime=time; self.stamp=stamp; continue }
                let isOpus = parts[0]=="opus"
                audioCodec = isOpus ? "Opus" : "PCM"
                guard parts.count==3, let n=Int(parts[2]),
                      isOpus ? (0...1275).contains(n) : (n==0 || n==1920) else {
                    throw Failure("Invalid audio record")
                }
                while limit - offset < n { try refill() }
                autoreleasepool { audio?.receive(time,Data(pending[offset..<(offset + n)]),opus:isOpus) }
                offset += n
                continue
            }
            if line == "clipboard-error" { clipboardError?(); continue }
            if line == "complete" && frames > 0 { return }
            if line == "reset" && seq > 0 {
                seq = 0
                resets += 1
                decoder = Decoder()
                continue
            }
            let f = line.split(separator: " ")
            guard f.count == 7, Int(f[0]) == seq, let x = Int(f[2]), let y = Int(f[3]),
                  let w = Int(f[4]), let h = Int(f[5]), let n = Int(f[6]),
                  (1...maxPayload).contains(n),
                  (((f[1] == "V" || f[1] == "A") && x == 0 && y == 0 &&
                    (640...7680).contains(w) && (480...4320).contains(h)) ||
                   (seq > 0 && (1...width).contains(w) && (1...height).contains(h) &&
                    (0...width-w).contains(x) && (0...height-h).contains(y) &&
                    w*h <= width*height/16 &&
                    ((f[1] == "T" && n == w*h*4) || (f[1] == "Z" && n < w*h*4))))
            else { throw Failure("Invalid stream record \(seq)") }
            while limit - offset < n { try refill() }
            if let sent=self.stamp { echo?(sent); self.stamp=nil }
            receivedAt=CACurrentMediaTime()
            payloadSize=n
            let received=ProcessInfo.processInfo.systemUptime
            func apply(_ payload: UnsafeBufferPointer<UInt8>) throws {
                let region=MTLRegionMake2D(x,y,w,h)
                try update(String(f[1]), region, payload)
                lastVideo = f[1] == "V" || f[1] == "A"
                if lastVideo {
                    videoCodec = f[1] == "A" ? (decoder.bitDepth == 10 ? "AV1 10b" : "AV1") : "HEVC"
                }
                updateMS=(ProcessInfo.processInfo.systemUptime-received)*1000
                try present()
                if f[1] != "V" && f[1] != "A" { try verifyTile?(region,payload) }
            }
            try autoreleasepool {
                try pending.withUnsafeBufferPointer { storage in
                    let payload = UnsafeBufferPointer(rebasing: storage[offset..<(offset + n)])
                    guard f[1] == "Z" else { return try apply(payload) }
                    let size = w * h * 4
                    if pixels.count < size { pixels = [UInt8](repeating: 0, count: size) }
                    var length = uLongf(size)
                    let status = pixels.withUnsafeMutableBufferPointer { dst in
                        uncompress(dst.baseAddress!, &length, payload.baseAddress!, uLong(n))
                    }
                    guard status == Z_OK, length == size else { throw Failure("Invalid compressed tile") }
                    try pixels.withUnsafeBufferPointer { try apply(UnsafeBufferPointer(rebasing: $0[..<size])) }
                }
            }
            offset += n
            seq += 1
        }
    }
}
