#if canImport(NowPlaying)
import Foundation
import NowPlaying
import Observation
import UIKit

// Modelo para el framework NowPlaying de iOS 27+ (sesión local).
// Apple pide NO mezclarlo con MPNowPlayingInfoCenter para la misma
// reproducción: en iOS 27+ manda esta sesión; en <27 se usa la ruta clásica.
// El arte animado extendido del Lock Screen va en `animatedArtwork`
// (clips locales generados por ArtworkVideoMaker, 1:1 y 3:4).

@available(iOS 27.0, *)
@MainActor
@Observable
final class NowPlayingModel: MediaSessionRepresentable {
    nonisolated let id = "mus.nowplaying"

    nonisolated static let transparentPNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8Xw8AAwMCAO+ip1sAAAAASUVORK5CYII=") ?? Data()

    var onCommand: ((String) -> Void)?

    var title = ""
    var artist = ""
    var durationSec: TimeInterval = 0
    var elapsedSec: TimeInterval = 0
    var timestamp: Date = .now
    var isPlaying = false
    var artworkImage: UIImage?
    var artworkID = "mus-art"
    var clipSquareURL: URL?
    var clipTallURL: URL?
    var animatedArtworkID = ""
    var artFullBleed = false
    var tallJpegURL: URL?

    /// Preview del arte animado ya compuesta: una vez por portada y variante
    /// (el sistema la pide varias veces y la composicion extendida es pesada).
    nonisolated private static let previewCache: NSCache<NSString, NSData> = {
        let c = NSCache<NSString, NSData>()
        c.countLimit = 24
        c.totalCostLimit = 50_000_000
        return c
    }()

    /// Purga las previews compuestas (regenerar portadas las invalida todas).
    nonisolated static func purgePreviewCache() { previewCache.removeAllObjects() }

