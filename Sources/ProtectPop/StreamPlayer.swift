import AVFoundation
import AppKit

/// Layer-backed view; the layer decodes HEVC with VideoToolbox (hardware) and shows frames as they arrive.
final class VideoView: NSView {
    let display = AVSampleBufferDisplayLayer()
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        display.videoGravity = .resizeAspect
        display.backgroundColor = NSColor.black.cgColor
        layer = display
    }
    required init?(coder: NSCoder) { fatalError() }
}

/// RTSP (H.265 + optional AAC) -> AVSampleBufferDisplayLayer / AVAudioEngine. All state lives on the RTSP queue.
final class StreamPlayer: @unchecked Sendable {
    private let client: RTSPClient
    private let view: VideoView
    nonisolated(unsafe) var muted: Bool { didSet { if muted { client.queue.async { self.audioOut?.player.stop() } } } }
    var onFirstFrame: (() -> Void)?
    /// Coded size of the stream, reported (on the main queue) whenever the format description changes.
    var onSize: ((CGSize) -> Void)?
    private var lastSize = CGSize.zero
    var onClose: ((Error?) -> Void)? { didSet { client.onClose = onClose } }

    // video
    private var vps: Data?, sps: Data?, pps: Data?
    private var format: CMFormatDescription?
    private var au: [Data] = []
    private var auKey = false
    private var fu: Data?
    private var synced = false
    private var firstFrame = false

    // audio
    private var aacConverter: AVAudioConverter?
    private var aacFormat: AVAudioFormat?
    private var audioOut: (engine: AVAudioEngine, player: AVAudioPlayerNode)?
    private let pcmFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!

    init(url: URL, view: VideoView, muted: Bool) {
        client = RTSPClient(url: url)
        self.view = view
        self.muted = muted
    }

    func start() async throws {
        try await client.play { [self] media in
            var out: [(SDPMedia, (RTPPacket) -> Void)] = []
            if let v = media.first(where: { $0.kind == "video" && $0.codec == "H265" }) {
                for (key, set) in [("sprop-vps", 32), ("sprop-sps", 33), ("sprop-pps", 34)] {
                    if let b = v.fmtp[key].flatMap({ Data(base64Encoded: $0) }) { store(b, type: set) }
                }
                out.append((v, { [self] p in video(p) }))
            }
            // The camera also offers Opus; AAC (16 kHz mono) is enough and has a native decoder.
            if let a = media.first(where: { $0.kind == "audio" && $0.codec == "MPEG4-GENERIC" }) {
                out.append((a, { [self] p in audio(p) }))
            }
            return out
        }
    }

    func stop() {
        client.stop()
        client.queue.async { [self] in
            audioOut?.player.stop()
            audioOut?.engine.stop()
            audioOut = nil
            view.display.sampleBufferRenderer.flush()
        }
    }

    // MARK: video (RFC 7798)

    private func store(_ nal: Data, type: Int) {
        switch type {
        case 32: if vps != nal { vps = nal; format = nil }
        case 33: if sps != nal { sps = nal; format = nil }
        case 34: if pps != nal { pps = nal; format = nil }
        default: break
        }
    }

    private func add(_ nal: Data) {
        guard nal.count > 2 else { return }
        let type = Int(nal[0] >> 1) & 0x3f
        switch type {
        case 32...34: store(nal, type: type)
        case 0...31:
            au.append(nal)
            if (16...23).contains(type) { auKey = true }
        default: break  // AUD, SEI, ...
        }
    }

    private func video(_ p: RTPPacket) {
        let d = p.payload
        guard d.count > 3 else { return }
        switch Int(d[0] >> 1) & 0x3f {
        case 48:  // aggregation packet
            var i = 2
            while i + 2 <= d.count {
                let n = Int(d[i]) << 8 | Int(d[i + 1])
                guard i + 2 + n <= d.count else { break }
                add(d[(i + 2)..<(i + 2 + n)])
                i += 2 + n
            }
        case 49:  // fragmentation unit
            let h = d[2]
            if h & 0x80 != 0 { fu = Data([(d[0] & 0x81) | ((h & 0x3f) << 1), d[1]]) }
            fu?.append(d[3...])
            if h & 0x40 != 0, let n = fu { add(n); fu = nil }
        default: add(d)
        }
        if p.marker { flush(timestamp: p.timestamp) }
    }

