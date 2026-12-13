import Foundation
import AVFoundation
import Accelerate

enum OfflineDJMode: String, Codable, CaseIterable {
    case flow = "flow"
    case party = "party"
    case chill = "chill"
    case all = "all"

    var label: String {
        switch self {
        case .flow: return "Flow"
        case .party: return "Fiesta"
        case .chill: return "Chill"
        case .all: return "Todo"
        }
    }
}

struct DJTrackProfile: Codable {
    let fileName: String
    let fileSize: Int64
    let mtime: Double
    let durationSec: Double
    let rmsDb: Double
    let energy: Double      // 0.0 ... 1.0
    let introSec: Double    // inicio real de música (recorte de silencio inicial)
    let outroSec: Double    // punto donde cae la energía al final
    let gain: Float         // 0.50 ... 1.0 (nivelación ReplayGain sin clipping)
}

final class OfflineDJ {
    static let shared = OfflineDJ()
    static var debugLog: ((String) -> Void)?

    private let lock = NSLock()
    private let cacheURL = MusSchemeHandler.musDir.appendingPathComponent("dj-profiles-v1.json")
    private var profiles: [String: DJTrackProfile] = [:]
    private var failedKeys: Set<String> = []
    private var analysisEpoch = 0
    private var analyzingFiles: Set<String> = []
    private var analysisEpoch = 0
    private var analyzingFiles: Set<String> = []
    private var analysisEpoch = 0
    private var analyzingFiles: Set<String> = []
    private var analysisEpoch = 0
    private var analyzingFiles: Set<String> = []
    private var analysisEpoch = 0
    private var analyzingFiles: Set<String> = []
    private var saveGen = 0
    private var lastWrittenGen = 0
    private let saveQueue = DispatchQueue(label: "mus.offline.dj.save", qos: .utility)
    private let workQueue = DispatchQueue(label: "mus.offline.dj", qos: .utility)
    private let restQueue = DispatchQueue(label: "mus.offline.dj.rest", qos: .background)

    private static let playableExts: Set<String> = ["m4a", "mp3", "aac", "flac", "wav", "alac", "aiff"]

    private init() {
        loadCache()
    }

    // MARK: - Consultas rápidas para LocalPlayer (thread-safe, O(1))

    func profile(for fileName: String) -> DJTrackProfile? {
        lock.lock()
        defer { lock.unlock() }
        return profiles[fileName]
    }

    func gain(for fileName: String) -> Float {
        lock.lock()
        let snap = profiles
        lock.unlock()
        if let p = snap[fileName] {
            // Derivar del rmsDb guardado (§79): reclamp 0.32..1.0 sin reanalizar la biblioteca.
            let raw = pow(10.0, (-16.0 - p.rmsDb) / 20.0)
            return Float(min(1.0, max(0.32, raw)))
        }
        let gains = snap.values.map { Float(min(1.0, max(0.32, pow(10.0, (-16.0 - $0.rmsDb) / 20.0)))) }
        guard !gains.isEmpty else { return 0.85 }
        return gains.sorted()[gains.count / 2]
    }

    func cancelPendingAnalysis() {
        lock.lock()
        analysisEpoch += 1
        analyzingFiles.removeAll()
        lock.unlock()
    }

    func introStartMs(for fileName: String, mode: OfflineDJMode) -> Double {
        guard let p = profile(for: fileName), p.introSec > 0.35 else { return 0 }
        let cap: Double = (mode == .party) ? 8.0 : 4.5
        return min(p.introSec, cap) * 1000.0
    }

    /// Segundo exacto donde debe arrancar el crossfade para `fileName`.
    func crossfadeTriggerSec(for fileName: String, durationSec: Double, crossfadeSec: Double) -> Double? {
        guard crossfadeSec >= 1.5 else { return nil }
        let prof = profile(for: fileName)
        let realDur = max(durationSec, prof?.durationSec ?? 0)
        // Pistas muy cortas (interludios < 22s) terminan natural sin cruzar
        guard realDur >= 22.0 else { return nil }

        let outro = prof?.outroSec ?? (realDur - 1.2)
        let clampedOutro = min(realDur - 0.8, max(realDur * 0.68, outro))
        let eff = effectiveCrossfadeSec(computedOutro: clampedOutro, realDur: realDur, requested: crossfadeSec)
        guard clampedOutro - eff >= 10.0 else { return nil }
        return max(10.0, clampedOutro - eff)
    }

