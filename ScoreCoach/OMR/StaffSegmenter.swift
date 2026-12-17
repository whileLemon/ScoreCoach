import UIKit
import Vision
import CoreImage

/// 一条被切出来的乐谱行（system）：可能包含一行或两行五线谱
struct StaffSystem: Identifiable {
    let id = UUID()
    let index: Int
    let image: UIImage
    /// 在原图中的归一化纵向范围，便于调试与回显
    let normalizedRect: CGRect
}

extension UIImage {
    func normalizedUp() -> UIImage {
        if imageOrientation == .up { return self }
        guard let cg = cgImage else { return self }
        let raw = CGSize(width: cg.width, height: cg.height)
        let swaps: [UIImage.Orientation] = [.left, .leftMirrored, .right, .rightMirrored]
        let target = swaps.contains(imageOrientation) ? CGSize(width: raw.height, height: raw.width) : raw

        let format = UIGraphicsImageRendererFormat.default()
        // 相册原图有 1200 万像素，用屏幕 scale(3x) 渲染会瞬间吃掉几百 MB 内存
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: target, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: target))
            draw(in: CGRect(origin: .zero, size: target))
        }
    }

    func resized(maxWidth: CGFloat) -> UIImage {
        guard size.width > maxWidth, size.width > 0 else { return self }
        let scale = maxWidth / size.width
        let target = CGSize(width: maxWidth, height: (size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: target, format: format)
        return renderer.image { _ in
            draw(in: CGRect(origin: .zero, size: target))
        }
    }
}

/// 相册照片是随手拍的，可能歪斜、带桌面背景；用 Vision 找纸张四角并做透视校正
enum DocumentCorrector {
    static func corrected(_ image: UIImage) -> UIImage {
        guard let cg = image.cgImage else { return image }
        let request = VNDetectDocumentSegmentationRequest()
        let handler = VNImageRequestHandler(cgImage: cg, orientation: .up, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return image
        }
        guard let observation = request.results?.first, observation.confidence > 0.5 else {
            return image
        }

        let w = CGFloat(cg.width)
        let h = CGFloat(cg.height)
        func scaled(_ point: CGPoint) -> CGPoint {
            CGPoint(x: point.x * w, y: point.y * h)
        }
        let tl = scaled(observation.topLeft)
        let tr = scaled(observation.topRight)
        let bl = scaled(observation.bottomLeft)
        let br = scaled(observation.bottomRight)

        let quadArea = polygonArea([tl, tr, br, bl])
        let imageArea = w * h
        guard quadArea > imageArea * 0.25, quadArea <= imageArea * 1.05 else { return image }

        guard let filter = CIFilter(name: "CIPerspectiveCorrection") else { return image }
        filter.setValue(CIImage(cgImage: cg), forKey: kCIInputImageKey)
        filter.setValue(CIVector(x: tl.x, y: tl.y), forKey: "inputTopLeft")
        filter.setValue(CIVector(x: tr.x, y: tr.y), forKey: "inputTopRight")
        filter.setValue(CIVector(x: bl.x, y: bl.y), forKey: "inputBottomLeft")
        filter.setValue(CIVector(x: br.x, y: br.y), forKey: "inputBottomRight")

        guard let output = filter.outputImage else { return image }
        let context = CIContext(options: nil)
        guard let outCG = context.createCGImage(output, from: output.extent) else { return image }
        return UIImage(cgImage: outCG, scale: 1, orientation: .up)
    }

    private static func polygonArea(_ points: [CGPoint]) -> CGFloat {
        var area: CGFloat = 0
        for index in points.indices {
            let a = points[index]
            let b = points[(index + 1) % points.count]
            area += a.x * b.y - b.x * a.y
        }
        return abs(area) / 2
    }
}

enum StaffSegmenter {

    struct LineCandidate {
        var centerY: Double
        var thickness: Int
    }

    struct Staff {
        var top: Double
        var bottom: Double
        var spacing: Double
    }

