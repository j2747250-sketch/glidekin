import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum ModelError: Error, Equatable, CustomStringConvertible {
    case config(String), auth, notFound, rateLimited(retryAfter: Double?), server(Int), rejected(String), dropped, offline(String)
    public var description: String {
        switch self {
        case .config(let s): return s
        case .auth: return "The provider rejected the API key. Check it in Settings."
        case .notFound: return "The provider doesn't know that model or address. Check Settings."
        case .rateLimited: return "The provider is rate-limiting you, or your credit has run out."
        case .server(let c): return "The provider had an error (\(c)). Try again shortly."
        case .rejected(let s): return "The provider refused the request: \(s)"
        case .dropped: return "The connection dropped before the reply finished."
        case .offline(let s): return "Can't reach the provider: \(s)"
        }
    }
    var retryable: Bool {
        switch self { case .rateLimited, .server, .dropped, .offline: return true; default: return false }
    }
}

public struct ModelRequest: Sendable {
    public var system: String, user: String, images: [ScreenImage]
    public init(system: String, user: String, images: [ScreenImage]) { self.system = system; self.user = user; self.images = images }
}

public struct ModelStream: Sendable {
    public var chunks: AsyncThrowingStream<String, Error>
    public var cancel: @Sendable () -> Void
    public init(chunks: AsyncThrowingStream<String, Error>, cancel: @escaping @Sendable () -> Void) { self.chunks = chunks; self.cancel = cancel }
}

/// The request starts when `stream` is called, not when it is first read. Speculation depends on that.
public protocol PlannerModel: Sendable { func stream(_ r: ModelRequest) -> ModelStream }

public enum Wire {
    public enum Event: Equatable { case text(String), finished, failed(String), other }

    public static func body(_ r: ModelRequest, _ c: ProviderConfig) throws -> Data {
        func b64(_ i: ScreenImage) -> String { i.jpeg.base64EncodedString() }
        let o: [String: Any]
        switch c.kind {
        case .openAIResponses:
            var content: [[String: Any]] = r.images.map { ["type": "input_image", "image_url": "data:image/jpeg;base64,\(b64($0))"] }
            content.append(["type": "input_text", "text": r.user])
            var d: [String: Any] = ["model": c.model, "stream": true, "store": false, "max_output_tokens": 4000,
                                    "instructions": r.system, "input": [["role": "user", "content": content]]]
            if !c.effort.isEmpty { d["reasoning"] = ["effort": c.effort] }
            o = d
        case .anthropic:
            var content: [[String: Any]] = r.images.map { ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": b64($0)]] }
            content.append(["type": "text", "text": r.user])
            var d: [String: Any] = ["model": c.model, "stream": true, "max_tokens": 4000,
                 "system": [["type": "text", "text": r.system, "cache_control": ["type": "ephemeral"]]],
                 "messages": [["role": "user", "content": content]]]
            if c.effort == "none" { d["thinking"] = ["type": "disabled"] }
            else if !c.effort.isEmpty { d["output_config"] = ["effort": c.effort] }
            o = d
        case .chatCompletions:
            let user: Any = r.images.isEmpty ? r.user :
                (r.images.map { ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(b64($0))"]] as [String: Any] } + [["type": "text", "text": r.user]])
            var d: [String: Any] = ["model": c.model, "stream": true,
                                    "messages": [["role": "system", "content": r.system], ["role": "user", "content": user]]]
            if !c.effort.isEmpty { d["reasoning_effort"] = c.effort }
            o = d
        }
        return try JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])
    }

    public static func request(_ r: ModelRequest, _ c: ProviderConfig, key: String) throws -> URLRequest {
        try c.validate()
        let path = c.kind == .openAIResponses ? "/responses" : c.kind == .anthropic ? "/messages" : "/chat/completions"
        let base = c.baseURL.hasSuffix("/") ? String(c.baseURL.dropLast()) : c.baseURL
        guard let url = URL(string: base + path) else { throw ModelError.config("The provider address isn't a valid URL.") }
        var q = URLRequest(url: url, timeoutInterval: 25)
        q.httpMethod = "POST"
        q.setValue("application/json", forHTTPHeaderField: "Content-Type")
        q.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if c.kind == .anthropic {
            q.setValue(key, forHTTPHeaderField: "x-api-key"); q.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        } else if !key.isEmpty { q.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        q.httpBody = try body(r, c)
        return q
    }

    public static func parse(line: String, kind: ProviderConfig.Kind) -> Event {
        guard line.hasPrefix("data:") else { return .other }
        let d = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
        if d == "[DONE]" { return .finished }
        guard let o = (try? JSONSerialization.jsonObject(with: Data(d.utf8))) as? [String: Any] else { return .other }
        func message(_ x: Any?) -> String { ((x as? [String: Any])?["message"] as? String) ?? "unknown error" }
        if let e = o["error"], !(e is NSNull) { return .failed(message(e)) }
        switch kind {
        case .openAIResponses:
            switch o["type"] as? String {
            case "response.output_text.delta": return .text(o["delta"] as? String ?? "")
            case "response.completed": return .finished
            case "response.failed": return .failed(message((o["response"] as? [String: Any])?["error"]))
            case "response.incomplete": return .failed("the reply was cut short")
            case "error": return .failed(o["message"] as? String ?? "unknown error")
            default: return .other
            }
        case .anthropic:
            switch o["type"] as? String {
            case "content_block_delta": return ((o["delta"] as? [String: Any])?["text"] as? String).map { .text($0) } ?? .other
            case "message_stop": return .finished
            default: return .other
            }
        case .chatCompletions:
            guard let c = (o["choices"] as? [[String: Any]])?.first else { return .other }
            if let t = (c["delta"] as? [String: Any])?["content"] as? String, !t.isEmpty { return .text(t) }
            return c["finish_reason"] is String ? .finished : .other
        }
    }

    static func status(_ code: Int, _ h: HTTPURLResponse, body: Data) -> ModelError {
        switch code {
        case 401, 403: return .auth
        case 404: return .notFound
        case 429, 402: return .rateLimited(retryAfter: (h.value(forHTTPHeaderField: "retry-after")).flatMap(Double.init))
        case 500...: return .server(code)
        default:
            let m = ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any]).flatMap { ($0["error"] as? [String: Any])?["message"] as? String }
            return .rejected(m.map { String($0.prefix(240)) } ?? "HTTP \(code)")
        }
    }
}

