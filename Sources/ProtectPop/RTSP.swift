import Foundation
import Network

struct RTPPacket {
    let marker: Bool
    let timestamp: UInt32
    let payload: Data  // zero-based

    init?(_ d: Data) {
        guard d.count >= 12, d[d.startIndex] >> 6 == 2 else { return nil }
        let b = d.startIndex
        var off = 12 + 4 * Int(d[b] & 0x0f)
        if d[b] & 0x10 != 0 {  // header extension
            guard d.count >= off + 4 else { return nil }
            off += 4 + 4 * (Int(d[b + off + 2]) << 8 | Int(d[b + off + 3]))
        }
        var end = d.count
        if d[b] & 0x20 != 0 { end -= Int(d[b + d.count - 1]) }  // padding
        guard end > off else { return nil }
        marker = d[b + 1] & 0x80 != 0
        timestamp = d[(b + 4)..<(b + 8)].reduce(0) { $0 << 8 | UInt32($1) }
        payload = Data(d[(b + off)..<(b + end)])
    }
}

struct SDPMedia {
    var kind = ""
    var codec = ""
    var clock = 0
    var control = ""
    var fmtp: [String: String] = [:]
}

func parseSDP(_ sdp: String) -> [SDPMedia] {
    var media: [SDPMedia] = []
    for line in sdp.split(whereSeparator: \.isNewline) {
        if line.hasPrefix("m=") {
            media.append(SDPMedia(kind: String(line.dropFirst(2).prefix { $0 != " " })))
        } else if !media.isEmpty {
            let i = media.count - 1
            if line.hasPrefix("a=rtpmap:") {
                let parts = line.split(separator: " ", maxSplits: 1)
                if parts.count == 2 {
                    let c = parts[1].split(separator: "/")
                    media[i].codec = c[0].uppercased()
                    media[i].clock = c.count > 1 ? Int(c[1]) ?? 0 : 0
                }
            } else if line.hasPrefix("a=control:") {
                media[i].control = String(line.dropFirst(10))
            } else if line.hasPrefix("a=fmtp:") {
                guard let sp = line.firstIndex(of: " ") else { continue }
                for kv in line[line.index(after: sp)...].split(separator: ";") {
                    let p = kv.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                    if p.count == 2 { media[i].fmtp[p[0].lowercased()] = p[1] }
                }
            }
        }
    }
    return media
}

/// Minimal RTSP client: TCP-interleaved RTP only, optionally over TLS (the console's self-signed cert is accepted,
/// the caller only ever connects to the user-configured console).
final class RTSPClient: @unchecked Sendable {
    struct Response { let status: Int; let headers: [String: String]; let body: Data }

    private let host: String, port: UInt16, path: String
    private let conn: NWConnection
    let queue = DispatchQueue(label: "protectpop.rtsp")

    private var buf = Data()
    private var cseq = 0
    private var session: String?
    private var pending: [Int: CheckedContinuation<Response, Error>] = [:]
    private var keepalive: DispatchSourceTimer?
    private var channels: [UInt8: (RTPPacket) -> Void] = [:]
    private var closed = false
    var onClose: ((Error?) -> Void)?

