import AVFoundation
import UIKit
import Vision

// Genera el clip de vídeo local que pide MPMediaItemAnimatedArtwork (iOS 26+)
// desde la portada estática. En vertical la portada va pegada abajo y arriba se
// extiende con un fade detallado de sus propias filas superiores: exacto en la
// costura y disolviéndose con desenfoque progresivo (más difuso cuanto más lejos), colores
// que siguen la paleta de la portada y oscurecido hacia arriba para que el reloj
// se lea limpio (el sistema muestra el clip a pantalla completa en el Lock). El
// bucle (e = 0→1→0) cierra sin salto. Se genera una vez por portada y se cachea:
//   art-<hash>_1x1v3.mp4  (720x720)
//   art-<hash>_3x4v3.mp4  (720x960)

enum ArtworkMode { case square, tall }

enum ArtworkComposer {
    static let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    static let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    struct Layers { let cover: CGImage; let ext: CGImage; let extSoft: CGImage?; let fullBleed: Bool; let anchorX: CGFloat; let anchorY: CGFloat; let zoomFactor: CGFloat }
    private static let ci = CIContext()
    private static let ciSoft = CIContext(options: [.useSoftwareRenderer: true])
    /// Flag de ciclo de vida para no generar en segundo plano (GPU revocada mataria la app).
    private static let bgLock = NSLock()
    private static var _backgrounded = false
    static var isBackgrounded: Bool { bgLock.lock(); defer { bgLock.unlock() }; return _backgrounded }
    static func setBackgrounded(_ v: Bool) { bgLock.lock(); _backgrounded = v; bgLock.unlock() }
    /// Decision de recorte memoizada por hash de la miniatura + modo: el mismo
    /// bundle de Vision no se repite entre JPEG, clips y previews.
    private static let cropCache: NSCache<NSString, NSString> = {
        let c = NSCache<NSString, NSString>()
        c.countLimit = 64
        return c
    }()
    private static let blurSigmas: [Double] = [10, 24, 48, 72]
    private static let blurBands: [(CGFloat, CGFloat)] = [(0.0, 0.36), (0.20, 0.56), (0.44, 0.82), (0.68, 1.0)]

    private static func normalized(_ image: UIImage) -> CGImage? {
        let f = UIGraphicsImageRendererFormat.default(); f.scale = 1; f.opaque = true
        var size = image.size
        let longest = max(size.width, size.height)
        if longest > 2048 {
            let sc = 2048 / longest
            size = CGSize(width: (size.width * sc).rounded(), height: (size.height * sc).rounded())
        }
        return UIGraphicsImageRenderer(size: size, format: f).image { ctx in ctx.cgContext.interpolationQuality = .high; image.draw(in: CGRect(origin: .zero, size: size)) }.cgImage
    }

    static func layers(for image: UIImage, size: CGSize, soft: Bool = true, fullBleed: Bool = false) -> Layers? {
        // Cuadrado: portada a pantalla completa con zoom suave.
        // Vertical (Lock): composicion extendida horneada una sola vez (dos
        // variantes de suavidad para el respiro lento); el album no se mueve.
        // `soft: false` omite la segunda variante: la preview solo usa la primera.
        guard let cg = normalized(image) else { return nil }
        if size.height > size.width {
            if fullBleed {
                // Modo B inteligente: recorte por importancia; si no hay ventana
                // segura (texto/logos en ambos bordes), cae a la composicion entera.
                let dec = smartCrop(cg, targetAspect: size.width / size.height)
                if dec.useFull, let fb = aspectFill(cg, size: size, offX: dec.offX, offY: dec.offY) {
                    return Layers(cover: fb, ext: fb, extSoft: nil, fullBleed: true, anchorX: dec.ax, anchorY: dec.ay, zoomFactor: dec.zoom)
                }
                guard let pair = extendedTall(cg, size: size, soft: false, neutral: true) else { return nil }
                return Layers(cover: cg, ext: pair.ext, extSoft: pair.soft, fullBleed: false, anchorX: 0.5, anchorY: 0.5, zoomFactor: 1)
            }
            // Sin composicion vertical valida: nil (antes se devolvia la portada cuadrada y se estiraba a 3:4).
            guard let pair = extendedTall(cg, size: size, soft: soft) else { return nil }
            return Layers(cover: cg, ext: pair.ext, extSoft: pair.soft, fullBleed: false, anchorX: 0.5, anchorY: 0.5, zoomFactor: 1)
        }
        return Layers(cover: cg, ext: cg, extSoft: nil, fullBleed: false, anchorX: 0.5, anchorY: 0.5, zoomFactor: 1)
    }

    /// Máscara vertical lineal: negro abajo (`from`) → blanco arriba (`to`).
    /// Como d=0 es la costura (abajo) y d=1 el extremo lejano (arriba), el
    /// gradiente va de y=h*from a y=h*to: los niveles de desenfoque entran con
    /// la distancia, y la mezcla de paleta solo actúa lejos del álbum.
    private static var maskCache: [String: CGImage] = [:]
    private static let maskLock = NSLock()

