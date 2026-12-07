// Calls (specification §16): signalling in CALL_SIGNAL envelopes, media
// from the client-core engine. Signalling mirrors the web client exactly:
// OFFER 1, ANSWER 2, HANGUP 3, DECLINE 4, BUSY 5, ROSTER 6, MEDIA 7;
// offers prekey-sealed and secret-carrying, everything else KEK-sealed
// under the call id; ICE travels inside the SDP; TTL 60, ring timeout
// 45 s; a busy device answers BUSY under the new leg's own secret and
// forgets it.

import AVFoundation
import AppKit
import SPCore

enum CallSignal {
    static let offer = 1
    static let answer = 2
    static let hangup = 3
    static let decline = 4
    static let busy = 5
    static let media = 7
    static let ttl = 60
    static let ringTimeout: TimeInterval = 45
}

enum CallPhase: Equatable {
    case idle
    case calling      // outgoing, waiting for an answer
    case ringing      // incoming, the user decides
    case connecting
    case connected
    case ended(String)
}

/// One call from this device's point of view. The engine handle lives in
/// the client core's registry; this object owns its lifetime.
@MainActor
final class CallModel: ObservableObject {
    nonisolated init() {}

    @Published var phase: CallPhase = .idle
    @Published var contactName = ""
    @Published var video = false
    @Published var muted = false
    @Published var peerMuted = false
    @Published var peerVideo = false
    @Published var seconds = 0

    nonisolated(unsafe) weak var model: AppModel?

    /// Headless tests run calls without touching any audio hardware:
    /// no mic tap, no speaker node, no ringtone. Signalling and the
    /// media engine connect exactly as they would in the app.
    var silent = false

    var isIdle: Bool { phase == .idle }

    private var callId = ""
    private var secret = ""
    private var role = "offer"
    private var peerAccount = ""
    private var peerDevice = ""
    /// Every device the offer went to: a hang-up before anyone answers
    /// must reach them all (§16.7 ends the ringing everywhere).
    private var peerDevices: [String] = []
    private var pendingSdp: String?
    private var engine: UInt64 = 0
    private var audio: CallAudio?
    private var ringTimer: Timer?
    private var tickTimer: Timer?
    private var ringtone: Ringtone?
    private var known: [[String: String]] = []

    // MARK: Outgoing

    func startCall(address: String, video: Bool) {
        guard phase == .idle, let model, let relay = model.relay, let id = model.identity,
              let contact = model.vault.contacts[address] else { return }
        self.video = video
        contactName = contact.displayName ?? contact.username
        peerAccount = contact.accountId
        peerDevice = ""
        phase = .calling
        Task { [weak self] in
            guard let self else { return }
            do {
                let callId = (try Core.call("random_id", ["len": 16])) as? String ?? ""
                let secret = (try Core.call("random_id", ["len": 32])) as? String ?? ""
                self.callId = callId
                self.secret = secret
                self.role = "offer"
                self.known = [["call_id": callId, "secret": secret]]
                let b = try await model.lookup(address)
                guard b["account_id"] as? String == contact.accountId else {
                    throw RelayError.unreachable("Their directory entry moved; try again.")
                }
                let devices = ((b["devices"] as? [[String: Any]]) ?? []).filter { ($0["prekey_spki"] as? String)?.isEmpty == false }
                self.peerDevices = devices.map { $0["device_id"] as? String ?? "" }
                guard !devices.isEmpty else {
                    throw RelayError.unreachable("They have no fresh keys right now; try again shortly.")
                }
                // The engine gathers ICE inside the offer SDP (§16.7).
                let ice = await Self.iceJson(model, relay)
                guard let e = Core.callCreate(ice: ice) else {
                    throw RelayError.unreachable("The call engine refused to start.")
                }
                self.engine = e
                _ = Core.callSetKeys(e, myKid: 1, peerKid: 2, secret: secret)
                guard let sdp = Core.callOffer(e) else { throw RelayError.unreachable("The engine could not build an offer.") }
                var sent = 0
                for d in devices {
                    do {
                        try await self.sealSend(relay, id, peerAccount, d["device_id"] as? String ?? "", [
                            "call_id": callId, "secret": secret, "type": CallSignal.offer,
                            "sdp": sdp,
                            "media": ["audio": true, "video": video, "presenting": false],
                        ], prekey: d["prekey_spki"] as? String)
                        sent += 1
                    } catch { /* one device failing must not stop the ring */ }
                }
                guard sent > 0 else { throw RelayError.unreachable("The call signal was refused.") }
                self.startAudio()
                self.armRingTimer(message: "No answer")
            } catch {
                self.teardown(String(describing: error))
            }
        }
    }

