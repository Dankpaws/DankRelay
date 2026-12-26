import Accelerate
import AVFoundation
import QuartzCore
import os

// Only the reader writes a checked-out buffer. A completion can run during
// player.stop(), so it returns just the slot and never touches DesktopAudio.
private final class AudioBufferPool: @unchecked Sendable {
    let buffers:[AVAudioPCMBuffer]
    private let lock=NSLock()
    private var available:[Int]

    init(format:AVAudioFormat) {
        buffers=(0..<16).compactMap { _ in
            AVAudioPCMBuffer(pcmFormat:format,frameCapacity:480)
        }
        available=Array(buffers.indices)
    }
    func take() -> Int? {
        lock.lock(); defer { lock.unlock() }
        return available.popLast()
    }
    func recycle(_ slot:Int) {
        lock.lock(); defer { lock.unlock() }
        available.append(slot)
    }
}

// The Metal callback only needs this timing measurement. Keep the player and
// decoder on the stream reader, even if presentation finishes after disconnect.
final class PresentationClock: Sendable {
    private let offset = OSAllocatedUnfairLock<Double?>(initialState: nil)
    var delay: Double? { offset.withLock { $0 } }

    func displayed(_ host: Double, at local: Double) {
        guard local > 0 else { return }
        let age = local - host
        offset.withLock { value in
            if let old = value, abs(old - age) < 0.1 { value = old * 0.9 + age * 0.1 }
            else { value = age }
        }
    }
}