    struct System {
        var top: Double
        var bottom: Double
        var spacing: Double
    }

    struct GrayImage {
        var pixels: [UInt8]
        var width: Int
        var height: Int
    }

    /// 把整页乐谱切成单独的行图，用于逐行送多模态模型
    static func systems(from image: UIImage) -> [StaffSystem] {
        systemsWithDiagnostics(from: image).systems
    }

    /// 同时告诉调用方是否用到了兜底切法，便于排查识别不准的原因
    static func systemsWithDiagnostics(from image: UIImage) -> (systems: [StaffSystem], usedFallback: Bool) {
        let normalized = image.normalizedUp()
        guard normalized.size.width > 1, normalized.size.height > 1 else { return ([], false) }

        // 相册照片：先做纸张透视校正，再做轻微倾斜校正
        let corrected = DocumentCorrector.corrected(normalized)
        let page = deskew(corrected)

        let analysis = page.resized(maxWidth: 1600)
        guard let rawGray = grayscaleBuffer(of: analysis) else {
            return (fallbackBands(from: page), true)
        }
        let gray = normalizedGray(rawGray)

        let lineSystems = staffLineSystems(page: page, analysis: analysis, gray: gray)
        let blockSystems = contentBlockSystems(page: page, analysis: analysis, gray: gray)

        // 五线谱线检测对照片的透视、阴影很敏感，容易整行漏掉；
        // 内容分块按“有墨迹的横向条带”切分，能覆盖全页。分块数更多时说明谱线漏检了。
        if blockSystems.count > lineSystems.count, blockSystems.count <= 40 {
            return (blockSystems, true)
        }
        if !lineSystems.isEmpty {
            return (lineSystems, false)
        }
        if !blockSystems.isEmpty {
            return (blockSystems, true)
        }
        return (fallbackBands(from: page), true)
    }

    /// 用五线谱线检测切行：干净扫描件/截图效果最好
    private static func staffLineSystems(page: UIImage, analysis: UIImage, gray: GrayImage) -> [StaffSystem] {
        let base = Int(otsuThreshold(gray))
        // 照片里谱线常常偏淡，单一阈值会漏行；依次放宽并取检出最多的一次
        let thresholds = [base, min(235, base + 25), min(240, base + 50)]
        var bestSystems: [System] = []

        for value in thresholds {
            let lines = staffLineCenters(gray, threshold: UInt8(value))
            guard lines.count >= 5 else { continue }
            let systems = groupIntoSystems(groupIntoStaves(lines))
            if systems.count > bestSystems.count { bestSystems = systems }
        }
        guard !bestSystems.isEmpty else { return [] }

        let yScale = page.size.height / analysis.size.height
        var result: [StaffSystem] = []
        for system in bestSystems {
            let spacing = max(4.0, system.spacing)
            let top = max(0, (system.top - spacing * 3.4) * yScale)
            let bottom = min(page.size.height, (system.bottom + spacing * 3.4) * yScale)
            guard bottom - top > 24 else { continue }

            let rect = CGRect(x: 0, y: top.rounded(),
                              width: page.size.width,
                              height: (bottom - top).rounded())
            guard let cropped = crop(page, rect: rect) else { continue }
            result.append(StaffSystem(index: result.count,
                                      image: cropped,
                                      normalizedRect: CGRect(x: 0,
                                                             y: top / page.size.height,
                                                             width: 1,
                                                             height: (bottom - top) / page.size.height)))
        }
        return result
    }

