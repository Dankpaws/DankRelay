import AVFoundation
import QuartzCore

// All scheduling is on the stream reader. Only presentation feedback and the
// mute flag cross threads. The bridge uses one monotonic clock for both tracks.
final class DesktopAudio {
    private let engine=AVAudioEngine(), player=AVAudioPlayerNode()
    private let format=AVAudioFormat(standardFormatWithSampleRate:48000,channels:2)!
    private var opusFormat:AVAudioFormat?
    private var opusDecoder:AVAudioConverter?
    private var opusPacket:AVAudioCompressedBuffer?
    private let lock=NSLock()
    private let audioLock=NSLock()
    private var presentation:Double?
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
    func displayed(_ host:Double, at local:Double) {
        guard local>0 else { return }
        lock.lock(); defer { lock.unlock() }
        let age=local-host
        if let old=presentation,abs(old-age)<0.1 {
            presentation=old*0.9+age*0.1
        } else { presentation=age }
    }
    func stop() {
        audioLock.lock(); defer { audioLock.unlock() }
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
    func receive(_ host:Double,_ data:Data,opus:Bool=false) {
        audioLock.lock(); defer { audioLock.unlock() }
        guard !disabled else { return }
        let now=CACurrentMediaTime()
        if first==0 { first=now }
        lock.lock()
        let video=presentation, silent=muted
        lock.unlock()
        if silent {
            if engine.isRunning { stop() }
            return
        }
        floorOffset=min(floorOffset+0.000002,now-host)
        let delay=min(0.045,max(0.022,(video ?? (floorOffset+0.025))-floorOffset))
        let desired=host+floorOffset+delay
        if desired<now-0.025 || (next>now+0.05 && next>desired+0.025) {
            dropped+=1
            lock.lock(); intervalDrops+=1; lock.unlock()
            if now-first>1 { steadyDrops+=1 }
            return
        }
        if !engine.isRunning {
            do { try engine.start() }
            catch { disabled=true; onError?(); return }
        }
        guard let block=AVAudioPCMBuffer(pcmFormat:format,frameCapacity:480),
              let out=block.floatChannelData else { return }
        if data.isEmpty {
            block.frameLength=480
            for c in 0..<2 { out[c].update(repeating:0,count:480) }
        } else if opus {
            guard decodeOpus(data,into:block) else {
                disabled=true; onError?(); return
            }
            guard block.frameLength>0 else { return }
        } else {
            block.frameLength=480
            data.withUnsafeBytes { bytes in
                for i in 0..<480 {
                    for c in 0..<2 {
                        let value=bytes.loadUnaligned(fromByteOffset:4*i+2*c,as:Int16.self)
                        out[c][i]=Float(Int16(littleEndian:value))/32768
                    }
                }
            }
        }
        let current=CACurrentMediaTime()
        if next<current-0.004 || desired-next>0.045 {
            player.stop()
            next=max(current+0.020,desired)
            player.scheduleBuffer(block)
            let start=AVAudioTime(hostTime:AVAudioTime.hostTime(forSeconds:next))
            if #available(macOS 27.0,*) {
                do { try player.playAudio(at:start) }
                catch { disabled=true; onError?(); return }
            } else { player.play(at:start) }
            starts+=1
        } else { player.scheduleBuffer(block) }
        next+=Double(block.frameLength)/48000.0
        packets+=1
    }
}
