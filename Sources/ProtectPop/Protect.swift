import Foundation

struct ProtectError: LocalizedError {
    let errorDescription: String?
    init(_ m: String) { errorDescription = m }
}

/// Official Protect integration API (X-API-KEY): REST for cameras/streams, websockets for events and device changes.
final class ProtectClient: NSObject, URLSessionDelegate, @unchecked Sendable {
    private let host: String
    private let key: String
    private var session: URLSession!

    init(host: String, key: String) throws {
        guard !host.isEmpty, !key.isEmpty else { throw ProtectError("Set console host and API key in Settings") }
        self.host = host
        self.key = key
        super.init()
        session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
    }

    // Consoles use self-signed certs; trust only the configured host.
    func urlSession(_ s: URLSession, didReceive c: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if c.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           c.protectionSpace.host == host, let t = c.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: t))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }

    private func request(_ path: String, scheme: String = "https") -> URLRequest {
        var r = URLRequest(url: URL(string: "\(scheme)://\(host)/proxy/protect/integration/v1\(path)")!)
        r.setValue(key, forHTTPHeaderField: "X-API-KEY")
        return r
    }

    private func call(_ path: String, post: [String: Any]? = nil) async throws -> Any {
        var r = request(path)
        if let post {
            r.httpMethod = "POST"
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = try JSONSerialization.data(withJSONObject: post)
        }
        let (data, resp) = try await session.data(for: r)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            throw ProtectError(code == 401 ? "API key rejected (401)" : "\(r.httpMethod ?? "GET") \(path) failed (\(code))")
        }
        return try JSONSerialization.jsonObject(with: data)
    }

    func cameras() async throws -> [Camera] {
        let list = try await call("/cameras") as? [[String: Any]] ?? []
        return await withTaskGroup(of: Camera?.self) { g in
            for c in list {
                guard let id = c["id"] as? String else { continue }
                g.addTask { Camera(id: id, name: c["name"] as? String ?? id, stream: await self.streamURL(id)) }
            }
            var out: [Camera] = []
            for await c in g { if let c { out.append(c) } }
            return out.sorted { $0.name < $1.name }
        }
    }

    /// Smallest stream wins (fastest start, no 4K needed). If only "high" exists, ask the console to create "low".
    private func streamURL(_ id: String) async -> URL? {
        let path = "/cameras/\(id)/rtsps-stream"
        func pick(_ s: [String: Any]?) -> String? { ["low", "medium", "high"].lazy.compactMap { s?[$0] as? String }.first }
        let existing = try? await call(path) as? [String: Any]
        var url = pick(existing)
        if existing?["low"] as? String == nil, existing?["medium"] as? String == nil,
           let made = try? await call(path, post: ["qualities": ["low"]]) as? [String: Any], let low = pick(made) {
            url = low
        }
        // Drop ?enableSrtp: RTP is interleaved inside the TLS connection, so SRTP would only add a second layer.
        guard var c = url.flatMap({ URLComponents(string: $0) }) else { return nil }
        c.query = nil
        return c.url
    }

    private func messages(_ path: String) -> AsyncThrowingStream<[String: Any], Error> {
        AsyncThrowingStream { cont in
            let ws = session.webSocketTask(with: request(path, scheme: "wss"))
            ws.resume()
            let ping = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(30))
                    ws.sendPing { _ in }
                }
            }
            let task = Task {
                do {
                    while true {
                        let text: String
                        switch try await ws.receive() {
                        case .string(let s): text = s
                        case .data(let d): text = String(decoding: d, as: UTF8.self)
                        @unknown default: continue
                        }
                        if let m = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] { cont.yield(m) }
                    }
                } catch { cont.finish(throwing: error) }
            }
            cont.onTermination = { _ in task.cancel(); ping.cancel(); ws.cancel(with: .goingAway, reason: nil) }
        }
    }

    /// (cameraId, detection) once per event+type; the console repeats each event as several `update`s.
    func events() -> AsyncThrowingStream<(String, Detection), Error> {
        AsyncThrowingStream { cont in
            let task = Task {
                var fired = Set<String>()
                do {
                    for try await m in messages("/subscribe/events") {
                        guard let item = m["item"] as? [String: Any], item["modelKey"] as? String == "event",
                              let id = item["id"] as? String, let cam = item["device"] as? String else { continue }
                        var dets: [Detection] = []
                        switch item["type"] as? String {
                        case "motion": dets = [.motion]
                        case "ring": dets = [.ring]
                        default: break
                        }
                        for s in item["smartDetectTypes"] as? [String] ?? [] { if let d = Detection(rawValue: s) { dets.append(d) } }
                        for d in dets where fired.insert("\(id):\(d.rawValue)").inserted { cont.yield((cam, d)) }
                    }
                    cont.finish()
                } catch { cont.finish(throwing: error) }
            }
            cont.onTermination = { _ in task.cancel() }
        }
    }

    /// Fires when a camera is added, removed or renamed.
    func cameraChanges(known: @escaping @Sendable () async -> [String: String]) -> AsyncThrowingStream<Void, Error> {
        AsyncThrowingStream { cont in
            let task = Task {
                do {
                    for try await m in messages("/subscribe/devices") {
                        guard let item = m["item"] as? [String: Any], item["modelKey"] as? String == "camera",
                              let id = item["id"] as? String else { continue }
                        let type = m["type"] as? String
                        if type == "add" || type == "remove" { cont.yield() }
                        else if let n = item["name"] as? String, await known()[id] != n { cont.yield() }
                    }
                    cont.finish()
                } catch { cont.finish(throwing: error) }
            }
            cont.onTermination = { _ in task.cancel() }
        }
    }
}
