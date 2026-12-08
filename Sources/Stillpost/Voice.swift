// Voice notes (§14, attachment kind "voice"): the mic records into AAC
// in an m4a container at 48 kHz mono — the format the web's
// MediaRecorder produces on Chrome, Edge and Safari, and the one every
// client can play. Recording enables the engine's voice processing
// (echo cancellation, automatic gain), matching the web's browser DSP
// chain. macOS has no AVAudioWriter, so the encoder is Extended Audio
// File: tap (hardware format) → AVAudioConverter → 48 kHz mono int16 →
// AAC packets in an m4a. Playback runs through AVAudioPlayer from
// verified bytes.

import AVFoundation
import AudioToolbox
import CoreAudioTypes

@MainActor
final class VoiceRecorder: ObservableObject {
    @Published var active = false
    @Published var elapsed = 0

    private var engine: AVAudioEngine?
    private var sink: AacSink?
    private var ticker: Timer?
    private var fileURL: URL?
    /// Set when the engine refuses to start (no mic permission, device
    /// busy) so the composer can show why instead of silently failing.
    var error: String?

    /// Starts capturing. Returns false and sets `error` if the mic is
    /// unavailable; the composer stays in text mode then.
    @discardableResult
    func start() -> Bool {
        error = nil
        let engine = AVAudioEngine()
        let input = engine.inputNode
        // Voice processing is the native stand-in for the web's
        // echoCancellation/noiseSuppression/autoGainControl constraints.
        try? input.setVoiceProcessingEnabled(true)
        let inFormat = input.outputFormat(forBus: 0)
        guard inFormat.sampleRate > 0 else {
            error = "The microphone is unavailable."
            return false
        }
        let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 1, interleaved: true)!
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-\(UUID().uuidString).m4a")
        guard let sink = AacSink(url: url) else {
            error = "The recorder could not start."
            return false
        }
        let converter = AVAudioConverter(from: inFormat, to: target)
        guard let converter else {
            error = "The recorder could not start."
            return false
        }
        input.installTap(onBus: 0, bufferSize: 2048, format: inFormat) { [weak sink] buffer, _ in
            sink?.accept(buffer, converter: converter, target: target)
        }
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            self.error = "The microphone is unavailable."
            return false
        }
        self.engine = engine
        self.sink = sink
        self.fileURL = url
        active = true
        elapsed = 0
        ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.elapsed += 1 }
        }
        return true
    }

    /// Stops and returns the recording. Recordings shorter than the
    /// web's 600 ms floor are discarded — a tap is not a note.
    func stop() -> (url: URL, durationMs: Int)? {
        finish()
        guard active, let url = fileURL else { return nil }
        let ms = elapsed * 1000
        active = false
        if ms < 600 {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return (url, ms)
    }

    /// Stops and throws the take away.
    func cancel() {
        let url = fileURL
        finish()
        active = false
        if let url { try? FileManager.default.removeItem(at: url) }
    }

    private func finish() {
        ticker?.invalidate()
        ticker = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        sink?.close()
        engine = nil
        sink = nil
    }
}

/// Encodes 48 kHz mono int16 frames into an AAC/m4a file through
/// Extended Audio File, which owns the LPCM→AAC conversion and the
/// container. Lives on the mic tap's queue; all state is confined to
/// it once created.
final class AacSink {
    private var extFile: ExtAudioFileRef?
    private let queue = DispatchQueue(label: "dev.stillpost.voice.aac")