    private static func rampMask(width: Int, height: Int, from: CGFloat, to: CGFloat) -> CGImage? {
        let maskKey = "\(width)x\(height)x\(from)x\(to)"
        maskLock.lock(); let maskHit = maskCache[maskKey]; maskLock.unlock()
        if let maskHit { return maskHit }
        let gray = CGColorSpaceCreateDeviceGray()
        guard from < to,
              let m = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                space: gray, bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let g = CGGradient(colorsSpace: gray,
                                 colors: [CGColor(gray: 0, alpha: 1), CGColor(gray: 0.156, alpha: 1), CGColor(gray: 0.5, alpha: 1), CGColor(gray: 0.844, alpha: 1), CGColor(gray: 1, alpha: 1)] as CFArray,
                                 locations: [0, 0.25, 0.5, 0.75, 1]) else { return nil }
        let h = CGFloat(height)
        m.drawLinearGradient(g, start: CGPoint(x: 0, y: h * from), end: CGPoint(x: 0, y: h * to),
                             options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        guard let made = m.makeImage() else { return nil }
        maskLock.lock(); maskCache[maskKey] = made; maskLock.unlock()
        return made
    }

    /// Aspect-fill al tamaño dado con recorte desde (offX, offY) en píxeles de
    /// la fuente (modo B). Sin offsets, centrado.
    private static func aspectFill(_ cg: CGImage, size: CGSize, offX: CGFloat = -1, offY: CGFloat = -1) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height),
                                  bitsPerComponent: 8, bytesPerRow: 0, space: srgb, bitmapInfo: bitmapInfo) else { return nil }
        ctx.interpolationQuality = .high
        let sc = max(size.width / CGFloat(max(1, cg.width)), size.height / CGFloat(max(1, cg.height)))
        let w = CGFloat(cg.width) * sc, h = CGFloat(cg.height) * sc
        let ovX = max(0, w - size.width), ovY = max(0, h - size.height)
        let cx = offX >= 0 ? offX * sc : ovX / 2
        let cy = offY >= 0 ? offY * sc : ovY / 2
        // X: recortar más por la izquierda desplaza la imagen a la izquierda.
        // Y (contexto bottom-up): recortar más por arriba desplaza la imagen abajo.
        ctx.draw(cg, in: CGRect(x: -cx, y: cy + size.height - h, width: w, height: h))
        return ctx.makeImage()
    }

    /// Mapas de Vision para el recorte: heatmaps de saliency (atencion 0.7 +
    /// objectness 0.3, buferes 64/68px remuestreados a la rejilla), cajas
    /// salientes como suelo y caras como suelo alto con su union en X.
    /// nil si Vision falla: el llamador sigue con el mapa de gradiente.
    private static func visionMaps(_ cg: CGImage, tw: Int, th: Int) -> (grid: [Float], boxesX: [CGRect], heatMax: Float)? {
        let src: CGImage
        let longest = max(CGFloat(max(1, cg.width)), CGFloat(max(1, cg.height)))
        if longest > 768 {
            let sc = 768 / longest
            let w = max(1, Int((CGFloat(cg.width) * sc).rounded())), h = max(1, Int((CGFloat(cg.height) * sc).rounded()))
            guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: srgb, bitmapInfo: bitmapInfo) else { return nil }
            ctx.interpolationQuality = .high
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            guard let sm = ctx.makeImage() else { return nil }
            src = sm
        } else { src = cg }
        let att = VNGenerateAttentionBasedSaliencyImageRequest()
        att.revision = VNGenerateAttentionBasedSaliencyImageRequestRevision1
        let obj = VNGenerateObjectnessBasedSaliencyImageRequest()
        obj.revision = VNGenerateObjectnessBasedSaliencyImageRequestRevision1
        let face = VNDetectFaceRectanglesRequest()
        if let rev = VNDetectFaceRectanglesRequest.supportedRevisions.max() { face.revision = rev }
        let textReq = VNRecognizeTextRequest()
        textReq.revision = VNRecognizeTextRequestRevision3
        textReq.recognitionLevel = .accurate
        textReq.usesLanguageCorrection = false
        textReq.minimumTextHeight = 0.025
        let human = VNDetectHumanRectanglesRequest()
        human.revision = VNDetectHumanRectanglesRequestRevision2
        let handler = VNImageRequestHandler(cgImage: src, orientation: .up, options: [:])
        do { try handler.perform([att, obj, face]) } catch { return nil }
        do { try handler.perform([textReq, human]) } catch { }
        guard let ao = att.results?.first as? VNSaliencyImageObservation else { return nil }
        var grid = heatGrid(ao.pixelBuffer, tw: tw, th: th) ?? [Float](repeating: 0, count: tw * th)
        if let oo = obj.results?.first as? VNSaliencyImageObservation, let og = heatGrid(oo.pixelBuffer, tw: tw, th: th) {
            for i in grid.indices { grid[i] = 0.7 * grid[i] + 0.3 * og[i] }
        }
        let heatMax = grid.max() ?? 0
        func rasterize(_ rect: CGRect, _ value: Float) {
            let x0 = max(0, Int(rect.minX * CGFloat(tw))), x1 = min(tw, Int((rect.maxX * CGFloat(tw)).rounded()))
            let y0 = max(0, Int(rect.minY * CGFloat(th))), y1 = min(th, Int((rect.maxY * CGFloat(th)).rounded()))
            guard x1 > x0, y1 > y0 else { return }
            for gy in y0..<y1 { for gx in x0..<x1 { let i = gy * tw + gx; if value > grid[i] { grid[i] = value } } }
        }
        for box in ao.salientObjects ?? [] { rasterize(box.boundingBox, 0.8 * Float(box.confidence)) }
        if let oo = obj.results?.first as? VNSaliencyImageObservation {
            for box in oo.salientObjects ?? [] { rasterize(box.boundingBox, 0.8 * Float(box.confidence)) }
        }
        var boxes: [CGRect] = []
        for f in face.results ?? [] {
            let b = f.boundingBox
            let ex = max(0, b.minX - b.width * 0.25), ey = max(0, b.minY - b.height * 0.2)
            let e = CGRect(x: ex, y: ey, width: min(1 - ex, b.width * 1.5), height: min(1 - ey, b.height * 1.6))
            rasterize(e, 0.85)
            boxes.append(b)
        }
        for obs in textReq.results ?? [] {
            guard let cand = try? obs.topCandidates(1).first, cand.confidence >= 0.3 else { continue }
            let b = obs.boundingBox
            let e = CGRect(x: max(0, b.minX - b.width * 0.06), y: max(0, b.minY - b.height * 0.06),
                           width: min(1, b.width * 1.12), height: min(1, b.height * 1.12))
            rasterize(e, min(0.95, 0.45 + 1.5 * sqrt(Float(b.width * b.height))))
            boxes.append(b)
        }
        for h in human.results ?? [] where h.confidence >= 0.3 {
            let b = h.boundingBox
            let e = CGRect(x: max(0, b.minX - b.width * 0.10), y: max(0, b.minY - b.height * 0.05),
                           width: min(1, b.width * 1.2), height: min(1, b.height * 1.15))
            rasterize(e, 0.80)
            boxes.append(b)
        }
        return (grid, boxes, heatMax)
    }

    private static func heatGrid(_ pb: CVPixelBuffer, tw: Int, th: Int) -> [Float]? {
        guard CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_OneComponent32Float else { return nil }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), bpr = CVPixelBufferGetBytesPerRow(pb)
        guard w > 0, h > 0 else { return nil }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        var out = [Float](repeating: 0, count: tw * th)
        for gy in 0..<th { for gx in 0..<tw {
            let nx = (Float(gx) + 0.5) / Float(tw)
            let ny = (Float(gy) + 0.5) / Float(th) // rejilla con origen abajo (como el contexto CG)
            let hx = min(w - 1, max(0, Int(nx * Float(w))))
            let hyRaw = min(h - 1, max(0, Int(ny * Float(h))))
            let hy = h - 1 - hyRaw // el buffer de Vision va fila superior primero; la rejilla, al reves
            out[gy * tw + gx] = base.advanced(by: hy * bpr + hx * 4).assumingMemoryBound(to: Float.self).pointee
        } }
        return out
    }

    /// Recorte inteligente (modo B): mapa de importancia (gradiente^1.5 +
    /// desviación + saturación×gradiente) sobre una miniatura de 96 px,
    /// difuminado radio 2; se elige la ventana de menor coste (importancia
    /// perdida + corte en bordes + prioridad al centro). Si ninguna ventana
    /// conserva lo esencial (texto/logos en ambos bordes), useFull=false y
    /// el llamador cae a la composición entera. Función pura de los píxeles:
    /// clip, JPEG y previews coinciden siempre.
    private static func smartCrop(_ cg: CGImage, targetAspect: CGFloat) -> (offX: CGFloat, offY: CGFloat, ax: CGFloat, ay: CGFloat, zoom: CGFloat, useFull: Bool) {
        let scw = CGFloat(max(1, cg.width)), sch = CGFloat(max(1, cg.height))
        let visW0 = min(scw, sch * targetAspect), visH0 = min(sch, scw / targetAspect)
        let centerDec = (offX: (scw - visW0) / 2, offY: (sch - visH0) / 2, ax: CGFloat(0.5), ay: CGFloat(0.5), zoom: CGFloat(1), useFull: true)
        let TW = 96
        let TH = max(16, Int((CGFloat(TW) * sch / scw).rounded()))
        guard let ctx = CGContext(data: nil, width: TW, height: TH, bitsPerComponent: 8, bytesPerRow: TW * 4,
                                  space: srgb, bitmapInfo: bitmapInfo), let data = ctx.data else { return centerDec }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: TW, height: TH))
        let px = data.bindMemory(to: UInt8.self, capacity: TW * TH * 4)
        var ys = [Float](repeating: 0, count: TW * TH)
        var mean: Float = 0
        for y in 0..<TH { for x in 0..<TW {
            let i = (y * TW + x) * 4
            let v = (0.299 * Float(px[i + 2]) + 0.587 * Float(px[i + 1]) + 0.114 * Float(px[i])) / 255
            ys[y * TW + x] = v; mean += v
        } }
        mean /= Float(TW * TH)
        var cropKeyStr = "\(TW)x\(TH)|\(Int(targetAspect * 1000))|"
        for i in stride(from: 0, to: ys.count, by: 16) { cropKeyStr += String(min(15, Int(ys[i] * 16)), radix: 16) }
        let cropKey = cropKeyStr as NSString
        if let hit = cropCache.object(forKey: cropKey) {
            let p = String(hit).split(separator: ",")
            if p.count == 6, let oX = Double(p[0]), let oY = Double(p[1]), let axx = Double(p[2]), let ayy = Double(p[3]), let zz = Double(p[4]), let uf = Int(p[5]) {
                return (offX: CGFloat(oX), offY: CGFloat(oY), ax: CGFloat(axx), ay: CGFloat(ayy), zoom: CGFloat(zz), useFull: uf == 1)
            }
        }
        var imp = [Float](repeating: 0, count: TW * TH)
        for y in 0..<TH { for x in 0..<TW {
            let i = y * TW + x
            let xm = max(0, x - 1), xp = min(TW - 1, x + 1), ym = max(0, y - 1), yp = min(TH - 1, y + 1)
            let g = abs(ys[y * TW + xp] - ys[y * TW + xm]) + abs(ys[yp * TW + x] - ys[ym * TW + x])
            let o = i * 4
            let r = Float(px[o + 2]), gn = Float(px[o + 1]), b = Float(px[o])
            let sat = (max(r, max(gn, b)) - min(r, min(gn, b))) / 255
            let dev = abs(ys[i] - mean)
            imp[i] = pow(g, 1.5) + 0.25 * dev * dev + 0.20 * sat * g
        } }
        var tmp = [Float](repeating: 0, count: imp.count)
        for y in 0..<TH { for x in 0..<TW { var s: Float = 0; for d in -2...2 { s += imp[y * TW + min(TW - 1, max(0, x + d))] }; tmp[y * TW + x] = s / 5 } }
        var bl = [Float](repeating: 0, count: imp.count)
        for y in 0..<TH { for x in 0..<TW { var s: Float = 0; for d in -2...2 { s += tmp[min(TH - 1, max(0, y + d)) * TW + x] }; bl[y * TW + x] = s / 5 } }
        imp = bl
        var prioBoxesX: [CGRect] = []
        if !isBackgrounded, let vm = visionMaps(cg, tw: TW, th: TH), let vMax = vm.grid.max(), vMax > 0, let gMax = imp.max(), gMax > 0 {
            let vw: Float = vm.heatMax < 0.08 ? 0 : 0.65 * min(1, vm.heatMax / 0.3)
            for i in imp.indices { imp[i] = vw * (vm.grid[i] / vMax) + (1 - vw) * (imp[i] / gMax) }
            prioBoxesX = vm.boxesX
        }
        let totalAll = imp.reduce(0, +)
        guard totalAll > 0.001 else { return centerDec }
        func pickAxis(_ sums: [Float], _ n: Int, _ win: Int, boxes: [(min: Float, max: Float)] = []) -> (off: Int, lost: Float, lostCenter: Float, stripL: Float, stripR: Float) {
            var pref = [Float](repeating: 0, count: n + 1)
            for i in 0..<n { pref[i + 1] = pref[i] + sums[i] }
            let tot = pref[n]
            guard tot > 0, win >= 1, win < n else { return (0, 0, 0, 0, 0) }
            let slack = n - win
            func lostAt(_ d: Int) -> Float { 1 - (pref[d + win] - pref[d]) / tot }
            let center = slack / 2
            var best = center, bestJ = Float.greatestFiniteMagnitude
            let avgCol = tot / Float(n)
            for dist in 0...slack {
                for cand in [center - dist, center + dist] {
                    guard cand >= 0, cand <= slack else { continue }
                    let eL = cand > 0 ? sums[cand - 1] : 0
                    let eR = cand + win < n ? sums[cand + win] : 0
                    let boundary = avgCol > 0 ? ((eL + eR) / 2) / avgCol : 0
                    let cd = slack > 0 ? abs(Float(cand) - Float(center)) / (Float(slack) / 2) : 0
                    var pen: Float = 0
                    for bx in boxes {
                        let vis = max(0, min(Float(cand + win), bx.max) - max(Float(cand), bx.min))
                        pen += 1 - vis / max(1, bx.max - bx.min)
                    }
                    let j = lostAt(cand) + 0.05 * boundary + 0.03 * cd * cd + pen
                    if j < bestJ { bestJ = j; best = cand }
                }
            }
            let stripN = max(1, n / 8)
            return (best, lostAt(best), lostAt(center), pref[stripN] / tot, (pref[n] - pref[n - stripN]) / tot)
        }
        var colSums = [Float](repeating: 0, count: TW)
        var rowSums = [Float](repeating: 0, count: TH)
        for y in 0..<TH { for x in 0..<TW { let v = imp[y * TW + x]; colSums[x] += v; rowSums[y] += v } }
        let srcAspect = scw / sch
        let winW = targetAspect < srcAspect ? min(TW, max(8, Int((CGFloat(TH) * targetAspect).rounded()))) : TW
        let winH = targetAspect > srcAspect ? min(TH, max(8, Int((CGFloat(TW) / targetAspect).rounded()))) : TH
        let axr = pickAxis(colSums, TW, winW, boxes: prioBoxesX.map { (min: Float(CGFloat($0.minX) * CGFloat(TW)), max: Float(CGFloat($0.maxX) * CGFloat(TW))) })
        let ayr = pickAxis(rowSums, TH, winH, boxes: prioBoxesX.map { (min: Float(CGFloat($0.minY) * CGFloat(TH)), max: Float(CGFloat($0.maxY) * CGFloat(TH))) })
        let lostBest = max(axr.lost, ayr.lost)
        let lostCenter = max(axr.lostCenter, ayr.lostCenter)
        let bothRich = (axr.stripL > 0.08 && axr.stripR > 0.08) || (ayr.stripL > 0.08 && ayr.stripR > 0.08)
        var retainedX: CGFloat = 1
        if !prioBoxesX.isEmpty, winW > 0 {
            var totW: CGFloat = 0, visW: CGFloat = 0
            let loN = CGFloat(axr.off) / CGFloat(TW), hiN = CGFloat(axr.off + winW) / CGFloat(TW)
            for b in prioBoxesX {
                let bw = max(0.001, b.maxX - b.minX)
                let vis = max(0, min(hiN, b.maxX) - max(loN, b.minX))
                totW += bw; visW += vis
            }
            if totW > 0 { retainedX = visW / totW }
        }
        let useFull = !(lostBest > 0.20 || (bothRich && lostBest > 0.12) || (lostCenter > 0.15 && lostBest > lostCenter - 0.02)) && retainedX >= 0.85
        guard useFull else {
            // En background no hubo Vision: no memoizar (la decision quedaria
            // envenenada para el primer plano, que si puede analizar).
            if !isBackgrounded { cropCache.setObject("\(centerDec.offX),\(centerDec.offY),0.5,0.5,1,0" as NSString, forKey: cropKey) }
            return (centerDec.offX, centerDec.offY, 0.5, 0.5, 1, false)
        }
        var axv: CGFloat = 0.5
        if winW < TW {
            var s: Float = 0, t: Float = 0
            for y in 0..<TH { for x in axr.off..<(axr.off + winW) { let v = imp[y * TW + x]; s += v * Float(x); t += v } }
            if t > 0 {
                let c = s / t
                let lo = Float(axr.off) + Float(winW) * 0.25, hi = Float(axr.off) + Float(winW) * 0.75
                axv = CGFloat((min(max(c, lo), hi) - Float(axr.off)) / Float(winW))
            }
        }
        var ayv: CGFloat = 0.5
        if winH < TH {
            var s: Float = 0, t: Float = 0
            for y in ayr.off..<(ayr.off + winH) { for x in 0..<TW { let v = imp[y * TW + x]; s += v * Float(y); t += v } }
            if t > 0 {
                let c = s / t
                let lo = Float(ayr.off) + Float(winH) * 0.25, hi = Float(ayr.off) + Float(winH) * 0.75
                // En el lienzo (bottom-up) el ancla Y se invierte respecto a la miniatura.
                ayv = 1 - CGFloat((min(max(c, lo), hi) - Float(ayr.off)) / Float(winH))
            }
        }
        var zoomF: CGFloat = 1
        func axisZoom(_ sums: [Float], _ off: Int, _ win: Int) -> CGFloat {
            guard win > 0, win < sums.count else { return 1 }
            var pref = [Float](repeating: 0, count: sums.count + 1)
            for i in 0..<sums.count { pref[i + 1] = pref[i] + sums[i] }
            let vis = pref[off + win] - pref[off]
            guard vis > 0 else { return 1 }
            let band = max(1, win * 3 / 100)
            let edge = (pref[off + band] - pref[off]) + (pref[off + win] - pref[off + win - band])
            return edge / vis > 0.12 ? 0.3 : 1
        }
        if winW < TW { zoomF = min(zoomF, axisZoom(colSums, axr.off, winW)) }
        if winH < TH { zoomF = min(zoomF, axisZoom(rowSums, ayr.off, winH)) }
        let result = (offX: CGFloat(axr.off) / CGFloat(TW) * scw, offY: CGFloat(ayr.off) / CGFloat(TH) * sch, ax: axv, ay: ayv, zoom: zoomF, useFull: true)
        if !isBackgrounded { cropCache.setObject("\(result.offX),\(result.offY),\(result.ax),\(result.ay),\(result.zoom),1" as NSString, forKey: cropKey) }
        return result
    }

    private static func blurred(_ img: CGImage, sigma: Double) -> CGImage? {
        let rect = CGRect(x: 0, y: 0, width: img.width, height: img.height)
        let b = CIImage(cgImage: img).clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: rect)
        return ci.createCGImage(b, from: rect, format: .BGRA8, colorSpace: srgb)
    }

    /// Portada pegada abajo; arriba, los colores siguen en un fade detallado:
    /// promedio por columna de las filas superiores con ventana creciente
    /// (exacto en la costura, disolviéndose lejos), desenfoque progresivo,
    /// mezcla de paleta y oscurecido para el reloj. Sin espejo ni filas estiradas.
    private static func extendedTall(_ cg: CGImage, size: CGSize, soft: Bool, neutral: Bool = false) -> (ext: CGImage, soft: CGImage?)? {
        let W = Int(size.width), H = Int(size.height)
        let coverH = Int((CGFloat(cg.height) * size.width / CGFloat(max(1, cg.width))).rounded())
        guard coverH >= 2 else { return nil }
        if coverH >= H - 8 { // con 1..8 px de margen bandH <= 0 y se caia al fallback estirado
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

        // 2) extension como fade detallado: cada fila destino es el promedio por
        //    columna de las primeras w(k) filas (w crece ~k^2 desde la costura):
        //    el color sigue hacia arriba y el detalle se disuelve sin estirar
        //    filas concretas ni espejar formas. Ventana deslizante: O(W) por fila.
        let L = max(8.0, 0.07 * Double(coverH))
        let topRows = min(coverH, max(2, Int(Double(coverH) * 0.20)))
        var far = [Double](repeating: 0, count: stride)
        for y in 0..<topRows { for i in 0..<stride { far[i] += Double(cp[y * stride + i]) } }
        for i in 0..<stride { far[i] /= Double(topRows) }
        // Levantar el fondo lejano si es casi negro (retratos oscuros): hacia la media de la portada.
        var farLum = 0.0, farCnt = 0
        for i in Swift.stride(from: 0, to: stride, by: 4) { farLum += 0.299 * far[i + 2] + 0.587 * far[i + 1] + 0.114 * far[i]; farCnt += 1 }
        farLum /= Double(max(1, farCnt))
        if farLum < 46 {
            var meanRGB = [Double](repeating: 0, count: 4)
            var mCnt = 0
            for y in Swift.stride(from: 0, to: coverH, by: 4) { for i in 0..<stride { meanRGB[i % 4] += Double(cp[y * stride + i]) }; mCnt += 1 }
            if mCnt > 0 {
                for c in 0..<4 { meanRGB[c] /= Double(mCnt) }
                let alpha = min(0.7, (46 - farLum) / 46 * 0.8 + 0.15)
                for i in 0..<stride where i % 4 != 3 { far[i] = far[i] * (1 - alpha) + meanRGB[i % 4] * alpha }
            }
        }
        // Tendencia vertical (gradientes suaves sin texto): continuar la
        // pendiente desde la costura con decaimiento en vez de replicar filas.
        var topEdgeEnergy2 = 0.0
        var topEdgeCnt2 = 0
        for y in 0..<topRows {
            for x in 0..<(W - 1) {
                let i0 = y * stride + x * 4, i1 = i0 + 4
                let l0 = 0.299 * Double(cp[i0 + 2]) + 0.587 * Double(cp[i0 + 1]) + 0.114 * Double(cp[i0])
                let l1 = 0.299 * Double(cp[i1 + 2]) + 0.587 * Double(cp[i1 + 1]) + 0.114 * Double(cp[i1])
                topEdgeEnergy2 += abs(l1 - l0); topEdgeCnt2 += 1
            }
        }
        let smoothTop = topEdgeCnt2 > 0 && topEdgeEnergy2 / Double(topEdgeCnt2) <= 16
        var topV = [Double](repeating: 0, count: stride)
        var slopeV = [Double](repeating: 0, count: stride)
        if smoothTop {
            let y8 = min(coverH - 1, 8)
            for i in 0..<stride {
                topV[i] = Double(cp[i])
                slopeV[i] = max(-4, min(4, (Double(cp[y8 * stride + i]) - Double(cp[i])) / Double(max(1, y8))))
            }
            for i in 0..<stride where i % 4 != 3 {
                let asym = topV[i] - slopeV[i] * 55.0 * (1.0 - exp(-Double(bandH) / 55.0))
                far[i] = max(0, min(255, asym))
            }
        }
        guard let sctx = CGContext(data: nil, width: W, height: bandH, bitsPerComponent: 8, bytesPerRow: stride,
                                   space: srgb, bitmapInfo: bitmapInfo), let sdata = sctx.data else { return nil }
        let sp = sdata.bindMemory(to: UInt8.self, capacity: stride * bandH)
        let maxW = min(coverH, max(2, Int(Double(coverH) * 0.45)))
        var sums = [Float](repeating: 0, count: stride)
        var curW = 0
        // De la costura hacia arriba: la ventana solo crece (k aumenta con el bucle).
        for y in (0..<bandH).reversed() { // la variable local `stride` sombrea a stride(from:...)
            let k = Double(bandH - 1 - y)                           // distancia a la costura
            let wdt = min(maxW, 1 + Int(k * k / (2 * L)))
            while curW < wdt {
                let rowOff = curW * stride
                for i in 0..<stride { sums[i] += Float(cp[rowOff + i]) }
                curW += 1
            }
            let scale = Float(1.0 / Double(wdt))
            let x = min(max((k - 0.8 * L) / (2.2 * L), 0), 1), wf = x * x * (3 - 2 * x)
            let tk = Double(k)
            let trendW: Double = smoothTop ? { let u = min(max((tk - 40) / 80, 0), 1); let s = u * u * (3 - 2 * u); return 1 - s }() : 0
            for i in 0..<stride {
                let avg = Double(sums[i] * scale)
                var v = avg * (1 - wf) + far[i] * wf
                if smoothTop, trendW > 0 {
                    let trendV = topV[i] - slopeV[i] * 55.0 * (1.0 - exp(-tk / 55.0))
                    v = trendV * trendW + v * (1 - trendW)
                }
                sp[y * stride + i] = UInt8(max(0, min(255, v)))
            }
        }
        guard let stretchedRaw = sctx.makeImage() else { return nil }
        var stretched = stretchedRaw
        // Texto arriba (mucha energia de borde horizontal): fundir la extension
        // en horizontal para que el titulo no se duplique en fantasma.
        var edgeEnergy = 0.0
        var edgeCnt = 0
        for y in 0..<topRows {
            for x in 0..<(W - 1) {
                let i0 = y * stride + x * 4, i1 = i0 + 4
                let l0 = 0.299 * Double(cp[i0 + 2]) + 0.587 * Double(cp[i0 + 1]) + 0.114 * Double(cp[i0])
                let l1 = 0.299 * Double(cp[i1 + 2]) + 0.587 * Double(cp[i1 + 1]) + 0.114 * Double(cp[i1])
                edgeEnergy += abs(l1 - l0); edgeCnt += 1
            }
        }
        if edgeCnt > 0, edgeEnergy / Double(edgeCnt) > 16 {
            let sw = max(1, W / 4)
            if let sctx2 = CGContext(data: nil, width: sw, height: bandH, bitsPerComponent: 8, bytesPerRow: sw * 4, space: srgb, bitmapInfo: bitmapInfo) {
                sctx2.interpolationQuality = .high
                sctx2.draw(stretchedRaw, in: CGRect(x: 0, y: 0, width: sw, height: bandH))
                if let small = sctx2.makeImage(), let bigCtx = CGContext(data: nil, width: W, height: bandH, bitsPerComponent: 8, bytesPerRow: stride, space: srgb, bitmapInfo: bitmapInfo) {
                    bigCtx.interpolationQuality = .high
                    bigCtx.draw(small, in: CGRect(x: 0, y: 0, width: W, height: bandH))
                    if let smeared = bigCtx.makeImage() { stretched = smeared }
                }
            }
        }

        // 3) dos composiciones: normal y una mas suave (el "respiro" del Lock
        //    cruza entre ambas; la portada es identica en las dos, no se mueve).
        guard let normal = tallComposition(cg, stretched: stretched, sigmas: blurSigmas,
                                           W: W, H: H, coverH: coverH, bot: bot, bandH: bandH, neutral: neutral) else { return nil }
        if !soft { return (normal, nil) }
        let softImg = tallComposition(cg, stretched: stretched, sigmas: blurSigmas.map { $0 * 1.6 },
                                      W: W, H: H, coverH: coverH, bot: bot, bandH: bandH, neutral: neutral)
        return (normal, softImg)
    }

    /// Compone la portada pegada abajo + extension con los niveles de desenfoque
    /// dados, paleta y sombra. La portada se dibuja igual en ambas variantes.
    private static func tallComposition(_ cg: CGImage, stretched: CGImage, sigmas: [Double],
                                        W: Int, H: Int, coverH: Int, bot: Int, bandH: Int, neutral: Bool = false) -> CGImage? {
        let ciCtx = isBackgrounded ? ciSoft : ci
        guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: srgb, bitmapInfo: bitmapInfo) else { return nil }
        ctx.interpolationQuality = .high
        let rect = CGRect(x: 0, y: 0, width: CGFloat(W), height: CGFloat(bandH))
        let bandRect = CGRect(x: 0, y: CGFloat(coverH + bot), width: CGFloat(W), height: CGFloat(bandH))
        let base = CIImage(cgImage: stretched)
        var levels: [CGImage] = []
        for sig in sigmas {
            if sig >= 8 {
                // Los desenfoques fuertes a media resolucion: al ampliarlos con
                // interpolacion alta el resultado es el mismo y va mucho mas rapido.
                let hw = max(1, W / 2), hh = max(1, bandH / 2)
                let smallRect = CGRect(x: 0, y: 0, width: hw, height: hh)
                let b = base.transformed(by: CGAffineTransform(scaleX: 0.5, y: 0.5)).clampedToExtent().applyingGaussianBlur(sigma: sig * 0.5).cropped(to: smallRect)
                guard let o = ciCtx.createCGImage(b, from: smallRect, format: .BGRA8, colorSpace: srgb) else { return nil }
                levels.append(o)
            } else {
                let b = base.clampedToExtent().applyingGaussianBlur(sigma: sig).cropped(to: rect)
                guard let o = ciCtx.createCGImage(b, from: rect, format: .BGRA8, colorSpace: srgb) else { return nil }
                levels.append(o)
            }
        }
        ctx.draw(stretched, in: bandRect)
        for (i, lv) in levels.enumerated() {
            let (a, b) = blurBands[i]
            if let m = rampMask(width: W, height: bandH, from: a, to: b) {
                ctx.saveGState(); ctx.clip(to: bandRect, mask: m); ctx.draw(lv, in: bandRect); ctx.restoreGState()
            }
        }
        if !neutral {
        // paleta global de la portada al 18 % (colores armónicos hacia arriba),
        // calculada en miniatura: con sigma 60 el detalle fino no existe.
        let pw = max(8, W / 8), ph = max(8, bandH / 8)
        var amb = CIImage(cgImage: cg).transformed(by: CGAffineTransform(scaleX: CGFloat(pw) / CGFloat(cg.width),
                                                                         y: CGFloat(ph) / CGFloat(cg.height)))
        amb = amb.clampedToExtent().applyingGaussianBlur(sigma: 7.5).cropped(to: CGRect(x: 0, y: 0, width: pw, height: ph))
        if let ambCG = ciCtx.createCGImage(amb, from: CGRect(x: 0, y: 0, width: pw, height: ph), format: .BGRA8, colorSpace: srgb),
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
        }
        // borde inferior (8 px con la última fila) y portada
        if let last = cg.cropping(to: CGRect(x: 0, y: cg.height - 1, width: cg.width, height: 1)) {
            ctx.draw(last, in: CGRect(x: 0, y: 0, width: CGFloat(W), height: CGFloat(bot)))
        }
        ctx.draw(cg, in: CGRect(x: 0, y: CGFloat(bot), width: CGFloat(W), height: CGFloat(coverH)))
        // Pluma (modo A): la extension difuminada se solapa sobre el borde
        // superior de la portada con rampa alfa suave para disolver la costura.
        let featherH = min(bandH, Int(CGFloat(coverH) * 0.12))
        if featherH > 2, !levels.isEmpty, let m = rampMask(width: W, height: featherH, from: 0, to: 1) {
            let strip = CGRect(x: 0, y: CGFloat(bot + coverH - featherH), width: CGFloat(W), height: CGFloat(featherH))
            ctx.saveGState(); ctx.clip(to: strip, mask: m)
            let esc = CGFloat(levels[0].width) / CGFloat(max(1, W))
            if let stripImg = levels[0].cropping(to: CGRect(x: 0, y: CGFloat(bandH - featherH) * esc, width: CGFloat(levels[0].width), height: CGFloat(featherH) * esc)) {
                ctx.draw(stripImg, in: strip)
            }
            ctx.restoreGState()
        }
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
            if L.fullBleed {
                // Modo B estatico: sin zoom ni cruce (sin movimiento ni cambio de brillo).
                ctx.draw(L.ext, in: CGRect(origin: .zero, size: size))
            } else {
                // Sin movimiento del album: la extension respira entre dos niveles de
                // suavidad (cruce lento) y el encuadre queda fijo.
                ctx.draw(L.ext, in: CGRect(origin: .zero, size: size))
                let a = CGFloat(0.45 * e)
                if a > 0.002, let softImg = L.extSoft {
                    ctx.setAlpha(a)
                    ctx.draw(softImg, in: CGRect(origin: .zero, size: size))
                    ctx.setAlpha(1)
                }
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
    static func makeClips(image: UIImage, hash: String, dir: URL, fullBleed: Bool = false, onTallDone: (() -> Void)? = nil) {
        if ArtworkComposer.isBackgrounded { return }
        render(image: image, size: CGSize(width: 720, height: 960), mode: .tall, fullBleed: fullBleed,
               out: dir.appendingPathComponent("art-\(hash)_3x4v6\(fullBleed ? "b" : "a").mp4"))
        onTallDone?() // el vertical es el que se ve en el Lock: publicar ya, sin esperar al cuadrado
        if ArtworkComposer.isBackgrounded { return }
        render(image: image, size: CGSize(width: 720, height: 720), mode: .square,
               out: dir.appendingPathComponent("art-\(hash)_1x1v3.mp4"))
    }

    private static func render(image: UIImage, size: CGSize, mode: ArtworkMode, fullBleed: Bool = false, out: URL) {
        if ArtworkComposer.isBackgrounded { return }
        let fm = FileManager.default
        if fm.fileExists(atPath: out.path) { return }
        guard let L = ArtworkComposer.layers(for: image, size: size, soft: mode == .tall, fullBleed: fullBleed) else { return }
        let tmpOut = out.deletingLastPathComponent().appendingPathComponent(out.lastPathComponent + ".tmp-" + UUID().uuidString + ".mp4")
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
                AVVideoAverageBitRateKey: mode == .tall ? 5_000_000 : 2_500_000,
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

        let fps = 12, frames = fps * 5 // el respiro es lento: 12 fps sobran y el clip se genera en la mitad de tiempo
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
        writer.finishWriting { [writer] in
            _ = writer // retenerlo hasta que el sistema confirme el fin: soltarlo antes puede colgar el pipeline
            sem.signal()
        }
        if sem.wait(timeout: .now() + 10) == .timedOut {
            writer.cancelWriting()
            if sem.wait(timeout: .now() + 20) == .timedOut { return }
        }
        if writer.status == .completed && written == frames && !abort {
            try? fm.removeItem(at: out); try? fm.moveItem(at: tmpOut, to: out)
        } else { try? fm.removeItem(at: tmpOut) }
    }
}
