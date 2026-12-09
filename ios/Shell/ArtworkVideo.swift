import AVFoundation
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

    struct Layers { let cover: CGImage; let ext: CGImage; let shade: CGImage }

    private static func normalized(_ image: UIImage) -> CGImage? {
        let f = UIGraphicsImageRendererFormat.default(); f.scale = 1; f.opaque = true
        return UIGraphicsImageRenderer(size: image.size, format: f).image { _ in image.draw(at: .zero) }.cgImage
    }

    static func layers(for image: UIImage, size: CGSize) -> Layers? {
        // Diseno clasico (el que mejor se veia): portada a pantalla completa con
        // zoom suave. Sin pipeline de desenfoque: preview y clips salen rapido.
        guard let cg = normalized(image), let shade = shadeImage(size: size) else { return nil }
        let ext = size.height > size.width ? (extendedTall(cg, size: size) ?? cg) : cg
        return Layers(cover: cg, ext: ext, shade: shade)
    }

    /// Extension tipo IA (sin ML): la caratula escalada al ancho del encuadre y sus
    /// franjas de borde estiradas hacia arriba/abajo, para que la imagen "siga" mas
    /// alla de sus bordes originales en vez de recortarse o dejar bandas vacias.
    private static func extendedTall(_ cg: CGImage, size: CGSize) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height),
                                  bitsPerComponent: 8, bytesPerRow: 0, space: srgb, bitmapInfo: bitmapInfo) else { return nil }
        ctx.interpolationQuality = .high
        let scaleW = size.width / CGFloat(max(1, cg.width))
        let scaledH = CGFloat(cg.height) * scaleW
        if scaledH >= size.height {
            let a = CGFloat(cg.width) / CGFloat(max(1, cg.height))
            var w = size.width, h = size.height
            if a > size.width / size.height { w = h * a } else { h = w / a }
            ctx.draw(cg, in: CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h))
            return ctx.makeImage()
        }
        let y0 = (size.height - scaledH) / 2
        let stripH = CGFloat(cg.height) * 0.14
        if let strip = cg.cropping(to: CGRect(x: 0, y: CGFloat(cg.height) - stripH, width: CGFloat(cg.width), height: stripH)) {
            ctx.draw(strip, in: CGRect(x: 0, y: 0, width: size.width, height: y0))
        }
        ctx.draw(cg, in: CGRect(x: 0, y: y0, width: size.width, height: scaledH))
        if let stripT = cg.cropping(to: CGRect(x: 0, y: 0, width: CGFloat(cg.width), height: stripH)) {
            ctx.draw(stripT, in: CGRect(x: 0, y: y0 + scaledH, width: size.width, height: size.height - y0 - scaledH))
        }
        return ctx.makeImage()
    }

    /// Fundido vertical: oscurece suave hacia abajo (donde va el reproductor) y un
    /// poco arriba (donde va el reloj): la caratula se derrite en los bordes como en
    /// las referencias, sin bandas ni cortes bruscos.
    private static func shadeImage(size: CGSize) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height),
                                  bitsPerComponent: 8, bytesPerRow: 0, space: srgb, bitmapInfo: bitmapInfo),
              let g = CGGradient(colorSpace: srgb,
                                 colorComponents: [0, 0, 0, 0.55, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0.22],
                                 locations: [0, 0.35, 0.88, 1], count: 4) else { return nil }
        ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: size.height), options: [])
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
        // 1:1 y 3:4: la portada llena el encuadre con zoom suave que vuelve (sin salto).
        // En vertical la portada llena todo el encuadre (sigue arriba y abajo sin barras);
        // en cuadrado encaja exacta. Zoom lento ida y vuelta en ambos.
        if mode == .tall {
            ctx.draw(L.ext, in: fill(L.ext, size, zoom: 1.06 + 0.05 * e))
            ctx.draw(L.shade, in: CGRect(origin: .zero, size: size))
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
