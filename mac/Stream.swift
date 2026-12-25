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

// Convert one Annex B access unit to length-prefixed HEVC samples.
private func units(_ bytes: [UInt8]) throws -> [[UInt8]] {
    var result = [[UInt8]](), start: Int?, zeros = 0
    for (i, byte) in bytes.enumerated() {
        if byte == 1 && zeros >= 2 {
            if let start { result.append(Array(bytes[start..<(i - zeros)])) }
            start = i + 1
        }
        zeros = byte == 0 ? zeros + 1 : 0
    }
    guard let start, start < bytes.count else { throw Failure("Invalid HEVC access unit") }
    result.append(Array(bytes[start...]))
    guard result.allSatisfy({ $0.count >= 2 }) else { throw Failure("Truncated HEVC unit") }
    return result
}

// Minimal big-endian bitreader for AV1 Sequence Header OBUs.
private struct BitReader {
    let bytes: [UInt8]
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
private func parseAV1(_ bytes: [UInt8], into sample: UnsafeMutableRawBufferPointer) throws
    -> (av1C: Data?, count: Int) {
    var count = 0
    var seqObu: [UInt8]?
    var seqPayload: [UInt8]?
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
            seqObu = Array(bytes[i..<end])
            seqPayload = Array(bytes[j..<end])
        }
        if obuType != 2 { // Strip Temporal Delimiter OBU for ISO BMFF / VideoToolbox.
            sample[count..<(count + end - i)].copyBytes(from: bytes[i..<end])
            count += end - i
        }
        i = end
    }
    guard count > 0 else { throw Failure("Empty AV1 sample") }
    guard let seqObu, let seqPayload else { return (nil, count) }
    var r = BitReader(bytes: seqPayload)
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
    av1C.append(contentsOf: seqObu)
    return (av1C, count)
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

    private func configureHEVC(_ nals: [[UInt8]], width: Int, height: Int) throws {
        let sets = try (32...34).map { type -> NSData in
            guard let bytes = nals.first(where: { Int(($0[0] >> 1) & 63) == type }) else {
                throw Failure("Missing HEVC parameter set")
            }
            return NSData(data: Data(bytes))
        }
        let ptrs = sets.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
        try withExtendedLifetime(sets) {
            try check(CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: nil, parameterSetCount: 3, parameterSetPointers: ptrs,
                parameterSetSizes: sets.map(\.length), nalUnitHeaderLength: 4,
                extensions: nil, formatDescriptionOut: &format))
        }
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

    // Decode is synchronous. Pack directly into one contiguous block and
    // describe only its populated prefix in the single-sample size table.
    private var block: CMBlockBuffer?
    private func sampleStorage(_ size: Int) throws -> UnsafeMutableRawBufferPointer {
        guard size > 0 else { throw Failure("Empty sample") }
        let capacity = block.map { CMBlockBufferGetDataLength($0) } ?? 0
        if size > capacity {
            var next: CMBlockBuffer?
            try check(CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil,
                blockLength: size, blockAllocator: nil, customBlockSource: nil,
                offsetToData: 0, dataLength: size, flags: kCMBlockBufferAssureMemoryNowFlag,
                blockBufferOut: &next))
            block = next
        }
        guard let block else { throw Failure("No sample storage") }
        var data: UnsafeMutablePointer<CChar>?
        try check(CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil,
            totalLengthOut: nil, dataPointerOut: &data))
        guard let data else { throw Failure("No sample bytes") }
        return UnsafeMutableRawBufferPointer(start: data, count: size)
    }

    func decode(_ kind: String, width: Int, height: Int, _ bytes: [UInt8]) throws -> CVPixelBuffer {
        if codec != kind || decWidth != width || decHeight != height {
            if let session { VTDecompressionSessionInvalidate(session) }
            session = nil; format = nil
        }
        codec = kind
        let sampleSize: Int
        if kind == "A" {
            let parsed = try parseAV1(bytes, into: sampleStorage(bytes.count))
            if session == nil {
                guard let av1C = parsed.av1C else { throw Failure("Missing AV1 sequence header") }
                bitDepth = (av1C.count > 2 && (av1C[2] & 0x40) != 0) ? 10 : 8
                try configureAV1(av1C, width: width, height: height)
            }
            sampleSize = parsed.count
        } else {
            let nals = try units(bytes)
            if session == nil { bitDepth = 8; try configureHEVC(nals, width: width, height: height) }
            let payload = nals.lazy.filter { !(32...34).contains(($0[0] >> 1) & 63) }
            sampleSize = payload.reduce(0) { $0 + 4 + $1.count }
            let storage = try sampleStorage(sampleSize)
            var offset = 0
            for nal in payload {
                storage.storeBytes(of: UInt32(nal.count).bigEndian, toByteOffset: offset, as: UInt32.self)
                offset += 4
                storage[offset..<(offset + nal.count)].copyBytes(from: nal)
                offset += nal.count
            }
        }
        guard let session, let format, let block else { throw Failure("No video decoder") }
        var buffer: CMSampleBuffer?
        try check(CMSampleBufferCreateReady(allocator: nil, dataBuffer: block,
            formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 0,
            sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: [sampleSize],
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
    private var texture: MTLTexture
    private var activeVideoImage: CVPixelBuffer?
    private var activeVideoTexture: CVMetalTexture?
    private let textureLock = NSLock()

    private var displayTexture: MTLTexture {
        activeVideoTexture.flatMap { CVMetalTextureGetTexture($0) } ?? texture
    }

    // A redraw can race the stream thread. Snapshot both owners with the texture.
    func displayTexture(for command: MTLCommandBuffer) -> MTLTexture {
        textureLock.lock()
        defer { textureLock.unlock() }
        retainVideo(until: command)
        return displayTexture
    }

    private func retainVideo(until command: MTLCommandBuffer) {
        guard let image = activeVideoImage, let wrapped = activeVideoTexture else { return }
        command.addCompletedHandler { _ in withExtendedLifetime((image, wrapped)) {} }
    }

    private func clearVideo() {
        activeVideoTexture = nil
        activeVideoImage = nil
    }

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
        // The incoming full frame replaces every pixel of the old canvas.
        lastUpdate?.waitUntilCompleted()
        texture = try Self.makeTexture(device, w, h)
        clearVideo()
        width = w; height = h
    }

    private func materializeVideo(_ cmd: MTLCommandBuffer, _ blit: MTLBlitCommandEncoder) {
        guard activeVideoTexture != nil else { return }
        retainVideo(until: cmd)
        blit.copy(from: displayTexture, to: texture)
        clearVideo()
    }

    func update(_ kind: String, _ rect: MTLRegion, _ bytes: [UInt8]) throws {
        if pipeline {
            errorLock.lock()
            let previous = renderError
            errorLock.unlock()
            if let previous { throw previous }
        }
        if kind == "V" || kind == "A" {
            let w = rect.size.width, h = rect.size.height
            let image = try decoder.decode(kind, width: w, height: h, bytes)
            var wrapped: CVMetalTexture?
            try check(CVMetalTextureCacheCreateTextureFromImage(nil, cache!, image, nil,
                .bgra8Unorm, w, h, 0, &wrapped))
            guard let wrapped, CVMetalTextureGetTexture(wrapped) != nil else {
                throw Failure("No decoder texture")
            }
            textureLock.lock()
            defer { textureLock.unlock() }
            try resize(w, h)
            activeVideoImage = image
            activeVideoTexture = wrapped
            frames += 1
            return
        }
        guard let src = device.makeBuffer(bytes: bytes, length: bytes.count, options: .storageModeShared)
        else { throw Failure("Tile upload failed") }
        textureLock.lock()
        defer { textureLock.unlock() }
        guard let cmd = queue.makeCommandBuffer(), let blit = cmd.makeBlitCommandEncoder()
        else { throw Failure("Metal command failed") }
        materializeVideo(cmd, blit)
        blit.copy(from: src, sourceOffset: 0, sourceBytesPerRow: rect.size.width*4,
            sourceBytesPerImage: bytes.count, sourceSize: rect.size, to: texture,
            destinationSlice: 0, destinationLevel: 0, destinationOrigin: rect.origin)
        patches += 1
        blit.endEncoding()
        if pipeline {
            slots.wait()
            cmd.addCompletedHandler { [weak self,slots] result in
                if let error=result.error,let self {
                    self.errorLock.lock()
                    self.renderError=error
                    self.errorLock.unlock()
                }
                slots.signal()
            }
            lastUpdate=cmd
            cmd.commit()
            return
        }
        cmd.commit()
        cmd.waitUntilCompleted()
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
    private let slots=DispatchSemaphore(value:2)
    private let errorLock=NSLock()
    private var renderError:Error?
    private var lastUpdate:MTLCommandBuffer?
    func readableTexture() throws -> MTLTexture {
        textureLock.lock()
        defer { textureLock.unlock() }
        if activeVideoTexture != nil {
            guard let cmd = queue.makeCommandBuffer(), let blit = cmd.makeBlitCommandEncoder()
            else { throw Failure("Metal command failed") }
            materializeVideo(cmd, blit)
            blit.endEncoding()
            lastUpdate = cmd
            cmd.commit()
        }
        lastUpdate?.waitUntilCompleted()
        if let error = lastUpdate?.error { throw error }
        return texture
    }
    var lastVideo=false
    private(set) var videoCodec="HEVC"
    var audioCodec:String?
    var transport="SSH"
    // Diagnostic only: count sharp horizontal changes and dark pixels, never save pixels.
    func panelSample() throws -> String {
        let texture = try readableTexture()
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
    var verifyTile: ((MTLRegion,[UInt8]) throws -> Void)?
    func consume(_ input: FileHandle, present: () throws -> Void) throws {
        var pending = Data(), seq = 0
        var chunk = [UInt8](repeating: 0, count: 65536)
        func read() throws {
            // Read what the pipe has now, even if it is just a small tile.
            var count: Int
            repeat {
                count = chunk.withUnsafeMutableBytes { Darwin.read(input.fileDescriptor,$0.baseAddress,$0.count) }
            } while count < 0 && errno == EINTR
            guard count > 0 else { throw Failure("Stream interrupted") }
            pending.append(contentsOf: chunk.prefix(count))
        }
        while true {
            while !pending.contains(10) {
                if pending.count > 360000 { throw Failure("Oversized header") }
                try read()
            }
            let end = pending.firstIndex(of: 10)!
            guard end - pending.startIndex <= 360000 else { throw Failure("Invalid header") }
            let line = String(decoding: pending[..<end], as: UTF8.self)
            pending.removeSubrange(...end)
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
                while pending.count<n { try read() }
                autoreleasepool { audio?.receive(time,Data(pending.prefix(n)),opus:isOpus) }
                pending.removeFirst(n)
                continue
            }
            if line == "clipboard-error" { clipboardError?(); continue }
            if line == "complete" && frames > 0 { return }
            if line == "reset" && seq > 0 {
                seq = 0
                resets += 1
                textureLock.lock()
                clearVideo()
                textureLock.unlock()
                decoder = Decoder()
                continue
            }
            let f = line.split(separator: " ")
            guard f.count == 7, Int(f[0]) == seq, let x = Int(f[2]), let y = Int(f[3]),
                  let w = Int(f[4]), let h = Int(f[5]), let n = Int(f[6]),
                  (1...16777216).contains(n),
                  (((f[1] == "V" || f[1] == "A") && x == 0 && y == 0 &&
                    (640...7680).contains(w) && (480...4320).contains(h)) ||
                   (seq > 0 && (1...width).contains(w) && (1...height).contains(h) &&
                    (0...width-w).contains(x) && (0...height-h).contains(y) &&
                    w*h <= width*height/16 &&
                    ((f[1] == "T" && n == w*h*4) || (f[1] == "Z" && n < w*h*4))))
            else { throw Failure("Invalid stream record \(seq)") }
            while pending.count < n { try read() }
            if let sent=self.stamp { echo?(sent); self.stamp=nil }
            receivedAt=CACurrentMediaTime()
            payloadSize=n
            let received=ProcessInfo.processInfo.systemUptime
            var payload = Array(pending.prefix(n))
            pending.removeFirst(n)
            if f[1] == "Z" {
                var length = uLongf(w*h*4)
                var pixels = [UInt8](repeating:0,count:w*h*4)
                guard uncompress(&pixels,&length,payload,uLong(n)) == Z_OK,
                      length == w*h*4 else { throw Failure("Invalid compressed tile") }
                payload = pixels
            }
            try autoreleasepool {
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
            seq += 1
        }
    }
}
