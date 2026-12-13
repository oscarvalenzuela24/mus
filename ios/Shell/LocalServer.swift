import Foundation
import Network

// Servidor HTTP local en 127.0.0.1 (puerto fijo para conservar el origen y su
// localStorage entre lanzamientos). Bajo musapp:// WKWebView no garantiza
// contexto seguro; sin el, Media Session y EME (FairPlay del SDK de Spotify)
// quedan restringidos. http://127.0.0.1 es un origen de confianza.
final class LocalServer {
    static let shared = LocalServer()
    static let port: UInt16 = 8787
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "mus.localserver")
    private let ctl = DispatchQueue(label: "mus.localserver.ctl")
    private let runningLock = NSLock()
    private var _running = false
    private(set) var running: Bool {
        get { runningLock.lock(); defer { runningLock.unlock() }; return _running }
        set { runningLock.lock(); _running = newValue; runningLock.unlock() }
    }

    func start() -> Bool {
        // Estado (running/listener) solo en ctl: antes viewDidLoad (main) y
        // ensureRunning/listenerDied (ctl) lo tocaban en paralelo.
        return ctl.sync { startLocked() }
    }

    private let boundPortLock = NSLock()
    private var _boundPort: UInt16 = LocalServer.port
    private(set) var boundPort: UInt16 {
        get { boundPortLock.lock(); defer { boundPortLock.unlock() }; return _boundPort }
        set { boundPortLock.lock(); _boundPort = newValue; boundPortLock.unlock() }
    }

    private func startLocked() -> Bool {
        if running { return true }
        if bind(requiredEndpoint: true) { return true }
        return bind(requiredEndpoint: false)
    }

    /// Revive el listener si iOS lo mato al suspender la app (NWListener pasa a .failed
    /// y `running` seguia en true: el WebView y los ficheros locales quedaban sin servidor).
    func ensureRunning() {
        ctl.async { [weak self] in
            guard let self else { return }
            if let l = self.listener, self.running {
                var alive = false
                switch l.state { case .ready, .waiting: alive = true; default: break }
                if !alive { self.running = false; self.listener = nil; l.cancel() }
            }
            _ = self.startLocked()
        }
    }

    private func listenerDied(_ l: NWListener?) {
        ctl.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, let l, self.listener === l else { return }
            self.running = false; self.listener = nil; l.cancel()
            _ = self.startLocked()
        }
    }

    private func bind(requiredEndpoint: Bool) -> Bool {
        guard let nwPort = NWEndpoint.Port(rawValue: Self.port) else { return false }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        if requiredEndpoint {
            params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: nwPort)
        } else {
            params.requiredInterfaceType = .loopback
        }
        func attemptBind(_ l: NWListener) -> Bool {
            l.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
            let sem = DispatchSemaphore(value: 0)
            let stateLock = NSLock()
            var ok = false
            var signaled = false
            l.stateUpdateHandler = { [weak self, weak l] st in
                switch st {
                case .ready:
                    stateLock.lock()
                    let first = !signaled
                    if first {
                        signaled = true; ok = true
                        if let self, let p = l?.port?.rawValue, p != self.boundPort {
                            self.boundPort = p
                            NotificationCenter.default.post(name: Notification.Name("musLocalServerPortChanged"), object: nil)
                        }
                    }
                    stateLock.unlock()
                    if first { sem.signal() }
                case .failed, .cancelled:
                    stateLock.lock()
                    let first = !signaled
                    if first { signaled = true }
                    stateLock.unlock()
                    if first { sem.signal() }
                    else { self?.listenerDied(l) }
                default: break
                }
            }
            l.start(queue: queue)
            _ = sem.wait(timeout: .now() + 3)
            stateLock.lock()
            let bound = ok
            signaled = true
            stateLock.unlock()
            if bound { listener = l; running = true } else { l.cancel() }
            return bound
        }
        if requiredEndpoint {
            guard let l = try? NWListener(using: params) else { return false }
            return attemptBind(l)
        }
        // Sin endpoint requerido: primero el puerto fijo 8787 (misma params loopback);
        // solo si falla, efímero — cambiar de puerto cambia el origen y borra localStorage (§68).
        if let l = try? NWListener(using: params, on: nwPort), attemptBind(l) { return true }
        guard let l2 = try? NWListener(using: params) else { return false }
        return attemptBind(l2)
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        // Timeout solo para lectura de cabeceras (cancelable; sin retener conn en main).
        let headerTimeout = DispatchWorkItem { conn.cancel() }
        queue.asyncAfter(deadline: .now() + 20, execute: headerTimeout)
        readRequest(conn, buffer: Data(), timeout: headerTimeout)
    }

    private func readRequest(_ conn: NWConnection, buffer: Data, timeout: DispatchWorkItem) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { timeout.cancel(); conn.cancel(); return }
            var buf = buffer
            if let data { buf.append(data) }
            if let headEnd = buf.range(of: Data("\r\n\r\n".utf8)) {
                timeout.cancel()
                let head = String(decoding: buf[buf.startIndex..<headEnd.lowerBound], as: UTF8.self)
                self.respond(conn, head: head)
                return
            }
            if error != nil || isComplete || buf.count > 256 * 1024 { timeout.cancel(); conn.cancel(); return }
            self.readRequest(conn, buffer: buf, timeout: timeout)
        }
    }

    private func respond(_ conn: NWConnection, head: String) {
        let lines = head.components(separatedBy: "\r\n")
        guard let first = lines.first else { conn.cancel(); return }
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { conn.cancel(); return }
        let method = String(parts[0])
        let rawPath = String(parts[1])
        let path = rawPath.split(separator: "?").first.map(String.init) ?? rawPath
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let c = line.firstIndex(of: ":") else { continue }
            headers[line[..<c].lowercased()] = line[line.index(after: c)...].trimmingCharacters(in: .whitespaces)
        }
        // Anti DNS-rebinding: solo atender el Host propio (otras webs en Safari no deben leer ficheros locales).
        guard let host = headers["host"]?.lowercased(),
              host == "127.0.0.1:\(Self.port)" || host == "localhost:\(Self.port)" || host == "127.0.0.1:\(boundPort)" || host == "localhost:\(boundPort)" || host == "127.0.0.1" || host == "localhost" else {
            send(conn, status: "403 Forbidden", headers: ["Content-Type": "text/plain"], body: Data()); return
        }
        if method == "OPTIONS" {
            send(conn, status: "204 No Content", headers: ["Allow": "GET, HEAD", "Content-Length": "0"], body: Data()); return
        }
        guard method == "GET" || method == "HEAD" else {
            send(conn, status: "405 Method Not Allowed", headers: ["Allow": "GET, HEAD", "Content-Type": "text/plain"], body: Data()); return
        }
        if path.hasSuffix("/favicon.ico") {
            send(conn, status: "204 No Content", headers: ["Content-Type": "image/x-icon"], body: Data()); return
        }
        if path == "/" || path.hasSuffix("/index.html") {
            guard let url = Bundle.main.url(forResource: "index", withExtension: "html"),
                  let data = try? Data(contentsOf: url) else {
                send(conn, status: "404 Not Found", headers: ["Content-Type": "text/plain"], body: Data()); return
            }
            send(conn, status: "200 OK", headers: ["Content-Type": "text/html; charset=utf-8", "Cache-Control": "no-cache"], body: method == "HEAD" ? Data() : data, contentLength: data.count)
            return
        }
        if path.hasPrefix("/local/") {
            let raw = String(path.dropFirst("/local/".count))
            guard let name = MusSchemeHandler.safeName(raw),
                  let file = try? FileHandle(forReadingFrom: MusSchemeHandler.musDir.appendingPathComponent(name)) else {
                send(conn, status: "404 Not Found", headers: ["Content-Type": "text/plain"], body: Data()); return
            }
            let total = (try? file.seekToEnd()) ?? 0 // throwing: sin NSException si el fichero desaparece en vuelo
            var start: UInt64 = 0, end: UInt64 = total > 0 ? total - 1 : 0
            var status = "200 OK"
            var extra: [String: String] = [:]
            if total > 0, let range = headers["range"] {
                if let r = Self.parseRange(range, total: total) {
                    start = r.0; end = r.1; status = "206 Partial Content"
                    extra["Content-Range"] = "bytes \(start)-\(end)/\(total)"
                } else {
                    var h416 = ["Content-Range": "bytes */\(total)", "Content-Type": MusSchemeHandler.mime(for: name), "Content-Length": "0"]
                    h416["Connection"] = "close"
                    var out = "HTTP/1.1 416 Range Not Satisfiable\r\n"
                    for (k, v) in h416 { out += "\(k): \(v)\r\n" }
                    out += "\r\n"
                    try? file.close()
                    conn.send(content: Data(out.utf8), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
                    return
                }
            }
            try? file.seek(toOffset: start)
            let contentLength: UInt64 = total > 0 ? end - start + 1 : 0
            var h = extra
            h["Content-Type"] = MusSchemeHandler.mime(for: name)
            if name.hasPrefix("art-") {
                h["Cache-Control"] = "no-cache" // un _tall15 regenerado no debe quedar congelado en WebKit (§44)
                if let attrs = try? FileManager.default.attributesOfItem(atPath: MusSchemeHandler.musDir.appendingPathComponent(name).path),
                   let mt = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 {
                    h["ETag"] = "\"\(total)-\(Int(mt * 1000))\""
                }
                if let et = h["ETag"],
                   let inm = headers["if-none-match"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                   inm == et || inm == "W/\(et)" || inm == "*" {
                    try? file.close()
                    send(conn, status: "304 Not Modified", headers: ["ETag": et, "Cache-Control": "no-cache"], body: Data())
                    return
                }
            }
            h["Accept-Ranges"] = "bytes"
            h["Content-Length"] = "\(contentLength)"
            h["Connection"] = "close"
            var out = "HTTP/1.1 \(status)\r\n"
            for (k, v) in h { out += "\(k): \(v)\r\n" }
            out += "\r\n"
            if method == "HEAD" {
                // HEAD: cerrar SOLO tras enviar las cabeceras (antes el
                // cancel inmediato cortaba la respuesta en vuelo).
                try? file.close()
                conn.send(content: Data(out.utf8), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
                return
            }
            // Chunks encadenados al envío de cabeceras: si el cliente ya cerró, no se lee disco.
            conn.send(content: Data(out.utf8), completion: .contentProcessed { [weak self] err in
                guard err == nil, let self else { try? file.close(); conn.cancel(); return }
                self.sendFileChunks(conn, handle: file, remaining: contentLength)
            })
            return
        }
        send(conn, status: "404 Not Found", headers: ["Content-Type": "text/plain"], body: Data())
    }

    private func send(_ conn: NWConnection, status: String, headers: [String: String], body: Data, contentLength: Int? = nil) {
        var h = headers
        h["Content-Length"] = "\(contentLength ?? body.count)"
        h["Connection"] = "close"
        var out = "HTTP/1.1 \(status)\r\n"
        for (k, v) in h { out += "\(k): \(v)\r\n" }
        out += "\r\n"
        var payload = Data(out.utf8)
        payload.append(body)
        conn.send(content: payload, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
    }

    private func sendFileChunks(_ conn: NWConnection, handle: FileHandle, remaining: UInt64) {
        var left = remaining
        func step() {
            if left == 0 {
                try? handle.close()
                conn.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
                return
            }
            let n = Int(min(left, 256 * 1024))
            guard let chunk = (try? handle.read(upToCount: n)) ?? nil, !chunk.isEmpty else {
                try? handle.close()
                conn.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
                return
            }
            left -= UInt64(chunk.count)
            let isLast = (left == 0)
            conn.send(content: chunk, contentContext: isLast ? .finalMessage : .defaultMessage, isComplete: isLast, completion: .contentProcessed { err in
                if err != nil || isLast { try? handle.close(); conn.cancel() } else { step() }
            })
        }
        step()
    }

    static func parseRange(_ header: String, total: UInt64) -> (UInt64, UInt64)? {
        guard header.hasPrefix("bytes="), total > 0 else { return nil }
        let spec = header.dropFirst(6).split(separator: ",").first.map(String.init) ?? ""
        let parts = spec.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        func u64(_ s: Substring) -> UInt64? { UInt64(s.trimmingCharacters(in: .whitespaces)) }
        var start: UInt64 = 0, end: UInt64 = total - 1
        if parts[0].isEmpty {
            let suffix = u64(parts[1]) ?? UInt64.max
            guard suffix > 0 else { return nil }
            start = suffix >= total ? 0 : total - suffix
        } else {
            guard let st = u64(parts[0]) else { return nil }
            start = st
            if !parts[1].isEmpty { end = u64(parts[1]) ?? UInt64.max }
        }
        if start > end || start >= total { return nil }
        if end >= total { end = total - 1 }
        return (start, end)
    }
}