    private func makeFormat() -> CMFormatDescription? {
        guard let vps, let sps, let pps else { return nil }
        let sets = [Array(vps), Array(sps), Array(pps)]
        var fd: CMFormatDescription?
        let st = sets[0].withUnsafeBufferPointer { a in sets[1].withUnsafeBufferPointer { b in sets[2].withUnsafeBufferPointer { c in
            let ptrs = [a.baseAddress!, b.baseAddress!, c.baseAddress!]
            return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: nil, parameterSetCount: 3, parameterSetPointers: ptrs,
                parameterSetSizes: [a.count, b.count, c.count], nalUnitHeaderLength: 4,
                extensions: nil, formatDescriptionOut: &fd)
        } } }
        return st == noErr ? fd : nil
    }

    private func flush(timestamp: UInt32) {
        defer { au = []; auKey = false }
        guard !au.isEmpty else { return }
        if format == nil {
            format = makeFormat()
            if let f = format {
                let d = CMVideoFormatDescriptionGetDimensions(f)
                let size = CGSize(width: Int(d.width), height: Int(d.height))
                if size != lastSize { lastSize = size; DispatchQueue.main.async { self.onSize?(size) } }
            }
        }
        guard let format else { return }
        if !synced {  // decoding can only start at a keyframe
            guard auKey else { return }
            synced = true
        }
        var data = Data()
        for n in au {
            var len = UInt32(n.count).bigEndian
            data.append(Data(bytes: &len, count: 4))
            data.append(n)
        }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: data.count,
                  blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: data.count,
                  flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr, let block,
              data.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: data.count) }) == noErr
        else { return }
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMTime(value: CMTimeValue(timestamp), timescale: 90000),
                                        decodeTimeStamp: .invalid)
        var size = data.count
        var sb: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
                  sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
                  sampleSizeArray: &size, sampleBufferOut: &sb) == noErr, let sb else { return }
        let att = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true) as! [NSMutableDictionary])[0]
        att[kCMSampleAttachmentKey_DisplayImmediately] = true  // live: no timeline, show on decode
        if !auKey { att[kCMSampleAttachmentKey_NotSync] = true }

        let r = view.display.sampleBufferRenderer
        if r.status == .failed { r.flush(); synced = false; return }
        r.enqueue(sb)
        if !firstFrame {
            firstFrame = true
            DispatchQueue.main.async { self.onFirstFrame?() }
        }
    }

    // MARK: audio (RFC 3640, AAC-hbr, 13-bit size + 3-bit index)

    private func audio(_ p: RTPPacket) {
        guard !muted else { return }
        let d = p.payload
        guard d.count > 4 else { return }
        let n = (Int(d[0]) << 8 | Int(d[1])) / 16
        var off = 2 + 2 * n
        for i in 0..<n {
            let size = (Int(d[2 + 2 * i]) << 8 | Int(d[3 + 2 * i])) >> 3
            guard off + size <= d.count else { return }
            decode(aac: d[off..<(off + size)])
            off += size
        }
    }

    private func decode(aac: Data) {
        if aacConverter == nil {
            var asbd = AudioStreamBasicDescription(mSampleRate: 16000, mFormatID: kAudioFormatMPEG4AAC, mFormatFlags: 2,
                mBytesPerPacket: 0, mFramesPerPacket: 1024, mBytesPerFrame: 0, mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
            guard let f = AVAudioFormat(streamDescription: &asbd) else { return }
            f.magicCookie = Data([0x14, 0x08])  // AudioSpecificConfig from the SDP: AAC-LC, 16 kHz, mono
            aacFormat = f
            aacConverter = AVAudioConverter(from: f, to: pcmFormat)
        }
        guard let conv = aacConverter, let fmt = aacFormat,
              let inBuf = Optional(AVAudioCompressedBuffer(format: fmt, packetCapacity: 1, maximumPacketSize: aac.count)),
              let out = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: 1024) else { return }
        aac.withUnsafeBytes { inBuf.data.copyMemory(from: $0.baseAddress!, byteCount: aac.count) }
        inBuf.byteLength = UInt32(aac.count)
        inBuf.packetCount = 1
        inBuf.packetDescriptions![0] = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(aac.count))
        var given = false
        var err: NSError?
        conv.convert(to: out, error: &err) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true; status.pointee = .haveData; return inBuf
        }
        guard err == nil, out.frameLength > 0 else { return }
        if audioOut == nil {
            let e = AVAudioEngine(), pn = AVAudioPlayerNode()
            e.attach(pn)
            e.connect(pn, to: e.mainMixerNode, format: pcmFormat)
            guard (try? e.start()) != nil else { return }
            audioOut = (e, pn)
            log("audio output started")
        }
        guard let (_, pn) = audioOut else { return }
        pn.scheduleBuffer(out)
        if !pn.isPlaying { pn.play() }
    }
}
