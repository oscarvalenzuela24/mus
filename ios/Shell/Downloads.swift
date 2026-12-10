import Foundation
import UIKit

// Descargas YouTube (Innertube) en iOS — port fiel de Innertube.java:
// clientes VISIONOS/ANDROID_VR/TVHTML5 con visitorData de sw.js_data,
// resolución de audio y descarga por chunks con Range + verificación.

final class DownloadManager {
    var onStatus: ((Int, String) -> Void)?
    var onSearchResult: ((Int, String) -> Void)?
    var onChanged: (() -> Void)?
    private var cancelledIDs: Set<Int> = []
    private var cancelTokens: [Int: UUID] = [:]
    private let cancelLock = NSLock()
    func cancelDownload(id: Int) { cancelLock.lock(); cancelledIDs.insert(id); cancelLock.unlock() }
    func isCancelled(id: Int) -> Bool { cancelLock.lock(); defer { cancelLock.unlock() }; return cancelledIDs.contains(id) }
    // Token por intento: los ids del JS renacen en cada carga de pagina y una
    // descarga vieja no debe resucitar ni borrar la cancelacion de la nueva.
    func beginDownload(id: Int) -> UUID {
        let g = UUID()
        cancelLock.lock(); cancelTokens[id] = g; cancelledIDs.remove(id); cancelLock.unlock()
        return g
    }
    func isCancelled(id: Int, gen: UUID) -> Bool {
        cancelLock.lock(); defer { cancelLock.unlock() }
        return cancelTokens[id] != gen || cancelledIDs.contains(id)
    }
    func clearCancelled(id: Int, gen: UUID) {
        cancelLock.lock()
        if cancelTokens[id] == gen { cancelTokens.removeValue(forKey: id); cancelledIDs.remove(id) }
        cancelLock.unlock()
    }

    private func sanitize(_ base: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:?*\"<>|")
        let s = base.unicodeScalars.map { bad.contains($0) ? "-" : Character($0) }
        let cleaned = String(s).trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty { return "mus" }
        var out = String(cleaned.prefix(120))
        if out.hasPrefix("art-") { out = "art_" + String(out.dropFirst(4)) } // "art-*" lo ocultan las listas de descargas
        while out.utf8.count > 180 { out.removeLast() } // limite en bytes UTF-8, con margen para extension y .part
        return out
    }

    @discardableResult func saveFile(name: String, base64: String) -> Bool {
        guard let data = Data(base64Encoded: base64), data.count <= 2 * 1024 * 1024,
              let safe = MusSchemeHandler.safeName(name),
              safe.lowercased().hasSuffix(".jpg") || safe.lowercased().hasSuffix(".jpeg") else { return false }
        let dest = MusSchemeHandler.musDir.appendingPathComponent(safe)
        return (try? data.write(to: dest, options: .atomic)) != nil
    }

    func search(query: String, id: Int) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            do {
                let json = try Innertube.search(query)
                self?.onSearchResult?(id, json)
            } catch {
                self?.onSearchResult?(id, "[]")
            }
        }
    }

    private final class BGBox {
        private var id: UIBackgroundTaskIdentifier = .invalid
        private let lock = NSLock()
        func set(_ v: UIBackgroundTaskIdentifier) { lock.lock(); id = v; lock.unlock() }
        func take() -> UIBackgroundTaskIdentifier { lock.lock(); defer { lock.unlock() }; let v = id; id = .invalid; return v }
    }

    func download(videoId: String, baseName: String, id: Int) {
        // El handler de expiracion DEBE terminar la tarea: si no, iOS mata la app.
        let box = BGBox()
        box.set(UIApplication.shared.beginBackgroundTask(withName: "mus-download-\(id)") { [weak self, box] in
            self?.cancelDownload(id: id)
            let t = box.take(); if t != .invalid { UIApplication.shared.endBackgroundTask(t) }
        })
        let cancelGen = beginDownload(id: id)
        let base = sanitize(baseName)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            defer {
                self?.clearCancelled(id: id, gen: cancelGen)
                DispatchQueue.main.async {
                    let t = box.take(); if t != .invalid { UIApplication.shared.endBackgroundTask(t) }
                }
            }
            self?.onStatus?(id, "working")
            var outURL: URL?
            do {
                let t = try Innertube.resolveAudio(videoId: videoId, shouldCancel: { [weak self] in self?.isCancelled(id: id, gen: cancelGen) == true })
                guard !t.mime.contains("webm") else { throw NSError(domain: "mus", code: -3, userInfo: [NSLocalizedDescriptionKey: "audio solo WebM (no playable en iOS)"]) }
                let out = MusSchemeHandler.musDir.appendingPathComponent(base + Innertube.ext(t.mime))
                let part = MusSchemeHandler.musDir.appendingPathComponent(base + ".part-" + String(id) + Innertube.ext(t.mime))
                outURL = part
                try Innertube.download(t, to: part, shouldCancel: { [weak self] in self?.isCancelled(id: id, gen: cancelGen) == true })
                if FileManager.default.fileExists(atPath: out.path) { try FileManager.default.removeItem(at: out) }
                try FileManager.default.moveItem(at: part, to: out)
                self?.onStatus?(id, "done:" + out.lastPathComponent)
                self?.onChanged?()
            } catch {
                // No dejar parciales corruptos en la biblioteca: se borra el fichero.
                if let outURL { try? FileManager.default.removeItem(at: outURL) }
                let msg = (error as NSError).localizedDescription
                self?.onStatus?(id, "error:" + msg)
                self?.onChanged?()
            }
        }
    }
}