    /// Fade que cabe en esta cancion (§79): nunca mas del 25% del tema ni mas alla del outro util.
    func effectiveCrossfadeSec(computedOutro: Double, realDur: Double, requested: Double) -> Double {
        min(requested, max(1.5, min(realDur * 0.25, computedOutro - 10.0)))
    }

    // MARK: - Escaneo + construcción de set (background)

    func prepareSet(
        mode: OfflineDJMode,
        avoidFiles: [String] = [],
        keepFirst: String? = nil,
        completion: @escaping ([LocalPlayer.MirrorTrack], Int) -> Void
    ) {
        workQueue.async { [weak self] in
            guard let self else { return }
            let files = self.listPlayableDownloads()
            guard !files.isEmpty else {
                DispatchQueue.main.async { completion([], 0) }
                return
            }

            // Podar perfiles de ficheros borrados (§79)
            do {
                let alive = Set(files.map { $0.lastPathComponent })
                lock.lock()
                let beforeCount = profiles.count
                profiles = profiles.filter { alive.contains($0.key) }
                let didPrune = profiles.count != beforeCount
                lock.unlock()
                if didPrune { saveCache() }
            }
            let myEpoch = analysisEpoch
            // Podar perfiles de ficheros borrados (§79)
            do {
                let alive = Set(files.map { $0.lastPathComponent })
                lock.lock()
                let beforeCount = profiles.count
                profiles = profiles.filter { alive.contains($0.key) }
                let didPrune = profiles.count != beforeCount
                lock.unlock()
                if didPrune { saveCache() }
            }
            let myEpoch = analysisEpoch
            // Podar perfiles de ficheros borrados (§79)
            do {
                let alive = Set(files.map { $0.lastPathComponent })
                lock.lock()
                let beforeCount = profiles.count
                profiles = profiles.filter { alive.contains($0.key) }
                let didPrune = profiles.count != beforeCount
                lock.unlock()
                if didPrune { saveCache() }
            }
            let myEpoch = analysisEpoch
            // Podar perfiles de ficheros borrados (§79)
            do {
                let alive = Set(files.map { $0.lastPathComponent })
                lock.lock()
                let beforeCount = profiles.count
                profiles = profiles.filter { alive.contains($0.key) }
                let didPrune = profiles.count != beforeCount
                lock.unlock()
                if didPrune { saveCache() }
            }
            let myEpoch = analysisEpoch
            // Podar perfiles de ficheros borrados (§79)
            do {
                let alive = Set(files.map { $0.lastPathComponent })
                lock.lock()
                let beforeCount = profiles.count
                profiles = profiles.filter { alive.contains($0.key) }
                let didPrune = profiles.count != beforeCount
                lock.unlock()
                if didPrune { saveCache() }
            }
            let myEpoch = analysisEpoch
            // Analizar hasta 24 pistas sin caché antes de arrancar (~0.4s); el resto en 2º plano
            let missing = self.filesNeedingAnalysis(from: files)
            if !missing.isEmpty {
                let immediate = Array(missing.prefix(24))
                self.analyzeBatch(immediate, epoch: myEpoch)
                if missing.count > 24, !ProcessInfo.processInfo.isLowPowerModeEnabled, ProcessInfo.processInfo.thermalState < .serious {
                    let rest = Array(missing.dropFirst(24))
                    let ep = myEpoch
                    self.restQueue.async { [weak self] in
                        self?.analyzeBatch(rest, epoch: ep)
                    }
                }
            }

            let ordered = self.buildOrderedSet(files: files, mode: mode, avoidFiles: avoidFiles, keepFirst: keepFirst)
            Self.debugLog?("dj set mode=\(mode.rawValue) tracks=\(ordered.count) newlyAnalyzed=\(min(missing.count, 24))")
            DispatchQueue.main.async {
                completion(ordered, files.count)
            }
        }
    }

