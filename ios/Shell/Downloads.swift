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
        let cleaned = String(s).trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        if cleaned.isEmpty { return "track" }
        var out = String(cleaned.prefix(120))
        if out.hasPrefix("art-") { out = "art_" + String(out.dropFirst(4)) } // "art-*" lo ocultan las listas de descargas
        while out.utf8.count > 180 { out.removeLast() } // limite en bytes UTF-8, con margen para extension y .part
        return out
    }

    @discardableResult func saveFile(name: String, base64: String) -> Bool {
        guard let data = Data(base64Encoded: base64),
              let safe = MusSchemeHandler.safeName(name) else { return false }
        let lower = safe.lowercased()
        let maxBytes: Int
        if lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg") { maxBytes = 5 * 1024 * 1024 }
        else if lower.hasSuffix(".lrc") || lower.hasSuffix(".txt") { maxBytes = 1024 * 1024 }
        else if lower.hasSuffix(".json") { maxBytes = 512 * 1024 }
        else { return false }
        guard data.count <= maxBytes else { return false }
        let dest = MusSchemeHandler.musDir.appendingPathComponent(safe)
        return (try? data.write(to: dest, options: .atomic)) != nil
    }

    // Colas acotadas: sin límite, una playlist larga encolaba decenas de bloques
    // utility bloqueando hilos en semáforo (starvation).
    private let searchQueue: OperationQueue = {
        let q = OperationQueue(); q.name = "mus.yt.search"; q.qualityOfService = .utility; q.maxConcurrentOperationCount = 4; return q
    }()
    private let downloadQueue: OperationQueue = {
        let q = OperationQueue(); q.name = "mus.yt.download"; q.qualityOfService = .utility; q.maxConcurrentOperationCount = 3; return q
    }()

    func search(query: String, id: Int) {
        searchQueue.addOperation { [weak self] in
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

    func download(videoId: String, baseName: String, id: Int, expectedMs: Double = 0) {
        // El handler de expiracion DEBE terminar la tarea: si no, iOS mata la app.
        let box = BGBox()
        box.set(UIApplication.shared.beginBackgroundTask(withName: "mus-download-\(id)") { [weak self, box] in
            self?.cancelDownload(id: id)
            let t = box.take(); if t != .invalid { UIApplication.shared.endBackgroundTask(t) }
        })
        let cancelGen = beginDownload(id: id)
        let base = sanitize(baseName)
        downloadQueue.addOperation { [weak self] in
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
                if expectedMs > 0, t.lengthMs > 0, abs(t.lengthMs - expectedMs) > 20_000 {
                    throw NSError(domain: "mus", code: -4, userInfo: [NSLocalizedDescriptionKey: "duración no coincide con Spotify (\(Int(t.lengthMs / 1000))s vs \(Int(expectedMs / 1000))s)"])
                }
                let out = MusSchemeHandler.musDir.appendingPathComponent(base + Innertube.ext(t.mime))
                let part = MusSchemeHandler.musDir.appendingPathComponent(base + ".part-" + String(id) + Innertube.ext(t.mime))
                outURL = part
                try Innertube.download(t, to: part, shouldCancel: { [weak self] in self?.isCancelled(id: id, gen: cancelGen) == true })
                let partSize = ((try? FileManager.default.attributesOfItem(atPath: part.path)[.size]) as? NSNumber)?.int64Value ?? 0
                guard partSize > 0 else { throw NSError(domain: "mus", code: -5, userInfo: [NSLocalizedDescriptionKey: "descarga vacía"]) }
                if FileManager.default.fileExists(atPath: out.path) {
                    _ = try FileManager.default.replaceItemAt(out, withItemAt: part)
                } else {
                    try FileManager.default.moveItem(at: part, to: out)
                }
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
    static var debugLog: ((String) -> Void)?
    private static let webUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/141.0.0.0 Safari/537.36"
    private static var visitorDataCache: String?
    private static let visitorLock = NSLock()

    struct Cfg {
        let num: Int
        let fields: [String: String]
        let nameV, versionV, uaV: String
        let originV: String?
    }

    struct AudioTrack {
        let url: String
        let mime: String
        let bitrate: Int
        let headers: [String: String]
        let lengthMs: Double
    }

    private static var clientCooldownUntil: [String: Date] = [:]
    private static let clientLock = NSLock()

    private static let clients: [Cfg] = [
        Cfg(num: 6,
            fields: ["deviceMake": "Apple", "deviceModel": "Apple Vision Pro", "osName": "visionOS", "osVersion": "2.0", "platform": "MOBILE"],
            nameV: "VISIONOS", versionV: "1.02",
            uaV: "com.google.ios.youtube/19.29.1 (iPhone16,2; U; CPU iOS 18_0 like Mac OS X;)", originV: nil),
        Cfg(num: 5,
            fields: ["deviceMake": "Apple", "deviceModel": "iPhone16,2", "osName": "iPhone", "osVersion": "18.3.2.22D82", "platform": "MOBILE"],
            nameV: "IOS", versionV: "20.10.4",
            uaV: "com.google.ios.youtube/20.10.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)", originV: nil),
        // ANDROID_VR 1.65.10 retirado: sirve ~1 min y luego HTTP 403 (verificado oct-nov 2026).
        Cfg(num: 7,
            fields: ["deviceMake": "Samsung", "deviceModel": "SMART.TV", "osName": "Tizen", "osVersion": "4.0", "platform": "TV"],
            nameV: "TVHTML5", versionV: "7.20260707.07.00",
            uaV: "Mozilla/5.0(SMART-TV; Linux; Tizen 4.0.0.2) AppleWebkit/605.1.15 (KHTML, like Gecko) SamsungBrowser/9.2 TV Safari/605.1.15",
            originV: "https://www.youtube.com"),
    ]

    private static func orderedClients() -> [Cfg] {
        let now = Date()
        clientLock.lock()
        let cd = clientCooldownUntil
        clientLock.unlock()
        let healthy = clients.filter { (cd[$0.nameV] ?? .distantPast) <= now }
        let cooled = clients.filter { (cd[$0.nameV] ?? .distantPast) > now }
        return healthy + cooled
    }

    private static func markClientCooldown(_ name: String, seconds: TimeInterval = 600) {
        clientLock.lock()
        clientCooldownUntil[name] = Date().addingTimeInterval(seconds)
        clientLock.unlock()
    }

    private static func clearClientCooldown(_ name: String) {
        clientLock.lock()
        clientCooldownUntil.removeValue(forKey: name)
        clientLock.unlock()
    }

    private static func err(_ msg: String) -> NSError {
        NSError(domain: "mus.innertube", code: -1, userInfo: [NSLocalizedDescriptionKey: msg])
    }

    // MARK: HTTP síncrono (semáforo) — corre en colas de fondo

    private static func request(_ urlString: String, method: String = "GET", body: Data? = nil, headers: [String: String] = [:], timeoutSec: TimeInterval = 30, deadlineSec: TimeInterval = 105, shouldCancel: (() -> Bool)? = nil) throws -> (Int, Data) {
        guard let url = URL(string: urlString) else { throw err("URL inválida") }
        var req = URLRequest(url: url, timeoutInterval: timeoutSec)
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
        let deadline = Date().addingTimeInterval(deadlineSec)
        while true {
            if shouldCancel?() == true { task.cancel(); throw err("cancelled") }
            if sem.wait(timeout: .now() + 0.15) == .success { break }
            if Date() > deadline { task.cancel(); throw err("timeout de red") }
        }
        if let failure { throw failure }
        return result ?? (-1, Data())
    }

    private static func httpGet(_ url: String, _ headers: [String: String], timeoutSec: TimeInterval = 30, deadlineSec: TimeInterval = 105, shouldCancel: (() -> Bool)? = nil) throws -> String {
        let (code, data) = try request(url, headers: headers, timeoutSec: timeoutSec, deadlineSec: deadlineSec, shouldCancel: shouldCancel)
        let body = String(data: data, encoding: .utf8) ?? ""
        guard (200..<300).contains(code) else { throw err("HTTP \(code) en \(url)") }
        return body
    }

    private static func httpPost(_ url: String, _ json: [String: Any], _ headers: [String: String], timeoutSec: TimeInterval = 30, deadlineSec: TimeInterval = 105, shouldCancel: (() -> Bool)? = nil) throws -> String {
        let body = try JSONSerialization.data(withJSONObject: json)
        let (code, data) = try request(url, method: "POST", body: body, headers: headers, timeoutSec: timeoutSec, deadlineSec: deadlineSec, shouldCancel: shouldCancel)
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

    static func search(_ query: String, timeoutSec: TimeInterval = 30, deadlineSec: TimeInterval = 105, shouldCancel: (() -> Bool)? = nil) throws -> String {
        if shouldCancel?() == true { throw err("cancelled") }
        do {
            let yt = try searchMusic(query, timeoutSec: timeoutSec, deadlineSec: deadlineSec, shouldCancel: shouldCancel)
            if !yt.isEmpty { debugLog?("ytm ok"); return yt }
            debugLog?("ytm fallback: sin resultados")
        } catch {
            if shouldCancel?() == true { throw error }
            debugLog?("ytm fallback: \(error.localizedDescription)")
        }
        if shouldCancel?() == true { throw err("cancelled") }
        let vd = try ensureVisitorData(shouldCancel: shouldCancel)
        // Respaldo WEB primero (devuelve videoRenderer consistente); VISIONOS solo si WEB devuelve vacío.
        let webBody: [String: Any] = [
            "context": ["client": ["clientName": "WEB", "clientVersion": "2.20260707.01.00", "hl": "en", "gl": "US", "visitorData": vd]],
            "query": query,
        ]
        let webHdrs = [
            "Content-Type": "application/json",
            "User-Agent": webUA,
            "Origin": "https://www.youtube.com",
            "Referer": "https://www.youtube.com/",
            "X-YouTube-Client-Name": "1",
            "X-YouTube-Client-Version": "2.20260707.01.00",
            "X-Goog-Visitor-Id": vd,
        ]
        if let resp = try? httpPost("https://www.youtube.com/youtubei/v1/search?key=\(apiKey)&prettyPrint=false", webBody, webHdrs, timeoutSec: timeoutSec, deadlineSec: deadlineSec, shouldCancel: shouldCancel),
           let data = resp.data(using: .utf8),
           let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            var out: [[String: Any]] = []
            collectVideos(root, into: &out, limit: 10)
            if !out.isEmpty {
                let outData = try JSONSerialization.data(withJSONObject: out)
                return String(data: outData, encoding: .utf8) ?? "[]"
            }
        }
        if shouldCancel?() == true { throw err("cancelled") }
        let c = clients[0]
        let body: [String: Any] = ["context": ["client": buildClient(c, vd)], "query": query]
        let resp = try httpPost("https://www.youtube.com/youtubei/v1/search?key=\(apiKey)&prettyPrint=false", body, headers(c, vd), timeoutSec: timeoutSec, deadlineSec: deadlineSec, shouldCancel: shouldCancel)
        guard let data = resp.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { throw err("search ilegible") }
        var out: [[String: Any]] = []
        collectVideos(root, into: &out, limit: 10)
        let outData = try JSONSerialization.data(withJSONObject: out)
        return String(data: outData, encoding: .utf8) ?? "[]"
    }

    /// Búsqueda de canciones en YouTube Music (WEB_REMIX + params Songs).
    /// Mismo formato de salida que la búsqueda general: [{id,title,author,durationSec}].
    private static func searchMusic(_ query: String, timeoutSec: TimeInterval = 30, deadlineSec: TimeInterval = 105, shouldCancel: (() -> Bool)? = nil) throws -> String {
        let vd = try? ensureVisitorData(shouldCancel: shouldCancel)
        var clientObj: [String: Any] = [
            "clientName": "WEB_REMIX",
            "clientVersion": "1.20260707.01.00",
            "platform": "DESKTOP",
            "clientFormFactor": "UNKNOWN_FORM_FACTOR",
            "hl": "en",
            "gl": "US",
        ]
        if let vd { clientObj["visitorData"] = vd }
        let body: [String: Any] = [
            "context": ["client": clientObj],
            "query": query,
            "params": "EgWKAQIIAw==",
        ]
        var hdrs = [
            "Content-Type": "application/json",
            "User-Agent": webUA,
            "Origin": "https://music.youtube.com",
            "Referer": "https://music.youtube.com/",
            "X-YouTube-Client-Name": "67",
            "X-YouTube-Client-Version": "1.20260707.01.00",
        ]
        if let vd { hdrs["X-Goog-Visitor-Id"] = vd }
        let resp = try httpPost("https://music.youtube.com/youtubei/v1/search?key=\(apiKey)&prettyPrint=false", body, hdrs, timeoutSec: timeoutSec, deadlineSec: deadlineSec, shouldCancel: shouldCancel)
        guard let data = resp.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { throw err("ytm ilegible") }
        var out: [[String: Any]] = []
        collectMusicItems(root, into: &out, limit: 10)
        if out.isEmpty { throw err("ytm sin resultados") }
        let outData = try JSONSerialization.data(withJSONObject: out)
        return String(data: outData, encoding: .utf8) ?? "[]"
    }

    private static func collectMusicItems(_ el: Any, into out: inout [[String: Any]], limit: Int, depth: Int = 0) {
        if depth > 64 || out.count >= limit { return }
        if let dict = el as? [String: Any] {
            if let item = dict["musicResponsiveListItemRenderer"] as? [String: Any] {
                if let entry = musicItemEntry(item), !out.contains(where: { ($0["id"] as? String) == entry["id"] as? String }) {
                    out.append(entry)
                }
                return
            }
            for (_, v) in dict { collectMusicItems(v, into: &out, limit: limit, depth: depth + 1); if out.count >= limit { return } }
        } else if let arr = el as? [Any] {
            for x in arr { collectMusicItems(x, into: &out, limit: limit, depth: depth + 1); if out.count >= limit { return } }
        }
    }

    private static func musicItemEntry(_ item: [String: Any]) -> [String: Any]? {
        guard let flex = item["flexColumns"] as? [[String: Any]], flex.count >= 1,
              let col0 = flex[0]["musicResponsiveListItemFlexColumnRenderer"] as? [String: Any],
              let runs0 = (col0["text"] as? [String: Any])?["runs"] as? [[String: Any]],
              let firstRun = runs0.first,
              let title = firstRun["text"] as? String,
              let nav = firstRun["navigationEndpoint"] as? [String: Any],
              let watch = nav["watchEndpoint"] as? [String: Any],
              let vid = watch["videoId"] as? String, !vid.isEmpty else { return nil }
        var authorParts: [String] = []
        var durSec = 0
        if flex.count >= 2,
           let col1 = flex[1]["musicResponsiveListItemFlexColumnRenderer"] as? [String: Any],
           let runs1 = (col1["text"] as? [String: Any])?["runs"] as? [[String: Any]] {
            for r in runs1 {
                let txt = (r["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if txt.isEmpty || txt == "•" || txt == "·" || txt == "-" { continue }
                let d = parseDurationText(txt)
                if d > 0 { durSec = d; continue }
                let low = txt.lowercased()
                if low == "song" || low == "video" || low == "canción"
                    || low.contains(" plays") || low.contains(" views")
                    || low.contains(" reproducciones") || low.contains(" vistas") { continue }
                authorParts.append(txt)
            }
        }
        return ["id": vid, "title": title, "author": authorParts.first ?? "", "durationSec": durSec]
    }

    private static func parseDurationText(_ s: String) -> Int {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard t.contains(":"), t.allSatisfy({ $0.isNumber || $0 == ":" }) else { return 0 }
        var sec = 0
        for part in t.split(separator: ":") {
            guard let n = Int(part) else { return 0 }
            sec = sec * 60 + n
        }
        return sec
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
            if let vwc = dict["videoWithContextRenderer"] as? [String: Any] {
                let vid = vwc["videoId"] as? String ?? ""
                if !vid.isEmpty && !out.contains(where: { ($0["id"] as? String) == vid }) {
                    out.append([
                        "id": vid,
                        "title": textOf(vwc["headline"] as? [String: Any]),
                        "author": textOf(vwc["shortBylineText"] as? [String: Any]),
                        "durationSec": parseLength(vwc["lengthText"] as? [String: Any]),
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

    private static func urlExpireDate(_ rawURL: String) -> Date? {
        guard let comps = URLComponents(string: rawURL),
              let expStr = comps.queryItems?.first(where: { $0.name == "expire" })?.value,
              let exp = TimeInterval(expStr), exp > 0 else { return nil }
        return Date(timeIntervalSince1970: exp)
    }

    /// Sonda ultracorta (~2 bytes via query range=0-1, o manifest HLS) para detectar HTTP 403 antes de entregar/cachear a AVPlayer.
    private static func probePlayable(_ track: AudioTrack, isHLS: Bool, shouldCancel: (() -> Bool)?) -> Bool {
        let probeURL: URL? = isHLS ? URL(string: track.url) : urlWithQueryRange(track.url, start: 0, end: 1)
        guard let url = probeURL else { return false }
        var req = URLRequest(url: url, timeoutInterval: 6)
        req.httpMethod = "GET"
        for (k, v) in track.headers { req.setValue(v, forHTTPHeaderField: k) }
        var statusCode = -1
        let sem = DispatchSemaphore(value: 0)
        let task = URLSession.shared.dataTask(with: req) { _, resp, err in
            if err == nil { statusCode = (resp as? HTTPURLResponse)?.statusCode ?? -1 }
            sem.signal()
        }
        task.resume()
        let deadline = Date().addingTimeInterval(7)
        while true {
            if shouldCancel?() == true { task.cancel(); return false }
            if sem.wait(timeout: .now() + 0.1) == .success { break }
            if Date() > deadline { task.cancel(); return false }
        }
        return statusCode == 200 || statusCode == 206
    }

    static func resolveAudio(videoId: String, allowHLS: Bool = false, verifyDirectURL: Bool = false, timeoutSec: TimeInterval = 30, deadlineSec: TimeInterval = 105, shouldCancel: (() -> Bool)? = nil) throws -> AudioTrack {
        var lastError: Error?
        for attempt in 0..<2 {
            let vd = try ensureVisitorData(shouldCancel: shouldCancel)
            for c in orderedClients() {
                if shouldCancel?() == true { throw err("cancelled") }
                do {
                    let body: [String: Any] = [
                        "context": ["client": buildClient(c, vd)],
                        "videoId": videoId,
                        "playbackContext": ["contentPlaybackContext": ["vis": 0, "lmt": 0]],
                        "racyCheckOk": true,
                        "contentCheckOk": true,
                    ]
                    let resp = try httpPost("https://www.youtube.com/youtubei/v1/player?key=\(apiKey)&prettyPrint=false", body, headers(c, vd), timeoutSec: timeoutSec, deadlineSec: deadlineSec, shouldCancel: shouldCancel)
                    guard let data = resp.data(using: .utf8),
                          let d = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { continue }
                    let ps = d["playabilityStatus"] as? [String: Any]
                    let status = ps?["status"] as? String ?? ""
                    if status != "OK" {
                        let reason = ps?["reason"] as? String ?? ""
                        lastError = err("\(c.nameV): \(status) \(reason)")
                        if status == "LOGIN_REQUIRED" { markClientCooldown(c.nameV, seconds: 600) }
                        continue
                    }
                    let sd = d["streamingData"] as? [String: Any]
                    let details = d["videoDetails"] as? [String: Any]
                    let fmts = sd?["adaptiveFormats"] as? [[String: Any]] ?? []
                    var h = ["User-Agent": c.uaV]
                    if let origin = c.originV { h["Origin"] = origin; h["Referer"] = origin + "/" }

                    var best: (track: AudioTrack, isDefault: Bool, isDRC: Bool)?
                    for f in fmts {
                        let mime = f["mimeType"] as? String ?? ""
                        let url = f["url"] as? String ?? ""
                        guard mime.hasPrefix("audio/"), !url.isEmpty, !mime.contains("webm") else { continue }
                        let lenMs = parseDurationMs(f, videoDetails: details)
                        let at = f["audioTrack"] as? [String: Any]
                        let isDef = (at?["audioIsDefault"] as? Bool) ?? true
                        let xtags = (f["xtags"] as? String ?? "").lowercased()
                        let isDRC = ((f["isDrc"] as? Bool) == true) || xtags.contains("drc=1")
                        let t = AudioTrack(url: url, mime: mime, bitrate: f["bitrate"] as? Int ?? 0, headers: h, lengthMs: lenMs)
                        if let cur = best {
                            if isDef != cur.isDefault { if isDef { best = (t, isDef, isDRC) }; continue }
                            if isDRC != cur.isDRC { if !isDRC { best = (t, isDef, isDRC) }; continue }
                            if better(t, cur.track) { best = (t, isDef, isDRC) }
                        } else {
                            best = (t, isDef, isDRC)
                        }
                    }

                    if let chosen = best?.track {
                        if !verifyDirectURL || probePlayable(chosen, isHLS: false, shouldCancel: shouldCancel) {
                            clearClientCooldown(c.nameV)
                            return chosen
                        }
                        debugLog?("stream-probe-403 \(c.nameV)")
                        lastError = err("\(c.nameV): audio directo rechazado (403)")
                        markClientCooldown(c.nameV, seconds: 300)
                    }

                    if allowHLS, let hlsURL = sd?["hlsManifestUrl"] as? String, !hlsURL.isEmpty {
                        let lenMs = parseDurationMs([:], videoDetails: details)
                        let hlsTrack = AudioTrack(url: hlsURL, mime: "application/vnd.apple.mpegurl", bitrate: 128_000, headers: h, lengthMs: lenMs)
                        if !verifyDirectURL || probePlayable(hlsTrack, isHLS: true, shouldCancel: shouldCancel) {
                            clearClientCooldown(c.nameV)
                            debugLog?("stream-hls-ok \(c.nameV)")
                            return hlsTrack
                        }
                        lastError = err("\(c.nameV): HLS rechazado")
                    } else if best == nil {
                        lastError = err("\(c.nameV): sin URLs de audio directas")
                    }
                } catch {
                    if shouldCancel?() == true { throw error }
                    lastError = error
                }
            }
            if attempt == 0 { visitorLock.lock(); visitorDataCache = nil; visitorLock.unlock() }
        }
        throw lastError ?? err("ningún cliente Innertube respondió")
    }

    private static func parseDurationMs(_ format: [String: Any], videoDetails: [String: Any]?) -> Double {
        func pos(_ v: Any?) -> Double? {
            if let n = v as? NSNumber { let d = n.doubleValue; return d > 0 ? d : nil }
            if let s = v as? String, let d = Double(s.trimmingCharacters(in: .whitespaces)), d > 0 { return d }
            return nil
        }
        if let ms = pos(format["approxDurationMs"]) { return ms }
        if let sec = pos(format["lengthSeconds"]) { return sec * 1000 }
        if let sec = pos(videoDetails?["lengthSeconds"]) { return sec * 1000 }
        return 0
    }

    private static var streamCache: [String: (track: AudioTrack, expiresAt: Date)] = [:]
    private static let streamCacheLock = NSLock()

    /// Resuelve el mejor audio para streaming online nativo: busca (YTM primero),
    /// prueba hasta 3 candidatos verificando duración contra Spotify (±25 s) y
    /// cachea la URL 45 min por query (las URLs firmadas caducan).
    private static func tokens(_ s: String) -> Set<String> {
        let f = s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
        return Set(f.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { $0.count > 1 })
    }

    static func invalidateStreamCache(query: String) {
        let key = query.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        streamCacheLock.lock()
        streamCache.removeValue(forKey: key)
        streamCacheLock.unlock()
    }

    /// Rango tambien en la query sin re-escapar los parametros firmados de la URL (§46).
    private static func urlWithQueryRange(_ rawURL: String, start: Int, end: Int) -> URL? {
        let rangeVal = "range=\(start)-\(end)"
        if let r = rawURL.range(of: #"(^|[?&])range=[^&]*"#, options: .regularExpression) {
            let prefix = rawURL[r].first.map { ($0 == "?" || $0 == "&") ? String($0) : "" } ?? ""
            var replaced = rawURL
            replaced.replaceSubrange(r, with: prefix + rangeVal)
            return URL(string: replaced)
        }
        return URL(string: rawURL + (rawURL.contains("?") ? "&" : "?") + rangeVal)
    }

    static func resolveBestOnlineAudio(query: String, expectedMs: Double, shouldCancel: (() -> Bool)? = nil) throws -> AudioTrack {
        let key = query.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let nowCheck = Date()
        streamCacheLock.lock()
        if let hit = streamCache[key], hit.expiresAt > nowCheck {
            let expOK = urlExpireDate(hit.track.url).map { $0.timeIntervalSince(nowCheck) > 120 } ?? true
            if expOK {
                streamCacheLock.unlock()
                return hit.track
            }
            streamCache.removeValue(forKey: key)
        }
        streamCacheLock.unlock()

        if shouldCancel?() == true { throw err("cancelled") }
        let json = try search(query, timeoutSec: 10, deadlineSec: 20, shouldCancel: shouldCancel)
        if shouldCancel?() == true { throw err("cancelled") }
        guard let data = json.data(using: .utf8),
              let items = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]],
              !items.isEmpty else { throw err("sin resultados online para \(query)") }

        let expectedSec = expectedMs / 1000.0
        let qTok = tokens(query)
        let qLow = query.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
        let penaltyWords = ["live", "en vivo", "karaoke", "remix", "cover", "sped up", "slowed", "nightcore", "instrumental"]
        func score(_ it: [String: Any]) -> Double {
            let title = it["title"] as? String ?? ""
            let author = it["author"] as? String ?? ""
            let cov = qTok.isEmpty ? 0.0 : Double(qTok.intersection(tokens(title + " " + author)).count) / Double(qTok.count)
            let d = Double(it["durationSec"] as? Int ?? 0)
            var sc = ((expectedSec > 10 && d > 0) ? min(abs(d - expectedSec), 60.0) : 30.0) - 40.0 * cov
            let t = title.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            for w in penaltyWords where t.contains(w) && !qLow.contains(w) { sc += 25.0 }
            return sc
        }
        var scored: [(idx: Int, item: [String: Any], score: Double)] = []
        for (i, it) in items.enumerated() { scored.append((idx: i, item: it, score: score(it))) }
        scored.sort { a, b in a.score == b.score ? a.idx < b.idx : a.score < b.score }
        let ranked = scored.map { $0.item }

        func cacheAndReturn(_ track: AudioTrack) -> AudioTrack {
            let nowC = Date()
            var expAt = nowC.addingTimeInterval(45 * 60)
            if let urlExp = urlExpireDate(track.url) {
                expAt = min(expAt, urlExp.addingTimeInterval(-120))
            }
            if expAt > nowC.addingTimeInterval(30) {
                streamCacheLock.lock()
                if streamCache.count > 40 {
                    streamCache = streamCache.filter { $0.value.expiresAt > nowC }
                    if streamCache.count > 40 { streamCache.removeAll() }
                }
                streamCache[key] = (track, expAt)
                streamCacheLock.unlock()
            }
            return track
        }

        var lastErr: Error?
        var looseFallback: (track: AudioTrack, diffMs: Double)?
        for item in ranked.prefix(5) {
            if shouldCancel?() == true { throw err("cancelled") }
            guard let vid = item["id"] as? String, !vid.isEmpty else { continue }
            do {
                let track = try resolveAudio(videoId: vid, allowHLS: true, verifyDirectURL: true, timeoutSec: 10, deadlineSec: 22, shouldCancel: shouldCancel)
                if expectedMs > 0, track.lengthMs > 0 {
                    let diff = abs(track.lengthMs - expectedMs)
                    if diff > 25_000 {
                        if diff <= 60_000, looseFallback == nil || diff < looseFallback!.diffMs {
                            looseFallback = (track, diff)
                        }
                        lastErr = err("duración divergente (\(Int(track.lengthMs / 1000))s vs \(Int(expectedMs / 1000))s)")
                        continue
                    }
                }
                return cacheAndReturn(track)
            } catch {
                if shouldCancel?() == true { throw error }
                lastErr = error
            }
        }
        if let fb = looseFallback {
            debugLog?("stream-dur-fallback diff=\(Int(fb.diffMs / 1000))s")
            return cacheAndReturn(fb.track)
        }
        throw lastErr ?? err("ningún candidato online reproducible")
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
        var useQueryRange = false
        while true {
            if shouldCancel?() == true { throw err("cancelled") }
            let rangeEnd = written + chunk - 1
            let reqURL: URL? = useQueryRange
                ? urlWithQueryRange(t.url, start: written, end: rangeEnd)
                : URL(string: t.url)
            guard let url = reqURL else { throw err("URL inválida") }
            var req = URLRequest(url: url, timeoutInterval: 60)
            for (k, v) in t.headers { req.setValue(v, forHTTPHeaderField: k) }
            if !useQueryRange {
                req.setValue("bytes=\(written)-\(rangeEnd)", forHTTPHeaderField: "Range")
            }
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
                    waited = sem.wait(timeout: .now() + 0.15) == .success
                }
                if let failure {
                    if let junk = result?.1 { try? FileManager.default.removeItem(at: junk) }
                    if attempt < 3 { Thread.sleep(forTimeInterval: 0.6); continue chunkFetch }
                    throw failure
                }
                guard let r = result else {
                    if attempt < 3 { Thread.sleep(forTimeInterval: 0.6); continue chunkFetch }
                    throw err("sin respuesta")
                }
                if r.0 != 200 && r.0 != 206 && r.0 != 416 && attempt < 3 && (r.0 == 403 || r.0 == 429 || r.0 >= 500) {
                    if let junk = r.1 { try? FileManager.default.removeItem(at: junk) }
                    if let nu = urlWithQueryRange(t.url, start: written, end: rangeEnd) {
                        req.url = nu
                        req.setValue(nil, forHTTPHeaderField: "Range")
                        useQueryRange = true
                    }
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
            if code == 200 && !useQueryRange {
                if written > 0 {
                    try handle.truncate(atOffset: 0)
                    try handle.seek(toOffset: 0)
                    written = 0
                    expected = -1
                }
            }
            if let cr = resp?.value(forHTTPHeaderField: "Content-Range"), let slash = cr.lastIndex(of: "/") {
                expected = Int(cr[cr.index(after: slash)...].trimmingCharacters(in: .whitespaces)) ?? expected
            }
            if expected < 0, code == 200, !useQueryRange, let cl = resp?.value(forHTTPHeaderField: "Content-Length") {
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
            if code == 200 && !useQueryRange { break }
            if chunkCount == 0 { break }
            if chunkCount < chunk && (expected < 0 || written >= expected) { break }
            if expected > 0 && written >= expected { break }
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
