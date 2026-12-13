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
                let json = try Innertube.search(query, timeoutSec: 12, deadlineSec: 22)
                self?.onSearchResult?(id, json)
            } catch {
                Innertube.debugLog?("yt-search-err \(error.localizedDescription)")
                self?.onSearchResult?(id, "[]")
            }
        }
    }

    private final class BGBox {
        private var id: UIBackgroundTaskIdentifier = .invalid
        private var done = false
        private let lock = NSLock()
        func markDone() { lock.lock(); done = true; lock.unlock() }
        var isDone: Bool { lock.lock(); defer { lock.unlock() }; return done }
        func set(_ v: UIBackgroundTaskIdentifier) { lock.lock(); id = v; lock.unlock() }
        func take() -> UIBackgroundTaskIdentifier { lock.lock(); defer { lock.unlock() }; let v = id; id = .invalid; return v }
    }

    private static func headLooksAudio(_ url: URL) -> Bool {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? fh.close() }
        let head = (try? fh.read(upToCount: 32)) ?? Data()
        if head.count < 4 { return false }
        let b = [UInt8](head)
        if b.count >= 8, b[4] == 0x66, b[5] == 0x74, b[6] == 0x79, b[7] == 0x70 { return true }
        if b.count >= 8 {
            for i in 0...(b.count - 4) where b[i] == 0x66 && b[i + 1] == 0x74 && b[i + 2] == 0x79 && b[i + 3] == 0x70 { return true }
        }
        if b[0] == 0x49, b[1] == 0x44, b[2] == 0x33 { return true }
        if b[0] == 0x66, b[1] == 0x4C, b[2] == 0x61, b[3] == 0x43 { return true }
        if b[0] == 0x52, b[1] == 0x49, b[2] == 0x46, b[3] == 0x46 { return true }
        if b[0] == 0x46, b[1] == 0x4F, b[2] == 0x52, b[3] == 0x4D { return true }
        if b[0] == 0x4F, b[1] == 0x67, b[2] == 0x67, b[3] == 0x53 { return true }
        if b[0] == 0x41, b[1] == 0x44, b[2] == 0x49, b[3] == 0x46 { return true }
        if b[0] == 0xFF, (b[1] & 0xE0) == 0xE0 { return true }
        return false
    }

    func download(videoId: String, baseName: String, id: Int, expectedMs: Double = 0) {
        // El handler de expiracion DEBE terminar la tarea: si no, iOS mata la app.
        let box = BGBox()
        var expHandler: (() -> Void)?
        expHandler = { [box] in
            guard !box.isDone else { return }
            // Renovar en vez de cancelar: pedir otro tramo y seguir descargando.
            // Con la pantalla bloqueada cada tramo es corto; cancelar aqui mataba
            // las playlists enteras al bloquear el iPhone (§54).
            let old = box.take()
            let nt = UIApplication.shared.beginBackgroundTask(withName: "mus-download-\(id)") { expHandler?() }
            box.set(nt)
            if old != .invalid { UIApplication.shared.endBackgroundTask(old) }
        }
        box.set(UIApplication.shared.beginBackgroundTask(withName: "mus-download-\(id)", expirationHandler: { expHandler?() }))
        let cancelGen = beginDownload(id: id)
        let base = sanitize(baseName)
        downloadQueue.addOperation { [weak self] in
            defer {
                box.markDone()
                self?.clearCancelled(id: id, gen: cancelGen)
                DispatchQueue.main.async {
                    let t = box.take(); if t != .invalid { UIApplication.shared.endBackgroundTask(t) }
                }
            }
            if self?.isCancelled(id: id, gen: cancelGen) != true { self?.onStatus?(id, "working") }
            var outURL: URL?
            let cancelCheck: () -> Bool = { [weak self] in self?.isCancelled(id: id, gen: cancelGen) == true }
            do {
                var downloadedOut: URL?
                var lastErr: Error?
                if downloadedOut == nil, !cancelCheck(), MusicSources.shared.config.priority == .subsonicFirst,
                   let sub = MusicSources.shared.resolveSubsonicSync(query: base, expectedMs: expectedMs, shouldCancel: cancelCheck) {
                    do {
                        let extSub = sub.codec.uppercased().contains("FLAC") ? ".flac" : (sub.codec.uppercased().contains("MP3") ? ".mp3" : (sub.codec.uppercased().contains("WAV") ? ".wav" : (sub.codec.uppercased().contains("AIFF") ? ".aiff" : ".m4a")))
                        let out = MusSchemeHandler.musDir.appendingPathComponent(base + extSub)
                        let part = MusSchemeHandler.musDir.appendingPathComponent(base + ".part-" + String(id) + "-" + String(cancelGen.uuidString.prefix(8)) + extSub)
                        outURL = part
                        try MusicSources.shared.downloadResolved(sub, to: part, shouldCancel: cancelCheck)
                        if cancelCheck() { throw NSError(domain: "mus", code: -1, userInfo: [NSLocalizedDescriptionKey: "cancelled"]) }
                        let partSizeS = ((try? FileManager.default.attributesOfItem(atPath: part.path)[.size]) as? NSNumber)?.int64Value ?? 0
                        if partSizeS > 0, DownloadManager.headLooksAudio(part) {
                            if FileManager.default.fileExists(atPath: out.path) {
                                _ = try FileManager.default.replaceItemAt(out, withItemAt: part)
                            } else {
                                try FileManager.default.moveItem(at: part, to: out)
                            }
                            downloadedOut = out
                        }
                    } catch {
                        if cancelCheck() { throw error }
                        if lastErr == nil { lastErr = error }
                    }
                }
                do {
                for dlAttempt in 0..<2 {
                    if cancelCheck() { throw NSError(domain: "mus", code: -1, userInfo: [NSLocalizedDescriptionKey: "cancelled"]) }
                    if dlAttempt > 0 { Thread.sleep(forTimeInterval: 1.0) } /* §80: respiro entre intentos */
                    let t = try Innertube.resolveAudio(videoId: videoId, allowHLS: false, verifyDirectURL: true, timeoutSec: 20, deadlineSec: 45, shouldCancel: cancelCheck)
                    guard !t.mime.contains("webm") else { throw NSError(domain: "mus", code: -3, userInfo: [NSLocalizedDescriptionKey: "audio solo WebM (no playable en iOS)"]) }
                    // Puerta laxa como el streaming (§75): >90 s es otra version; <=90 s se acepta.
                    if expectedMs > 0, t.lengthMs > 0, abs(t.lengthMs - expectedMs) > 90_000 {
                        throw NSError(domain: "mus", code: -4, userInfo: [NSLocalizedDescriptionKey: "duración no coincide con Spotify (\(Int(t.lengthMs / 1000))s vs \(Int(expectedMs / 1000))s)"])
                    }
                    let out = MusSchemeHandler.musDir.appendingPathComponent(base + Innertube.ext(t.mime))
                    let part = MusSchemeHandler.musDir.appendingPathComponent(base + ".part-" + String(id) + "-" + String(cancelGen.uuidString.prefix(8)) + Innertube.ext(t.mime))
                    outURL = part
                    do {
                        try Innertube.download(t, to: part, shouldCancel: cancelCheck)
                        let partSize = ((try? FileManager.default.attributesOfItem(atPath: part.path)[.size]) as? NSNumber)?.int64Value ?? 0
                        guard partSize > 0 else { throw NSError(domain: "mus", code: -5, userInfo: [NSLocalizedDescriptionKey: "descarga vacía"]) }
                        if !DownloadManager.headLooksAudio(part) { throw NSError(domain: "mus", code: -7, userInfo: [NSLocalizedDescriptionKey: "contenido no es audio"]) }
                        if FileManager.default.fileExists(atPath: out.path) {
                            _ = try FileManager.default.replaceItemAt(out, withItemAt: part)
                        } else {
                            try FileManager.default.moveItem(at: part, to: out)
                        }
                        downloadedOut = out
                        break
                    } catch {
                        if let p = outURL { try? FileManager.default.removeItem(at: p) }
                        lastErr = error
                        let msg = (error as NSError).localizedDescription
                        if dlAttempt == 0, !cancelCheck(), (msg.contains("HTTP 403") || msg.contains("HTTP 410")) {
                            Innertube.invalidateVisitorData()
                            continue
                        }
                        throw error
                    }
                }
                } catch {
                    // resolveAudio/duración lanzan fuera del do/catch interno: sin esto
                    // el error saltaba al catch externo y el fallback de fuentes
                    // (§63) nunca se alcanzaba (LOGIN_REQUIRED llegaba crudo al toast).
                    if cancelCheck() { throw error }
                    if lastErr == nil { lastErr = error }
                }
                if downloadedOut == nil, !cancelCheck(), MusicSources.shared.config.priority != .innertubeOnly {
                    for fb in MusicSources.shared.resolveFallbackCandidatesByVideoIdSync(videoId, shouldCancel: cancelCheck) {
                        if cancelCheck() { break }
                        do {
                            let out = MusSchemeHandler.musDir.appendingPathComponent(base + ".m4a")
                            let part = MusSchemeHandler.musDir.appendingPathComponent(base + ".part-" + String(id) + "-" + String(cancelGen.uuidString.prefix(8)) + ".m4a")
                            outURL = part
                            try MusicSources.shared.downloadResolved(fb, to: part, shouldCancel: cancelCheck)
                            if cancelCheck() { throw NSError(domain: "mus", code: -1, userInfo: [NSLocalizedDescriptionKey: "cancelled"]) }
                            let partSize = ((try? FileManager.default.attributesOfItem(atPath: part.path)[.size]) as? NSNumber)?.int64Value ?? 0
                            if partSize > 0, DownloadManager.headLooksAudio(part) {
                                if FileManager.default.fileExists(atPath: out.path) {
                                    _ = try FileManager.default.replaceItemAt(out, withItemAt: part)
                                } else {
                                    try FileManager.default.moveItem(at: part, to: out)
                                }
                                downloadedOut = out
                                break
                            }
                            lastErr = NSError(domain: "mus", code: -7, userInfo: [NSLocalizedDescriptionKey: "contenido no es audio (fallback)"])
                        } catch {
                            if cancelCheck() { throw error }
                            lastErr = error
                        }
                    }
                }
                guard let out = downloadedOut else { throw lastErr ?? NSError(domain: "mus", code: -6, userInfo: [NSLocalizedDescriptionKey: "descarga fallida"]) }
                // Actualizar el caché de archivos ANTES de avisar done: (FIFO en main garantiza downloadsCache al día).
                if self?.isCancelled(id: id, gen: cancelGen) != true {
                    self?.onChanged?()
                    self?.onStatus?(id, "done:" + out.lastPathComponent)
                }
            } catch {
                if let outURL { try? FileManager.default.removeItem(at: outURL) }
                let msg = (error as NSError).localizedDescription
                if self?.isCancelled(id: id, gen: cancelGen) != true {
                    self?.onStatus?(id, "error:" + msg)
                    self?.onChanged?()
                }
            }
        }
    }
}

