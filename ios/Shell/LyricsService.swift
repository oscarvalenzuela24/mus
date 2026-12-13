import Foundation
import Compression

enum LyricSyncLevel: String, Codable, Comparable {
    case plain
    case line
    case word
    case syllable

    private var rank: Int {
        switch self {
        case .plain: return 0
        case .line: return 1
        case .word: return 2
        case .syllable: return 3
        }
    }

    static func < (lhs: LyricSyncLevel, rhs: LyricSyncLevel) -> Bool {
        lhs.rank < rhs.rank
    }
}

struct LyricWord: Codable {
    let text: String
    let startMs: Int
    let endMs: Int
    let isBg: Bool?
}

struct LyricLine: Codable {
    let startMs: Int
    let endMs: Int
    let text: String
    let words: [LyricWord]?
    let translation: String?
}

struct SyncedLyrics: Codable {
    let syncLevel: LyricSyncLevel
    let source: String
    let lines: [LyricLine]
}

final class LyricsService {
    static var debugLog: ((String) -> Void)?

    private static let lyricsPlusMirrors = [
        "https://lyricsplus.binimum.org",
        "https://lyricsplus.atomix.one",
        "https://lyricsplus.prjktla.workers.dev",
        "https://lyricsplus-seven.vercel.app",
    ]

    private static let krcXorKey: [UInt8] = [
        64, 71, 97, 119, 94, 50, 116, 71,
        81, 54, 49, 45, 206, 210, 110, 105,
    ]

    private static let userAgent = "mus/1.0 (iOS)"

    /// Busca letras multi-proveedor y devuelve el JSON unificado en main thread (`"{}"` si no hubo coincidencia).
    func fetch(
        id: Int,
        title: String,
        artist: String,
        album: String = "",
        durationMs: Double = 0,
        forceRefresh: Bool = false,
        completion: @escaping (Int, String) -> Void
    ) {
        let cleanTitle = Self.stripTrackNoise(title)
        let primaryArtist = Self.primaryArtist(artist)
        let cacheURL = Self.cacheFileURL(artist: primaryArtist, title: cleanTitle, durationMs: Int(durationMs))

        Task.detached(priority: .userInitiated) {
            let startedAt = Date()
            var cachedBest: SyncedLyrics? = nil
            var effCacheURL = cacheURL
            var cachedL = Self.cachedLyrics(at: cacheURL)
            if cachedL == nil, durationMs > 0, let altURL = Self.cacheFileURL(artist: primaryArtist, title: cleanTitle, durationMs: 0), let altL = Self.cachedLyrics(at: altURL) {
                cachedL = altL
                effCacheURL = altURL
            }
            if let cachedL {
                if !forceRefresh, cachedL.syncLevel >= .word, let txt = Self.readCache(at: effCacheURL) {
                    await MainActor.run { completion(id, txt) }
                    return
                }
                cachedBest = cachedL /* respaldo: nunca bajar de nivel al reescribir (§66) */
            }

            let durSec = durationMs > 0 ? Int((durationMs / 1000.0).rounded()) : 0
            var best: SyncedLyrics? = cachedBest

            func consider(_ candidate: SyncedLyrics?) {
                guard let c = candidate, !c.lines.isEmpty else { return }
                if let cur = best {
                    if c.syncLevel > cur.syncLevel { best = c }
                } else {
                    best = c
                }
            }

            // 1. LyricsPlus (Apple Music / Musixmatch / Spotify con tiempos por palabra/sílaba)
            if let lp = await Self.fetchLyricsPlus(title: cleanTitle, artist: primaryArtist, album: album, durationSec: durSec, deadline: startedAt.addingTimeInterval(20)) {
                consider(lp)
                if lp.syncLevel >= .word {
                    if let cb = cachedBest, cb.syncLevel > lp.syncLevel, let txt = Self.readCache(at: effCacheURL) {
                        await MainActor.run { completion(id, txt) }
                    } else {
                        Self.debugLog?("lyr ok \(lp.source) level=\(lp.syncLevel.rawValue)")
                        let json = Self.encodeAndCache(lp, to: cacheURL)
                        await MainActor.run { completion(id, json) }
                    }
                    return
                }
            }

            // 2. KuGou KRC (palabra por palabra) con respaldo LRC
            if Date().timeIntervalSince(startedAt) <= 20, let kg = await Self.fetchKuGou(title: cleanTitle, artist: primaryArtist, durationMs: Int(durationMs)) {
                consider(kg)
                if kg.syncLevel >= .word {
                    if let cb = cachedBest, cb.syncLevel > kg.syncLevel, let txt = Self.readCache(at: effCacheURL) {
                        await MainActor.run { completion(id, txt) }
                    } else {
                        Self.debugLog?("lyr ok \(kg.source) level=\(kg.syncLevel.rawValue)")
                        let json = Self.encodeAndCache(kg, to: cacheURL)
                        await MainActor.run { completion(id, json) }
                    }
                    return
                }
            }

            // 3. LRCLIB (catálogo amplio por línea + texto plano)
            if (best == nil || best!.syncLevel < .word), Date().timeIntervalSince(startedAt) <= 20 {
                if let lrc = await Self.fetchLRCLIB(title: cleanTitle, artist: primaryArtist, album: album, durationSec: durSec) {
                    consider(lrc)
                }
            }

            if let finalLyrics = best {
                if let cb = cachedBest, cb.syncLevel > finalLyrics.syncLevel, let txt = Self.readCache(at: effCacheURL) {
                    await MainActor.run { completion(id, txt) }
                } else {
                    Self.debugLog?("lyr ok \(finalLyrics.source) level=\(finalLyrics.syncLevel.rawValue)")
                    let json = Self.encodeAndCache(finalLyrics, to: cacheURL)
                    await MainActor.run { completion(id, json) }
                }
            } else {
                Self.debugLog?("lyr miss \(primaryArtist) - \(cleanTitle)")
                await MainActor.run { completion(id, "{}") }
            }
        }
    }