    /// 用横向内容条带切行：对照片更稳，谱线偏淡、轻微倾斜也能覆盖整页
    private static func contentBlockSystems(page: UIImage, analysis: UIImage, gray: GrayImage) -> [StaffSystem] {
        let width = gray.width
        let height = gray.height
        var density = [Double](repeating: 0, count: height)

        // 每行用“本行均值 - 32”作为局部阈值，兼顾阴影和偏淡的谱线
        for y in 0..<height {
            let start = y * width
            var sum = 0
            for x in 0..<width { sum += Int(gray.pixels[start + x]) }
            let mean = Double(sum) / Double(width)
            let cutoff = max(60.0, min(235.0, mean - 32))
            var dark = 0
            for x in 0..<width where Double(gray.pixels[start + x]) < cutoff { dark += 1 }
            density[y] = Double(dark) / Double(width)
        }

        // 纵向膨胀 ±3 行：把五线谱内部的细缝连起来，又不会跨越行与行之间的空白
        var active = [Bool](repeating: false, count: height)
        for y in 0..<height where density[y] > 0.002 {
            let lower = max(0, y - 3)
            let upper = min(height - 1, y + 3)
            for k in lower...upper { active[k] = true }
        }

        var runs: [(Int, Int)] = []
        var start: Int?
        for y in 0..<height {
            if active[y] {
                if start == nil { start = y }
            } else if let begin = start {
                runs.append((begin, y - 1))
                start = nil
            }
        }
        if let begin = start { runs.append((begin, height - 1)) }

        // 过滤页眉、页码之类太矮的墨迹条带
        let blocks = runs.filter { $0.1 - $0.0 >= 14 }
        guard !blocks.isEmpty else { return [] }

        let yScale = page.size.height / analysis.size.height
        var result: [StaffSystem] = []
        for block in blocks {
            let blockHeight = Double(block.1 - block.0 + 1)
            let margin = max(6.0, blockHeight * 0.10)
            let top = max(0, (Double(block.0) - margin) * yScale)
            let bottom = min(page.size.height, (Double(block.1) + margin) * yScale)
            guard bottom - top > 24 else { continue }

            let rect = CGRect(x: 0, y: top.rounded(),
                              width: page.size.width,
                              height: (bottom - top).rounded())
            guard let cropped = crop(page, rect: rect) else { continue }
            result.append(StaffSystem(index: result.count,
                                      image: cropped,
                                      normalizedRect: CGRect(x: 0,
                                                             y: top / page.size.height,
                                                             width: 1,
                                                             height: (bottom - top) / page.size.height)))
        }
        return result
    }

    // MARK: - 图像处理

    private static func grayscaleBuffer(of image: UIImage) -> GrayImage? {
        guard let cg = image.cgImage else { return nil }
        let width = cg.width
        let height = cg.height
        var pixels = [UInt8](repeating: 255, count: width * height)
        guard let context = CGContext(data: &pixels,
                                      width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: width,
                                      space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
            return nil
        }
        context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        return GrayImage(pixels: pixels, width: width, height: height)
    }

    /// 深色背景（平板深色模式截图等）转成浅底深字，方便统一做墨迹检测
    private static func normalizedGray(_ image: GrayImage) -> GrayImage {
        var sum: UInt64 = 0
        for value in image.pixels { sum += UInt64(value) }
        let mean = Double(sum) / Double(max(1, image.pixels.count))
        guard mean < 110 else { return image }
        return GrayImage(pixels: image.pixels.map { 255 - $0 },
                         width: image.width, height: image.height)
    }

    /// 估计五线谱的倾斜角并转正；角度很小则不动，避免无意义的重采样
    private static func deskew(_ image: UIImage) -> UIImage {
        let small = image.resized(maxWidth: 900)
        guard let raw = grayscaleBuffer(of: small) else { return image }
        let gray = normalizedGray(raw)
        let threshold = otsuThreshold(gray)
        let angle = bestAngle(gray, threshold: threshold)
        guard abs(angle) > 0.35 else { return image }
        return rotate(image, radians: -angle * .pi / 180)
    }

