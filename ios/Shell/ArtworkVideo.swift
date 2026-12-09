import AVFoundation
import UIKit

// Genera el clip de vídeo local que pide MPMediaItemAnimatedArtwork (iOS 26+)
// desde la portada estática. En vertical la portada va pegada abajo y arriba se
// extiende continuando sus propias filas superiores: 1:1 en la costura y luego
// estirándose, con desenfoque progresivo (más difuso cuanto más lejos), colores
// que siguen la paleta de la portada y oscurecido hacia arriba para que el reloj
// se lea limpio (el sistema muestra el clip a pantalla completa en el Lock). El
// bucle (e = 0→1→0) cierra sin salto. Se genera una vez por portada y se cachea:
//   art-<hash>_1x1.mp4  (720x720)
//   art-<hash>_3x4.mp4  (720x960)

enum ArtworkMode { case square, tall }

enum ArtworkComposer {
    static let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    static let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    struct Layers { let cover: CGImage; let ext: CGImage; let extSoft: CGImage? }
    private static let ci = CIContext()
    private static let blurSigmas: [Double] = [3, 10, 24, 48]
    private static let blurBands: [(CGFloat, CGFloat)] = [(0.04, 0.28), (0.24, 0.52), (0.48, 0.78), (0.72, 1.0)]

    private static func normalized(_ image: UIImage) -> CGImage? {
        let f = UIGraphicsImageRendererFormat.default(); f.scale = 1; f.opaque = true
        return UIGraphicsImageRenderer(size: image.size, format: f).image { _ in image.draw(at: .zero) }.cgImage
    }

    static func layers(for image: UIImage, size: CGSize, soft: Bool = true) -> Layers? {
        // Cuadrado: portada a pantalla completa con zoom suave.
        // Vertical (Lock): composicion extendida horneada una sola vez (dos
        // variantes de suavidad para el respiro lento); el album no se mueve.
        // `soft: false` omite la segunda variante: la preview solo usa la primera.
        guard let cg = normalized(image) else { return nil }
        if size.height > size.width, let pair = extendedTall(cg, size: size, soft: soft) {
            return Layers(cover: cg, ext: pair.ext, extSoft: pair.soft)
        }
        return Layers(cover: cg, ext: cg, extSoft: nil)
    }

    /// Máscara vertical lineal: negro abajo (`from`) → blanco arriba (`to`).
    /// Como d=0 es la costura (abajo) y d=1 el extremo lejano (arriba), el
    /// gradiente va de y=h*from a y=h*to: los niveles de desenfoque entran con
    /// la distancia, y la mezcla de paleta solo actúa lejos del álbum.
    private static func rampMask(width: Int, height: Int, from: CGFloat, to: CGFloat) -> CGImage? {
        let gray = CGColorSpaceCreateDeviceGray()
        guard from < to,
              let m = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                space: gray, bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let g = CGGradient(colorsSpace: gray,
                                 colors: [CGColor(gray: 0, alpha: 1), CGColor(gray: 1, alpha: 1)] as CFArray,
                                 locations: [0, 1]) else { return nil }
        let h = CGFloat(height)
        m.drawLinearGradient(g, start: CGPoint(x: 0, y: h * from), end: CGPoint(x: 0, y: h * to),
                             options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        return m.makeImage()
    }

    /// Portada pegada abajo; arriba, extensión continua: en la costura muestrea
    /// 1:1 las filas superiores y se va estirando hacia arriba, con desenfoque
    /// progresivo, mezcla de paleta y oscurecido para el reloj. Sin espejo ni
    /// franja estirada (evitan duplicados y rayas de colores).
    private static func extendedTall(_ cg: CGImage, size: CGSize, soft: Bool) -> (ext: CGImage, soft: CGImage?)? {
        let W = Int(size.width), H = Int(size.height)
        let coverH = Int((CGFloat(cg.height) * size.width / CGFloat(max(1, cg.width))).rounded())
        if coverH >= H {
            guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: srgb, bitmapInfo: bitmapInfo) else { return nil }
            ctx.interpolationQuality = .high
            let sc = max(size.width / CGFloat(cg.width), size.height / CGFloat(cg.height))
            let w = CGFloat(cg.width) * sc, h = CGFloat(cg.height) * sc
            ctx.draw(cg, in: CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h))
            guard let img = ctx.makeImage() else { return nil }
            return (img, img)
        }
        let bot = 8
        let bandH = H - coverH - bot
        guard bandH > 0 else { return nil }
        let stride = W * 4

        // 1) portada a ancho de lienzo (fila 0 = arriba de la imagen)
        guard let cctx = CGContext(data: nil, width: W, height: coverH, bitsPerComponent: 8, bytesPerRow: stride,
                                   space: srgb, bitmapInfo: bitmapInfo), let cdata = cctx.data else { return nil }
        cctx.interpolationQuality = .high
        cctx.draw(cg, in: CGRect(x: 0, y: 0, width: W, height: coverH))
        let cp = cdata.bindMemory(to: UInt8.self, capacity: stride * coverH)