    init?(url: URL) {
        var fileASBD = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 1024,
            mBytesPerFrame: 0, mChannelsPerFrame: 1, mBitsPerChannel: 0,
            mReserved: 0)
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = kAudioChannelLayoutTag_Mono
        var clientASBD = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2,
            mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
        var extFile: ExtAudioFileRef?
        let status = withUnsafePointer(to: &fileASBD) { asbd in
            withUnsafePointer(to: &layout) { layout in
                ExtAudioFileCreateWithURL(url as CFURL, kAudioFileM4AType, asbd, layout, 1, &extFile)
            }
        }
        guard status == noErr, let opened = extFile else { return nil }
        var size = UInt32(MemoryLayout<AudioConverterRef?>.size)
        var converter: AudioConverterRef?
        // Ask the encoder for the web's 32 kbit/s budget; a refusal is
        // not fatal — the default bitrate still produces a valid note.
        if ExtAudioFileGetProperty(opened, kExtAudioFileProperty_AudioConverter, &size, &converter) == noErr,
           let conv = converter {
            var bitrate: UInt32 = 32_000
            AudioConverterSetProperty(conv, kAudioConverterEncodeBitRate, UInt32(MemoryLayout<UInt32>.size), &bitrate)
        }
        var clientSet: OSStatus = noErr
        withUnsafeMutablePointer(to: &clientASBD) { client in
            clientSet = ExtAudioFileSetProperty(opened, kExtAudioFileProperty_ClientDataFormat, UInt32(MemoryLayout<AudioStreamBasicDescription>.size), client)
        }
        guard clientSet == noErr else {
            ExtAudioFileDispose(opened)
            return nil
        }
        self.extFile = opened
    }

    /// Accepts one hardware tap buffer, converts it to 48 kHz mono
    /// int16, and writes it. Conversion failures are dropped: a lost
    /// buffer is inaudible, a crashed recorder is a lost note.
    func accept(_ buffer: AVAudioPCMBuffer, converter: AVAudioConverter, target: AVAudioFormat) {
        queue.async { [self] in
            let ratio = target.sampleRate / buffer.format.sampleRate
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
            guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
            var err: NSError?
            var fed = false
            let status = converter.convert(to: out, error: &err) { _, inStatus in
                if fed {
                    inStatus.pointee = .noDataNow
                    return nil
                }
                fed = true
                inStatus.pointee = .haveData
                return buffer
            }
            if status == .haveData { self.write(out) }
        }
    }

    private func write(_ buffer: AVAudioPCMBuffer) {
        guard let file = extFile, buffer.frameLength > 0,
              let ints = buffer.int16ChannelData?[0] else { return }
        var list = AudioBufferList(mNumberBuffers: 1, mBuffers: (AudioBuffer(mNumberChannels: 1, mDataByteSize: buffer.frameLength * 2, mData: UnsafeMutableRawPointer(mutating: ints))))
        var frames = UInt32(buffer.frameLength)
        _ = withUnsafeMutablePointer(to: &list) { ptr in
            ExtAudioFileWrite(file, frames, ptr)
        }
    }

    func close() {
        queue.sync {
            if let file = extFile {
                ExtAudioFileDispose(file)
                self.extFile = nil
            }
        }
    }
}

