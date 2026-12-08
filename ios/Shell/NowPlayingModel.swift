#if canImport(NowPlaying)
import Foundation
import NowPlaying
import Observation
import UIKit

// Modelo para el framework NowPlaying de iOS 27+ (sesión local).
// Apple pide NO mezclarlo con MPNowPlayingInfoCenter para la misma
// reproducción: en iOS 27+ manda esta sesión; en <27 se usa la ruta clásica.

@available(iOS 27.0, *)
@MainActor
@Observable
final class NowPlayingModel: MediaSessionRepresentable {
    nonisolated let id = "mus.nowplaying"

    var onCommand: ((String) -> Void)?

    var title = ""
    var artist = ""
    var durationSec: TimeInterval = 0
    var elapsedSec: TimeInterval = 0
    var timestamp: Date = .now
    var isPlaying = false
    var artworkImage: UIImage?
    var artworkID = "mus-art"

    var content: (any MediaContentRepresentable)? {
        guard !title.isEmpty else { return nil }
        let img = artworkImage
        let artID = artworkID
        return MusicContent(
            id: "mus-\(artID)",
            songTitle: title,
            artistName: artist,
            albumName: "",
            type: .audio,
            duration: durationSec > 0 ? .finite(durationSec) : .continuous,
            isExplicit: false,
            artwork: Artwork(id: artID) { _ in
                if let img, let d = img.jpegData(compressionQuality: 0.85) {
                    return try ArtworkRepresentation(data: d)
                }
                return try ArtworkRepresentation(data: Data())
            })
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
        ]
    }
}
#endif