        // 2) fuente de la extensión: 1:1 en la costura y estirándose hacia arriba;
        //    lejos manda el promedio de las filas superiores (color continuo).
        let L = max(8.0, 0.07 * Double(coverH))
        let topRows = max(2, Int(Double(coverH) * 0.08))
        var far = [Double](repeating: 0, count: stride)
        for y in 0..<topRows { for i in 0..<stride { far[i] += Double(cp[y * stride + i]) } }
        for i in 0..<stride { far[i] /= Double(topRows) }
        guard let sctx = CGContext(data: nil, width: W, height: bandH, bitsPerComponent: 8, bytesPerRow: stride,
                                   space: srgb, bitmapInfo: bitmapInfo), let sdata = sctx.data else { return nil }
        let sp = sdata.bindMemory(to: UInt8.self, capacity: stride * bandH)
        for y in 0..<bandH {
            let k = Double(bandH - 1 - y)                           // distancia a la costura
            let g = L * (1 - exp(-k / L))                           // pendiente 1 en la costura → 0 lejos
            let y0 = min(coverH - 1, Int(g)), y1 = min(coverH - 1, y0 + 1), t = g - Double(y0)
            let x = min(max((k - 0.4 * L) / (1.4 * L), 0), 1), wf = x * x * (3 - 2 * x)
            for i in 0..<stride {
                let near = Double(cp[y0 * stride + i]) * (1 - t) + Double(cp[y1 * stride + i]) * t
                sp[y * stride + i] = UInt8(max(0, min(255, near * (1 - wf) + far[i] * wf)))
            }
        }
        guard let stretched = sctx.makeImage() else { return nil }

        // 3) dos composiciones: normal y una mas suave (el "respiro" del Lock
        //    cruza entre ambas; la portada es identica en las dos, no se mueve).
        guard let normal = tallComposition(cg, stretched: stretched, sigmas: blurSigmas,
                                           W: W, H: H, coverH: coverH, bot: bot, bandH: bandH) else { return nil }
        if !soft { return (normal, nil) }
        let softImg = tallComposition(cg, stretched: stretched, sigmas: blurSigmas.map { $0 * 1.6 },
                                      W: W, H: H, coverH: coverH, bot: bot, bandH: bandH)
        return (normal, softImg)
    }

    /// Compone la portada pegada abajo + extension con los niveles de desenfoque
    /// dados, paleta y sombra. La portada se dibuja igual en ambas variantes.
    private static func tallComposition(_ cg: CGImage, stretched: CGImage, sigmas: [Double],
                                        W: Int, H: Int, coverH: Int, bot: Int, bandH: Int) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: srgb, bitmapInfo: bitmapInfo) else { return nil }
        ctx.interpolationQuality = .high
        let rect = CGRect(x: 0, y: 0, width: CGFloat(W), height: CGFloat(bandH))
        let bandRect = CGRect(x: 0, y: CGFloat(coverH + bot), width: CGFloat(W), height: CGFloat(bandH))
        let base = CIImage(cgImage: stretched)
        var levels: [CGImage] = []
        for sig in sigmas {
            let b = base.clampedToExtent().applyingGaussianBlur(sigma: sig).cropped(to: rect)
            guard let o = ci.createCGImage(b, from: rect, format: .BGRA8, colorSpace: srgb) else { return nil }
            levels.append(o)
        }
        ctx.draw(stretched, in: bandRect)
        for (i, lv) in levels.enumerated() {
            let (a, b) = blurBands[i]
            if let m = rampMask(width: W, height: bandH, from: a, to: b) {
                ctx.saveGState(); ctx.clip(to: bandRect, mask: m); ctx.draw(lv, in: bandRect); ctx.restoreGState()
            }
        }
        // paleta global de la portada al 18 % (colores armónicos hacia arriba)
        var amb = CIImage(cgImage: cg).transformed(by: CGAffineTransform(scaleX: CGFloat(W) / CGFloat(cg.width),
                                                                         y: CGFloat(bandH) / CGFloat(cg.height)))
        amb = amb.clampedToExtent().applyingGaussianBlur(sigma: 60).cropped(to: rect)
        if let ambCG = ci.createCGImage(amb, from: rect, format: .BGRA8, colorSpace: srgb),
           let m = rampMask(width: W, height: bandH, from: 0, to: 1) {
            ctx.saveGState(); ctx.clip(to: bandRect, mask: m); ctx.setAlpha(0.18)
            ctx.draw(ambCG, in: bandRect); ctx.restoreGState()
        }
        // oscurecer hacia arriba (reloj legible)
        ctx.saveGState(); ctx.clip(to: bandRect)
        if let g = CGGradient(colorsSpace: srgb,
                             colors: [UIColor.black.withAlphaComponent(0).cgColor,
                                      UIColor.black.withAlphaComponent(0.40).cgColor] as CFArray,
                             locations: [0, 1]) {
            ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: CGFloat(coverH + bot)), end: CGPoint(x: 0, y: CGFloat(H)), options: [])
        }
        ctx.restoreGState()
        // borde inferior (8 px con la última fila) y portada
        if let last = cg.cropping(to: CGRect(x: 0, y: cg.height - 1, width: cg.width, height: 1)) {
            ctx.draw(last, in: CGRect(x: 0, y: 0, width: CGFloat(W), height: CGFloat(bot)))
        }
        ctx.draw(cg, in: CGRect(x: 0, y: CGFloat(bot), width: CGFloat(W), height: CGFloat(coverH)))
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
            // Sin movimiento del album: la extension respira entre dos niveles de
            // suavidad (cruce lento) y el encuadre queda fijo.
            ctx.draw(L.ext, in: CGRect(origin: .zero, size: size))
            let a = CGFloat(0.45 * e)
            if a > 0.002, let softImg = L.extSoft {
                ctx.setAlpha(a)
                ctx.draw(softImg, in: CGRect(origin: .zero, size: size))
                ctx.setAlpha(1)
            }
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
        guard let L = ArtworkComposer.layers(for: image, size: size, soft: mode == .tall) else { return }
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
                AVVideoAverageBitRateKey: mode == .tall ? 3_500_000 : 2_500_000,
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