    // MARK: - Caché en disco

    private static func cacheFileURL(artist: String, title: String, durationMs: Int = 0) -> URL? {
        let raw = "lyr-\(artist) - \(title)" + (durationMs > 0 ? "-d\(Int((Double(durationMs) / 1000.0).rounded()))" : "")
        let bad = CharacterSet(charactersIn: "/\\:?*\"<>|")
        let cleaned = String(raw.unicodeScalars.map { bad.contains($0) ? "-" : Character($0) })
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        var base = String(cleaned.prefix(110))
        while base.utf8.count > 160 { base.removeLast() }
        let fname = base + ".json"
        guard let safe = MusSchemeHandler.safeName(fname) else { return nil }
        return MusSchemeHandler.musDir.appendingPathComponent(safe)
    }

    private static func cachedLyrics(at url: URL?) -> SyncedLyrics? {
        guard let url, let data = try? Data(contentsOf: url), !data.isEmpty,
              let decoded = try? JSONDecoder().decode(SyncedLyrics.self, from: data),
              !decoded.lines.isEmpty else { return nil }
        return decoded
    }

    private static func readCache(at url: URL?) -> String? {
        guard let url, let data = try? Data(contentsOf: url), !data.isEmpty,
              let decoded = try? JSONDecoder().decode(SyncedLyrics.self, from: data),
              !decoded.lines.isEmpty,
              let text = String(data: data, encoding: .utf8) else { return nil }
        return text
    }