    // MARK: - Listado de descargas reproducibles en iOS

    private func listPlayableDownloads() -> [URL] {
        let dir = MusSchemeHandler.musDir
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        return items.filter { url in
            let name = url.lastPathComponent
            if name.contains(".part-") || name.hasPrefix("art-") || name.hasPrefix("lrc-") || name.hasPrefix("lyr-") {
                return false
            }
            let ext = url.pathExtension.lowercased()
            guard Self.playableExts.contains(ext) else { return false }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return size > 16_384
        }
    }

    private func filesNeedingAnalysis(from urls: [URL]) -> [URL] {
        lock.lock()
        let snap = profiles
        lock.unlock()
        return urls.filter { url in
            let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let sz = Int64(vals?.fileSize ?? 0)
            let mt = vals?.contentModificationDate?.timeIntervalSince1970 ?? 0
            let fkey = "\(url.lastPathComponent)|\(sz)|\(Int(mt))"
            lock.lock(); let isFailed = failedKeys.contains(fkey); lock.unlock()
            if isFailed { return false }
            lock.lock(); let isAnalyzing = analyzingFiles.contains(url.lastPathComponent); lock.unlock()
            if isAnalyzing { return false }
            lock.lock(); let isAnalyzing = analyzingFiles.contains(url.lastPathComponent); lock.unlock()
            if isAnalyzing { return false }
            lock.lock(); let isAnalyzing = analyzingFiles.contains(url.lastPathComponent); lock.unlock()
            if isAnalyzing { return false }
            lock.lock(); let isAnalyzing = analyzingFiles.contains(url.lastPathComponent); lock.unlock()
            if isAnalyzing { return false }
            lock.lock(); let isAnalyzing = analyzingFiles.contains(url.lastPathComponent); lock.unlock()
            if isAnalyzing { return false }
            guard let existing = snap[url.lastPathComponent] else { return true }
            return existing.fileSize != sz || abs(existing.mtime - mt) > 1.0
        }
    }

    // MARK: - Análisis ligero con AVAssetReader + vDSP (8 kHz mono, <2 MB RAM)

    private func analyzeBatch(_ urls: [URL], epoch: Int) {
        guard !urls.isEmpty else { return }
        lock.lock(); analyzingFiles.formUnion(urls.map { $0.lastPathComponent }); lock.unlock()
        let sem = DispatchSemaphore(value: 3)
        let group = DispatchGroup()
        var newItems: [String: DJTrackProfile] = [:]
        let itemLock = NSLock()

        for url in urls {
            group.enter()
            DispatchQueue.global(qos: .utility).async {
                sem.wait()
                defer { sem.signal(); group.leave() }
                if self.analysisEpoch != epoch { return }
                if self.analysisEpoch != epoch { return }
                if self.analysisEpoch != epoch { return }
                if self.analysisEpoch != epoch { return }
                if self.analysisEpoch != epoch { return }
                if let prof = self.analyzeSingle(url: url) {
                    itemLock.lock()
                    newItems[prof.fileName] = prof
                    itemLock.unlock()
                } else {
                    let v2 = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                    let fk2 = "\(url.lastPathComponent)|\(Int64(v2?.fileSize ?? 0))|\(Int(v2?.contentModificationDate?.timeIntervalSince1970 ?? 0))"
                    self.lock.lock(); self.failedKeys.insert(fk2); self.lock.unlock()
                }
            }
        }
        group.wait()

        if !newItems.isEmpty {
            lock.lock()
            for (k, v) in newItems { profiles[k] = v }
            lock.unlock()
            saveCache()
        }
        lock.lock(); analyzingFiles.subtract(urls.map { $0.lastPathComponent }); lock.unlock()
    }

    private func analyzeSingle(url: URL) -> DJTrackProfile? {
        let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let sz = Int64(vals?.fileSize ?? 0)
        let mt = vals?.contentModificationDate?.timeIntervalSince1970 ?? 0

        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .audio).first,
              let reader = try? AVAssetReader(asset: asset) else { return nil }