enum Innertube {
    private static let apiKey = "AIzaSyAO_FJ2SlqU8QSTEHLGCilw_Y9_11qcW8s"
    static var debugLog: ((String) -> Void)?
    private static let webUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/141.0.0.0 Safari/537.36"
    private static var visitorDataCache: String?
    private static var visitorDataAt: Date = .distantPast
    private static var visitorGen = 0
    private static let visitorLock = NSLock()

    static func invalidateVisitorData() {
        visitorLock.lock()
        visitorGen += 1
        visitorDataCache = nil
        visitorDataAt = .distantPast
        visitorLock.unlock()
    }

    struct Cfg {
        let key: String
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
        let contentLength: Int64
        init(url: String, mime: String, bitrate: Int, headers: [String: String], lengthMs: Double, contentLength: Int64 = 0) {
            self.url = url; self.mime = mime; self.bitrate = bitrate; self.headers = headers; self.lengthMs = lengthMs; self.contentLength = contentLength
        }
    }

    private static var clientCooldownUntil: [String: Date] = [:]
    private static let clientLock = NSLock()

    // IOS (num 5) retirado: Google bloquea sus URLs directas y segmentos HLS con HTTP 403 sin PO Token.
    private static let clients: [Cfg] = [
        Cfg(key: "VISIONOS-101", num: 101,
            fields: ["deviceMake": "Apple", "deviceModel": "RealityDevice17,1", "osName": "visionOS", "osVersion": "26.5.23O471"],
            nameV: "VISIONOS", versionV: "1.02",
            uaV: "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.5 Safari/605.1.15", originV: nil),
        Cfg(key: "VISIONOS-6", num: 6,
            fields: ["deviceMake": "Apple", "deviceModel": "Apple Vision Pro", "osName": "visionOS", "osVersion": "2.0", "platform": "MOBILE"],
            nameV: "VISIONOS", versionV: "1.02",
            uaV: "com.google.ios.youtube/19.29.1 (iPhone16,2; U; CPU iOS 18_0 like Mac OS X;)", originV: nil),
        Cfg(key: "ANDROID_VR", num: 28,
            fields: ["deviceMake": "Oculus", "deviceModel": "Quest 3", "osName": "Android", "osVersion": "12L", "androidSdkVersion": "32"],
            nameV: "ANDROID_VR", versionV: "1.65.10",
            uaV: "com.google.android.apps.youtube.vr.oculus/1.65.10 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip", originV: nil),
        Cfg(key: "TVHTML5-SAM", num: 7,
            fields: ["deviceMake": "Samsung", "deviceModel": "UKS9800", "platform": "TV"],
            nameV: "TVHTML5", versionV: "5.20220918",
            uaV: "Mozilla/5.0 (SMART-TV; Linux; Tizen 2.4.0) AppleWebKit/538.1 (KHTML, like Gecko) Version/2.4.0 TV Safari/538.1",
            originV: "https://www.youtube.com"),
        Cfg(key: "TVHTML5-7", num: 7,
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
        let healthy = clients.filter { (cd[$0.key] ?? .distantPast) <= now }
        let cooled = clients.filter { (cd[$0.key] ?? .distantPast) > now }
        return healthy + cooled
    }

    private static func markClientCooldown(_ key: String, seconds: TimeInterval = 300) {
        clientLock.lock()
        clientCooldownUntil[key] = Date().addingTimeInterval(seconds)
        clientLock.unlock()
    }

    private static func clearClientCooldown(_ key: String) {
        clientLock.lock()
        clientCooldownUntil.removeValue(forKey: key)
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

    private static var visitorFetchSem: DispatchSemaphore?

    static func ensureVisitorData(timeoutSec: TimeInterval = 12, deadlineSec: TimeInterval = 22, shouldCancel: (() -> Bool)? = nil) throws -> String {
        let now = Date()
        visitorLock.lock()
        if let v = visitorDataCache, now.timeIntervalSince(visitorDataAt) < 1800 {
            visitorLock.unlock()
            return v
        }
        if let semW = visitorFetchSem {
            let waitBeganW = Date()
            visitorLock.unlock()
            while semW.wait(timeout: .now() + 0.5) == .timedOut {
                if Date().timeIntervalSince(waitBeganW) > deadlineSec + 10 { throw err("timeout visitorData") }
                if shouldCancel?() == true { throw err("cancelled") }
                // Otro waiter pudo consumir la unica señal: si el cache ya
                // esta poblado, salir ya en vez de esperar para siempre (§75).
                visitorLock.lock()
                let vNow = visitorDataCache
                let freshNow = vNow != nil && Date().timeIntervalSince(visitorDataAt) < 1800
                visitorLock.unlock()
                if freshNow, let vNow { return vNow }
                // Si el holder fallo, libero el semaforo y ya no somos suyo:
                // recursar (puede que ahora nos toque fetch a nosotros) (§77).
                visitorLock.lock()
                let semGone = visitorFetchSem !== semW
                visitorLock.unlock()
                if semGone { return try ensureVisitorData(timeoutSec: timeoutSec, deadlineSec: deadlineSec, shouldCancel: shouldCancel) }
            }
            visitorLock.lock()
            if let v = visitorDataCache, Date().timeIntervalSince(visitorDataAt) < 1800 {
                visitorLock.unlock()
                return v
            }
            visitorLock.unlock()
            return try ensureVisitorData(timeoutSec: timeoutSec, deadlineSec: deadlineSec, shouldCancel: shouldCancel)
        }
        let mySem = DispatchSemaphore(value: 0)
        visitorFetchSem = mySem
        let genAtStart = visitorGen
        visitorLock.unlock()
        defer {
            visitorLock.lock()
            if visitorFetchSem === mySem { visitorFetchSem = nil }
            visitorLock.unlock()
            mySem.signal()
        }
        let body = try httpGet("https://www.youtube.com/sw.js_data", ["User-Agent": webUA], timeoutSec: timeoutSec, deadlineSec: deadlineSec, shouldCancel: shouldCancel)
        guard let s = body.firstIndex(where: { $0 == "{" || $0 == "[" }) else { throw err("sw.js_data sin JSON") }
        let jsonText = String(body[s...])
        guard let data = jsonText.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) else { throw err("sw.js_data ilegible") }
        guard let vd = findVisitorData(root) else { throw err("visitorData no encontrado en sw.js_data") }
        visitorLock.lock()
        if visitorGen == genAtStart {
            visitorDataCache = vd
            visitorDataAt = Date()
            visitorLock.unlock()
            return vd
        }
        if let fresh = visitorDataCache {
            visitorLock.unlock()
            return fresh
        }
        visitorLock.unlock()
        // Invalidado durante el fetch: soltar el single-flight ANTES de reintentar (si no, auto-espera §67).
        visitorLock.lock()
        if visitorFetchSem === mySem { visitorFetchSem = nil }
        visitorLock.unlock()
        mySem.signal()
        return try ensureVisitorData(timeoutSec: timeoutSec, deadlineSec: deadlineSec, shouldCancel: shouldCancel)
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
        let searchDeadline = Date().addingTimeInterval(deadlineSec)
        func remainingSec() -> TimeInterval { max(2, searchDeadline.timeIntervalSinceNow) }
        do {
            let yt = try searchMusic(query, timeoutSec: timeoutSec, deadlineSec: remainingSec(), shouldCancel: shouldCancel)
            if !yt.isEmpty { debugLog?("ytm ok"); return yt }
            debugLog?("ytm fallback: sin resultados")
        } catch {
            if shouldCancel?() == true { throw error }
            debugLog?("ytm fallback: \(error.localizedDescription)")
        }
        if shouldCancel?() == true { throw err("cancelled") }
        let vd: String
        do {
            vd = try ensureVisitorData(timeoutSec: min(timeoutSec, 12), deadlineSec: min(remainingSec(), 20), shouldCancel: shouldCancel)
        } catch {
            if shouldCancel?() == true { throw error }
            debugLog?("search vd reintento: \(error.localizedDescription)")
            invalidateVisitorData()
            vd = try ensureVisitorData(timeoutSec: min(timeoutSec, 12), deadlineSec: min(remainingSec(), 20), shouldCancel: shouldCancel)
        }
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
        if let resp = try? httpPost("https://www.youtube.com/youtubei/v1/search?key=\(apiKey)&prettyPrint=false", webBody, webHdrs, timeoutSec: timeoutSec, deadlineSec: remainingSec(), shouldCancel: shouldCancel),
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
        let resp = try httpPost("https://www.youtube.com/youtubei/v1/search?key=\(apiKey)&prettyPrint=false", body, headers(c, vd), timeoutSec: timeoutSec, deadlineSec: remainingSec(), shouldCancel: shouldCancel)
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
        // WEB_REMIX sin mezclar visitorData de www.youtube.com (evita 400/vacíos en music.youtube.com).
        let clientObj: [String: Any] = [
            "clientName": "WEB_REMIX",
            "clientVersion": "1.20260707.01.00",
            "platform": "DESKTOP",
            "clientFormFactor": "UNKNOWN_FORM_FACTOR",
            "hl": "en",
            "gl": "US",
        ]
        let body: [String: Any] = [
            "context": ["client": clientObj],
            "query": query,
            "params": "EgWKAQIIAw==",
        ]
        let hdrs = [
            "Content-Type": "application/json",
            "User-Agent": webUA,
            "Origin": "https://music.youtube.com",
            "Referer": "https://music.youtube.com/",
            "X-YouTube-Client-Name": "67",
            "X-YouTube-Client-Version": "1.20260707.01.00",
        ]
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
              let title = firstRun["text"] as? String else { return nil }
        let navVid = ((firstRun["navigationEndpoint"] as? [String: Any])?["watchEndpoint"] as? [String: Any])?["videoId"] as? String
        let plVid = (item["playlistItemData"] as? [String: Any])?["videoId"] as? String
        guard let vid = (navVid?.isEmpty == false ? navVid : plVid), !vid.isEmpty else { return nil }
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

    /// Probe acotado por delegate: lee hasta maxBytes y cancela (sin URLSessionStreamTask).
    private final class BoundedProbeDelegate: NSObject, URLSessionDataDelegate {
        private let maxBytes: Int
        private let sem = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var buffer = Data()
        private var statusCode = -1
        private var finished = false

        init(maxBytes: Int) { self.maxBytes = maxBytes }

        func waitSlice(_ timeout: TimeInterval) -> Bool {
            sem.wait(timeout: .now() + timeout) == .success
        }

        func waitResult() -> (Int, Data) {
            // El bucle de syncProbeRequest ya puede haber consumido la señal
            // con waitSlice: si finish() ya ocurrio, no esperar otra (§75).
            lock.lock(); let done = finished; lock.unlock()
            if !done { sem.wait() }
            lock.lock(); defer { lock.unlock() }
            return (statusCode, buffer)
        }

        private func finish() {
            lock.lock()
            let first = !finished
            finished = true
            lock.unlock()
            if first { sem.signal() }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            lock.lock(); statusCode = code; lock.unlock()
            if !(200...299).contains(code) {
                completionHandler(.cancel)
                finish()
                return
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            var reachedCap = false
            lock.lock()
            let remaining = maxBytes - buffer.count
            if remaining > 0 { buffer.append(data.prefix(remaining)) }
            if buffer.count >= maxBytes { reachedCap = true }
            lock.unlock()
            if reachedCap {
                dataTask.cancel()
                finish()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            finish()
        }
    }

    private static func syncProbeRequest(_ url: URL, headers: [String: String], rangeHeader: String? = nil, shouldCancel: (() -> Bool)?, finishBy: Date? = nil, maxBytes: Int = 65536) -> (Int, Data) {
        var req = URLRequest(url: url, timeoutInterval: 6)
        req.httpMethod = "GET"
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if let rangeHeader { req.setValue(rangeHeader, forHTTPHeaderField: "Range") }
        if shouldCancel?() == true { return (-2, Data()) }
        let delegate = BoundedProbeDelegate(maxBytes: maxBytes)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = req.timeoutInterval > 0 ? req.timeoutInterval : 6
        config.timeoutIntervalForResource = max(config.timeoutIntervalForRequest, finishBy.map { max(1, $0.timeIntervalSinceNow) } ?? 12)
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        let task = session.dataTask(with: req)
        task.resume()
        var probeWatchdog: DispatchWorkItem?
        if let finishBy {
            let w = DispatchWorkItem { task.cancel() }
            probeWatchdog = w
            DispatchQueue.global().asyncAfter(deadline: .now() + max(0.5, finishBy.timeIntervalSinceNow), execute: w)
        }
        defer { probeWatchdog?.cancel() }
        var cancelledByCaller = false
        while !delegate.waitSlice(0.15) {
            if shouldCancel?() == true { cancelledByCaller = true; task.cancel(); break }
            if let finishBy, Date() > finishBy { task.cancel(); break }
        }
        let r = delegate.waitResult()
        session.invalidateAndCancel()
        if cancelledByCaller { return (-2, Data()) }
        return r
    }

    private static func firstChildPlaylistURL(inM3U8 text: String) -> URL? {
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("#EXT-X-MEDIA"), line.contains("TYPE=AUDIO"),
               let r = line.range(of: #"URI="([^"]+)""#, options: .regularExpression) {
                let quoted = String(line[r]).dropFirst(5).dropLast(1)
                if let u = URL(string: String(quoted)) { return u }
            }
        }
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if !line.isEmpty, !line.hasPrefix("#"), line.hasPrefix("http"), let u = URL(string: line) {
                return u
            }
        }
        return nil
    }

    /// Sonda real compatible con AVPlayer e Innertube.download:
    /// - Audio directo: primero cabecera HTTP Range: bytes=0-1023; si 400/403, respalda con ?range=0-1023.
    /// - HLS: comprueba #EXTM3U y también sondea la playlist hija de audio (descarta falsos 200 con segmentos 403).
    /// Magia de contenedor en los primeros bytes (misma tabla que
    /// DownloadManager.headLooksAudio, sobre Data en memoria) (§75).
    private static func looksAudioHead(_ data: Data) -> Bool {
        let b = [UInt8](data.prefix(32))
        if b.count < 4 { return false }
        if b.count >= 8 {
            for i in 0...(b.count - 4) where b[i] == 0x66 && b[i + 1] == 0x74 && b[i + 2] == 0x79 && b[i + 3] == 0x70 { return true }
        }
        if b[0] == 0x49, b[1] == 0x44, b[2] == 0x33 { return true }
        if b[0] == 0x66, b[1] == 0x4C, b[2] == 0x61, b[3] == 0x43 { return true }
        if b[0] == 0x52, b[1] == 0x49, b[2] == 0x46, b[3] == 0x46 { return true }
        if b[0] == 0x46, b[1] == 0x4F, b[2] == 0x52, b[3] == 0x4D { return true }
        if b[0] == 0x4F, b[1] == 0x67, b[2] == 0x67, b[3] == 0x53 { return true }
        if b[0] == 0x41, b[1] == 0x44, b[2] == 0x49, b[3] == 0x46 { return true }
        if b[0] == 0xFF, (b[1] & 0xE0) == 0xE0 { return true }
        return false
    }

    private static func probePlayable(_ track: AudioTrack, isHLS: Bool, shouldCancel: (() -> Bool)?, finishBy: Date? = nil, headerRangeOnly: Bool = false) -> (ok: Bool, code: Int) {
        if isHLS {
            guard let url = URL(string: track.url) else { return (false, -1) }
            let (code, data) = syncProbeRequest(url, headers: track.headers, shouldCancel: shouldCancel, finishBy: finishBy, maxBytes: 512 * 1024)
            let txt = String(decoding: data, as: UTF8.self)
            guard code == 200, txt.contains("#EXTM3U") else {
                return (false, code)
            }
            if let child = firstChildPlaylistURL(inM3U8: txt) {
                let (c2, c2data) = syncProbeRequest(child, headers: track.headers, shouldCancel: shouldCancel, finishBy: finishBy, maxBytes: 512 * 1024)
                let c2ok = (c2 == 200 || c2 == 206) && String(decoding: c2data, as: UTF8.self).contains("#EXTM3U")
                return (c2ok, c2)
            }
            return (true, code)
        }
        guard let directURL = URL(string: track.url) else { return (false, -1) }
        let (code1, data1) = syncProbeRequest(directURL, headers: track.headers, rangeHeader: "bytes=0-1023", shouldCancel: shouldCancel, finishBy: finishBy)
        if code1 == 200 || code1 == 206, data1.count >= 4, looksAudioHead(data1) { return (true, code1) }
        if code1 == -2 { return (false, -2) }
        if headerRangeOnly { return (false, code1) } // streaming: AVPlayer pide Range por header, nunca ?range= (§77)
        if (code1 == 400 || code1 == 403 || code1 == -1 || code1 == 200 || code1 == 206), let qURL = urlWithQueryRange(track.url, start: 0, end: 1023) {
            let (code2, data2) = syncProbeRequest(qURL, headers: track.headers, shouldCancel: shouldCancel, finishBy: finishBy)
            return ((code2 == 200 || code2 == 206) && data2.count >= 4 && looksAudioHead(data2), code2)
        }
        return (false, code1)
    }

    static func resolveAudio(videoId: String, allowHLS: Bool = false, verifyDirectURL: Bool = false, timeoutSec: TimeInterval = 30, deadlineSec: TimeInterval = 105, shouldCancel: (() -> Bool)? = nil, deadlineDate: Date? = nil, headerRangeOnly: Bool = false) throws -> AudioTrack {
        var lastError: Error?
        let resolveStart = Date()
        let baseCap = Swift.max(90, deadlineSec * 3)
        let resolveCap = deadlineDate.map { min(baseCap, max(1, $0.timeIntervalSince(resolveStart))) } ?? baseCap
        var hlsFallbacksAll: [(key: String, track: AudioTrack)] = []
        for attempt in 0..<2 {
            if attempt > 0, Date().timeIntervalSince(resolveStart) > resolveCap { break }
            let vd: String
            do {
                vd = try ensureVisitorData(timeoutSec: min(timeoutSec, 12), deadlineSec: min(min(deadlineSec, 20), max(3, resolveCap - Date().timeIntervalSince(resolveStart))), shouldCancel: shouldCancel)
            } catch {
                // Sin visitorData no se aborta todo (§77): siguiente intento con vd fresco.
                if shouldCancel?() == true { throw error }
                lastError = error
                invalidateVisitorData()
                continue
            }
            var hlsFallbacks: [(key: String, track: AudioTrack)] = []

            // Pasada 1: buscar audio directo mp4/m4a verificable en todos los clientes.
            for c in orderedClients() {
                if shouldCancel?() == true { throw err("cancelled") }
                if Date().timeIntervalSince(resolveStart) > resolveCap { break }
                do {
                    let body: [String: Any] = [
                        "context": ["client": buildClient(c, vd)],
                        "videoId": videoId,
                        "playbackContext": ["contentPlaybackContext": ["vis": 0, "lmt": 0]],
                        "racyCheckOk": true,
                        "contentCheckOk": true,
                    ]
                    let resp = try httpPost("https://www.youtube.com/youtubei/v1/player?key=\(apiKey)&prettyPrint=false", body, headers(c, vd), timeoutSec: timeoutSec, deadlineSec: min(deadlineSec, max(3, resolveCap - Date().timeIntervalSince(resolveStart))), shouldCancel: shouldCancel)
                    guard let data = resp.data(using: .utf8),
                          let d = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { continue }
                    let ps = d["playabilityStatus"] as? [String: Any]
                    let status = ps?["status"] as? String ?? ""
                    if status != "OK" {
                        let reason = ps?["reason"] as? String ?? ""
                        lastError = err("\(c.key): \(status) \(reason)")
                        debugLog?("yt-playability \(c.key) \(status) \(reason)")
                        if status == "LOGIN_REQUIRED" { markClientCooldown(c.key, seconds: 600) } else { markClientCooldown(c.key, seconds: 300) }
                        continue
                    }
                    let sd = d["streamingData"] as? [String: Any]
                    let details = d["videoDetails"] as? [String: Any]
                    let fmts = sd?["adaptiveFormats"] as? [[String: Any]] ?? []
                    var h = ["User-Agent": c.uaV]
                    if let origin = c.originV { h["Origin"] = origin; h["Referer"] = origin + "/" }

                    if allowHLS, let hlsURL = sd?["hlsManifestUrl"] as? String, !hlsURL.isEmpty {
                        let lenMs = parseDurationMs([:], videoDetails: details)
                        hlsFallbacks.append((c.key, AudioTrack(url: hlsURL, mime: "application/vnd.apple.mpegurl", bitrate: 128_000, headers: h, lengthMs: lenMs)))
                    }

                    var all: [(track: AudioTrack, isDef: Bool, isDRC: Bool)] = []
                    for f in fmts {
                        let mime = f["mimeType"] as? String ?? ""
                        let url = f["url"] as? String ?? ""
                        guard mime.hasPrefix("audio/"), !url.isEmpty, !mime.contains("webm") else { continue }
                        let lenMs = parseDurationMs(f, videoDetails: details)
                        let at = f["audioTrack"] as? [String: Any]
                        let isDef = (at?["audioIsDefault"] as? Bool) ?? true
                        let xtags = (f["xtags"] as? String ?? "").lowercased()
                        let isDRC = ((f["isDrc"] as? Bool) == true) || xtags.contains("drc=1")
                        let clen = (f["contentLength"] as? NSNumber)?.int64Value ?? Int64(f["contentLength"] as? String ?? "") ?? 0
                        all.append((AudioTrack(url: url, mime: mime, bitrate: f["bitrate"] as? Int ?? 0, headers: h, lengthMs: lenMs, contentLength: clen), isDef, isDRC))
                    }
                    let rankedTracks: [AudioTrack] = all.sorted { a, b in
                        if a.isDef != b.isDef { return a.isDef && !b.isDef }
                        if a.isDRC != b.isDRC { return !a.isDRC && b.isDRC }
                        return better(a.track, b.track)
                    }.map { $0.track }

                    if let first = rankedTracks.first {
                        if !verifyDirectURL {
                            clearClientCooldown(c.key)
                            return first
                        }
                        var saw403 = false
                        for cand in rankedTracks.prefix(3) {
                            if shouldCancel?() == true { throw err("cancelled") }
                            if Date().timeIntervalSince(resolveStart) > resolveCap { break }
                            let probe = probePlayable(cand, isHLS: false, shouldCancel: shouldCancel, finishBy: resolveStart.addingTimeInterval(resolveCap), headerRangeOnly: headerRangeOnly)
                            if probe.ok {
                                clearClientCooldown(c.key)
                                debugLog?("stream-ok \(c.key) direct")
                                return cand
                            }
                            debugLog?("stream-probe-fail \(c.key) code=\(probe.code)")
                            lastError = err("\(c.key): audio directo rechazado (HTTP \(probe.code))")
                            if probe.code == 403 { saw403 = true }
                        }
                        if saw403 { markClientCooldown(c.key, seconds: 300) }
                    } else {
                        lastError = err("\(c.key): sin URLs de audio directas")
                    }
                } catch {
                    if shouldCancel?() == true { throw error }
                    lastError = error
                    markClientCooldown(c.key, seconds: 300)
                }
            }

            hlsFallbacksAll.append(contentsOf: hlsFallbacks)
            if attempt == 0 { invalidateVisitorData() }
        }
        // Pasada 2 (tras agotar intentos con visitor fresco): HLS verificando playlist hija.
        if allowHLS {
            var seenHLS = Set<String>()
            let hlsDedup = hlsFallbacksAll.filter { seenHLS.insert($0.track.url).inserted }
            for cand in hlsDedup {
                if shouldCancel?() == true { throw err("cancelled") }
                if Date().timeIntervalSince(resolveStart) > resolveCap { break }
                let probe = probePlayable(cand.track, isHLS: true, shouldCancel: shouldCancel, finishBy: resolveStart.addingTimeInterval(resolveCap))
                if probe.ok {
                    debugLog?("stream-hls-ok \(cand.key)")
                    return cand.track
                }
                debugLog?("stream-hls-fail \(cand.key) code=\(probe.code)")
            }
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
    private static var streamInFlight: [String: DispatchSemaphore] = [:]
    private static let streamCacheLock = NSLock()

    /// Resuelve el mejor audio para streaming online nativo: busca (YTM primero),
    /// prueba hasta 3 candidatos verificando duración contra Spotify (±25 s) y
    /// cachea la URL 45 min por query (las URLs firmadas caducan).
    private static func tokens(_ s: String) -> Set<String> {
        let f = s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
        return Set(f.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { $0.count > 1 })
    }

    static func invalidateStreamCache(query: String) {
        let base = query.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty else { return }
        streamCacheLock.lock()
        streamCache = streamCache.filter { $0.key != base && !$0.key.hasPrefix(base + "|") }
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

    static func resolveBestOnlineAudio(query: String, expectedMs: Double, shouldCancel: (() -> Bool)? = nil, trackId: String = "") throws -> AudioTrack {
        let key = query.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) + (trackId.isEmpty ? "" : "|" + trackId)
        var myFlightSem: DispatchSemaphore?
        let waitBegan = Date()
        while true {
            let nowCheck = Date()
            streamCacheLock.lock()
            if let hit = streamCache[key], hit.expiresAt > nowCheck {
                let expOK = urlExpireDate(hit.track.url).map { $0.timeIntervalSince(nowCheck) > 120 } ?? true
                let durOK = !(expectedMs > 0 && hit.track.lengthMs > 0 && abs(hit.track.lengthMs - expectedMs) > 90_000)
                if expOK && durOK {
                    streamCacheLock.unlock()
                    return hit.track
                }
                streamCache.removeValue(forKey: key)
            }
            if let sem = streamInFlight[key] {
                streamCacheLock.unlock()
                if shouldCancel?() == true { throw err("cancelled") }
                _ = sem.wait(timeout: .now() + 5)
                if shouldCancel?() == true { throw err("cancelled") }
                if Date().timeIntervalSince(waitBegan) > 35 { throw err("timeout esperando resolucion en curso") }
                continue
            }
            let sem = DispatchSemaphore(value: 0)
            streamInFlight[key] = sem
            myFlightSem = sem
            streamCacheLock.unlock()
            break
        }
        defer {
            streamCacheLock.lock()
            if streamInFlight[key] === myFlightSem { streamInFlight.removeValue(forKey: key) }
            streamCacheLock.unlock()
            myFlightSem?.signal()
        }

        let overallDeadline = waitBegan.addingTimeInterval(35) /* §80: el reloj corre desde que llego este play, no tras la espera de vuelo */
        func cacheAndReturn(_ track: AudioTrack, cache: Bool = true) -> AudioTrack {
            let nowC = Date()
            var expAt = nowC.addingTimeInterval(45 * 60)
            if let urlExp = urlExpireDate(track.url) {
                expAt = min(expAt, urlExp.addingTimeInterval(-120))
            }
            if cache, expAt > nowC.addingTimeInterval(30) {
                streamCacheLock.lock()
                if streamCache.count > 40 {
                    streamCache = streamCache.filter { $0.value.expiresAt > nowC }
                    if streamCache.count > 40 {
                        let byExpiry = streamCache.sorted { $0.value.expiresAt < $1.value.expiresAt }
                        for (k2, _) in byExpiry.prefix(streamCache.count - 40) { streamCache.removeValue(forKey: k2) }
                    }
                }
                streamCache[key] = (track, expAt)
                streamCacheLock.unlock()
            }
            return track
        }
        if MusicSources.shared.config.priority == .subsonicFirst, shouldCancel?() != true,
           let st = MusicSources.shared.resolveSubsonicSync(query: query, expectedMs: expectedMs, shouldCancel: shouldCancel) {
            let codecUp = st.codec.uppercased()
            let mime = codecUp.contains("FLAC") ? "audio/flac" : codecUp.contains("ALAC") ? "audio/alac" : codecUp.contains("MP3") ? "audio/mpeg" : "audio/mp4"
            return cacheAndReturn(AudioTrack(url: st.url.absoluteString, mime: mime, bitrate: st.bitrateKbps * 1000, headers: st.headers, lengthMs: 0))
        }
        if shouldCancel?() == true { throw err("cancelled") }
        let json = try search(query, timeoutSec: 10, deadlineSec: 12, shouldCancel: shouldCancel)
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


        var lastErr: Error?
        var looseFallback: (track: AudioTrack, diffMs: Double)?
        var bestAny: (track: AudioTrack, diffMs: Double)?
        for item in ranked.prefix(5) {
            if shouldCancel?() == true { throw err("cancelled") }
            if Date() > overallDeadline { break }
            guard let vid = item["id"] as? String, !vid.isEmpty else { continue }
            do {
                let track = try resolveAudio(videoId: vid, allowHLS: true, verifyDirectURL: true, timeoutSec: 10, deadlineSec: 22, shouldCancel: shouldCancel, deadlineDate: overallDeadline, headerRangeOnly: true)
                if expectedMs > 0, track.lengthMs > 0 {
                    let diff = abs(track.lengthMs - expectedMs)
                    if diff > 25_000 {
                        if bestAny == nil || diff < bestAny!.diffMs { bestAny = (track, diff) }
                        if diff <= 90_000, looseFallback == nil || diff < looseFallback!.diffMs {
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
        if let bb = bestAny {
            // Ultimo recurso (§77): reproducible aunque la version difiera >90 s.
            debugLog?("stream-dur-last diff=\(Int(bb.diffMs / 1000))s")
            return cacheAndReturn(bb.track, cache: false)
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
        var expected = t.contentLength > 0 ? Int(t.contentLength) : -1
        var downloadDeadline = Date().addingTimeInterval(600)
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
            let prevExpected = expected
            var thisTotal = -1
            if let cr = resp?.value(forHTTPHeaderField: "Content-Range"), let slash = cr.lastIndex(of: "/") {
                thisTotal = Int(cr[cr.index(after: slash)...].trimmingCharacters(in: .whitespaces)) ?? -1
            }
            if thisTotal < 0, code == 200, let cl = resp?.value(forHTTPHeaderField: "Content-Length") {
                thisTotal = Int(cl.trimmingCharacters(in: .whitespaces)) ?? -1
            }
            if code == 200, written > 0 {
                // 200 = cuerpo completo (el servidor ignoro el Range): reiniciar
                // siempre; anexar el cuerpo entero al prefijo corrompe el fichero (§75).
                try handle.truncate(atOffset: 0)
                try handle.seek(toOffset: 0)
                written = 0
                expected = thisTotal
            }
            if let cr = resp?.value(forHTTPHeaderField: "Content-Range"), let slash = cr.lastIndex(of: "/"), code == 206 || prevExpected < 0 {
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
            if chunkCount > 0 { downloadDeadline = Date().addingTimeInterval(600) } /* §80: se renueva con progreso */
            if Date() > downloadDeadline { throw err("descarga excedio el tiempo") }
            if code == 200, prevExpected < 0 || written >= expected { break }
            if chunkCount == 0 {
                if code == 206 { throw err("respuesta vacía del servidor") }
                if expected > 0, written < expected { throw err("respuesta vacía del servidor") }
                break
            }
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