    private static func pruneLyricsCache(except keep: URL) {
        guard let dir = keep.deletingLastPathComponent(), let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return }
        let lyr = names.filter { $0.hasPrefix("lyr-") && $0.hasSuffix(".json") }
        guard lyr.count > 300 else { return }
        let withDates: [(String, Date)] = lyr.map { n in
            let u = dir.appendingPathComponent(n)
            let mt = (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return (n, mt)
        }
        var total = 0
        for (n, _) in withDates { if let sz = try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(n).path)[.size] as? NSNumber { total += sz.intValue } }
        guard total > 30_000_000 else { return }
        let sorted = withDates.sorted { $0.1 < $1.1 }
        var remaining = lyr.count
        var bytes = total
        for (n, _) in sorted {
            if remaining <= 240 && bytes <= 24_000_000 { break }
            let u = dir.appendingPathComponent(n)
            if u == keep { continue }
            if let sz = try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? NSNumber { bytes -= sz.intValue }
            try? FileManager.default.removeItem(at: u)
            remaining -= 1
        }
    }

    private static func pruneLyricsCache(except keep: URL) {
        guard let dir = keep.deletingLastPathComponent(), let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return }
        let lyr = names.filter { $0.hasPrefix("lyr-") && $0.hasSuffix(".json") }
        guard lyr.count > 300 else { return }
        let withDates: [(String, Date)] = lyr.map { n in
            let u = dir.appendingPathComponent(n)
            let mt = (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return (n, mt)
        }
        var total = 0
        for (n, _) in withDates { if let sz = try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(n).path)[.size] as? NSNumber { total += sz.intValue } }
        guard total > 30_000_000 else { return }
        let sorted = withDates.sorted { $0.1 < $1.1 }
        var remaining = lyr.count
        var bytes = total
        for (n, _) in sorted {
            if remaining <= 240 && bytes <= 24_000_000 { break }
            let u = dir.appendingPathComponent(n)
            if u == keep { continue }
            if let sz = try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? NSNumber { bytes -= sz.intValue }
            try? FileManager.default.removeItem(at: u)
            remaining -= 1
        }
    }

    private static func pruneLyricsCache(except keep: URL) {
        guard let dir = keep.deletingLastPathComponent(), let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return }
        let lyr = names.filter { $0.hasPrefix("lyr-") && $0.hasSuffix(".json") }
        guard lyr.count > 300 else { return }
        let withDates: [(String, Date)] = lyr.map { n in
            let u = dir.appendingPathComponent(n)
            let mt = (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return (n, mt)
        }
        var total = 0
        for (n, _) in withDates { if let sz = try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(n).path)[.size] as? NSNumber { total += sz.intValue } }
        guard total > 30_000_000 else { return }
        let sorted = withDates.sorted { $0.1 < $1.1 }
        var remaining = lyr.count
        var bytes = total
        for (n, _) in sorted {
            if remaining <= 240 && bytes <= 24_000_000 { break }
            let u = dir.appendingPathComponent(n)
            if u == keep { continue }
            if let sz = try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? NSNumber { bytes -= sz.intValue }
            try? FileManager.default.removeItem(at: u)
            remaining -= 1
        }
    }

    private static func pruneLyricsCache(except keep: URL) {
        guard let dir = keep.deletingLastPathComponent(), let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return }
        let lyr = names.filter { $0.hasPrefix("lyr-") && $0.hasSuffix(".json") }
        guard lyr.count > 300 else { return }
        let withDates: [(String, Date)] = lyr.map { n in
            let u = dir.appendingPathComponent(n)
            let mt = (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return (n, mt)
        }
        var total = 0
        for (n, _) in withDates { if let sz = try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(n).path)[.size] as? NSNumber { total += sz.intValue } }
        guard total > 30_000_000 else { return }
        let sorted = withDates.sorted { $0.1 < $1.1 }
        var remaining = lyr.count
        var bytes = total
        for (n, _) in sorted {
            if remaining <= 240 && bytes <= 24_000_000 { break }
            let u = dir.appendingPathComponent(n)
            if u == keep { continue }
            if let sz = try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? NSNumber { bytes -= sz.intValue }
            try? FileManager.default.removeItem(at: u)
            remaining -= 1
        }
    }

    private static func pruneLyricsCache(except keep: URL) {
        guard let dir = keep.deletingLastPathComponent(), let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return }
        let lyr = names.filter { $0.hasPrefix("lyr-") && $0.hasSuffix(".json") }
        guard lyr.count > 300 else { return }
        let withDates: [(String, Date)] = lyr.map { n in
            let u = dir.appendingPathComponent(n)
            let mt = (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return (n, mt)
        }
        var total = 0
        for (n, _) in withDates { if let sz = try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(n).path)[.size] as? NSNumber { total += sz.intValue } }
        guard total > 30_000_000 else { return }
        let sorted = withDates.sorted { $0.1 < $1.1 }
        var remaining = lyr.count
        var bytes = total
        for (n, _) in sorted {
            if remaining <= 240 && bytes <= 24_000_000 { break }
            let u = dir.appendingPathComponent(n)
            if u == keep { continue }
            if let sz = try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? NSNumber { bytes -= sz.intValue }
            try? FileManager.default.removeItem(at: u)
            remaining -= 1
        }
    }

    private static func encodeAndCache(_ lyrics: SyncedLyrics, to url: URL?) -> String {
        if let existing = cachedLyrics(at: url), existing.syncLevel > lyrics.syncLevel, let txt = readCache(at: url) { return txt }
        guard let data = try? JSONEncoder().encode(lyrics),
              let json = String(data: data, encoding: .utf8) else { return "{}" }
        if let url {
            try? data.write(to: url, options: .atomic)
            Self.pruneLyricsCache(except: url)
        }
        return json
    }

    // MARK: - Proveedor 1: LyricsPlus (multi-mirror)

    private static func fetchLyricsPlus(title: String, artist: String, album: String, durationSec: Int, deadline: Date = .distantFuture) async -> SyncedLyrics? {
        var bestPlus: SyncedLyrics?
        for base in lyricsPlusMirrors {
            if Date() > deadline { break }
            guard var comps = URLComponents(string: base + "/v2/lyrics/get") else { continue }
            var items = [
                URLQueryItem(name: "title", value: title),
                URLQueryItem(name: "artist", value: artist),
                URLQueryItem(name: "source", value: "apple,lyricsplus,musixmatch-word,musixmatch,spotify"),
            ]
            if !album.isEmpty { items.append(URLQueryItem(name: "album", value: album)) }
            if durationSec > 0 { items.append(URLQueryItem(name: "duration", value: String(durationSec))) }
            comps.queryItems = items
            guard let url = comps.url else { continue }

            var req = URLRequest(url: url, timeoutInterval: 3.5)
            req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  let code = (resp as? HTTPURLResponse)?.statusCode, code == 200,
                  let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let rawLines = root["lyrics"] as? [[String: Any]], !rawLines.isEmpty else { continue }

            let metaSource = ((root["metadata"] as? [String: Any])?["source"] as? String) ?? "lyricsplus"
            let rawType = (root["type"] as? String ?? "").lowercased()
            var hasWords = false
        var syllableLines = 0, wordLines = 0
            var isSyllable = rawType.contains("syllable")
            var lines: [LyricLine] = []

            for (idx, item) in rawLines.enumerated() {
                let startMs = intMs(item["time"]) ?? intMs(item["startTime"]) ?? 0
                let durMs = intMs(item["duration"]) ?? 0
                let nextStart = (idx + 1 < rawLines.count)
                    ? (intMs(rawLines[idx + 1]["time"]) ?? intMs(rawLines[idx + 1]["startTime"]) ?? (startMs + 4000))
                    : (startMs + max(durMs, 4000))
                let endMs = durMs > 0 ? (startMs + durMs) : max(startMs + 500, nextStart)
                let text = (item["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

                var words: [LyricWord]? = nil
                var lineSyl = false
                if let syls = item["syllabus"] as? [[String: Any]], !syls.isEmpty {
                    var parsedWords: [LyricWord] = []
                    for (si, s) in syls.enumerated() {
                        let wText = s["text"] as? String ?? ""
                        if wText.isEmpty { continue }
                        let wStart = intMs(s["time"]) ?? intMs(s["startTime"]) ?? startMs
                        let wDur = intMs(s["duration"]) ?? 0
                        let nextWStart = (si + 1 < syls.count)
                            ? (intMs(syls[si + 1]["time"]) ?? intMs(syls[si + 1]["startTime"]) ?? endMs)
                            : endMs
                        let wEnd = wDur > 0 ? (wStart + wDur) : max(wStart + 120, nextWStart)
                        let bg = s["isBackground"] as? Bool
                        if !wText.hasSuffix(" ") && si + 1 < syls.count { lineSyl = true }
                        parsedWords.append(LyricWord(text: wText, startMs: wStart, endMs: wEnd, isBg: bg == true ? true : nil))
                    }
                    if !parsedWords.isEmpty {
                        hasWords = true
                        if lineSyl { syllableLines += 1 } else { wordLines += 1 }
                        if !lineSyl {
                            // Nivel palabra: espacios entre spans para que el renderer no pegue palabras.
                            for wi2 in parsedWords.indices where wi2 + 1 < parsedWords.count && !parsedWords[wi2].text.hasSuffix(" ") {
                                let w0 = parsedWords[wi2]
                                parsedWords[wi2] = LyricWord(text: w0.text + " ", startMs: w0.startMs, endMs: w0.endMs, isBg: w0.isBg)
                            }
                        }
                        words = parsedWords
                    }
                }

                let effText = text.isEmpty ? (words?.map(\.text).joined() ?? "") : text
                if effText.isEmpty { continue }
                let trans = (item["translation"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                lines.append(LyricLine(
                    startMs: startMs,
                    endMs: endMs,
                    text: effText,
                    words: words,
                    translation: (trans?.isEmpty == false) ? trans : nil
                ))
            }

            if !lines.isEmpty {
                let level: LyricSyncLevel = hasWords ? ((syllableLines > wordLines) ? .syllable : .word) : .line
                let candPlus = SyncedLyrics(syncLevel: level, source: "lyricsplus:\(metaSource)", lines: lines)
                if level >= .word { return candPlus }
                if bestPlus == nil || level > bestPlus!.syncLevel { bestPlus = candPlus }
            }
        }
        return bestPlus
    }

    // MARK: - Proveedor 2: KuGou (KRC palabra por palabra + respaldo LRC)

    private static func fetchKuGou(title: String, artist: String, durationMs: Int) async -> SyncedLyrics? {
        guard var sComps = URLComponents(string: "https://krcs.kugou.com/search") else { return nil }
        var sItems = [
            URLQueryItem(name: "ver", value: "1"),
            URLQueryItem(name: "man", value: "yes"),
            URLQueryItem(name: "client", value: "mobi"),
            URLQueryItem(name: "keyword", value: "\(artist) - \(title)"),
        ]
        if durationMs > 0 { sItems.append(URLQueryItem(name: "duration", value: String(durationMs))) }
        sComps.queryItems = sItems
        guard let sURL = sComps.url else { return nil }

        var sReq = URLRequest(url: sURL, timeoutInterval: 5.5)
        sReq.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        guard let (sData, sResp) = try? await URLSession.shared.data(for: sReq),
              (sResp as? HTTPURLResponse)?.statusCode == 200,
              let root = (try? JSONSerialization.jsonObject(with: sData)) as? [String: Any],
              let candidates = root["candidates"] as? [[String: Any]], !candidates.isEmpty else { return nil }

        let chosen = candidates.first { cand in
            guard durationMs > 0 else { return true }
            guard let cd = intMs(cand["duration"]), cd > 0 else { return false }
            return abs(cd - durationMs) <= 15_000
        }
        guard let chosen else { return nil }

        guard let cid = chosen["id"] as? String ?? (chosen["id"] as? NSNumber)?.stringValue,
              let key = chosen["accesskey"] as? String, !cid.isEmpty, !key.isEmpty else { return nil }

        // Intento A: formato KRC (sincronización por palabra/sílaba)
        if let krcText = await downloadKuGou(id: cid, accesskey: key, fmt: "krc"),
           let parsed = parseKRC(krcText) {
            return parsed
        }
        // Intento B: formato LRC clásico
        if let lrcText = await downloadKuGou(id: cid, accesskey: key, fmt: "lrc"),
           let parsed = parseLRC(lrcText, source: "kugou:lrc") {
            return parsed
        }
        return nil
    }

    private static func downloadKuGou(id: String, accesskey: String, fmt: String) async -> String? {
        guard var comps = URLComponents(string: "https://lyrics.kugou.com/download") else { return nil }
        comps.queryItems = [
            URLQueryItem(name: "ver", value: "1"),
            URLQueryItem(name: "client", value: "pc"),
            URLQueryItem(name: "id", value: id),
            URLQueryItem(name: "accesskey", value: accesskey),
            URLQueryItem(name: "fmt", value: fmt),
            URLQueryItem(name: "charset", value: "utf8"),
        ]
        guard let url = comps.url else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 5.5)
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let b64 = root["content"] as? String,
              let raw = Data(base64Encoded: b64) else { return nil }

        if fmt == "lrc" {
            return String(data: raw, encoding: .utf8)
        }
        // KRC: cabecera "krc1" (4 bytes) + XOR 16 bytes + zlib
        guard raw.count > 6,
              raw[0] == 0x6B, raw[1] == 0x72, raw[2] == 0x63, raw[3] == 0x31 else { return nil }
        var xored = Data(count: raw.count - 4)
        for i in 0..<(raw.count - 4) {
            xored[i] = raw[i + 4] ^ krcXorKey[i % krcXorKey.count]
        }
        guard let inflated = inflateZlib(xored) else { return nil }
        return String(data: inflated, encoding: .utf8)
    }

    private static func inflateZlib(_ data: Data) -> Data? {
        guard data.count > 2 else { return nil }
        let hasZlibHeader = (data[data.startIndex] & 0x0F) == 0x08
        let payload = hasZlibHeader ? data.dropFirst(2) : data
        var cap = max(payload.count * 6, 32 * 1024)
        for _ in 0..<4 {
            var out = Data(count: cap)
            let decoded = out.withUnsafeMutableBytes { dstPtr in
                payload.withUnsafeBytes { srcPtr in
                    guard let dst = dstPtr.bindMemory(to: UInt8.self).baseAddress,
                          let src = srcPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                    return compression_decode_buffer(dst, cap, src, payload.count, nil, COMPRESSION_ZLIB)
                }
            }
            if decoded > 0 && decoded < cap {
                out.count = decoded
                return out
            }
            cap *= 2
        }
        return nil
    }

    private static func parseKRC(_ text: String) -> SyncedLyrics? {
        guard let lineRe = try? NSRegularExpression(pattern: #"^\[(\d+),(\d+)\](.+)$"#),
              let wordRe = try? NSRegularExpression(pattern: #"<(\d+),(\d+),\d+>([^<]+)"#) else { return nil }

        var lines: [LyricLine] = []
        for rawLine in text.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            let ns = trimmed as NSString
            guard let lm = lineRe.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)),
                  let lineStart = Int(ns.substring(with: lm.range(at: 1))),
                  let lineDur = Int(ns.substring(with: lm.range(at: 2))) else { continue }
            let body = ns.substring(with: lm.range(at: 3))
            let bodyNS = body as NSString
            let matches = wordRe.matches(in: body, range: NSRange(location: 0, length: bodyNS.length))
            var words: [LyricWord] = []
            for wm in matches {
                guard let off = Int(bodyNS.substring(with: wm.range(at: 1))),
                      let dur = Int(bodyNS.substring(with: wm.range(at: 2))) else { continue }
                let wText = bodyNS.substring(with: wm.range(at: 3))
                if wText.isEmpty { continue }
                let wStart = lineStart + off
                words.append(LyricWord(text: wText, startMs: wStart, endMs: wStart + max(dur, 80), isBg: nil))
            }
            let fullText = words.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
            if fullText.isEmpty { continue }
            lines.append(LyricLine(
                startMs: lineStart,
                endMs: lineStart + max(lineDur, 500),
                text: fullText,
                words: words.isEmpty ? nil : words,
                translation: nil
            ))
        }
        guard !lines.isEmpty else { return nil }
        let anyWords = lines.contains { $0.words != nil && !($0.words!.isEmpty) }
        return SyncedLyrics(syncLevel: anyWords ? .word : .line, source: "kugou:krc", lines: lines)
    }

    // MARK: - Proveedor 3: LRCLIB

    private static func fetchLRCLIB(title: String, artist: String, album: String, durationSec: Int) async -> SyncedLyrics? {
        if var comps = URLComponents(string: "https://lrclib.net/api/get") {
            var items = [
                URLQueryItem(name: "track_name", value: title),
                URLQueryItem(name: "artist_name", value: artist),
            ]
            if !album.isEmpty { items.append(URLQueryItem(name: "album_name", value: album)) }
            if durationSec > 0 { items.append(URLQueryItem(name: "duration", value: String(durationSec))) }
            comps.queryItems = items
            if let url = comps.url, let rec = await fetchJSONDict(url),
               let parsed = parseLRCLIBRecord(rec), parsed.syncLevel >= .line {
                return parsed
            }
        }

        guard var sComps = URLComponents(string: "https://lrclib.net/api/search") else { return nil }
        sComps.queryItems = [
            URLQueryItem(name: "track_name", value: title),
            URLQueryItem(name: "artist_name", value: artist),
        ]
        guard let sURL = sComps.url else { return nil }
        var req = URLRequest(url: sURL, timeoutInterval: 6)
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]], !list.isEmpty else { return nil }

        let sorted = list.sorted { a, b in
            let aSync = (a["syncedLyrics"] as? String)?.isEmpty == false ? 0 : 1
            let bSync = (b["syncedLyrics"] as? String)?.isEmpty == false ? 0 : 1
            if aSync != bSync { return aSync < bSync }
            if durationSec > 0 {
                let da = abs((a["duration"] as? Double ?? 0) - Double(durationSec))
                let db = abs((b["duration"] as? Double ?? 0) - Double(durationSec))
                return da < db
            }
            return false
        }
        for rec in sorted.prefix(3) {
            if durationSec > 0, let d = rec["duration"] as? Double, d > 0, abs(d - Double(durationSec)) > 18 { continue }
            if let parsed = parseLRCLIBRecord(rec) { return parsed }
        }
        return nil
    }

    private static func fetchJSONDict(_ url: URL) async -> [String: Any]? {
        var req = URLRequest(url: url, timeoutInterval: 6)
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return dict
    }

    private static func parseLRCLIBRecord(_ rec: [String: Any]) -> SyncedLyrics? {
        if let synced = rec["syncedLyrics"] as? String, !synced.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let parsed = parseLRC(synced, source: "lrclib") {
            return parsed
        }
        if let plain = rec["plainLyrics"] as? String, !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let lines = plain.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .map { LyricLine(startMs: 0, endMs: 0, text: $0, words: nil, translation: nil) }
            if !lines.isEmpty {
                return SyncedLyrics(syncLevel: .plain, source: "lrclib:plain", lines: lines)
            }
        }
        return nil
    }

    // MARK: - Parser LRC y Enhanced LRC (<mm:ss.xx>)

    static func parseLRC(_ text: String, source: String) -> SyncedLyrics? {
        guard let tagRe = try? NSRegularExpression(pattern: #"\[(\d{1,2}):(\d{2})(?:[.:](\d{1,3}))?\]"#),
              let elrcRe = try? NSRegularExpression(pattern: #"<(\d{1,2}):(\d{2})(?:[.:](\d{1,3}))?>([^<]+)"#) else { return nil }

        var rawEntries: [(startMs: Int, body: String)] = []
        for rawLine in text.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            let ns = trimmed as NSString
            let tags = tagRe.matches(in: trimmed, range: NSRange(location: 0, length: ns.length))
            guard !tags.isEmpty else { continue }
            let lastTagEnd = tags.last!.range.location + tags.last!.range.length
            let body = ns.substring(from: lastTagEnd).trimmingCharacters(in: .whitespaces)
            if body.isEmpty { continue }
            for t in tags {
                let ms = parseTimeMatch(ns, t)
                rawEntries.append((ms, body))
            }
        }
        guard !rawEntries.isEmpty else { return nil }
        rawEntries.sort { $0.startMs < $1.startMs }

        var hasWordSync = false
        var lines: [LyricLine] = []
        for (i, entry) in rawEntries.enumerated() {
            let endMs = (i + 1 < rawEntries.count) ? max(entry.startMs + 400, rawEntries[i + 1].startMs) : (entry.startMs + 4500)
            let bNS = entry.body as NSString
            let wMatches = elrcRe.matches(in: entry.body, range: NSRange(location: 0, length: bNS.length))
            if !wMatches.isEmpty {
                hasWordSync = true
                var words: [LyricWord] = []
                for (wi, wm) in wMatches.enumerated() {
                    let wStart = parseTimeMatch(bNS, wm)
                    let wText = bNS.substring(with: wm.range(at: 4))
                    let wEnd = (wi + 1 < wMatches.count) ? max(wStart + 100, parseTimeMatch(bNS, wMatches[wi + 1])) : endMs
                    words.append(LyricWord(text: wText, startMs: wStart, endMs: wEnd, isBg: nil))
                }
                let plainText = words.map(\.text).joined().trimmingCharacters(in: .whitespaces)
                lines.append(LyricLine(startMs: entry.startMs, endMs: endMs, text: plainText, words: words, translation: nil))
            } else {
                lines.append(LyricLine(startMs: entry.startMs, endMs: endMs, text: entry.body, words: nil, translation: nil))
            }
        }
        return SyncedLyrics(syncLevel: hasWordSync ? .word : .line, source: source, lines: lines)
    }

    private static func parseTimeMatch(_ ns: NSString, _ match: NSTextCheckingResult) -> Int {
        let min = Int(ns.substring(with: match.range(at: 1))) ?? 0
        let sec = Int(ns.substring(with: match.range(at: 2))) ?? 0
        var frac = 0
        if match.range(at: 3).location != NSNotFound {
            let fStr = ns.substring(with: match.range(at: 3))
            if fStr.count == 1 { frac = (Int(fStr) ?? 0) * 100 }
            else if fStr.count == 2 { frac = (Int(fStr) ?? 0) * 10 }
            else { frac = Int(fStr.prefix(3)) ?? 0 }
        }
        return (min * 60 + sec) * 1000 + frac
    }

    // MARK: - Helpers

    private static func intMs(_ v: Any?) -> Int? {
        if let i = v as? Int { return i }
        if let d = v as? Double { return Int(d.rounded()) }
        if let s = v as? String, let d = Double(s) { return Int(d.rounded()) }
        return nil
    }

    private static func primaryArtist(_ artist: String) -> String {
        let split = artist.components(separatedBy: CharacterSet(charactersIn: ",;&"))
        return (split.first ?? artist).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stripTrackNoise(_ title: String) -> String {
        let patterns = [
            #"\s*[\(\[][^)\]]*(feat|ft\.|remaster|version|edit|deluxe|radio)[^)\]]*[\)\]]"#,
            #"\s+-\s+.*(remaster|version|edit|mono|stereo|deluxe).*$"#,
        ]
        var out = title
        for p in patterns {
            out = out.replacingOccurrences(of: p, with: "", options: [.regularExpression, .caseInsensitive])
        }
        let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? title : trimmed
    }
}