    // MARK: Incoming

    /// Routes one CALL_SIGNAL envelope (from the fetch path, already
    /// class-checked). Acks are the fetch path's business.
    func receive(_ item: AppModel.FetchItem) async {
        guard let model, let relay = model.relay, let id = model.identity else { return }
        do {
            let sig = try Core.callObject("open_call", [
                "identity": JSONValue.of(id),
                "item": JSONValue.of(item),
                "prekeys": JSONValue.of(relay.account!.prekeys),
                "calls": JSONValue.of(known),
                "now": Int(Date().timeIntervalSince1970),
            ])
            let type = sig["type"] as? Int ?? 0
            let callId = sig["call_id"] as? String ?? ""
            if type == CallSignal.offer {
                await receiveOffer(relay, id, sig, callId)
                return
            }
            // Everything else answers a leg we know.
            guard callId == self.callId, sig["sender_account_id"] as? String == peerAccount else { return }
            switch type {
            case CallSignal.answer:
                guard role == "offer", phase == .calling || phase == .connecting else { return }
                if peerDevice.isEmpty { peerDevice = sig["sender_device_id"] as? String ?? "" }
                cancelRingTimer()
                phase = .connecting
                guard let sdp = sig["sdp"] as? String, Core.callSetAnswer(engine, sdp: sdp) else {
                    teardown("Connection failed")
                    return
                }
                ringtone?.stop()
                ringtone = nil
                phase = .connected
                startAudio()
                startTicker()
                announceMedia()
            case CallSignal.media:
                let media = sig["media"] as? [String: Any]
                peerMuted = !(media?["audio"] as? Bool ?? true)
                peerVideo = media?["video"] as? Bool ?? false
            case CallSignal.busy:
                teardown("Busy")
            case CallSignal.decline:
                teardown("Declined")
            case CallSignal.hangup:
                teardown("Ended")
            default:
                break
            }
        } catch {
            // Not a call for us, or malformed: the envelope is acked by
            // the fetch path either way.
        }
    }

    private func receiveOffer(_ relay: Relay, _ id: Identity, _ sig: [String: Any], _ callId: String) async {
        guard let model else { return }
        let from = sig["sender_account_id"] as? String ?? ""
        let device = sig["sender_device_id"] as? String ?? ""
        let media = sig["media"] as? [String: Any]
        let wantsVideo = media?["video"] as? Bool ?? false
        // Busy only while a call is genuinely live: a just-ended call
        // is over, and a new ring deserves its moment.
        if phase != .idle && !phase.isEnded {
            _ = try? await sealSend(relay, id, from, device, [
                "call_id": callId, "secret": sig["secret"] as? String ?? "", "type": CallSignal.busy,
            ], prekey: nil)
            return
        }
        // Only someone this device knows gets to ring it.
        guard let entry = model.vault.contacts.first(where: { $0.value.accountId == from }) else { return }
        let secret = sig["secret"] as? String ?? ""
        self.callId = callId
        self.secret = secret
        self.role = "answer"
        self.peerAccount = from
        self.peerDevice = device
        self.contactName = entry.value.displayName ?? entry.value.username
        self.video = wantsVideo
        self.known.append(["call_id": callId, "secret": secret])
        self.pendingSdp = sig["sdp"] as? String
        let ice = await Self.iceJson(model, relay)
        guard let e = Core.callCreate(ice: ice) else {
            teardown("The call engine refused to start")
            return
        }
        engine = e
        _ = Core.callSetKeys(e, myKid: 2, peerKid: 1, secret: secret)
        phase = .ringing
        if !silent {
            ringtone = Ringtone()
            ringtone?.start()
        }
        armRingTimer(message: "No answer")
    }

    // MARK: User actions