    init(url: URL) {
        host = url.host ?? ""
        let tls = url.scheme == "rtsps"
        port = UInt16(url.port ?? (tls ? 322 : 554))
        path = url.path
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params: NWParameters
        if tls {
            let o = NWProtocolTLS.Options()
            sec_protocol_options_set_verify_block(o.securityProtocolOptions, { _, _, done in done(true) }, queue)
            params = NWParameters(tls: o, tcp: tcp)
        } else {
            params = NWParameters(tls: nil, tcp: tcp)
        }
        conn = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: params)
    }

    /// Connects, negotiates and starts playback. `pick` chooses the tracks from the SDP; packets then arrive via the handlers.
    func play(pick: @escaping ([SDPMedia]) -> [(SDPMedia, (RTPPacket) -> Void)]) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            var resumed = false
            conn.stateUpdateHandler = { [weak self] st in
                switch st {
                case .ready where !resumed: resumed = true; c.resume()
                case .failed(let e): if !resumed { resumed = true; c.resume(throwing: e) }; self?.finish(e)
                case .cancelled: self?.finish(nil)
                default: break
                }
            }
            conn.start(queue: queue)
        }
        receive()
        let base = "rtsp://\(host):\(port)\(path)"
        let d = try await request("DESCRIBE", base, ["Accept": "application/sdp"])
        let tracks = pick(parseSDP(String(decoding: d.body, as: UTF8.self)))
        guard !tracks.isEmpty else { throw ProtectError("No playable tracks") }
        for (i, (m, handler)) in tracks.enumerated() {
            let ch = UInt8(i * 2)
            queue.sync { channels[ch] = handler }
            let url = m.control.hasPrefix("rtsp") ? m.control : "\(base)/\(m.control)"
            let r = try await request("SETUP", url, ["Transport": "RTP/AVP/TCP;unicast;interleaved=\(ch)-\(ch + 1)"])
            if session == nil, let s = r.headers["session"] {
                let parts = s.split(separator: ";")
                session = String(parts[0])
            }
        }
        _ = try await request("PLAY", base, ["Range": "npt=now-"])
        queue.async { [self] in
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + 20, repeating: 20)
            t.setEventHandler { [weak self] in self?.send("OPTIONS", base, [:], cseqOut: nil) }
            t.resume()
            keepalive = t
        }
    }

    func stop() {
        queue.async { [self] in
            guard !closed else { return }
            send("TEARDOWN", "rtsp://\(host):\(port)\(path)", [:], cseqOut: nil)
            queue.asyncAfter(deadline: .now() + 0.1) { self.conn.cancel() }
            finish(nil, cancel: false)
        }
    }

    private func finish(_ e: Error?, cancel: Bool = true) {
        queue.async { [self] in
            guard !closed else { return }
            closed = true
            keepalive?.cancel()
            for (_, c) in pending { c.resume(throwing: e ?? ProtectError("Connection closed")) }
            pending = [:]
            if cancel { conn.cancel() }
            onClose?(e)
        }
    }

    private func request(_ method: String, _ url: String, _ headers: [String: String]) async throws -> Response {
        let r: Response = try await withCheckedThrowingContinuation { c in
            queue.async { [self] in
                guard !closed else { return c.resume(throwing: ProtectError("Connection closed")) }
                send(method, url, headers, cseqOut: c)
            }
        }
        guard r.status == 200 else { throw ProtectError("\(method) failed (\(r.status))") }
        return r
    }

    private func send(_ method: String, _ url: String, _ headers: [String: String], cseqOut: CheckedContinuation<Response, Error>?) {
        cseq += 1
        if let c = cseqOut { pending[cseq] = c }
        var s = "\(method) \(url) RTSP/1.0\r\nCSeq: \(cseq)\r\nUser-Agent: ProtectPop\r\n"
        if let session { s += "Session: \(session)\r\n" }
        for (k, v) in headers { s += "\(k): \(v)\r\n" }
        conn.send(content: Data((s + "\r\n").utf8), completion: .contentProcessed { _ in })
    }

    private func receive() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isDone, err in
            guard let self else { return }
            if let data { self.buf.append(data); self.parse() }
            if err != nil || isDone { self.finish(err) } else { self.receive() }
        }
    }

    private func parse() {
        while let first = buf.first {
            let s = buf.startIndex
            if first == 0x24 {  // '$' interleaved RTP/RTCP
                guard buf.count >= 4 else { return }
                let len = Int(buf[s + 2]) << 8 | Int(buf[s + 3])
                guard buf.count >= 4 + len else { return }
                let ch = buf[s + 1]
                if let h = channels[ch], let p = RTPPacket(buf[(s + 4)..<(s + 4 + len)]) { h(p) }
                buf.removeFirst(4 + len)
            } else {
                guard let end = buf.range(of: Data("\r\n\r\n".utf8)) else { return }
                let head = String(decoding: buf[s..<end.lowerBound], as: UTF8.self)
                var headers: [String: String] = [:]
                let lines = head.components(separatedBy: "\r\n")
                for l in lines.dropFirst() {
                    if let i = l.firstIndex(of: ":") {
                        headers[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces)
                    }
                }
                let bodyLen = Int(headers["content-length"] ?? "") ?? 0
                guard buf.count >= end.upperBound - s + bodyLen else { return }
                let body = Data(buf[end.upperBound..<(end.upperBound + bodyLen)])
                buf.removeFirst(end.upperBound - s + bodyLen)
                let status = Int(lines[0].split(separator: " ").dropFirst().first ?? "") ?? 0
                if let n = Int(headers["cseq"] ?? ""), let c = pending.removeValue(forKey: n) {
                    c.resume(returning: Response(status: status, headers: headers, body: body))
                }
            }
        }
    }
}