/// Writes a synthetic voice note for the smoke suite: one second of
/// quiet sine through the exact AAC/m4a path a real recording takes.
/// No microphone involved.
func voiceTestTone(url: URL, seconds: Double) -> Bool {
    var fileASBD = AudioStreamBasicDescription(
        mSampleRate: 48_000, mFormatID: kAudioFormatMPEG4AAC,
        mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 1024,
        mBytesPerFrame: 0, mChannelsPerFrame: 1, mBitsPerChannel: 0,
        mReserved: 0)
    var layout = AudioChannelLayout()
    layout.mChannelLayoutTag = kAudioChannelLayoutTag_Mono
    var clientASBD = AudioStreamBasicDescription(
        mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
        mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2,
        mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
    var extFile: ExtAudioFileRef?
    let status = withUnsafePointer(to: &fileASBD) { asbd in
        withUnsafePointer(to: &layout) { layout in
            ExtAudioFileCreateWithURL(url as CFURL, kAudioFileM4AType, asbd, layout, 1, &extFile)
        }
    }
    guard status == noErr, let file = extFile else { return false }
    defer { ExtAudioFileDispose(file) }
    var clientSet: OSStatus = noErr
    withUnsafeMutablePointer(to: &clientASBD) { client in
        clientSet = ExtAudioFileSetProperty(file, kExtAudioFileProperty_ClientDataFormat, UInt32(MemoryLayout<AudioStreamBasicDescription>.size), client)
    }
    guard clientSet == noErr else { return false }
    let total = Int(48_000 * seconds)
    var written = 0
    while written < total {
        let n = min(4800, total - written)
        var frame = Data(capacity: n * 2)
        for i in 0..<n {
            let t = Double(written + i) / 48_000.0
            let v = Int16(sin(t * 2 * .pi * 220) * 6000)
            withUnsafeBytes(of: v.littleEndian) { frame.append(contentsOf: $0) }
        }
        var list = AudioBufferList(mNumberBuffers: 1, mBuffers: (AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(n * 2), mData: nil)))
        let ok = frame.withUnsafeBytes { raw in
            list.mBuffers.mData = UnsafeMutableRawPointer(mutating: raw.baseAddress)
            return withUnsafeMutablePointer(to: &list) { ptr in
                ExtAudioFileWrite(file, UInt32(n), ptr)
            }
        }
        guard ok == noErr else { return false }
        written += n
    }
    return true
}

/// One playing voice note. Owns the player and publishes position so
/// the bubble's slider can track it; one row per message, stopped when
/// it finishes or the view goes away.
@MainActor
final class VoicePlayer: ObservableObject, Identifiable {
    @Published var playing = false
    @Published var position: Double = 0
    var duration: Double
    var player: AVAudioPlayer?
    private var ticker: Timer?
    let id = UUID()

    init(data: Data, durationMs: Int) {
        self.duration = durationMs > 0 ? Double(durationMs) / 1000 : 0
        // The file type hint keeps AVAudioPlayer from guessing wrong on
        // raw AAC payloads.
        self.player = try? AVAudioPlayer(data: data, fileTypeHint: AVFileType.m4a.rawValue)
        if self.duration == 0 { self.duration = player?.duration ?? 0 }
        player?.prepareToPlay()
        player?.delegate = PlayerDelegate.shared
        PlayerDelegate.shared.register(self)
    }

    func toggle() {
        guard let player, player.duration > 0 else { return }
        if player.isPlaying {
            player.pause()
            playing = false
            ticker?.invalidate()
        } else {
            player.play()
            playing = true
            ticker = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, let p = self.player else { return }
                    self.position = p.currentTime
                    if !p.isPlaying && self.position > 0 {
                        self.playing = false
                        self.position = 0
                        self.ticker?.invalidate()
                    }
                }
            }
        }
    }

    func seek(_ t: Double) {
        player?.currentTime = t
        position = t
    }

    func stopForGood() {
        player?.stop()
        ticker?.invalidate()
        PlayerDelegate.shared.unregister(self)
    }

    fileprivate func finished() {
        playing = false
        position = 0
        ticker?.invalidate()
    }
}

/// AVAudioPlayerDelegate fires off the main actor; this shim hops the
/// "finished" event back to the owning player.
final class PlayerDelegate: NSObject, AVAudioPlayerDelegate {
    static let shared = PlayerDelegate()
    private final class Box {
        weak var base: VoicePlayer?
        init(_ base: VoicePlayer) { self.base = base }
    }
    private var boxes: [UUID: Box] = [:]

    func register(_ p: VoicePlayer) { boxes[p.id] = Box(p) }
    func unregister(_ p: VoicePlayer) { boxes.removeValue(forKey: p.id) }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        // The delegate fires on the main actor; say so for the compiler.
        MainActor.assumeIsolated {
            boxes = boxes.filter { $0.value.base != nil }
            for (_, box) in boxes where box.base?.player === player {
                box.base?.finished()
            }
        }
    }
}