// All scheduling is on the stream reader. The bridge uses one monotonic clock for both tracks.
final class DesktopAudio {
    private let engine=AVAudioEngine(), player=AVAudioPlayerNode()
    private let format:AVAudioFormat
    private let pool:AudioBufferPool
    private let silence:AVAudioPCMBuffer?
    private var opusFormat:AVAudioFormat?
    private var opusDecoder:AVAudioConverter?
    private var opusPacket:AVAudioCompressedBuffer?
    private let lock=NSLock()
    private let audioLock=NSLock()
    let presentation = PresentationClock()
    private var floorOffset=Double.infinity, next=0.0
    private var disabled=false
    private var muted=false
    private(set) var packets=0,starts=0,dropped=0
    private var intervalDrops=0
    func takeDrops() -> Int {
        lock.lock(); defer { lock.unlock() }
        let n=intervalDrops
        intervalDrops=0
        return n
    }
    private var first=0.0
    private(set) var steadyDrops=0
    var onError:(()->Void)?
    init() {
        let format=AVAudioFormat(standardFormatWithSampleRate:48000,channels:2)!
        self.format=format
        pool=AudioBufferPool(format:format)
        silence=AVAudioPCMBuffer(pcmFormat:format,frameCapacity:480)
        if let silence {
            silence.frameLength=480
            for c in 0..<2 { silence.floatChannelData![c].update(repeating:0,count:480) }
        }
        engine.attach(player)
        if #available(macOS 27.0,*) {
            do { try engine.connectNode(player,to:engine.mainMixerNode,format:format) }
            catch { disabled=true }
        } else { engine.connect(player,to:engine.mainMixerNode,format:format) }
        if CommandLine.arguments.contains("--window-test") { player.volume=0 }
    }
    func prepare() {
        if disabled { onError?(); return }
        do { try engine.start() }
        catch { disabled=true; onError?() }
    }
    var rendered:Bool {
        guard let time=player.lastRenderTime,
              let playback=player.playerTime(forNodeTime:time) else { return false }
        return playback.sampleTime>0
    }
    func setMuted(_ value:Bool) {
        lock.lock(); muted=value; lock.unlock()
    }
    func stop() {
        audioLock.lock(); defer { audioLock.unlock() }
        stopLocked()
    }
    private func stopLocked() {
        player.stop()
        engine.stop()
        opusDecoder=nil
        opusPacket=nil
        next=0
    }
    private func decodeOpus(_ data:Data, into block:AVAudioPCMBuffer) -> Bool {
        if opusDecoder==nil {
            var desc=AudioStreamBasicDescription(mSampleRate:48000,mFormatID:kAudioFormatOpus,
                mFormatFlags:0,mBytesPerPacket:0,mFramesPerPacket:480,mBytesPerFrame:0,
                mChannelsPerFrame:2,mBitsPerChannel:0,mReserved:0)
            guard let src=AVAudioFormat(streamDescription:&desc),
                  let conv=AVAudioConverter(from:src,to:format) else { return false }
            opusFormat=src
            opusDecoder=conv
            opusPacket=AVAudioCompressedBuffer(format:src,packetCapacity:1,maximumPacketSize:1275)
        }
        guard let conv=opusDecoder, let pkt=opusPacket, data.count<=1275 else { return false }
        data.copyBytes(to:pkt.data.assumingMemoryBound(to:UInt8.self),count:data.count)
        pkt.byteLength=UInt32(data.count)
        pkt.packetCount=1
        pkt.packetDescriptions![0]=AudioStreamPacketDescription(mStartOffset:0,
            mVariableFramesInPacket:480,mDataByteSize:UInt32(data.count))
        var sent=false
        var error:NSError?
        block.frameLength=0
        let status=conv.convert(to:block,error:&error) { _,state in
            if sent { state.pointee = .noDataNow; return nil }
            sent=true
            state.pointee = .haveData
            return pkt
        }
        return status != .error && sent
    }
    private func convertPCM(_ data:Data, into block:AVAudioPCMBuffer) {
        block.frameLength=480
        let out=block.floatChannelData!
        func convert(_ samples:UnsafePointer<Int16>) {
            var scale:Float=1.0/32768
            for c in 0..<2 {
                vDSP_vflt16(samples+c,2,out[c],1,480)
                vDSP_vsmul(out[c],1,&scale,out[c],1,480)
            }
        }
        // Both macOS architectures are little-endian. Data slices can start
        // on an odd byte, so only reinterpret naturally aligned samples.
        data.withUnsafeBytes { (bytes:UnsafeRawBufferPointer) in
            let pcm=UnsafeRawBufferPointer(rebasing:bytes[..<1920])
            if Int(bitPattern:pcm.baseAddress!) % MemoryLayout<Int16>.alignment == 0 {
                pcm.withMemoryRebound(to:Int16.self) { convert($0.baseAddress!) }
            } else {
                withUnsafeTemporaryAllocation(of:Int16.self,capacity:960) { scratch in
                    UnsafeMutableRawBufferPointer(scratch).copyMemory(from:pcm)
                    convert(scratch.baseAddress!)
                }
            }
        }
    }
    func receive(_ host:Double,_ data:Data,opus:Bool=false) {
        audioLock.lock(); defer { audioLock.unlock() }
        guard !disabled else { return }
        lock.lock()
        let silent=muted
        lock.unlock()
        if silent {
            if engine.isRunning { stopLocked() }
            return
        }
        guard opus || data.isEmpty || data.count>=1920 else { return }
        let video = presentation.delay
        let now=CACurrentMediaTime()
        if first==0 { first=now }
        floorOffset=min(floorOffset+0.000002,now-host)
        let delay=min(0.045,max(0.022,(video ?? (floorOffset+0.025))-floorOffset))
        let desired=host+floorOffset+delay
        if desired<now-0.025 || (next>now+0.05 && next>desired+0.025) {
            dropped+=1
            lock.lock(); intervalDrops+=1; lock.unlock()
            if now-first>1 { steadyDrops+=1 }
            return
        }
        let starting = !engine.isRunning
        if starting {
            do { try engine.start() }
            catch { disabled=true; onError?(); return }
        }
        let slot:Int?
        let block:AVAudioPCMBuffer
        if data.isEmpty {
            guard let silence else { return }
            slot=nil
            block=silence
        } else {
            slot=pool.take()
            if let slot { block=pool.buffers[slot] }
            else {
                // Overflow buffers are owned by the player and never grow the pool.
                guard let extra=AVAudioPCMBuffer(pcmFormat:format,frameCapacity:480) else { return }
                block=extra
            }
            if opus {
                let decoded=decodeOpus(data,into:block)
                guard decoded && block.frameLength>0 else {
                    if let slot { pool.recycle(slot) }
                    if !decoded { disabled=true; onError?() }
                    return
                }
            } else { convertPCM(data,into:block) }
        }
        // Engine startup and decoding can consume a significant part of the lead time.
        let current=starting || (opus && !data.isEmpty) ? CACurrentMediaTime() : now
        let restart=next<current-0.004 || desired-next>0.045
        if restart {
            player.stop()
            next=max(current+0.020,desired)
        }
        let duration=Double(block.frameLength)/48000.0
        if let slot {
            player.scheduleBuffer(block,completionCallbackType:.dataConsumed) { [pool] _ in
                pool.recycle(slot)
            }
        } else { player.scheduleBuffer(block) }
        if restart {
            let start=AVAudioTime(hostTime:AVAudioTime.hostTime(forSeconds:next))
            if #available(macOS 27.0,*) {
                do { try player.playAudio(at:start) }
                catch { disabled=true; onError?(); return }
            } else { player.play(at:start) }
            starts+=1
        }
        next+=duration
        packets+=1
    }
}