    private static func bestAngle(_ gray: GrayImage, threshold: UInt8) -> Double {
        let width = gray.width
        let height = gray.height
        let step = 2
        var xs: [Float] = []
        var ys: [Float] = []
        xs.reserveCapacity(100_000)
        ys.reserveCapacity(100_000)

        var y = 0
        while y < height {
            let rowStart = y * width
            var x = 0
            while x < width {
                if gray.pixels[rowStart + x] < threshold {
                    xs.append(Float(x))
                    ys.append(Float(y))
                }
                x += step
            }
            y += step
        }
        guard xs.count > 400 else { return 0 }

        let centerX = Float(width) / 2
        let bins = height * 2
        var bestAngle = 0.0
        var bestScore = -Double.infinity

        for degrees in stride(from: -8.0, through: 8.0, by: 0.5) {
            let tangent = Float(tan(degrees * .pi / 180))
            var counts = [Int](repeating: 0, count: bins)
            for index in xs.indices {
                let projected = ys[index] - (xs[index] - centerX) * tangent + Float(height) / 2
                let bin = Int(projected.rounded())
                if bin >= 0, bin < bins {
                    counts[bin] += 1
                }
            }
            var score = 0.0
            for count in counts where count > 0 {
                score += Double(count * count)
            }
            if score > bestScore {
                bestScore = score
                bestAngle = degrees
            }
        }
        return bestAngle
    }