    func accept(video withVideo: Bool) {
        guard phase == .ringing, role == "answer", let sdp = pendingSdp else { return }
        cancelRingTimer()
        ringtone?.stop()
        ringtone = nil
        phase = .connecting
        video = withVideo
        Task { [weak self] in
            guard let self else { return }
            guard let answered = Core.callAnswer(self.engine, sdp: sdp) else {
                self.teardown("Connection failed")
                return
            }
            do {
                try await self.sealSendToPeer([
                    "call_id": self.callId, "secret": self.secret, "type": CallSignal.answer,
                    "sdp": answered,
                    "media": ["audio": !self.muted, "video": withVideo, "presenting": false],
                ])
                self.pendingSdp = nil
                self.phase = .connected
                self.startAudio()
                self.startTicker()
                self.announceMedia()
            } catch {
                self.teardown(String(describing: error))
            }
        }
    }

    func decline() {
        guard phase == .ringing else { return }
        cancelRingTimer()
        ringtone?.stop()
        ringtone = nil
        let c = callId, s = secret
        teardown("Declined")
        Task { [weak self] in
            _ = try? await self?.sealSendToPeer(["call_id": c, "secret": s, "type": CallSignal.decline])
        }
    }

    func hangup() {
        guard phase != .idle else { return }
        let c = callId, s = secret
        let notify = phase == .connected || phase == .connecting || phase == .calling
        teardown("Ended")
        if notify {
            Task { [weak self] in
                _ = try? await self?.sealSendToPeer(["call_id": c, "secret": s, "type": CallSignal.hangup])
            }
        }
    }

    func toggleMute() {
        muted.toggle()
        audio?.muted = muted
        announceMedia()
    }

    private func announceMedia() {
        guard phase == .connected else { return }
        let c = callId, s = secret
        let audioOn = !muted, videoOn = video
        Task { [weak self] in
            _ = try? await self?.sealSendToPeer([
                "call_id": c, "secret": s, "type": CallSignal.media,
                "media": ["audio": audioOn, "video": videoOn, "presenting": false],
            ])
        }
    }

    // MARK: Lifetime

    private func teardown(_ reason: String) {
        cancelRingTimer()
        tickTimer?.invalidate()
        tickTimer = nil
        ringtone?.stop()
        ringtone = nil
        audio?.stop()
        audio = nil
        if engine != 0 {
            Core.callClose(engine)
            engine = 0
        }
        pendingSdp = nil
        muted = false
        peerMuted = false
        peerVideo = false
        phase = .ended(reason)
        // Back to idle once the dismissal has had its moment.
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard let self, self.phase.isEnded else { return }
            self.phase = .idle
        }
    }

    private func armRingTimer(message: String) {
        cancelRingTimer()
        ringTimer = Timer.scheduledTimer(withTimeInterval: CallSignal.ringTimeout, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let wasRinging = self.phase == .ringing
                let c = self.callId, s = self.secret
                self.teardown(message)
                if wasRinging {
                    Task { [weak self] in
                        _ = try? await self?.sealSendToPeer(["call_id": c, "secret": s, "type": CallSignal.hangup])
                    }
                }
            }
        }
    }

    private func cancelRingTimer() {
        ringTimer?.invalidate()
        ringTimer = nil
    }

    private func startTicker() {
        seconds = 0
        tickTimer?.invalidate()
        tickTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.seconds += 1 }
        }
    }

    private func startAudio() {
        guard !silent, audio == nil, engine != 0 else { return }
        let a = CallAudio(engine: engine)
        a.start()
        audio = a
    }

    // MARK: Signalling

    private func sealSend(_ relay: Relay, _ id: Identity, _ account: String, _ device: String, _ signal: [String: Any], prekey: String?) async throws {
        guard let model else { throw RelayError.unreachable("no model") }
        var to: [String: Any] = [
            "account_id": account,
            "device_id": device,
            "prekey_spki": prekey ?? "",
            "server_id": relay.id,
        ]
        if prekey == nil { to.removeValue(forKey: "prekey_spki") }
        let sealed = try Core.callObject("seal_call", [
            "identity": JSONValue.of(id),
            "to": to,
            "signal": signal,
            "now": Int(Date().timeIntervalSince1970),
            "ttl": CallSignal.ttl,
        ])
        guard let envelope = sealed["envelope"] as? String else { throw RelayError.unreachable("seal_call failed") }
        _ = try await RelayTransport.control(id, relay.info, relay.url, Op.send, ["envelopes": [envelope]])
        _ = model
    }

    /// One signal for the current call to the peer's device (KEK path).
    /// Before anyone has answered, the offerer signals every device it
    /// rang; afterwards the answering device only.
    private func sealSendToPeer(_ signal: [String: Any]) async throws {
        guard let model, let relay = model.relay, let id = model.identity else { return }
        let targets = peerDevice.isEmpty ? peerDevices : [peerDevice]
        for device in targets where !device.isEmpty {
            try await sealSend(relay, id, peerAccount, device, signal, prekey: nil)
        }
    }

    /// The relay's own ICE service (§16.7): STUN/TURN from ICE_SERVERS,
    /// never third-party STUN. A relay without ICE support still lets
    /// host candidates connect.
    static func iceJson(_ model: AppModel, _ relay: Relay) async -> String {
        guard let id = model.identity else { return "" }
        do {
            let body = try await RelayTransport.control(id, relay.info, relay.url, Op.iceServers, [:])
            let servers = body["servers"] as? [[String: Any]] ?? []
            guard let data = try? JSONSerialization.data(withJSONObject: servers) else { return "" }
            return String(data: data, encoding: .utf8) ?? ""
        } catch {
            return ""
        }
    }
}

