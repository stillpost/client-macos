// Live delivery (§15.6): one WebSocket per relay; every frame an
// envelope. The subscribe frame is built by the core on open; every
// incoming frame is opened by the core and its items handed to the
// model. Reconnects use capped, jittered backoff, like the web client.

import Foundation
import SPCore

@MainActor
final class LiveStream: NSObject {
    private let model: AppModel
    private var task: URLSessionWebSocketTask?
    private var requestId = ""
    private var closedByUs = false
    private var backoff: TimeInterval = 0.5
    private var running = false

    init(model: AppModel) {
        self.model = model
    }

    func start() {
        guard !running else { return }
        running = true
        closedByUs = false
        connect()
    }

    func stop() {
        running = false
        closedByUs = true
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
    }

    private func connect() {
        guard running, let relay = model.relay, relay.account != nil else { return }
        guard let url = URL(string: relay.url.replacingOccurrences(of: "http", with: "ws") + "/v\(relay.info.apiVersion)/stream") else { return }
        let task = URLSession.shared.webSocketTask(with: url)
        self.task = task
        task.resume()
        // Subscribe immediately on open, exactly as the web client does.
        Task {
            do {
                guard let id = model.identity else { return }
                // SPT/1.1 §12.1: present the relay's resume token on
                // reconnect; a plain subscribe sends an empty body.
                var subBody: [String: Any] = [:]
                if let tok = relay.resumeToken, !tok.isEmpty {
                    subBody["resume_token"] = tok
                }
                let req = try Core.callObject("control_request", [
                    "identity": JSONValue.of(id),
                    "relay": JSONValue.of(relay.info),
                    "op": Op.subscribe,
                    "body": subBody,
                    "now": Int(Date().timeIntervalSince1970),
                ])
                guard let blob = req["blob"] as? String, let bytes = Data(hex: blob) else { return }
                self.requestId = req["request_id"] as? String ?? ""
                try await task.send(.data(bytes))
                if ProcessInfo.processInfo.environment["SP_DEBUG"] != nil { print("    [stream] subscribed") }
                self.receiveLoop(task)
            } catch {
                self.reconnect()
            }
        }
    }

    private func receiveLoop(_ task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            // The receive callback runs off the main actor; every touch of
            // our state below is main-actor, so hop first.
            Task { @MainActor [weak self] in
                guard let self, self.running, self.task === task else { return }
                switch result {
                case let .success(.data(data)):
                    if ProcessInfo.processInfo.environment["SP_DEBUG"] != nil { print("    [stream] frame \(data.count)B") }
                    Task {
                        await self.handle(data)
                        self.receiveLoop(task)
                    }
                case .success:
                    self.receiveLoop(task)
                case .failure:
                    self.reconnect()
                }
            }
        }
    }

    private func handle(_ data: Data) async {
        guard let relay = model.relay, let id = model.identity else { return }
        let blob = data.map { String(format: "%02x", $0) }.joined()
        do {
            let out = try Core.callObject("control_response", [
                "identity": JSONValue.of(id),
                "relay": JSONValue.of(relay.info),
                "op": Op.subscribe,
                "request_id": requestId,
                "blob": blob,
            ])
            guard out["status"] as? Int == 0 else {
                if ProcessInfo.processInfo.environment["SP_DEBUG"] != nil { print("    [stream] status \(out["status"] ?? "?")") }
                task?.cancel(with: .goingAway, reason: nil)
                return
            }
            let body = out["body"] as? [String: Any] ?? [:]
            // SPT/1.1 §12.1: keep the relay's fresh resume token opaquely.
            if let rt = body["resume_token"] as? String, !rt.isEmpty {
                model.noteResumeToken(rt)
            }
            if ProcessInfo.processInfo.environment["SP_DEBUG"] != nil {
                let n = (body["items"] as? [[String: Any]])?.count ?? -1
                print("    [stream] items \(n)")
            }
            let itemsData = try JSONSerialization.data(withJSONObject: body["items"] ?? [])
            let items = try JSONDecoder().decode([AppModel.FetchItem].self, from: itemsData)
            try await model.handle(items)
            backoff = 0.5 // a good frame resets the backoff
        } catch {
            reconnect()
        }
    }

    private func reconnect() {
        guard running, !closedByUs else { return }
        if ProcessInfo.processInfo.environment["SP_DEBUG"] != nil { print("    [stream] reconnecting") }
        task = nil
        let wait = min(backoff * 2, 30)
        backoff = wait
        // The reconnect hops back through the main actor: the model's
        // vault is only touched there.
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * (0.75 + Double.random(in: 0...0.5)) * 1_000_000_000))
            self?.connect()
        }
    }
}