    private static func rotate(_ image: UIImage, radians: Double) -> UIImage {
        guard let cg = image.cgImage else { return image }
        let width = CGFloat(cg.width)
        let height = CGFloat(cg.height)
        let cosine = abs(cos(radians))
        let sine = abs(sin(radians))
        let target = CGSize(width: (width * cosine + height * sine).rounded(.up),
                            height: (width * sine + height * cosine).rounded(.up))

        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        let upright = UIImage(cgImage: cg, scale: 1, orientation: .up)
        return UIGraphicsImageRenderer(size: target, format: format).image { context in
            let ctx = context.cgContext
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: target))
            ctx.translateBy(x: target.width / 2, y: target.height / 2)
            ctx.rotate(by: CGFloat(radians))
            upright.draw(in: CGRect(x: -width / 2, y: -height / 2, width: width, height: height))
        }
    }

    private static func otsuThreshold(_ image: GrayImage) -> UInt8 {
        var histogram = [Int](repeating: 0, count: 256)
        for value in image.pixels { histogram[Int(value)] += 1 }

        let total = image.pixels.count
        var sum: Double = 0
        for i in 0..<256 { sum += Double(i * histogram[i]) }

        var sumBackground: Double = 0
        var weightBackground = 0
        var bestVariance: Double = 0
        var threshold: UInt8 = 128

        for i in 0..<256 {
            weightBackground += histogram[i]
            if weightBackground == 0 { continue }
            let weightForeground = total - weightBackground
            if weightForeground == 0 { break }

            sumBackground += Double(i * histogram[i])
            let meanBackground = sumBackground / Double(weightBackground)
            let meanForeground = (sum - sumBackground) / Double(weightForeground)
            let variance = Double(weightBackground) * Double(weightForeground)
                * (meanBackground - meanForeground) * (meanBackground - meanForeground)

            if variance > bestVariance {
                bestVariance = variance
                threshold = UInt8(i)
            }
        }
        return threshold
    }

    /// 找出横贯乐谱区、墨迹比例很高的行，认为是五线谱线。
    /// 只看墨迹列的中间 60%，这样相册照片里的桌面、页边距不会拉低比例。
    private static func staffLineCenters(_ image: GrayImage, threshold: UInt8) -> [LineCandidate] {
        var columnInk = [Int](repeating: 0, count: image.width)
        for y in 0..<image.height {
            let rowStart = y * image.width
            for x in 0..<image.width where image.pixels[rowStart + x] < threshold {
                columnInk[x] += 1
            }
        }

        let minColumnInk = max(2, image.height / 200)
        var left = 0
        var right = image.width - 1
        while left < right, columnInk[left] < minColumnInk { left += 1 }
        while right > left, columnInk[right] < minColumnInk { right -= 1 }

        var x0 = left
        var x1 = right
        if right - left < image.width / 5 {
            x0 = 0
            x1 = image.width - 1
        } else {
            let margin = Int(Double(right - left) * 0.2)
            x0 = left + margin
            x1 = right - margin
        }
        let sampleWidth = max(1, x1 - x0)

        var candidates: [LineCandidate] = []
        var runStart: Int?

        func closeRun(endingBefore y: Int) {
            guard let start = runStart else { return }
            candidates.append(LineCandidate(centerY: Double(start + y - 1) / 2.0,
                                            thickness: max(1, y - start)))
            runStart = nil
        }

        for y in 0..<image.height {
            var dark = 0
            let rowStart = y * image.width
            for x in x0...x1 where image.pixels[rowStart + x] < threshold {
                dark += 1
            }
            let ratio = Double(dark) / Double(sampleWidth)
            if ratio > 0.55 {
                if runStart == nil { runStart = y }
            } else {
                closeRun(endingBefore: y)
            }
        }
        closeRun(endingBefore: image.height)
        return candidates
    }

    private static func groupIntoStaves(_ lines: [LineCandidate]) -> [Staff] {
        var staves: [Staff] = []
        var index = 0
        while index + 4 < lines.count {
            let group = Array(lines[index..<(index + 5)])
            let gaps = zip(group.dropFirst(), group).map { $0.centerY - $1.centerY }
            guard let firstGap = gaps.first, firstGap > 2.5, firstGap < 40,
                  gaps.allSatisfy({ abs($0 - firstGap) < max(1.5, firstGap * 0.45) }) else {
                index += 1
                continue
            }
            staves.append(Staff(top: group[0].centerY, bottom: group[4].centerY, spacing: firstGap))
            index += 5
        }
        return staves
    }

    private static func groupIntoSystems(_ staves: [Staff]) -> [System] {
        var systems: [System] = []
        var index = 0
        while index < staves.count {
            var bottom = staves[index].bottom
            var spacing = staves[index].spacing
            let top = staves[index].top
            var next = index + 1
            while next < staves.count {
                let gap = staves[next].top - bottom
                if gap > 0, gap < spacing * 3.2 {
                    bottom = staves[next].bottom
                    spacing = min(spacing, staves[next].spacing)
                    next += 1
                } else {
                    break
                }
            }
            systems.append(System(top: top, bottom: bottom, spacing: spacing))
            index = next
        }
        return systems
    }

    private static func fallbackBands(from image: UIImage) -> [StaffSystem] {
        let height = image.size.height
        let bandHeight = height / 3.0
        var result: [StaffSystem] = []
        for i in 0..<3 {
            let overlap = bandHeight * 0.12
            let top = max(0, CGFloat(i) * bandHeight - overlap).rounded()
            let bottom = min(height, CGFloat(i + 1) * bandHeight + overlap).rounded()
            let rect = CGRect(x: 0, y: top, width: image.size.width, height: bottom - top)
            if let cropped = crop(image, rect: rect) {
                result.append(StaffSystem(index: i,
                                          image: cropped,
                                          normalizedRect: CGRect(x: 0, y: top / height,
                                                                 width: 1, height: (bottom - top) / height)))
            }
        }
        return result
    }

    private static func crop(_ image: UIImage, rect: CGRect) -> UIImage? {
        guard let cg = image.cgImage else { return nil }
        let scaled = CGRect(x: rect.origin.x * image.scale,
                            y: rect.origin.y * image.scale,
                            width: rect.width * image.scale,
                            height: rect.height * image.scale).integral
        let bounds = CGRect(x: 0, y: 0, width: cg.width, height: cg.height)
        let clipped = scaled.intersection(bounds)
        guard !clipped.isEmpty, let sub = cg.cropping(to: clipped) else { return nil }
        return UIImage(cgImage: sub, scale: image.scale, orientation: .up)
    }
}
