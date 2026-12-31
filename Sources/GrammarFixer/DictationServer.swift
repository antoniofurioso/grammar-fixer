import Foundation
import Network

/// Tiny OpenAI-compatible endpoint on 127.0.0.1 so dictation apps (FluidVoice, etc.) can send each
/// transcript through Grammar Fixer: set the app's "OpenAI-compatible" provider to
/// http://127.0.0.1:11500/v1 with model `grammar-fixer` (Harper) or `grammar-fixer-rewrite` (Harper + Ollama).
/// Also answers the Grammar Fixer browser extension (/v1/browser/…, see BrowserExtension).
/// Listens on loopback only: nothing is reachable from the network.
@MainActor
final class DictationServer {
    static let models = ["grammar-fixer", "grammar-fixer-rewrite"]

    private var listener: NWListener?
    private var config: (on: Bool, port: UInt16)?
    private var openConnections = 0
    private let engine: CheckEngine
    private(set) var status = "Off"
    private var port: UInt16 = 0
    private var dictationOn = false
    private var extensionOn = false
    /// "Add to dictionary" from the browser extension.
    var onAddWord: ((String) -> Void)?

    private static let maxBody = 256 * 1024
    private static let maxHeader = 16 * 1024
    private static let maxConnections = 8

    init(engine: CheckEngine) { self.engine = engine }

    /// Runs while dictation or the browser extension is on; each only gets its own endpoints.
    func setEnabled(dictation: Bool, browserExtension: Bool, port: UInt16) {
        dictationOn = dictation
        extensionOn = browserExtension
        setListening(dictation || browserExtension, port: port)
    }

