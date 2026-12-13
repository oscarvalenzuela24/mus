import Foundation
import AVFoundation
import CoreMedia
import CryptoKit

enum MusicSourcePriority: String, Codable, CaseIterable {
    case innertubeWithFallback = "innertube_fallback"
    case innertubeOnly = "innertube_only"
    case subsonicFirst = "subsonic_first"

    var label: String {
        switch self {
        case .innertubeWithFallback: return "YouTube Music + Piped/Invidious"
        case .innertubeOnly: return "Solo YouTube Music (Innertube)"
        case .subsonicFirst: return "Navidrome/Subsonic → YouTube Music"
        }
    }
}

struct MusicSourcesConfig: Codable {
    var priority: MusicSourcePriority = .innertubeWithFallback
    var pipedInstances: [String] = [
        "https://pipedapi.kavin.rocks",
        "https://pipedapi.adminforge.de",
        "https://api.piped.private.coffee",
    ]
    var invidiousInstances: [String] = [
        "https://inv.nadeko.net",
        "https://invidious.nerdvpn.de",
    ]
    var subsonicUrl: String = ""
    var subsonicUser: String = ""
    var subsonicPass: String = ""

    var hasSubsonic: Bool {
        !subsonicUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !subsonicUser.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !subsonicPass.isEmpty
    }
}

struct ResolvedExternalStream {
    let url: URL
    let sourceName: String
    let codec: String
    let bitrateKbps: Int
    let isLossless: Bool
    let headers: [String: String]
}

final class MusicSources {
    static let shared = MusicSources()
    static var debugLog: ((String) -> Void)?

    private let lock = NSLock()
    private let defaultsKey = "mus_music_sources_v1"
    private var _config: MusicSourcesConfig

    private init() {
        if let data = UserDefaults.standard.data(forKey: "mus_music_sources_v1"),
           let decoded = try? JSONDecoder().decode(MusicSourcesConfig.self, from: data) {
            _config = decoded
        } else {
            _config = MusicSourcesConfig()
        }
    }

    var config: MusicSourcesConfig {
        lock.lock()
        defer { lock.unlock() }
        return _config
    }