    nonisolated private static func fileSig(_ u: URL?) -> String {
        guard let u, let a = try? FileManager.default.attributesOfItem(atPath: u.path) else { return "0" }
        let sz = (a[.size] as? NSNumber)?.int64Value ?? 0
        let mt = (a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(sz)-\(Int(mt))"
    }

    nonisolated private static func previewData(_ img: UIImage, tall: Bool, artID: String, fullBleed: Bool = false, tallJpegURL: URL? = nil) throws -> Data {
        let key = artID + (tall ? "|tall" : "|square") + (tall && tallJpegURL != nil ? "|\(fileSig(tallJpegURL))" : "")
        if let hit = previewCache.object(forKey: key as NSString) { return hit as Data }
        if tall, let u = tallJpegURL, let data = try? Data(contentsOf: u), !data.isEmpty {
            previewCache.setObject(data as NSData, forKey: key as NSString, cost: data.count)
            return data
        }
        let size = tall ? CGSize(width: 720, height: 960) : CGSize(width: 720, height: 720)
        if ArtworkComposer.isBackgrounded {
            // Nunca la cuadrada original para 3:4 (el sistema puede descartar el
            // animado): fillPreview garantiza el ratio destino. Sin cachear.
            let fbImg = tall ? ArtworkComposer.fillPreview(img, size: size) : img
            if let d = fbImg.jpegData(compressionQuality: 0.85) { return d }
            throw NSError(domain: "musArtwork", code: -1, userInfo: [NSLocalizedDescriptionKey: "preview no disponible"])
        }
        guard img.size.width > 0, img.size.height > 0 else { throw NSError(domain: "musArtwork", code: -1, userInfo: [NSLocalizedDescriptionKey: "preview no disponible"]) }
        // soft: false: en el primer fotograma la segunda variante no se ve.
        if let L = ArtworkComposer.memoizedLayers(for: img, size: size, soft: false, fullBleed: fullBleed, hash: artID),
           let f = ArtworkComposer.firstFrame(L, size: size, mode: tall ? .tall : .square),
           let d = f.jpegData(compressionQuality: 0.90) {
            previewCache.setObject(d as NSData, forKey: key as NSString, cost: d.count)
            return d
        }
        // Sin capas: para tall, fillPreview con el ratio correcto (nunca la
        // cuadrada original); para square, la imagen tal cual.
        let fbImg2 = tall ? ArtworkComposer.fillPreview(img, size: size) : img
        if let d = fbImg2.jpegData(compressionQuality: 0.85) {
            if !tall { previewCache.setObject(d as NSData, forKey: key as NSString, cost: d.count) }
            return d
        }
        throw NSError(domain: "musArtwork", code: -1, userInfo: [NSLocalizedDescriptionKey: "preview no disponible"])
    }

    var content: (any MediaContentRepresentable)? {
        guard !title.isEmpty else { return nil }
        let img = artworkImage
        let artID = artworkID
        let sq = clipSquareURL
        let tall = clipTallURL
        let animID = animatedArtworkID.isEmpty ? "mus-anim-\(artID)" : animatedArtworkID
        let fb = artFullBleed
        let tj = tallJpegURL
        // Nunca publicar AnimatedArtwork solo [.square]: SpringBoard cachea animID como 1:1.
        let hasAnimated = (tall != nil)
        let hasTallStatic = !hasAnimated && (tj.map { FileManager.default.fileExists(atPath: $0.path) } ?? false)
        let baseContentID = "mus-\(LocalPlayer.stableHash(title + "|" + artist))"
        return MusicContent(
            id: hasAnimated ? "\(baseContentID)-anim" : baseContentID,
            songTitle: title,
            artistName: artist,
            albumName: "",
            type: .audio,
            duration: .finite(max(0, durationSec)),
            artwork: Artwork(id: hasTallStatic ? "\(artID)-ts-\(Self.fileSig(tj))" : artID) { _ in
                if hasTallStatic, let tj {
                    let tallKey = "\(artID)|tallstatic|\(Self.fileSig(tj))" as NSString
                    if let hit = Self.previewCache.object(forKey: tallKey) {
                        return try ArtworkRepresentation(data: hit as Data)
                    }
                    if let d = try? Data(contentsOf: tj), !d.isEmpty {
                        Self.previewCache.setObject(d as NSData, forKey: tallKey, cost: d.count)
                        return try ArtworkRepresentation(data: d)
                    }
                }
                let baseKey = "\(artID)|base" as NSString
                if let hit = Self.previewCache.object(forKey: baseKey) {
                    return try ArtworkRepresentation(data: hit as Data)
                }
                if let img, let d = img.jpegData(compressionQuality: 0.85) {
                    Self.previewCache.setObject(d as NSData, forKey: baseKey, cost: d.count)
                    return try ArtworkRepresentation(data: d)
                }
                // Sin imagen todavia: error en vez de PNG transparente (el sistema
                // cachearia el placeholder bajo este artID para siempre).
                throw NSError(domain: "mus", code: 2, userInfo: [NSLocalizedDescriptionKey: "arte aun no disponible"])
            },
            animatedArtwork: !hasAnimated ? nil : AnimatedArtwork(
                id: animID,
                supportedAspectRatios: ((tall != nil) ? [.tall] as [AnimatedArtwork.AspectRatio] : []) + ((sq != nil) ? [.square] : []),
                preview: { _, ratio in
                    guard let img else {
                        throw NSError(domain: "mus", code: 3, userInfo: [NSLocalizedDescriptionKey: "preview aun no disponible"])
                    }
                    return try ArtworkRepresentation(data: Self.previewData(img, tall: ratio == .tall, artID: animID, fullBleed: fb, tallJpegURL: tj))
                },
                video: { _, ratio in
                    let u = ratio == .tall ? tall : sq
                    guard let u, FileManager.default.fileExists(atPath: u.path) else {
                        throw NSError(domain: "mus", code: 1, userInfo: [NSLocalizedDescriptionKey: "clip de arte no listo"])
                    }
                    return u
                }))
    }

    var playbackSnapshot: MediaPlaybackSnapshot? {
        guard !title.isEmpty else { return nil }
        if isPlaying {
            return MediaPlaybackSnapshot(state: .playing(rate: 1.0), elapsedTime: elapsedSec, timestamp: timestamp)
        }
        return MediaPlaybackSnapshot(state: .paused, elapsedTime: elapsedSec, timestamp: timestamp)
    }

    var commands: [MediaCommand] {
        [
            .play { [weak self] in self?.onCommand?("play") },
            .pause { [weak self] in self?.onCommand?("pause") },
            .next { [weak self] in self?.onCommand?("next") },
            .previous { [weak self] in self?.onCommand?("prev") },
            .seekToPosition { [weak self] t in
                guard t.isFinite else { return }
                self?.onCommand?("seek:\(Int(max(0, t) * 1000))")
            },
        ]
    }
}
#endif
