import AVFoundation
import CoreImage
import UIKit

// Genera el clip de vídeo local que pide MPMediaItemAnimatedArtwork (iOS 26+)
// desde la portada estática. En vertical la portada va ancha y se funde por
// arriba y por abajo con su propia versión desenfocada y saturada (el fondo
// "mezcla" con el Lock); el fondo se mueve en sentido contrario al zoom
// (paralaje). El bucle (e = 0→1→0) cierra sin salto. Se genera una vez por
// portada y se cachea junto a las descargas:
//   art-<hash>_1x1.mp4  (720x720)
//   art-<hash>_3x4.mp4  (720x960)

enum ArtworkMode { case square, tall }

enum ArtworkComposer {
    static let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    static let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    private static let ci = CIContext()

    struct Layers { let bg: CGImage; let cover: CGImage; let fade: CGImage }

    private static func normalized(_ image: UIImage) -> CGImage? {
        let f = UIGraphicsImageRendererFormat.default(); f.scale = 1; f.opaque = true
        return UIGraphicsImageRenderer(size: image.size, format: f).image { _ in image.draw(at: .zero) }.cgImage
    }

    private static func blurredBackground(_ cg: CGImage, size: CGSize) -> CGImage? {
        let small = CGSize(width: (size.width / 4).rounded(), height: (size.height / 4).rounded())
        var img = CIImage(cgImage: cg)
        let s = max(small.width / img.extent.width, small.height / img.extent.height)
        img = img.transformed(by: CGAffineTransform(scaleX: s, y: s))
        let ox = img.extent.minX + (img.extent.width - small.width) / 2
        let oy = img.extent.minY + (img.extent.height - small.height) / 2
        img = img.cropped(to: CGRect(x: ox, y: oy, width: small.width, height: small.height))
                 .transformed(by: CGAffineTransform(translationX: -ox, y: -oy))
        let rect = CGRect(origin: .zero, size: small)
        img = img.clampedToExtent().applyingGaussianBlur(sigma: 14).cropped(to: rect)
        img = img.applyingFilter("CIColorControls", parameters: [
            kCIInputSaturationKey: 1.4, kCIInputBrightnessKey: -0.10, kCIInputContrastKey: 1.05])
        return ci.createCGImage(img, from: rect, format: .BGRA8, colorSpace: srgb)
    }

    /// Máscara gris vertical: transparente en los bordes de la portada, opaca en el centro.
    private static func fadeMask(height h: Int) -> CGImage? {
        let gray = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(data: nil, width: 4, height: h, bitsPerComponent: 8, bytesPerRow: 4,
                                  space: gray, bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let g = CGGradient(colorSpace: gray, colorComponents: [0, 1, 1, 1, 1, 1, 0, 1],
                                 locations: [0, 0.14, 0.86, 1], count: 4) else { return nil }
        ctx.drawLinearGradient(g, start: .zero, end: CGPoint(x: 0, y: CGFloat(h)), options: [])
        return ctx.makeImage()
    }

    static func layers(for image: UIImage, size: CGSize) -> Layers? {
        guard let cg = normalized(image), let bg = blurredBackground(cg, size: size),
              let fade = fadeMask(height: 256) else { return nil }
        return Layers(bg: bg, cover: cg, fade: fade)
    }

    private static func fill(_ img: CGImage, _ size: CGSize, zoom: Double) -> CGRect {
        let a = CGFloat(img.width) / CGFloat(max(1, img.height)), t = size.width / size.height
        var w = size.width, h = size.height
        if a > t { w = h * a } else { h = w / a }
        w *= CGFloat(zoom); h *= CGFloat(zoom)
        return CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h)
    }

    static func draw(_ L: Layers, in ctx: CGContext, size: CGSize, phase: Double, mode: ArtworkMode) {
        let e = 0.5 - 0.5 * cos(2 * Double.pi * phase)   // 0→1→0: el bucle cierra sin salto
        ctx.interpolationQuality = .high
        ctx.setFillColor(UIColor.black.cgColor)
        ctx.fill(CGRect(origin: .zero, size: size))
        switch mode {
        case .square:
            ctx.draw(L.cover, in: fill(L.cover, size, zoom: 1.0 + 0.07 * e))
        case .tall:
            ctx.draw(L.bg, in: fill(L.bg, size, zoom: 1.12 - 0.05 * e))   // paralaje inverso
            let side = size.width * (1.0 + 0.05 * e)
            let rect = CGRect(x: (size.width - side) / 2,
                              y: (size.height - side) / 2 + size.height * 0.04,
                              width: side, height: side)
            ctx.saveGState()
            ctx.clip(to: rect, mask: L.fade)
            ctx.draw(L.cover, in: rect)
            ctx.restoreGState()
        }
    }

    /// Primer fotograma (idéntico al clip): sirve de vista previa estática.
    static func firstFrame(_ L: Layers, size: CGSize, mode: ArtworkMode) -> UIImage? {
        guard let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height),
                                  bitsPerComponent: 8, bytesPerRow: 0, space: srgb, bitmapInfo: bitmapInfo) else { return nil }
        draw(L, in: ctx, size: size, phase: 0, mode: mode)
        return ctx.makeImage().map { UIImage(cgImage: $0) }
    }
}

enum ArtworkVideoMaker {
    static func makeClips(image: UIImage, hash: String, dir: URL) {
        render(image: image, size: CGSize(width: 720, height: 720), mode: .square,
               out: dir.appendingPathComponent("art-\(hash)_1x1.mp4"))
        render(image: image, size: CGSize(width: 720, height: 960), mode: .tall,
               out: dir.appendingPathComponent("art-\(hash)_3x4.mp4"))
    }

    private static func render(image: UIImage, size: CGSize, mode: ArtworkMode, out: URL) {
        let fm = FileManager.default
        if fm.fileExists(atPath: out.path) { return }
        guard let L = ArtworkComposer.layers(for: image, size: size) else { return }
        let tmpOut = out.deletingLastPathComponent().appendingPathComponent(out.lastPathComponent + ".tmp.mp4")
        try? fm.removeItem(at: tmpOut)
        guard let writer = try? AVAssetWriter(outputURL: tmpOut, fileType: .mp4) else { return }
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: size.width, AVVideoHeightKey: size.height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 2_500_000,
                AVVideoMaxKeyFrameIntervalKey: 24,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel],
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: size.width, kCVPixelBufferHeightKey as String: size.height])
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        guard let pool = adaptor.pixelBufferPool else { writer.cancelWriting(); return }

        let fps = 24, frames = fps * 5
        var written = 0, abort = false
        for f in 0..<frames {
            var ticks = 0
            while !input.isReadyForMoreMediaData {
                ticks += 1
                if ticks > 1000 || writer.status != .writing { abort = true; break }
                Thread.sleep(forTimeInterval: 0.002)
            }
            if abort { break }
            var pb: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb) == kCVReturnSuccess, let buffer = pb else { break }
            CVPixelBufferLockBaseAddress(buffer, [])
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer),
                                      width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                      space: ArtworkComposer.srgb, bitmapInfo: ArtworkComposer.bitmapInfo) else { break }
            ArtworkComposer.draw(L, in: ctx, size: size, phase: Double(f) / Double(frames), mode: mode)
            if adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(f), timescale: Int32(fps))) { written += 1 }
        }
        input.markAsFinished()
        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting { sem.signal() }
        _ = sem.wait(timeout: .now() + 10)
        if writer.status == .completed && written == frames && !abort {
            try? fm.removeItem(at: out); try? fm.moveItem(at: tmpOut, to: out)
        } else { try? fm.removeItem(at: tmpOut) }
    }
}
