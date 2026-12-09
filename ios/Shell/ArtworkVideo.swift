import AVFoundation
import UIKit

// Genera el clip de vídeo local que pide MPMediaItemAnimatedArtwork (iOS 26+)
// desde la portada estática. El sistema lo muestra a pantalla completa en el
// Lock, así que en vertical la portada se compone inmersiva: centro nítido y
// continuación espejada y suavizada arriba/abajo que se funde a negro donde
// se asientan el reloj y los controles (como una extensión del wallpaper, sin
// bandas duras). El bucle (e = 0→1→0) cierra sin salto. Se genera una vez por
// portada y se cachea junto a las descargas:
//   art-<hash>_1x1.mp4  (720x720)
//   art-<hash>_3x4.mp4  (720x960)

enum ArtworkMode { case square, tall }

enum ArtworkComposer {
    static let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    static let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    struct Layers { let base: CGImage }

    private static func normalized(_ image: UIImage) -> CGImage? {
        let f = UIGraphicsImageRendererFormat.default(); f.scale = 1; f.opaque = true
        return UIGraphicsImageRenderer(size: image.size, format: f).image { _ in image.draw(at: .zero) }.cgImage
    }

    static func layers(for image: UIImage, size: CGSize) -> Layers? {
        // Cuadrado: portada a pantalla completa con zoom suave.
        // Vertical (Lock): composicion inmersiva ya horneada una sola vez; cada
        // fotograma solo la dibuja. Sin CoreImage: preview y clips rapidos.
        guard let cg = normalized(image) else { return nil }
        let base = size.height > size.width ? (immersive(cg, size: size) ?? cg) : cg
        return Layers(base: base)
    }

    /// Portada inmersiva 3:4: el cuadrado nitido ocupa el ancho completo y las
    /// franjas de arriba/abajo continuan la imagen espejada, suavizada y fundida
    /// a negro en los bordes exteriores (donde el sistema pone reloj y controles).
    private static func immersive(_ cg: CGImage, size: CGSize) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height),
                                  bitsPerComponent: 8, bytesPerRow: 0, space: srgb, bitmapInfo: bitmapInfo) else { return nil }
        ctx.interpolationQuality = .high
        ctx.setFillColor(UIColor.black.cgColor)
        ctx.fill(CGRect(origin: .zero, size: size))
        let side = size.width
        let band = (size.height - side) / 2
        let y0 = band
        ctx.draw(cg, in: CGRect(x: 0, y: y0, width: side, height: side))
        if band >= 2 {
            drawExtension(ctx, cg: cg, size: size, band: band, top: true)
            drawExtension(ctx, cg: cg, size: size, band: band, top: false)
        }
        return ctx.makeImage()
    }

    /// Dibuja una banda de continuacion desde el borde correspondiente de la
    /// portada: espejo vertical + suavizado barato (mini lienzo) + fundido a negro
    /// hacia el borde exterior. Coste: una vez por portada, no por fotograma.
    private static func drawExtension(_ ctx: CGContext, cg: CGImage, size: CGSize, band: CGFloat, top: Bool) {
        let srcH = CGFloat(cg.height) * band / size.width
        let srcRect = CGRect(x: 0, y: top ? CGFloat(cg.height) - srcH : 0,
                             width: CGFloat(cg.width), height: srcH)
        guard srcH >= 1, let strip = cg.cropping(to: srcRect) else { return }

        // Mini lienzo: dibujamos la franja espejada ahi y al escalarla al ancho
        // real queda un degradado suave (un blur barato).
        let smallW = max(16, Int(size.width / 8))
        let smallH = max(4, Int(band / 8))
        guard let sctx = CGContext(data: nil, width: smallW, height: smallH, bitsPerComponent: 8,
                                   bytesPerRow: 0, space: srgb, bitmapInfo: bitmapInfo) else { return }
        sctx.interpolationQuality = .high
        // espejo vertical: la fila 0 de la portada queda pegada a la costura
        sctx.translateBy(x: 0, y: CGFloat(smallH))
        sctx.scaleBy(x: 1, y: -1)
        sctx.draw(strip, in: CGRect(x: 0, y: 0, width: smallW, height: smallH))
        guard let soft = sctx.makeImage() else { return }

        let rect = CGRect(x: 0, y: top ? size.height - band : 0, width: size.width, height: band)
        ctx.saveGState()
        ctx.clip(to: rect)
        ctx.draw(soft, in: rect)
        // fundido a negro: transparente en la costura, opaco en el borde exterior
        let clear = UIColor.black.withAlphaComponent(0).cgColor
        let dark = UIColor.black.withAlphaComponent(0.9).cgColor
        if let g = CGGradient(colorsSpace: srgb,
                             colors: (top ? [clear, dark] : [dark, clear]) as CFArray,
                             locations: [0, 1]) {
            let seam = CGPoint(x: 0, y: top ? rect.minY : rect.maxY)
            let edge = CGPoint(x: 0, y: top ? rect.maxY : rect.minY)
            ctx.drawLinearGradient(g, start: seam, end: edge, options: [])
        }
        ctx.restoreGState()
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
        // La composicion ya llena el encuadre; el zoom lento va y vuelve sin salto.
        ctx.draw(L.base, in: fill(L.base, size, zoom: 1.0 + 0.07 * e))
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