enum Innertube {
    private static let apiKey = "AIzaSyAO_FJ2SlqU8QSTEHLGCilw_Y9_11qcW8s"
    private static let webUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/141.0.0.0 Safari/537.36"
    private static var visitorDataCache: String?
    private static let visitorLock = NSLock()

    struct Cfg {
        let name, version, ua, origin: String?
        let num: Int
        let fields: [String: String]
        // origin libre de opcionales en uso: se pasa como String? abajo
        let nameV, versionV, uaV: String
        let originV: String?
    }

    struct AudioTrack {
        let url: String
        let mime: String
        let bitrate: Int
        let headers: [String: String]
    }

    private static let clients: [Cfg] = [
        Cfg(name: nil, version: nil, ua: nil, origin: nil, num: 6,
            fields: ["deviceMake": "Apple", "deviceModel": "Apple Vision Pro", "osName": "visionOS", "osVersion": "2.0", "platform": "MOBILE"],
            nameV: "VISIONOS", versionV: "1.02",
            uaV: "com.google.ios.youtube/19.29.1 (iPhone16,2; U; CPU iOS 18_0 like Mac OS X;)", originV: nil),
        Cfg(name: nil, version: nil, ua: nil, origin: nil, num: 28,
            fields: ["deviceMake": "Oculus", "deviceModel": "Quest 3", "osName": "Android", "osVersion": "12L", "androidSdkVersion": "32"],
            nameV: "ANDROID_VR", versionV: "1.65.10",
            uaV: "com.google.android.apps.youtube.vr.oculus/1.65.10 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip", originV: nil),
        Cfg(name: nil, version: nil, ua: nil, origin: nil, num: 7,
            fields: ["deviceMake": "Samsung", "deviceModel": "SMART.TV", "osName": "Tizen", "osVersion": "4.0", "platform": "TV"],
            nameV: "TVHTML5", versionV: "7.20260707.07.00",
            uaV: "Mozilla/5.0(SMART-TV; Linux; Tizen 4.0.0.2) AppleWebkit/605.1.15 (KHTML, like Gecko) SamsungBrowser/9.2 TV Safari/605.1.15",
            originV: "https://www.youtube.com"),
    ]

    private static func err(_ msg: String) -> NSError {
        NSError(domain: "mus.innertube", code: -1, userInfo: [NSLocalizedDescriptionKey: msg])
    }

    // MARK: HTTP síncrono (semáforo) — corre en colas de fondo

