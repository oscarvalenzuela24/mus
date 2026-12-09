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

    private static func previewData(_ img: UIImage, tall: Bool) -> Data {
        let size = tall ? CGSize(width: 720, height: 960) : CGSize(width: 720, height: 720)
        guard img.size.width > 0, img.size.height > 0 else { return transparentPNG }
        if let L = ArtworkComposer.layers(for: img, size: size),
           let f = ArtworkComposer.firstFrame(L, size: size, mode: tall ? .tall : .square) {
            return f.jpegData(compressionQuality: 0.85) ?? transparentPNG
        }
        return transparentPNG
    }

    var content: (any MediaContentRepresentable)? {
        guard !title.isEmpty else { return nil }
        let img = artworkImage
        let artID = artworkID
        let sq = clipSquareURL
        let tall = clipTallURL
        let animID = animatedArtworkID.isEmpty ? "mus-anim-\(artID)" : animatedArtworkID
        return MusicContent(
            id: "mus-\(artID)",
            songTitle: title,
            artistName: artist,
            albumName: "",
            type: .audio,
            duration: .finite(max(0, durationSec)),
            artwork: Artwork(id: artID) { _ in
                if let img, let d = img.jpegData(compressionQuality: 0.85) {
                    return try ArtworkRepresentation(data: d)
                }
                return try ArtworkRepresentation(data: Self.transparentPNG)
            },
            animatedArtwork: AnimatedArtwork(
                id: animID,
                supportedAspectRatios: [.square, .tall],
                preview: { _, ratio in
                    if let img {
                        return try ArtworkRepresentation(data: Self.previewData(img, tall: ratio == .tall))
                    }
                    return try ArtworkRepresentation(data: Self.transparentPNG)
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
            .seekToPosition { [weak self] t in self?.onCommand?("seek:\(Int(t * 1000))") },
        ]
    }
}
#endif