/// One warm URLSession (HTTP/2, kept-alive TLS) shared by all requests.
public final class HTTPPlanner: PlannerModel, @unchecked Sendable {
    let config: ProviderConfig, key: String
    private let router = Router()
    private let session: URLSession

    public init(config: ProviderConfig, key: String) {
        self.config = config; self.key = key
        let c = URLSessionConfiguration.ephemeral     // nothing about the screen touches a disk cache
        c.urlCache = nil; c.httpCookieStorage = nil
        session = URLSession(configuration: c, delegate: router, delegateQueue: nil)
    }
    deinit { session.finishTasksAndInvalidate() }

    /// Opens the TLS connection while you are still talking.
    public func warmUp() {
        guard (try? config.validate()) != nil, let u = URL(string: config.baseURL) else { return }
        var r = URLRequest(url: u, timeoutInterval: 5); r.httpMethod = "HEAD"
        session.dataTask(with: r).resume()
    }

    public func stream(_ r: ModelRequest) -> ModelStream {
        let (out, cont) = AsyncThrowingStream<String, Error>.makeStream()
        let work = Task { [self] in
            do {
                let req = try Wire.request(r, config, key: key)
                var attempt = 0
                while true {
                    var got = false, finished = false
                    do {
                        for try await line in router.lines(session, req) {
                            switch Wire.parse(line: line, kind: config.kind) {
                            case .text(let t): got = true; cont.yield(t)
                            case .finished: finished = true
                            case .failed(let m): throw ModelError.rejected(m)
                            case .other: break
                            }
                        }
                        try Task.checkCancellation()
                        if !finished { throw ModelError.dropped }
                        cont.finish(); return
                    } catch let e as ModelError where e.retryable && !got && attempt < 2 {
                        // Safe to retry only because nothing has been acted on yet.
                        attempt += 1
                        var pause = 0.25 * pow(3, Double(attempt - 1))
                        if case .rateLimited(let after?) = e { if after > 5 { throw e }; pause = max(pause, after) }
                        try await Task.sleep(nanoseconds: UInt64(pause * 1e9))
                    }
                }
            } catch { cont.finish(throwing: error) }
        }
        cont.onTermination = { _ in work.cancel() }
        return ModelStream(chunks: out, cancel: { work.cancel() })
    }
}

private final class Router: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private final class Sink { var buf = Data(), status: HTTPURLResponse?, cont: AsyncThrowingStream<String, Error>.Continuation
        init(_ c: AsyncThrowingStream<String, Error>.Continuation) { cont = c } }
    private var sinks: [Int: Sink] = [:]
    private let lock = NSLock()
    private func sink(_ id: Int) -> Sink? { lock.lock(); defer { lock.unlock() }; return sinks[id] }

    func lines(_ s: URLSession, _ r: URLRequest) -> AsyncThrowingStream<String, Error> {
        let (st, c) = AsyncThrowingStream<String, Error>.makeStream()
        let t = s.dataTask(with: r)
        lock.lock(); sinks[t.taskIdentifier] = Sink(c); lock.unlock()
        c.onTermination = { _ in t.cancel() }
        t.resume()
        return st
    }
    func urlSession(_ s: URLSession, dataTask t: URLSessionDataTask, didReceive r: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        sink(t.taskIdentifier)?.status = r as? HTTPURLResponse
        completionHandler(.allow)
    }
    func urlSession(_ s: URLSession, dataTask t: URLSessionDataTask, didReceive data: Data) {
        guard let k = sink(t.taskIdentifier) else { return }
        k.buf.append(data)
        guard (k.status?.statusCode ?? 200) < 300 else { return }
        while let n = k.buf.firstIndex(of: 10) {
            var line = k.buf[k.buf.startIndex..<n]
            if line.last == 13 { line = line.dropLast() }
            k.cont.yield(String(decoding: line, as: UTF8.self))
            k.buf = Data(k.buf[k.buf.index(after: n)...])
        }
    }
    func urlSession(_ s: URLSession, task t: URLSessionTask, didCompleteWithError e: Error?) {
        lock.lock(); let k = sinks.removeValue(forKey: t.taskIdentifier); lock.unlock()
        guard let k else { return }
        if let e { k.cont.finish(throwing: (e as? URLError)?.code == .cancelled ? CancellationError() : ModelError.offline(e.localizedDescription)); return }
        if let h = k.status, h.statusCode >= 300 { k.cont.finish(throwing: Wire.status(h.statusCode, h, body: k.buf)); return }
        if !k.buf.isEmpty { k.cont.yield(String(decoding: k.buf, as: UTF8.self)) }
        k.cont.finish()
    }
    /// A redirect could carry the key and the screenshot to another host.
    func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection r: HTTPURLResponse, newRequest: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