    private static func request(_ urlString: String, method: String = "GET", body: Data? = nil, headers: [String: String] = [:], shouldCancel: (() -> Bool)? = nil) throws -> (Int, Data) {
        guard let url = URL(string: urlString) else { throw err("URL inválida") }
        var req = URLRequest(url: url, timeoutInterval: 30)
        req.httpMethod = method
        req.httpBody = body
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        var result: (Int, Data)?
        var failure: Error?
        let sem = DispatchSemaphore(value: 0)
        let task = URLSession.shared.dataTask(with: req) { data, resp, error in
            if let error { failure = error }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            result = (code, data ?? Data())
            sem.signal()
        }
        task.resume()
        let deadline = Date().addingTimeInterval(105)
        while true {
            if shouldCancel?() == true { task.cancel(); throw err("cancelled") }
            if sem.wait(timeout: .now() + 2) == .success { break }
            if Date() > deadline { task.cancel(); throw err("timeout de red") }
        }
        if let failure { throw failure }
        return result ?? (-1, Data())
    }

    private static func httpGet(_ url: String, _ headers: [String: String], shouldCancel: (() -> Bool)? = nil) throws -> String {
        let (code, data) = try request(url, headers: headers, shouldCancel: shouldCancel)
        let body = String(data: data, encoding: .utf8) ?? ""
        guard (200..<300).contains(code) else { throw err("HTTP \(code) en \(url)") }
        return body
    }

    private static func httpPost(_ url: String, _ json: [String: Any], _ headers: [String: String], shouldCancel: (() -> Bool)? = nil) throws -> String {
        let body = try JSONSerialization.data(withJSONObject: json)
        let (code, data) = try request(url, method: "POST", body: body, headers: headers, shouldCancel: shouldCancel)
        let text = String(data: data, encoding: .utf8) ?? ""
        guard (200..<300).contains(code) else { throw err("HTTP \(code) en player") }
        return text
    }

    // MARK: visitorData

