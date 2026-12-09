import AVFoundation
import UIKit

// Genera el clip de vídeo local que pide MPMediaItemAnimatedArtwork (iOS 26+)
// desde la portada estática. En vertical la portada va pegada abajo y arriba se
// extiende con sus propias filas superiores estiradas y muy desenfocadas,
// oscurecidas hacia arriba y fundidas sin costura (el sistema muestra el clip a
// pantalla completa en el Lock, como parte del wallpaper). El bucle (e = 0→1→0)
// cierra sin salto. Se genera una vez por portada y se cachea junto a las descargas:
//   art-<hash>_1x1.mp4  (720x720)
//   art-<hash>_3x4.mp4  (720x960)

enum ArtworkMode { case square, tall }

enum ArtworkComposer {
    static let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    static let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    struct Layers { let cover: CGImage; let ext: CGImage }
    private static let ci = CIContext()

    private static func normalized(_ image: UIImage) -> CGImage? {
        let f = UIGraphicsImageRendererFormat.default(); f.scale = 1; f.opaque = true
        return UIGraphicsImageRenderer(size: image.size, format: f).image { _ in image.draw(at: .zero) }.cgImage
    }

    static func layers(for image: UIImage, size: CGSize) -> Layers? {
        // Cuadrado: portada a pantalla completa con zoom suave.
        // Vertical (Lock): composicion extendida horneada una sola vez; cada
        // fotograma solo la dibuja, preview y clips siguen siendo rapidos.
        guard let cg = normalized(image) else { return nil }
        let ext = size.height > size.width ? (extendedTall(cg, size: size) ?? cg) : cg
        return Layers(cover: cg, ext: ext)
    }

    /// Máscara gris para fundir el borde superior de la portada con la extensión:
    /// 0 en el borde (se ve la extensión) → 1 a `seam` px hacia adentro.
    private static func seamMask(width: Int, height: Int, seam: CGFloat) -> CGImage? {
        let gray = CGColorSpaceCreateDeviceGray()
        let seam = min(seam, CGFloat(height))
        guard seam > 0,
              let m = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                space: gray, bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let g = CGGradient(colorsSpace: gray,
                                 colors: [CGColor(gray: 0, alpha: 1), CGColor(gray: 0.22, alpha: 1), CGColor(gray: 1, alpha: 1)] as CFArray,
                                 locations: [0, 0.5, 1]) else { return nil }
        let h = CGFloat(height)
        m.drawLinearGradient(g, start: CGPoint(x: 0, y: h), end: CGPoint(x: 0, y: h - seam), options: [.drawsAfterEndLocation])
        return m.makeImage()
    }

    /// Portada pegada abajo; arriba, extensión = filas del borde superior estiradas y muy
    /// desenfocadas, oscurecidas hacia arriba y fundidas con la portada (sin costura).
    private static func extendedTall(_ cg: CGImage, size: CGSize) -> CGImage? {
        let W = size.width, H = size.height
        let coverH = (CGFloat(cg.height) * W / CGFloat(max(1, cg.width))).rounded()
        guard let ctx = CGContext(data: nil, width: Int(W), height: Int(H), bitsPerComponent: 8, bytesPerRow: 0,
                                  space: srgb, bitmapInfo: bitmapInfo) else { return nil }
        ctx.interpolationQuality = .high
        if coverH >= H {
            let sc = max(W / CGFloat(max(1, cg.width)), H / CGFloat(max(1, cg.height)))
            let w = CGFloat(cg.width) * sc, h = CGFloat(cg.height) * sc
            ctx.draw(cg, in: CGRect(x: (W - w) / 2, y: (H - h) / 2, width: w, height: h))
            return ctx.makeImage()
        }
        let bot: CGFloat = 8, seam: CGFloat = 96
        let bandH = H - coverH - bot + seam
        let rowsH = max(1, Int(Double(cg.height) * 0.05))
        guard let rows = cg.cropping(to: CGRect(x: 0, y: 0, width: CGFloat(cg.width), height: CGFloat(rowsH))) else { return nil }
        var e = CIImage(cgImage: rows)
        e = e.transformed(by: CGAffineTransform(scaleX: W / e.extent.width, y: bandH / e.extent.height))
        let rect = CGRect(x: 0, y: 0, width: W, height: bandH)
        e = e.clampedToExtent().applyingGaussianBlur(sigma: 34).cropped(to: rect)
        guard let extCG = ci.createCGImage(e, from: rect, format: .BGRA8, colorSpace: srgb) else { return nil }
        let bandRect = CGRect(x: 0, y: H - bandH, width: W, height: bandH)
        ctx.draw(extCG, in: bandRect)
        ctx.saveGState(); ctx.clip(to: bandRect)
        if let g = CGGradient(colorsSpace: srgb,
                             colors: [UIColor.black.withAlphaComponent(0).cgColor,
                                      UIColor.black.withAlphaComponent(0.40).cgColor] as CFArray,
                             locations: [0, 1]) {
            ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: H - bandH), end: CGPoint(x: 0, y: H), options: [])
        }
        ctx.restoreGState()
        if let last = cg.cropping(to: CGRect(x: 0, y: CGFloat(cg.height - 1), width: CGFloat(cg.width), height: 1)) {
            ctx.draw(last, in: CGRect(x: 0, y: 0, width: W, height: bot))
        }
        let coverRect = CGRect(x: 0, y: bot, width: W, height: coverH)
        if let mask = seamMask(width: Int(W), height: Int(coverH), seam: seam) {
            ctx.saveGState(); ctx.clip(to: coverRect, mask: mask)
            ctx.draw(cg, in: coverRect); ctx.restoreGState()
        } else { ctx.draw(cg, in: coverRect) }
        return ctx.makeImage()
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
        if mode == .tall {
            // Zoom anclado abajo: el borde inferior no se mueve; va y vuelve sin salto.
            let z = CGFloat(1.0 + 0.06 * e)
            let w = size.width * z, h = size.height * z
            ctx.draw(L.ext, in: CGRect(x: (size.width - w) / 2, y: 0, width: w, height: h))
        } else {
            ctx.draw(L.cover, in: fill(L.cover, size, zoom: 1.0 + 0.07 * e))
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