        let sampleRate: Double = 8000.0
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }

        let frameSamples = 4000 // 0.5 s por ventana
        var accum = [Float]()
        accum.reserveCapacity(frameSamples * 2)
        var scratch = [Float]()
        var frameRMS = [Float]()
        frameRMS.reserveCapacity(600)
        var totalSamples = 0

        while reader.status == .reading, let sb = output.copyNextSampleBuffer() {
            guard let bb = CMSampleBufferGetDataBuffer(sb) else { continue }
            let byteLen = CMBlockBufferGetDataLength(bb)
            let floatCount = byteLen / MemoryLayout<Float>.size
            guard floatCount > 0 else { continue }
            if scratch.count < floatCount { scratch = [Float](repeating: 0, count: floatCount) }
            let status = scratch.withUnsafeMutableBytes { rawBuf -> OSStatus in
                guard let base = rawBuf.baseAddress else { return -1 }
                return CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: floatCount * MemoryLayout<Float>.size, destination: base)
            }
            guard status == kCMBlockBufferNoErr else { continue }

            accum.append(contentsOf: scratch.prefix(floatCount))
            totalSamples += floatCount

            var offset = 0
            while accum.count - offset >= frameSamples {
                var rms: Float = 0
                accum.withUnsafeBufferPointer { ptr in
                    if let base = ptr.baseAddress {
                        vDSP_rmsqv(base.advanced(by: offset), 1, &rms, vDSP_Length(frameSamples))
                    }
                }
                frameRMS.append(rms)
                offset += frameSamples
            }
            if offset > 0 { accum.removeFirst(offset) }
        }
        reader.cancelReading()

        let durationSec = Double(totalSamples) / sampleRate
        guard durationSec > 5.0, !frameRMS.isEmpty else { return nil }

        // Sonoridad media sobre el 60% superior de ventanas (ignora silencios/intros)
        let sortedRMS = frameRMS.sorted()
        let startIdx = Int(Double(sortedRMS.count) * 0.40)
        let bodySlice = sortedRMS[startIdx...]
        let meanRMS = max(1e-6, bodySlice.reduce(0, +) / Float(max(1, bodySlice.count)))
        let rmsDb = 20.0 * log10(Double(meanRMS))

        // Empuje rítmico (variación positiva entre ventanas consecutivas)
        var posDeltaSum: Float = 0
        if frameRMS.count > 1 {
            for i in 1..<frameRMS.count {
                let d = frameRMS[i] - frameRMS[i - 1]
                if d > 0 { posDeltaSum += d }
            }
        }
        let punch = Double(posDeltaSum / Float(max(1, frameRMS.count))) / Double(meanRMS)
        let loudNorm = min(1.0, max(0.0, (rmsDb + 25.0) / 18.0))
        let punchNorm = min(1.0, max(0.0, punch * 2.6))
        let energy = min(1.0, max(0.0, loudNorm * 0.72 + punchNorm * 0.28))

        // ReplayGain ligero (objetivo -16 dBFS, nunca > 1.0 para evitar saturación)
        let diffDb = -16.0 - rmsDb
        let rawGain = pow(10.0, diffDb / 20.0)
        let gain = Float(min(1.0, max(0.52, rawGain)))

        // Detección de intro silencioso (-40 dB)
        let introThresh: Float = pow(10.0, -40.0 / 20.0)
        var introFrame = 0
        for (i, r) in frameRMS.enumerated() {
            if r >= introThresh { introFrame = i; break }
        }
        let introSec = min(min(10.0, durationSec * 0.12), max(0.0, Double(introFrame) * 0.5 - 0.25))

        // Detección de outro / caída de energía al final (-14 dB respecto a la media de la canción)
        let outroThresh = max(pow(10.0, -34.0 / 20.0), meanRMS * 0.22)
        var outroFrame = frameRMS.count - 1
        let minOutroFrame = Int(Double(frameRMS.count) * 0.50)
        var i = frameRMS.count - 1
        while i >= minOutroFrame {
            if frameRMS[i] >= outroThresh { outroFrame = i; break }
            i -= 1
        }
        let rawOutro = Double(outroFrame + 1) * 0.5
        let outroSec = min(durationSec - 0.8, max(durationSec - min(22.0, durationSec * 0.20), rawOutro))

        guard rmsDb.isFinite, energy.isFinite, introSec.isFinite, outroSec.isFinite, gain.isFinite else { return nil }

        return DJTrackProfile(
            fileName: url.lastPathComponent,
            fileSize: sz,
            mtime: mt,
            durationSec: durationSec,
            rmsDb: rmsDb,
            energy: energy,
            introSec: introSec,
            outroSec: outroSec,
            gain: gain
        )
    }
    // MARK: - Construcción de cola estilo DJ

    private func buildOrderedSet(
        files: [URL],
        mode: OfflineDJMode,
        avoidFiles: [String],
        keepFirst: String?
    ) -> [LocalPlayer.MirrorTrack] {
        lock.lock()
        let snap = profiles
        lock.unlock()

        struct Candidate {
            let track: LocalPlayer.MirrorTrack
            let energy: Double
            let artistKey: String
            let jitter: Double
            let durationSec: Double
        }

        let avoidSet = Set(avoidFiles)
        var pool: [Candidate] = files.map { url in
            let fn = url.lastPathComponent
            let tr = buildMirrorTrack(for: fn, profile: snap[fn])
            let en = snap[fn]?.energy ?? 0.5
            let aKey = tr.a.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            return Candidate(track: tr, energy: en, artistKey: aKey, jitter: Double.random(in: -0.14...0.14), durationSec: snap[fn]?.durationSec ?? 0)
        }

        // Si tenemos suficientes pistas, dejar al final las recién escuchadas
        let fresh = pool.filter { !avoidSet.contains($0.track.f) }
        if !fresh.isEmpty { pool = fresh }

        guard !pool.isEmpty else { return [] }

        var result: [Candidate] = []
        if let keep = keepFirst, let idx = pool.firstIndex(where: { $0.track.f == keep }) {
            result.append(pool.remove(at: idx))
        }

        func pickNext(target: Double, recentCount: Int) -> Candidate? {
            guard !pool.isEmpty else { return nil }
            let recentArts = Set(result.suffix(recentCount).map(\.artistKey))
            var bestIdx = 0
            var bestScore = Double.greatestFiniteMagnitude
            for (i, c) in pool.enumerated() {
                var sc = abs(c.energy - target) + abs(c.jitter) * 0.4
                if recentArts.contains(c.artistKey) { sc += 0.65 }
                if let last = result.last, last.durationSec < 30, c.durationSec < 30 { sc += 0.3 }
                if sc < bestScore { bestScore = sc; bestIdx = i }
            }
            return pool.remove(at: bestIdx)
        }

        switch mode {
        case .all:
            while let pick = pickNext(target: result.last?.energy ?? 0.55, recentCount: 2) {
                result.append(pick)
            }

        case .party:
            // Rampa de energia: sube a pico al 65% y baja suave (§79, antes empezaba en el pico y caia)
            var stepP = 0
            while !pool.isEmpty {
                stepP += 1
                let totalSteps = max(1, result.count + pool.count)
                let frac = Double(stepP) / Double(totalSteps + 1)
                let target = frac < 0.65 ? 0.55 + 0.35 * (frac / 0.65) : 0.9 - 0.3 * ((frac - 0.65) / 0.35)
                guard let pick = pickNext(target: target, recentCount: 3) else { break }
                result.append(pick)
            }

        case .chill:
            // Banda baja con subida muy suave (§79, antes terminaba en lo mas fuerte)
            var stepC = 0
            while !pool.isEmpty {
                stepC += 1
                let totalSteps = max(1, result.count + pool.count)
                let frac = Double(stepC) / Double(totalSteps + 1)
                let target = 0.32 + 0.18 * frac
                guard let pick = pickNext(target: target, recentCount: 3) else { break }
                result.append(pick)
            }

        case .flow:
            // Olas de energía suaves: sube gradualmente hasta un pico y vuelve a bajar
            if result.isEmpty {
                let midPool = pool.enumerated().sorted { abs($0.element.energy - 0.55) < abs($1.element.energy - 0.55) }
                let pickIdx = midPool.prefix(min(5, midPool.count)).randomElement()?.offset ?? 0
                result.append(pool.remove(at: pickIdx))
            }
            var step = 0
            while !pool.isEmpty {
                step += 1
                let prevEnergy = result.last?.energy ?? 0.55
                // Onda sinusoidal suave de periodo ~10 canciones
                let waveBias = sin(Double(step) * 0.62) * 0.14
                let target = min(0.95, max(0.15, prevEnergy + waveBias))
                let recentArts = Set(result.suffix(3).map(\.artistKey))

                var bestIdx = 0
                var bestScore = Double.greatestFiniteMagnitude
                for (i, c) in pool.enumerated() {
                    var sc = abs(c.energy - target) + Double.random(in: 0...0.06)
                    if recentArts.contains(c.artistKey) { sc += 0.65 }
                    if let last = result.last, last.durationSec < 30, c.durationSec < 30 { sc += 0.3 }
                    if let last = result.last, last.durationSec < 30, c.durationSec < 30 { sc += 0.3 }
                    if let last = result.last, last.durationSec < 30, c.durationSec < 30 { sc += 0.3 }
                    if let last = result.last, last.durationSec < 30, c.durationSec < 30 { sc += 0.3 }
                    if let last = result.last, last.durationSec < 30, c.durationSec < 30 { sc += 0.3 }
                    if sc < bestScore { bestScore = sc; bestIdx = i }
                }
                result.append(pool.remove(at: bestIdx))
            }
        }

        return result.map(\.track)
    }

    private func buildMirrorTrack(for fileName: String, profile: DJTrackProfile?) -> LocalPlayer.MirrorTrack {
        let base = (fileName as NSString).deletingPathExtension
        let parts = base.components(separatedBy: " - ")
        var artist = parts.count > 1 ? parts[0] : ""
        var title = parts.count > 1 ? parts.dropFirst().joined(separator: " - ") : base
        var cover = ""
        var durMs = (profile?.durationSec ?? 0) * 1000.0
        var spid: String? = nil

        let metaURL = MusSchemeHandler.musDir.appendingPathComponent(fileName + ".dlmeta.json")
        if let data = try? Data(contentsOf: metaURL),
           let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            if let t = j["title"] as? String, !t.isEmpty { title = t }
            if let a = j["artist"] as? String, !a.isEmpty { artist = a }
            if let c = j["cover"] as? String, !c.isEmpty { cover = c }
            if let d = j["dur"] as? Double, d > 0 { durMs = d }
            else if let d = j["dur"] as? Int, d > 0 { durMs = Double(d) }
            if let id = j["spid"] as? String, !id.isEmpty { spid = id }
        }

        if cover.isEmpty {
            let jpg = base + ".jpg"
            if FileManager.default.fileExists(atPath: MusSchemeHandler.musDir.appendingPathComponent(jpg).path) {
                cover = jpg
            }
        }

        return LocalPlayer.MirrorTrack(f: fileName, t: title, a: artist, c: cover, d: durMs, q: nil, id: spid, lf: nil)
    }

    // MARK: - Persistencia JSON

    private func loadCache() {
        guard let data = try? Data(contentsOf: cacheURL),
              let decoded = try? JSONDecoder().decode([String: DJTrackProfile].self, from: data) else { return }
        lock.lock()
        profiles = decoded
        lock.unlock()
    }

    private func saveCache() {
        lock.lock()
        saveGen += 1
        let gen = saveGen
        let copy = profiles
        lock.unlock()
        saveQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            if gen < self.lastWrittenGen { self.lock.unlock(); return }
            self.lastWrittenGen = gen
            self.lock.unlock()
            guard let data = try? JSONEncoder().encode(copy) else { return }
            try? data.write(to: self.cacheURL, options: .atomic)
        }
    }
}