    static func ensureVisitorData(shouldCancel: (() -> Bool)? = nil) throws -> String {
        visitorLock.lock()
        if let v = visitorDataCache { visitorLock.unlock(); return v }
        visitorLock.unlock()
        let body = try httpGet("https://www.youtube.com/sw.js_data", ["User-Agent": webUA], shouldCancel: shouldCancel)
        guard let s = body.firstIndex(where: { $0 == "{" || $0 == "[" }) else { throw err("sw.js_data sin JSON") }
        let jsonText = String(body[s...])
        guard let data = jsonText.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) else { throw err("sw.js_data ilegible") }
        guard let vd = findVisitorData(root) else { throw err("visitorData no encontrado en sw.js_data") }
        visitorLock.lock(); visitorDataCache = vd; visitorLock.unlock()
        return vd
    }

    private static func findVisitorData(_ el: Any, depth: Int = 0) -> String? {
        if depth > 64 { return nil }
        if let arr = el as? [Any] {
            for x in arr { if let r = findVisitorData(x, depth: depth + 1) { return r } }
        } else if let dict = el as? [String: Any] {
            for (_, v) in dict { if let r = findVisitorData(v, depth: depth + 1) { return r } }
        } else if let s = el as? String {
            if s.hasPrefix("Cg"), s.count >= 42,
               s.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "%" || $0 == "-" }) { return s }
        }
        return nil
    }

    private static func buildClient(_ c: Cfg, _ vd: String) -> [String: Any] {
        var client: [String: Any] = ["clientName": c.nameV, "clientVersion": c.versionV, "hl": "en", "gl": "US", "visitorData": vd]
        for (k, v) in c.fields { client[k] = v }
        return client
    }

    private static func headers(_ c: Cfg, _ vd: String) -> [String: String] {
        var h = [
            "Content-Type": "application/json",
            "User-Agent": c.uaV,
            "X-YouTube-Client-Name": String(c.num),
            "X-YouTube-Client-Version": c.versionV,
            "X-Goog-Visitor-Id": vd,
        ]
        if let origin = c.originV { h["Origin"] = origin; h["Referer"] = origin + "/" }
        return h
    }

    // MARK: Search

    static func search(_ query: String) throws -> String {
        let vd = try ensureVisitorData()
        let c = clients[0]
        let body: [String: Any] = ["context": ["client": buildClient(c, vd)], "query": query]
        let resp = try httpPost("https://www.youtube.com/youtubei/v1/search?key=\(apiKey)&prettyPrint=false", body, headers(c, vd))
        guard let data = resp.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { throw err("search ilegible") }
        var out: [[String: Any]] = []
        collectVideos(root, into: &out, limit: 10)
        let outData = try JSONSerialization.data(withJSONObject: out)
        return String(data: outData, encoding: .utf8) ?? "[]"
    }

    private static func collectVideos(_ el: Any, into out: inout [[String: Any]], limit: Int, depth: Int = 0) {
        if depth > 64 { return }
        if out.count >= limit { return }
        if let dict = el as? [String: Any] {
            if let vr = dict["videoRenderer"] as? [String: Any] ?? dict["compactVideoRenderer"] as? [String: Any] {
                let vid = vr["videoId"] as? String ?? ""
                if !vid.isEmpty && !out.contains(where: { ($0["id"] as? String) == vid }) {
                    out.append([
                        "id": vid,
                        "title": textOf(vr["title"] as? [String: Any]),
                        "author": byline(vr),
                        "durationSec": parseLength(vr["lengthText"] as? [String: Any]),
                    ])
                }
                return
            }
            for (_, v) in dict { collectVideos(v, into: &out, limit: limit, depth: depth + 1); if out.count >= limit { return } }
        } else if let arr = el as? [Any] {
            for x in arr { collectVideos(x, into: &out, limit: limit, depth: depth + 1); if out.count >= limit { return } }
        }
    }

    private static func textOf(_ t: [String: Any]?) -> String {
        guard let t else { return "" }
        if let s = t["simpleText"] as? String, !s.isEmpty { return s }
        guard let runs = t["runs"] as? [[String: Any]] else { return "" }
        return runs.compactMap { $0["text"] as? String }.joined()
    }

    private static func byline(_ vr: [String: Any]) -> String {
        for key in ["longBylineText", "ownerText"] {
            if let lb = vr[key] as? [String: Any],
               let runs = lb["runs"] as? [[String: Any]], let first = runs.first?["text"] as? String {
                return first
            }
        }
        return ""
    }

    private static func parseLength(_ lt: [String: Any]?) -> Int {
        guard let lt else { return 0 }
        var s = lt["simpleText"] as? String ?? ""
        if s.isEmpty, let runs = lt["runs"] as? [[String: Any]] {
            s = runs.compactMap { $0["text"] as? String }.joined()
        }
        var sec = 0
        for p in s.split(separator: ":") {
            guard let n = Int(p.trimmingCharacters(in: .whitespaces)) else { return 0 }
            sec = sec * 60 + n
        }
        return sec
    }

    // MARK: Resolve + download

    static func resolveAudio(videoId: String, shouldCancel: (() -> Bool)? = nil) throws -> AudioTrack {
        var lastError: Error?
        for attempt in 0..<2 {
            let vd = try ensureVisitorData(shouldCancel: shouldCancel)
            for c in clients {
                do {
                    let body: [String: Any] = [
                        "context": ["client": buildClient(c, vd)],
                        "videoId": videoId,
                        "playbackContext": ["contentPlaybackContext": ["vis": 0, "lmt": 0]],
                        "racyCheckOk": true,
                        "contentCheckOk": true,
                    ]
                    let resp = try httpPost("https://www.youtube.com/youtubei/v1/player?key=\(apiKey)&prettyPrint=false", body, headers(c, vd), shouldCancel: shouldCancel)
                    guard let data = resp.data(using: .utf8),
                          let d = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { continue }
                    let ps = d["playabilityStatus"] as? [String: Any]
                    let status = ps?["status"] as? String ?? ""
                    if status != "OK" {
                        lastError = err("\(c.nameV): \(status) \(ps?["reason"] as? String ?? "")")
                        continue
                    }
                    let sd = d["streamingData"] as? [String: Any]
                    let fmts = sd?["adaptiveFormats"] as? [[String: Any]] ?? []
                    var best: AudioTrack?
                    for f in fmts {
                        let mime = f["mimeType"] as? String ?? ""
                        let url = f["url"] as? String ?? ""
                        guard mime.hasPrefix("audio/"), !url.isEmpty else { continue }
                        let t = AudioTrack(url: url, mime: mime, bitrate: f["bitrate"] as? Int ?? 0, headers: [:])
                        if best == nil || better(t, best!) { best = t }
                    }
                    if var best {
                        var h = ["User-Agent": c.uaV]
                        if let origin = c.originV { h["Origin"] = origin; h["Referer"] = origin + "/" }
                        best = AudioTrack(url: best.url, mime: best.mime, bitrate: best.bitrate, headers: h)
                        return best
                    }
                    lastError = err("\(c.nameV): sin URLs de audio directas")
                } catch {
                    if shouldCancel?() == true { throw error }
                    lastError = error
                }
            }
            if attempt == 0 { visitorLock.lock(); visitorDataCache = nil; visitorLock.unlock() }
        }
        throw lastError ?? err("ningún cliente Innertube respondió")
    }

    private static func better(_ a: AudioTrack, _ b: AudioTrack) -> Bool {
        // AVPlayer no reproduce WebM/Opus: el AAC en mp4 manda siempre sobre webm.
        let aAAC = a.mime.contains("mp4") && (a.mime.contains("mp4a") || a.mime.contains("aac"))
        let bAAC = b.mime.contains("mp4") && (b.mime.contains("mp4a") || b.mime.contains("aac"))
        if aAAC != bAAC { return aAAC }
        let aMp4 = a.mime.contains("mp4"), bMp4 = b.mime.contains("mp4")
        if aMp4 != bMp4 { return aMp4 }
        if aMp4 {
            let aOk = a.bitrate <= 200_000, bOk = b.bitrate <= 200_000
            if aOk != bOk { return aOk }
        }
        return a.bitrate > b.bitrate
    }

    static func download(_ t: AudioTrack, to out: URL, shouldCancel: (() -> Bool)? = nil) throws {
        let chunk = 1024 * 1024
        var written = 0
        var expected = -1
        let downloadDeadline = Date().addingTimeInterval(600)
        let maxBytes = 250 * 1024 * 1024
        if FileManager.default.fileExists(atPath: out.path) { try FileManager.default.removeItem(at: out) }
        FileManager.default.createFile(atPath: out.path, contents: nil)
        let handle = try FileHandle(forWritingTo: out)
        defer { try? handle.close() }
        while true {
            if shouldCancel?() == true { throw err("cancelled") }
            guard let url = URL(string: t.url) else { throw err("URL inválida") }
            var req = URLRequest(url: url, timeoutInterval: 60)
            for (k, v) in t.headers { req.setValue(v, forHTTPHeaderField: k) }
            req.setValue("bytes=\(written)-\(written + chunk - 1)", forHTTPHeaderField: "Range")
            var code = -1
            var tmpURL: URL?
            var resp: HTTPURLResponse?
            defer { if let t = tmpURL { try? FileManager.default.removeItem(at: t) } } // parciales/errores: no dejar basura en tmp
            var attempt = 0
            chunkFetch: while true {
                attempt += 1
                var result: (Int, URL?, HTTPURLResponse?)?
                var failure: Error?
                let sem = DispatchSemaphore(value: 0)
                // downloadTask a disco: si el servidor ignora el Range, el cuerpo
                // completo no pasa por RAM (antes: dataTask lo acumulaba entero).
                let task = URLSession.shared.downloadTask(with: req) { loc, r, error in
                    if let error { failure = error }
                    var saved: URL?
                    // Si expiró por cancelación/timeout, NO copiar el temporal:
                    // dejaría un .tmp huérfano y un chunk a medias como bueno.
                    if shouldCancel?() == true {
                        result = ((r as? HTTPURLResponse)?.statusCode ?? -1, nil, r as? HTTPURLResponse)
                        sem.signal()
                        return
                    }
                    if let loc {
                        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("mus-chunk-\(UUID().uuidString).tmp")
                        if (try? FileManager.default.copyItem(at: loc, to: dest)) != nil { saved = dest }
                    }
                    result = ((r as? HTTPURLResponse)?.statusCode ?? -1, saved, r as? HTTPURLResponse)
                    sem.signal()
                }
                task.resume()
                // Esperas por rebanadas: si expira el background task (o el deadline), se cancela el chunk en curso en vez de bloquear hasta el timeout de red.
                var waited = false
                while !waited {
                    if shouldCancel?() == true { task.cancel(); throw err("cancelled") }
                    if Date() > downloadDeadline { task.cancel(); throw err("descarga excedio el tiempo") }
                    waited = sem.wait(timeout: .now() + 2) == .success
                }
                if let failure {
                    if attempt < 3 { Thread.sleep(forTimeInterval: 0.6); continue chunkFetch }
                    throw failure
                }
                guard let r = result else {
                    if attempt < 3 { Thread.sleep(forTimeInterval: 0.6); continue chunkFetch }
                    throw err("sin respuesta")
                }
                if r.0 != 200 && r.0 != 206 && r.0 != 416 && attempt < 3 && (r.0 == 403 || r.0 == 429 || r.0 >= 500) {
                    if let junk = r.1 { try? FileManager.default.removeItem(at: junk) }
                    Thread.sleep(forTimeInterval: 0.6)
                    continue chunkFetch
                }
                code = r.0; tmpURL = r.1; resp = r.2
                break chunkFetch
            }
            // Total del Content-Range tambien en 416 ("bytes */TOTAL"), y en 206 el rango debe empezar en lo ya escrito.
            if let cr = resp?.value(forHTTPHeaderField: "Content-Range"), let slash = cr.lastIndex(of: "/") {
                let totalStr = cr[cr.index(after: slash)...].trimmingCharacters(in: .whitespaces)
                if let tot = Int(totalStr), tot > 0 { expected = tot }
                if code == 206 {
                    let rangePart = cr[..<slash]
                    if rangePart.hasPrefix("bytes "), let dash = rangePart.lastIndex(of: "-") {
                        let startStr = rangePart[rangePart.index(rangePart.startIndex, offsetBy: 6)..<dash].trimmingCharacters(in: .whitespaces)
                        if let rstart = Int(startStr), rstart != written { throw err("rango desplazado del servidor (\(rstart) != \(written))") }
                    }
                }
            }
            if code == 206 && resp?.value(forHTTPHeaderField: "Content-Range") == nil { throw err("206 sin Content-Range") }
            if code == 416 { break }
            guard code == 200 || code == 206 else { throw err("HTTP \(code) al descargar") }
            if code == 200, written > 0 {
                try handle.truncate(atOffset: 0)
                try handle.seek(toOffset: 0)
                written = 0
                expected = -1
            }
            if let cr = resp?.value(forHTTPHeaderField: "Content-Range"), let slash = cr.lastIndex(of: "/") {
                expected = Int(cr[cr.index(after: slash)...].trimmingCharacters(in: .whitespaces)) ?? expected
            }
            if expected < 0, code == 200, let cl = resp?.value(forHTTPHeaderField: "Content-Length") {
                expected = Int(cl.trimmingCharacters(in: .whitespaces)) ?? -1
            }
            var chunkCount = 0
            if let tmpURL {
                defer { try? FileManager.default.removeItem(at: tmpURL) }
                let tmpSize = (try? FileManager.default.attributesOfItem(atPath: tmpURL.path)[.size] as? NSNumber)?.int64Value ?? 0
                if written + Int(tmpSize) > maxBytes { throw err("descarga demasiado grande") }
                if let th = try? FileHandle(forReadingFrom: tmpURL) {
                    defer { try? th.close() }
                    while true {
                        let part = (try? th.read(upToCount: 256 * 1024)) ?? nil
                        guard let part, !part.isEmpty else { break }
                        try handle.write(contentsOf: part)
                        chunkCount += part.count
                        if shouldCancel?() == true { throw err("cancelled") }
                    }
                }
            }
            written += chunkCount
            if Date() > downloadDeadline { throw err("descarga excedio el tiempo") }
            if code == 200 { break }
            if chunkCount == 0 { break }
            if chunkCount < chunk && (expected < 0 || written >= expected) { break }
        }
        if written == 0 { throw err("descarga vacía") }
        if expected > 0, written != expected { throw err("descarga incompleta (\(written)/\(expected) bytes)") }
    }

    static func ext(_ mime: String) -> String {
        if mime.contains("webm") { return ".webm" }
        if mime.contains("mpeg") { return ".mp3" }
        if mime.contains("ogg") { return ".ogg" }
        return ".m4a"
    }
}