    /// Devuelve el JSON sanitizado (sin exponer la contraseña en texto plano a JS).
    func publicConfigJSON() -> String {
        let cfg = config
        let dict: [String: Any] = [
            "priority": cfg.priority.rawValue,
            "priorityLabel": cfg.priority.label,
            "pipedCount": cfg.pipedInstances.count,
            "invidiousCount": cfg.invidiousInstances.count,
            "subsonicUrl": cfg.subsonicUrl,
            "subsonicUser": cfg.subsonicUser,
            "hasSubsonic": cfg.hasSubsonic,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let str = String(data: data, encoding: .utf8) else { return "{}" }
        return str
    }

    @discardableResult
    func updateFromJSON(_ json: String) -> String {
        guard let data = json.data(using: .utf8),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return publicConfigJSON()
        }
        lock.lock()
        var next = _config
        if let p = dict["priority"] as? String, let parsed = MusicSourcePriority(rawValue: p) {
            next.priority = parsed
        }
        if let su = dict["subsonicUrl"] as? String {
            next.subsonicUrl = su.trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        if let u = dict["subsonicUser"] as? String {
            next.subsonicUser = u.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let pw = dict["subsonicPass"] as? String {
            next.subsonicPass = pw
        }
        if dict["clearSubsonic"] as? Bool == true {
            next.subsonicUrl = ""
            next.subsonicUser = ""
            next.subsonicPass = ""
            if next.priority == .subsonicFirst {
                next.priority = .innertubeWithFallback
            }
        }
        if let piped = dict["pipedInstances"] as? [String] {
            let clean = piped.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
                .filter { $0.hasPrefix("https://") }
            next.pipedInstances = Array(clean.prefix(6))
        }
        if let inv = dict["invidiousInstances"] as? [String] {
            let clean = inv.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
                .filter { $0.hasPrefix("https://") }
            next.invidiousInstances = Array(clean.prefix(6))
        }
        if next.priority == .subsonicFirst && !next.hasSubsonic { next.priority = .innertubeWithFallback }
        _config = next
        if let encoded = try? JSONEncoder().encode(next) {
            UserDefaults.standard.set(encoded, forKey: defaultsKey)
        }
        lock.unlock()
        Self.debugLog?("sources updated priority=\(next.priority.rawValue) subsonic=\(next.hasSubsonic)")
        return publicConfigJSON()
    }

    // MARK: - Resolución Navidrome / Subsonic (FLAC / ALAC / AAC nativos en iOS)

    func resolveSubsonic(title: String, artist: String, durationMs: Double) async -> ResolvedExternalStream? {
        let cfg = config
        guard cfg.hasSubsonic,
              let base = URL(string: cfg.subsonicUrl),
              base.scheme == "https" || base.scheme == "http" else { return nil }

        let auth = subsonicAuthItems(user: cfg.subsonicUser, pass: cfg.subsonicPass)
        guard var comps = URLComponents(string: cfg.subsonicUrl + "/rest/search3.view") else { return nil }
        comps.queryItems = auth + [
            URLQueryItem(name: "query", value: "\(artist) \(title)"),
            URLQueryItem(name: "songCount", value: "8"),
            URLQueryItem(name: "albumCount", value: "0"),
            URLQueryItem(name: "artistCount", value: "0"),
        ]
        guard let searchURL = comps.url else { return nil }

        var req = URLRequest(url: searchURL, timeoutInterval: 6)
        req.setValue("mus/1.0 (iOS)", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let sr = root["subsonic-response"] as? [String: Any],
              (sr["status"] as? String) == "ok",
              let res3 = sr["searchResult3"] as? [String: Any],
              let songs = res3["song"] as? [[String: Any]], !songs.isEmpty else { return nil }

        let targetSec = durationMs > 0 ? durationMs / 1000.0 : 0
        let chosen = songs.first { song in
            let sDur = (song["duration"] as? Double) ?? Double(song["duration"] as? Int ?? 0)
            if targetSec > 0, sDur > 0, abs(sDur - targetSec) > 15 { return false }
            let suffix = (song["suffix"] as? String ?? "").lowercased()
            // Formatos decodificados nativamente por AVPlayer en iOS (incluye FLAC y ALAC)
            return ["flac", "m4a", "alac", "mp3", "aac", "wav", "aiff"].contains(suffix)
        }
        guard let chosen else { return nil }

        guard let songId = chosen["id"] as? String, !songId.isEmpty else { return nil }
        guard var stComps = URLComponents(string: cfg.subsonicUrl + "/rest/stream.view") else { return nil }
        stComps.queryItems = auth + [URLQueryItem(name: "id", value: songId)]
        guard let streamURL = stComps.url else { return nil }

        let suffix = (chosen["suffix"] as? String ?? "audio").uppercased()
        let bitrate = chosen["bitRate"] as? Int ?? 0
        let isLossless = ["FLAC", "ALAC", "WAV", "AIFF"].contains(suffix)
        Self.debugLog?("sources subsonic hit codec=\(suffix) br=\(bitrate)k")
        return ResolvedExternalStream(
            url: streamURL,
            sourceName: "Navidrome / Subsonic",
            codec: suffix,
            bitrateKbps: bitrate,
            isLossless: isLossless,
            headers: [:]
        )
    }

    /// Versión síncrona para resolveBestOnlineAudio (cola de operaciones en background).
    func resolveSubsonicSync(query: String, expectedMs: Double, shouldCancel: (() -> Bool)? = nil) -> ResolvedExternalStream? {
        let sem = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var out: ResolvedExternalStream?
        Task.detached(priority: .utility) {
            let r = await self.resolveSubsonic(title: query, artist: "", durationMs: expectedMs)
            lock.lock(); out = r; lock.unlock()
            sem.signal()
        }
        let waitDeadline = Date().addingTimeInterval(12)
        while sem.wait(timeout: .now() + 0.25) == .timedOut {
            if shouldCancel?() == true { return nil }
            if Date() > waitDeadline { return nil }
        }
        lock.lock(); defer { lock.unlock() }
        return out
    }

    // MARK: - Respaldo Piped / Invidious para un videoId ya resuelto

    func resolveFallbackCandidatesByVideoId(_ videoId: String) async -> [ResolvedExternalStream] {
        let cfg = config
        guard cfg.priority != .innertubeOnly, !videoId.isEmpty else { return [] }
        var found: [ResolvedExternalStream] = []

        for base in cfg.pipedInstances {
            guard let url = URL(string: "\(base)/streams/\(videoId)") else { continue }
            var req = URLRequest(url: url, timeoutInterval: 3)
            req.setValue("mus/1.0 (iOS)", forHTTPHeaderField: "User-Agent")
            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  (resp as? HTTPURLResponse)?.statusCode == 200,
                  let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let streams = root["audioStreams"] as? [[String: Any]] else { continue }

            let m4a = streams.filter {
                let mime = ($0["mimeType"] as? String ?? "").lowercased()
                return mime.contains("mp4") || mime.contains("m4a") || mime.contains("aac")
            }.sorted { ($0["bitrate"] as? Int ?? 0) > ($1["bitrate"] as? Int ?? 0) }

            if let best = m4a.first,
               let rawURL = best["url"] as? String,
               let streamURL = URL(string: rawURL) {
                let kbps = (best["bitrate"] as? Int ?? 0) / 1000
                Self.debugLog?("sources piped hit \(base) \(kbps)k")
                found.append(ResolvedExternalStream(
                    url: streamURL,
                    sourceName: "Piped",
                    codec: "AAC (M4A)",
                    bitrateKbps: kbps,
                    isLossless: false,
                    headers: [:]
                ))
            }
        }

        for base in cfg.invidiousInstances {
            guard let url = URL(string: "\(base)/api/v1/videos/\(videoId)?fields=adaptiveFormats") else { continue }
            var req = URLRequest(url: url, timeoutInterval: 3)
            req.setValue("mus/1.0 (iOS)", forHTTPHeaderField: "User-Agent")
            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  (resp as? HTTPURLResponse)?.statusCode == 200,
                  let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let formats = root["adaptiveFormats"] as? [[String: Any]] else { continue }

            let m4a = formats.filter {
                let t = ($0["type"] as? String ?? "").lowercased()
                return t.hasPrefix("audio/mp4") || t.contains("mp4a")
            }.sorted { (Int($0["bitrate"] as? String ?? "") ?? ($0["bitrate"] as? Int ?? 0)) > (Int($1["bitrate"] as? String ?? "") ?? ($1["bitrate"] as? Int ?? 0)) }

            if let best = m4a.first,
               let rawURL = best["url"] as? String,
               let streamURL = URL(string: rawURL) {
                let rawBr = Int(best["bitrate"] as? String ?? "") ?? (best["bitrate"] as? Int ?? 0)
                let kbps = rawBr / 1000
                Self.debugLog?("sources invidious hit \(base) \(kbps)k")
                found.append(ResolvedExternalStream(
                    url: streamURL,
                    sourceName: "Invidious",
                    codec: "AAC (M4A)",
                    bitrateKbps: kbps,
                    isLossless: false,
                    headers: [:]
                ))
            }
        }
        return found
    }

    func resolveFallbackByVideoId(_ videoId: String) async -> ResolvedExternalStream? {
        await resolveFallbackCandidatesByVideoId(videoId).first
    }

    /// Versión síncrona para DownloadManager (OperationQueue en background).
    func resolveFallbackByVideoIdSync(_ videoId: String, shouldCancel: (() -> Bool)? = nil) -> ResolvedExternalStream? {
        // La cascada Piped x3 + Invidious x2 a 5 s/instancia puede tardar ~25 s:
        // esperar 30 s y leer bajo lock (sin leer tras timeout: escritura en carrera).
        let sem = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var out: ResolvedExternalStream?
        Task.detached(priority: .utility) {
            let r = await self.resolveFallbackByVideoId(videoId)
            lock.lock(); out = r; lock.unlock()
            sem.signal()
        }
        let waitDeadline = Date().addingTimeInterval(30)
        while sem.wait(timeout: .now() + 0.25) == .timedOut {
            if shouldCancel?() == true { return nil }
            if Date() > waitDeadline { return nil }
        }
        lock.lock(); defer { lock.unlock() }
        return out
    }

    func resolveFallbackCandidatesByVideoIdSync(_ videoId: String, shouldCancel: (() -> Bool)? = nil) -> [ResolvedExternalStream] {
        let sem = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var out: [ResolvedExternalStream] = []
        Task.detached(priority: .utility) {
            let r = await self.resolveFallbackCandidatesByVideoId(videoId)
            lock.lock(); out = r; lock.unlock()
            sem.signal()
        }
        let waitDeadline = Date().addingTimeInterval(30)
        while sem.wait(timeout: .now() + 0.25) == .timedOut {
            if shouldCancel?() == true { return [] }
            if Date() > waitDeadline { return [] }
        }
        lock.lock(); defer { lock.unlock() }
        return out
    }

    func downloadResolved(_ stream: ResolvedExternalStream, to dest: URL, shouldCancel: (() -> Bool)? = nil) throws {
        var req = URLRequest(url: stream.url, timeoutInterval: 35)
        req.setValue("mus/1.0 (iOS)", forHTTPHeaderField: "User-Agent")
        for (k, v) in stream.headers { req.setValue(v, forHTTPHeaderField: k) }

        let sem = DispatchSemaphore(value: 0)
        var tmpURL: URL?
        defer { if let t = tmpURL { try? FileManager.default.removeItem(at: t) } } // sin huérfanos en errores/cancel
        var httpCode = 0
        var netErr: Error?
        let task = URLSession.shared.downloadTask(with: req) { u, resp, err in
            httpCode = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if let err { netErr = err }
            else if let u {
                let copy = dest.deletingLastPathComponent().appendingPathComponent(".part-" + UUID().uuidString + ".tmp")
                do {
                    try FileManager.default.moveItem(at: u, to: copy)
                    tmpURL = copy
                } catch { netErr = error }
            }
            sem.signal()
        }
        task.resume()
        let dlDeadline = Date().addingTimeInterval(600)
        while sem.wait(timeout: .now() + 0.25) == .timedOut {
            if shouldCancel?() == true {
                task.cancel()
                throw NSError(domain: "mus", code: -1, userInfo: [NSLocalizedDescriptionKey: "cancelled"])
            }
            if Date() > dlDeadline {
                task.cancel()
                throw NSError(domain: "mus", code: -2, userInfo: [NSLocalizedDescriptionKey: "timeout de descarga (\(stream.sourceName))"])
            }
        }
        if let netErr { throw netErr }
        guard (200..<300).contains(httpCode), let tmp = tmpURL else {
            throw NSError(domain: "mus", code: httpCode, userInfo: [NSLocalizedDescriptionKey: "HTTP \(httpCode) (\(stream.sourceName))"])
        }
        // Validación de contenido FAIL-CLOSED: una página HTML/challenge guardada como .m4a envenena la caché para siempre.
        let headData: Data? = {
            guard let fh = try? FileHandle(forReadingFrom: tmp) else { return nil }
            defer { try? fh.close() }
            return try? fh.read(upToCount: 32)
        }()
        guard let head = headData, head.count >= 4 else {
            throw NSError(domain: "mus", code: -3, userInfo: [NSLocalizedDescriptionKey: "contenido no es audio (\(stream.sourceName))"])
        }
        let b = [UInt8](head)
        var isAudioHead = false
        if b.count >= 8 {
            for i in 0...(b.count - 4) where b[i] == 0x66 && b[i + 1] == 0x74 && b[i + 2] == 0x79 && b[i + 3] == 0x70 { isAudioHead = true; break }
        }
        if b[0] == 0x49, b[1] == 0x44, b[2] == 0x33 { isAudioHead = true }
        if b[0] == 0x66, b[1] == 0x4C, b[2] == 0x61, b[3] == 0x43 { isAudioHead = true }
        if b[0] == 0x52, b[1] == 0x49, b[2] == 0x46, b[3] == 0x46 { isAudioHead = true }
        if b[0] == 0x46, b[1] == 0x4F, b[2] == 0x52, b[3] == 0x4D { isAudioHead = true }
        if b[0] == 0x4F, b[1] == 0x67, b[2] == 0x67, b[3] == 0x53 { isAudioHead = true }
        if b[0] == 0x41, b[1] == 0x44, b[2] == 0x49, b[3] == 0x46 { isAudioHead = true }
        if b[0] == 0xFF, (b[1] & 0xE0) == 0xE0 { isAudioHead = true }
        guard isAudioHead else {
            throw NSError(domain: "mus", code: -3, userInfo: [NSLocalizedDescriptionKey: "contenido no es audio (\(stream.sourceName))"])
        }
        if FileManager.default.fileExists(atPath: dest.path) {
            try? FileManager.default.removeItem(at: dest)
        }
        try FileManager.default.moveItem(at: tmp, to: dest)
    }

    private func subsonicAuthItems(user: String, pass: String) -> [URLQueryItem] {
        let salt = String(UUID().uuidString.prefix(10)).lowercased()
        let digest = Insecure.MD5.hash(data: Data((pass + salt).utf8))
        let token = digest.map { String(format: "%02x", $0) }.joined()
        return [
            URLQueryItem(name: "u", value: user),
            URLQueryItem(name: "t", value: token),
            URLQueryItem(name: "s", value: salt),
            URLQueryItem(name: "v", value: "1.16.1"),
            URLQueryItem(name: "c", value: "mus"),
            URLQueryItem(name: "f", value: "json"),
        ]
    }
}

// MARK: - Inspector técnico real de audio (AVURLAsset / CoreMedia)

enum AudioTechInspector {
    static func inspectLocalFile(at url: URL, source: String = "Descarga local") async -> String {
        let asset = AVURLAsset(url: url)
        var codec = url.pathExtension.uppercased()
        var container = url.pathExtension.uppercased()
        var bitrateKbps = 0
        var sampleRateHz = 0
        var channels = 0
        var bitDepth = 0
        var isLossless = false

        if let tracks = try? await asset.loadTracks(withMediaType: .audio), let track = tracks.first {
            if let rate = try? await track.load(.estimatedDataRate), rate > 0 {
                bitrateKbps = Int((rate / 1000.0).rounded())
            }
            if let descs = try? await track.load(.formatDescriptions), let desc = descs.first {
                let sub = CMFormatDescriptionGetMediaSubType(desc)
                switch sub {
                case kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2:
                    codec = "AAC"
                case kAudioFormatAppleLossless:
                    codec = "ALAC"; isLossless = true
                case kAudioFormatFLAC:
                    codec = "FLAC"; isLossless = true
                case kAudioFormatMPEGLayer3:
                    codec = "MP3"
                case kAudioFormatOpus:
                    codec = "Opus"
                case kAudioFormatLinearPCM:
                    codec = "PCM"; isLossless = true
                default:
                    break
                }
                if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee {
                    sampleRateHz = Int(asbd.mSampleRate.rounded())
                    channels = Int(asbd.mChannelsPerFrame)
                    bitDepth = Int(asbd.mBitsPerChannel)
                }
            }
        }
        if container == "M4A" && isLossless { container = "M4A (ALAC)" }
        return encode(
            source: source,
            codec: codec.isEmpty ? "Desconocido" : codec,
            container: container,
            bitrateKbps: bitrateKbps,
            sampleRateHz: sampleRateHz,
            bitDepth: bitDepth,
            channels: channels,
            isLossless: isLossless
        )
    }

    static func encode(
        source: String,
        codec: String,
        container: String = "",
        bitrateKbps: Int = 0,
        sampleRateHz: Int = 0,
        bitDepth: Int = 0,
        channels: Int = 2,
        isLossless: Bool = false
    ) -> String {
        let dict: [String: Any] = [
            "source": source,
            "codec": codec,
            "container": container,
            "bitrateKbps": bitrateKbps,
            "sampleRateHz": sampleRateHz,
            "bitDepth": bitDepth,
            "channels": channels,
            "lossless": isLossless,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let str = String(data: data, encoding: .utf8) else { return "{}" }
        return str
    }
}
