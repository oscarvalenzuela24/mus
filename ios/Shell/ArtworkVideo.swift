import AVFoundation
import UIKit

// Genera el clip de vídeo local que pide MPMediaItemAnimatedArtwork (iOS 26+)
// desde la portada estática: zoom suave que va y vuelve (bucle sin salto).
// Se genera una vez por portada y se cachea junto a las descargas:
//   art-<hash>_1x1.mp4  (720x720)
//   art-<hash>_3x4.mp4  (720x960, recorte vertical centrado)

enum ArtworkVideoMaker {
    static func makeClips(image: UIImage, hash: String, dir: URL) {
        render(image: image, size: CGSize(width: 720, height: 720),
               out: dir.appendingPathComponent("art-\(hash)_1x1.mp4"))
        render(image: image, size: CGSize(width: 720, height: 960),
               out: dir.appendingPathComponent("art-\(hash)_3x4.mp4"))
    }

    private static func render(image: UIImage, size: CGSize, out: URL) {
        let fm = FileManager.default
        if fm.fileExists(atPath: out.path) { return }
        try? fm.removeItem(at: out)

        // Imagen normalizada (sin orientación EXIF) como CGImage.
        let norm = UIGraphicsImageRenderer(size: image.size).image { _ in
            image.draw(in: CGRect(origin: .zero, size: image.size))
        }
        guard let cgImage = norm.cgImage else { return }

        let tmpOut = out.deletingLastPathComponent().appendingPathComponent(out.lastPathComponent + ".tmp.mp4")
        try? fm.removeItem(at: tmpOut)
        guard let writer = try? AVAssetWriter(outputURL: tmpOut, fileType: .mp4) else { return }
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: size.width,
            AVVideoHeightKey: size.height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 2_500_000,
                AVVideoMaxKeyFrameIntervalKey: 24,
            ],
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: size.width,
            kCVPixelBufferHeightKey as String: size.height,
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: attrs)
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)

        let fps = 24, seconds = 5, frames = fps * seconds
        let aspect = CGFloat(cgImage.width) / CGFloat(max(1, cgImage.height))
        let targetAspect = size.width / size.height
        var fillW = size.width, fillH = size.height
        if aspect > targetAspect { fillW = fillH * aspect } else { fillH = fillW / aspect }

        var framesWritten = 0
        var abortRender = false
        for f in 0..<frames {
            var waitTicks = 0
            while !input.isReadyForMoreMediaData {
                waitTicks += 1
                if waitTicks > 1000 || writer.status != .writing { abortRender = true; break }
                Thread.sleep(forTimeInterval: 0.002)
            }
            if abortRender { break }
            let phase = Double(f) / Double(frames)
            let zoom = 1.0 + 0.08 * (0.5 - 0.5 * cos(2 * Double.pi * phase))
            let drawW = fillW * CGFloat(zoom), drawH = fillH * CGFloat(zoom)
            let rect = CGRect(x: (size.width - drawW) / 2, y: (size.height - drawH) / 2, width: drawW, height: drawH)

            var buffer: CVPixelBuffer?
            guard CVPixelBufferCreate(nil, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess,
                  let buffer else { break }
            CVPixelBufferLockBaseAddress(buffer, [])
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer),
                                      width: Int(size.width), height: Int(size.height),
                                      bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { break }
            ctx.setFillColor(UIColor.black.cgColor)
            ctx.fill(CGRect(origin: .zero, size: size))
            // Sin flip Y: el CVPixelBuffer es top-first y con el flip el clip
            // salia invertido en el lock screen expandido (el preview, via
            // UIGraphics, siempre se vio bien).
            ctx.draw(cgImage, in: rect)
            if adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(f), timescale: Int32(fps))) { framesWritten += 1 }
        }
        input.markAsFinished()
        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting { sem.signal() }
        _ = sem.wait(timeout: .now() + 10)
        if writer.status == .completed && framesWritten == frames && !abortRender {
            try? fm.removeItem(at: out)
            try? fm.moveItem(at: tmpOut, to: out)
        } else {
            try? fm.removeItem(at: tmpOut)
        }
    }
}