    private func setListening(_ on: Bool, port: UInt16) {
        if let c = config, c.on == on, c.port == port { return } // unchanged: keep the running listener
        config = (on, port)
        self.port = port
        listener?.stateUpdateHandler = nil
        listener?.cancel()
        listener = nil
        status = "Off"
        guard on, let p = NWEndpoint.Port(rawValue: port) else { return }
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: p)
        guard let l = try? NWListener(using: params) else { status = "Couldn't start"; return }
        l.newConnectionHandler = { [weak self] conn in
            Task { @MainActor in self?.serve(conn) }
        }
        l.stateUpdateHandler = { [weak self, weak l] state in
            Task { @MainActor in
                guard let self, let l, self.listener === l else { return } // ignore stale listeners
                switch state {
                case .ready: self.status = "Running on 127.0.0.1:\(port)"
                case .failed(let e): self.status = "Failed: \(e.localizedDescription) (port in use?)"
                default: break
                }
            }
        }
        l.start(queue: .main)
        listener = l
    }

    // MARK: HTTP

    private func serve(_ conn: NWConnection) {
        guard openConnections < Self.maxConnections else { conn.cancel(); return }
        openConnections += 1
        conn.stateUpdateHandler = { [weak self] state in
            if case .cancelled = state { Task { @MainActor in self?.openConnections -= 1 } }
        }
        conn.start(queue: .main)
        // Drop connections that never finish (long enough for an AI check from the browser extension).
        DispatchQueue.main.asyncAfter(deadline: .now() + 75) { conn.cancel() }
        receive(conn, buffer: Data())
    }

    private func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, error in
            Task { @MainActor in
                guard let self else { return }
                var buf = buffer
                if let data { buf.append(data) }
                switch Request.parse(buf, maxHeader: Self.maxHeader, maxBody: Self.maxBody) {
                case .complete(let req):
                    let resp = await self.handle(req)
                    conn.send(content: resp, completion: .contentProcessed { _ in conn.cancel() })
                case .invalid(let code):
                    conn.send(content: self.json(code, ["error": ["message": "Bad request"]]),
                              completion: .contentProcessed { _ in conn.cancel() })
                case .incomplete where done || error != nil:
                    conn.cancel()
                case .incomplete:
                    self.receive(conn, buffer: buf)
                }
            }
        }
    }

    private struct Request {
        let method: String, path: String, host: String, origin: String?, body: Data

        enum Parse { case complete(Request), incomplete, invalid(Int) }

        static func parse(_ d: Data, maxHeader: Int, maxBody: Int) -> Parse {
            guard let sep = d.range(of: Data("\r\n\r\n".utf8)) else {
                return d.count > maxHeader ? .invalid(400) : .incomplete
            }
            guard sep.lowerBound <= maxHeader, let head = String(data: d[..<sep.lowerBound], encoding: .utf8) else {
                return .invalid(400)
            }
            let lines = head.components(separatedBy: "\r\n")
            let first = lines.first?.split(separator: " ") ?? []
            guard first.count >= 2 else { return .invalid(400) }
            var headers: [String: String] = [:]
            for l in lines.dropFirst() {
                let p = l.split(separator: ":", maxSplits: 1)
                if p.count == 2 { headers[p[0].lowercased()] = p[1].trimmingCharacters(in: .whitespaces) }
            }
            let len = headers["content-length"].map { Int($0) ?? -1 } ?? 0
            guard len >= 0 else { return .invalid(400) }
            guard len <= maxBody else { return .invalid(413) }
            let body = d[sep.upperBound...]
            guard body.count >= len else { return .incomplete }
            return .complete(Request(method: String(first[0]), path: String(first[1]),
                                     host: headers["host"] ?? "", origin: headers["origin"], body: Data(body.prefix(len))))
        }
    }

    private func handle(_ r: Request) async -> Data {
        // Only this Mac's own apps: refuse web pages (DNS rebinding / cross-site requests).
        let okHosts = ["127.0.0.1:\(port)", "localhost:\(port)", "[::1]:\(port)"]
        guard okHosts.contains(r.host.lowercased()) else { return json(403, ["error": ["message": "Forbidden"]]) }
        let path = r.path.split(separator: "?").first.map(String.init) ?? r.path
        // Browser extension: only its own origin (moz-extension:// / chrome-extension://).
        if path.hasPrefix("/v1/browser/") {
            guard extensionOn, r.method == "POST", let family = BrowserExtension.family(origin: r.origin) else {
                return json(403, ["error": ["message": "Forbidden"]])
            }
            BrowserExtension.seen(family)
            return await browser(String(path.dropFirst("/v1/browser/".count)), r.body)
        }
        guard dictationOn, r.origin == nil || r.origin == "null" else {
            return json(403, ["error": ["message": "Forbidden"]])
        }
        switch (r.method, path) {
        case ("GET", "/v1/models"), ("GET", "/models"):
            return json(200, ["object": "list", "data": Self.models.map { ["id": $0, "object": "model", "owned_by": "grammar-fixer"] }])
        case ("POST", "/v1/chat/completions"), ("POST", "/chat/completions"):
            return await chat(r.body)
        default:
            return json(404, ["error": ["message": "Not found"]])
        }
    }

    private func chat(_ body: Data) async -> Data {
        guard let req = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let messages = req["messages"] as? [[String: Any]] else {
            return json(400, ["error": ["message": "Invalid request"]])
        }
        let model = req["model"] as? String ?? Self.models[0]
        // The transcript is the last user message (content: string or [{type:text,text:…}]).
        let userText: String = messages.last(where: { ($0["role"] as? String) == "user" }).map { m in
            if let s = m["content"] as? String { return s }
            if let parts = m["content"] as? [[String: Any]] { return parts.compactMap { $0["text"] as? String }.joined() }
            return ""
        } ?? ""
        let transcript = Self.extractTranscript(userText)

        var out = transcript
        if let e = await EngineFixer(engine: engine, options: .current(ai: true)).edits(for: transcript) {
            out = e.applied(to: transcript)
        }
        // Rewrite only if the model gave a sane answer; otherwise keep the grammar-fixed text.
        if model == "grammar-fixer-rewrite", case .success(let r) = await OllamaRewriter.fromSettings().rewrite(out),
           !r.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            out = r
        }
        if req["stream"] as? Bool == true { return stream(out, model: model) }
        let created = Int(Date().timeIntervalSince1970)
        return json(200, [
            "id": "chatcmpl-gf\(created)", "object": "chat.completion", "created": created, "model": model,
            "choices": [["index": 0, "finish_reason": "stop", "message": ["role": "assistant", "content": out]]],
            "usage": ["prompt_tokens": 0, "completion_tokens": 0, "total_tokens": 0],
        ])
    }

    // MARK: Browser extension

    private func browser(_ op: String, _ body: Data) async -> Data {
        let req = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        switch op {
        case "status":
            return json(200, ["ok": true, "paused": Settings.isPaused, "underline": Settings.liveUnderline,
                              "extensionVersion": BrowserExtension.version])
        case "check":
            guard let text = req["text"] as? String, (text as NSString).length <= 50_000 else {
                return json(400, ["error": ["message": "Invalid request"]])
            }
            // Paused / underlines off in the app: the extension shows nothing either.
            guard !Settings.isPaused, Settings.liveUnderline else { return json(200, ["issues": [Any](), "deep": false]) }
            let ai = req["ai"] as? Bool == true && Settings.aiProofreadLive
            let issues = await engine.check(text, .current(ai: ai)) ?? []
            return json(200, [
                "issues": issues.map { i -> [String: Any] in
                    ["start": i.range.location, "length": i.range.length, "message": i.message,
                     "suggestion": i.suggestion ?? NSNull(), "kind": i.kind, "source": i.source.rawValue]
                },
                // The extension reloads itself when its folder has a newer version.
                "extensionVersion": BrowserExtension.version,
                // Worth a second, slower request with ai: true (same limit as the app's underlines).
                "deep": !ai && Settings.aiProofreadLive && (text as NSString).length <= 1500,
            ])
        case "add-word":
            guard let w = (req["word"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !w.isEmpty, w.count <= 64, !w.contains(where: \.isNewline) else {
                return json(400, ["error": ["message": "Invalid word"]])
            }
            onAddWord?(w)
            return json(200, ["ok": true])
        default:
            return json(404, ["error": ["message": "Not found"]])
        }
    }

    /// Dictation apps may wrap the transcript in their own prompt; take the quoted/tagged part if any.
    static func extractTranscript(_ s: String) -> String {
        for (open, close) in [("<transcript>", "</transcript>"), ("<text>", "</text>")] {
            if let a = s.range(of: open), let b = s.range(of: close, range: a.upperBound..<s.endIndex) {
                return String(s[a.upperBound..<b.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return s
    }

    /// Server-sent events, for clients that ask for streaming.
    private func stream(_ text: String, model: String) -> Data {
        let created = Int(Date().timeIntervalSince1970)
        func chunk(_ delta: [String: Any], _ finish: Any) -> String {
            let obj: [String: Any] = ["id": "chatcmpl-gf\(created)", "object": "chat.completion.chunk", "created": created,
                                      "model": model, "choices": [["index": 0, "delta": delta, "finish_reason": finish]]]
            let d = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
            return "data: " + (String(data: d, encoding: .utf8) ?? "{}") + "\n\n"
        }
        let body = chunk(["role": "assistant", "content": text], NSNull()) + chunk([:], "stop") + "data: [DONE]\n\n"
        return response(200, body, type: "text/event-stream")
    }

    private func json(_ code: Int, _ obj: Any) -> Data {
        let d = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
        return response(code, String(data: d, encoding: .utf8) ?? "{}", type: "application/json")
    }

    private func response(_ code: Int, _ body: String, type: String) -> Data {
        let reason = [200: "OK", 400: "Bad Request", 403: "Forbidden", 404: "Not Found", 413: "Payload Too Large"][code] ?? "Error"
        let b = Data(body.utf8)
        let head = "HTTP/1.1 \(code) \(reason)\r\nContent-Type: \(type); charset=utf-8\r\nContent-Length: \(b.count)\r\n"
            + "Connection: close\r\n\r\n"
        return Data(head.utf8) + b
    }
}