extension CallPhase {
    var isEnded: Bool {
        if case .ended = self { return true }
        return false
    }
}

/// A short looping ring tone from the system's own sounds — no asset
/// to ship.
final class Ringtone {
    private var timer: Timer?
    private let sound = NSSound(named: "Tink")

    func start() {
        sound?.play()
        timer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: true) { [weak self] _ in
            self?.sound?.stop()
            self?.sound?.play()
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        sound?.stop()
    }
}

/// Microphone in, speaker out, through the client-core engine: capture
/// is a tap on the input node converted to 48 kHz mono i16; playback is
/// a source node pulling decoded i16 from the engine and converting up.
final class CallAudio {
    private let handle: UInt64
    private let engine = AVAudioEngine()
    private var converter: AVAudioConverter?
    private var micQueue = DispatchQueue(label: "dev.stillpost.mic")
    var muted = false

    init(engine: UInt64) {
        self.handle = engine
    }

    func start() {
        do {
            let input = engine.inputNode
            let inFormat = input.outputFormat(forBus: 0)
            let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 1, interleaved: true)!
            converter = AVAudioConverter(from: inFormat, to: target)
            let outFormat = engine.outputNode.outputFormat(forBus: 0)

            // Speaker: a source node renders whatever the engine decoded.
            let source = AVAudioSourceNode { [weak self] _, _, frames, audioBufferList in
                guard let self else { return noErr }
                let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
                guard let first = buffers.first, let mData = first.mData else { return noErr }
                let count = Int(frames)
                var pcm = [Int16](repeating: 0, count: count)
                let n = pcm.withUnsafeMutableBufferPointer { buf in
                    Core.callPullSpeaker(self.handle, out: buf.baseAddress!, max: count)
                }
                let dst = mData.assumingMemoryBound(to: Float32.self)
                let channels = max(1, Int(first.mNumberChannels))
                for i in 0..<count {
                    let v = i < n ? Float32(pcm[i]) / 32768.0 : 0
                    for c in 0..<channels {
                        dst[i * channels + c] = v
                    }
                }
                return noErr
            }
            engine.attach(source)
            engine.connect(source, to: engine.mainMixerNode, format: outFormat)

            input.installTap(onBus: 0, bufferSize: 1024, format: inFormat) { [weak self] buffer, _ in
                guard let self, !self.muted else { return }
                self.micQueue.async {
                    guard let conv = self.converter else { return }
                    let ratio = 48_000.0 / max(1, inFormat.sampleRate)
                    let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
                    guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
                    var err: NSError?
                    var fed = false
                    let status = conv.convert(to: out, error: &err) { _, inStatus in
                        if fed {
                            inStatus.pointee = .noDataNow
                            return nil
                        }
                        fed = true
                        inStatus.pointee = .haveData
                        return buffer
                    }
                    if status == .haveData, let ints = out.int16ChannelData?[0] {
                        Core.callPushMic(self.handle, ints, samples: Int(out.frameLength))
                    }
                }
            }
            engine.prepare()
            try engine.start()
        } catch {
            // No microphone permission or a dead device: the call still
            // rings and connects; the peer hears silence instead of us.
        }
    }

    func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }
}
