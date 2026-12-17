import Foundation

// MARK: - StaffDewarping
//
// Port of `homr/staff_dewarping.py`.
//
// The Python module corrects gentle vertical waviness in a cropped staff image
// before inference. It samples the detected staff line (the 3rd line, `y[2]`) at
// a grid of x positions, builds a set of "span" points (where the line actually
// is) and "optimal" points (where the line should be — a flat average), then
// estimates a piecewise-affine transform (Delaunay triangulation + per-triangle
// `cv2.getAffineTransform` + `cv2.warpAffine`) that straightens the image.
//
// Swift 端实现了轻量 Bowyer–Watson Delaunay 三角剖分 + 每个三角形一组仿射矩阵：
// 正向矩阵把原图坐标映射到拉平后的坐标（transformPoint），逆向矩阵用于逐像素
// 反向采样（warpImage）。控制点少于 3 个或全部退化时回退为单位变换（原图不变），
// 与 homr 自身异常时退回 identity 的行为一致。
//
// NOTE: the training-only `warp_image_randomly` / `warp_image_array_randomly*`
// functions are intentionally NOT ported — they are dataset augmentation used
// during model training, not part of the inference pipeline.

// MARK: - PiecewiseAffineTransform

/// 分段仿射变换：Delaunay 三角剖分后每个三角形独立求仿射矩阵。
/// 控制点不足或退化时保持 identity。
final class PiecewiseAffineTransform {
    /// Recorded source control points.
    private(set) var srcPoints: [CV.PointF] = []
    /// Recorded destination control points.
    private(set) var dstPoints: [CV.PointF] = []

    private struct Triangle {
        let s0, s1, s2: CV.PointF
        let d0, d1, d2: CV.PointF
        // 正向仿射 dst = f(src)
        let f0, f1, f2, f3, f4, f5: Double
        // 逆向仿射 src = g(dst)
        let g0, g1, g2, g3, g4, g5: Double
        let minX, maxX, minY, maxY: Double
    }

    private struct RawTriangle {
        var a: Int
        var b: Int
        var c: Int
        var cx: Double
        var cy: Double
        var r2: Double
    }

    private var triangles: [Triangle] = []
    private var identity = true

    init() {}

    /// Port of `estimate`: triangulate `src` and precompute per-triangle affine maps.
    func estimate(src: [CV.PointF], dst: [CV.PointF]) {
        self.srcPoints = src
        self.dstPoints = dst
        triangles = []
        identity = true

        let count = min(src.count, dst.count)
        guard count >= 3 else { return }

        // 去掉重合控制点（网格采样可能在同一位置重复生成点）
        var uniqueSrc: [CV.PointF] = []
        var uniqueDst: [CV.PointF] = []
        var seen = Set<String>()
        for i in 0..<count {
            let key = String(format: "%.2f,%.2f", src[i].x, src[i].y)
            if seen.contains(key) { continue }
            seen.insert(key)
            uniqueSrc.append(src[i])
            uniqueDst.append(dst[i])
        }
        guard uniqueSrc.count >= 3 else { return }

        let indices = Self.delaunay(uniqueSrc)
        var built: [Triangle] = []
        for (ia, ib, ic) in indices {
            let s0 = uniqueSrc[ia], s1 = uniqueSrc[ib], s2 = uniqueSrc[ic]
            let d0 = uniqueDst[ia], d1 = uniqueDst[ib], d2 = uniqueDst[ic]
            guard let f = Self.affine(from: s0, s1, s2, to: d0, d1, d2),
                  let g = Self.affine(from: d0, d1, d2, to: s0, s1, s2) else { continue }
            built.append(Triangle(
                s0: s0, s1: s1, s2: s2, d0: d0, d1: d1, d2: d2,
                f0: f.0, f1: f.1, f2: f.2, f3: f.3, f4: f.4, f5: f.5,
                g0: g.0, g1: g.1, g2: g.2, g3: g.3, g4: g.4, g5: g.5,
                minX: min(d0.x, d1.x, d2.x), maxX: max(d0.x, d1.x, d2.x),
                minY: min(d0.y, d1.y, d2.y), maxY: max(d0.y, d1.y, d2.y)
            ))
        }
        triangles = built
        identity = built.isEmpty
    }

    /// Port of `transform_point`: apply the triangle affine map containing the point.
    func transformPoint(_ point: CV.PointF) -> CV.PointF {
        guard !identity else { return point }
        for tri in triangles {
            guard Self.contains(tri.s0, tri.s1, tri.s2, x: point.x, y: point.y) else { continue }
            let x = tri.f0 * point.x + tri.f1 * point.y + tri.f2
            let y = tri.f3 * point.x + tri.f4 * point.y + tri.f5
            return CV.PointF(x, y)
        }
        return point
    }

    /// Port of `warp_image`: 反向采样每个目标像素，把弯曲的五线谱拉平。
    func warpImage(_ image: GrayscaleImage, fillColor: UInt8 = 255, order: Int = 1) -> GrayscaleImage {
        guard !identity else { return image }
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return image }

        var output = [UInt8](repeating: fillColor, count: width * height)
        let source = image.pixels
        let bilinear = order != 0

        for tri in triangles {
            let x0 = max(0, Int(tri.minX.rounded(.down)))
            let x1 = min(width - 1, Int(tri.maxX.rounded(.up)))
            let y0 = max(0, Int(tri.minY.rounded(.down)))
            let y1 = min(height - 1, Int(tri.maxY.rounded(.up)))
            guard x0 <= x1, y0 <= y1 else { continue }

            for y in y0...y1 {
                let py = Double(y) + 0.5
                let row = y * width
                for x in x0...x1 {
                    let px = Double(x) + 0.5
                    guard Self.contains(tri.d0, tri.d1, tri.d2, x: px, y: py) else { continue }
                    let sx = tri.g0 * px + tri.g1 * py + tri.g2 - 0.5
                    let sy = tri.g3 * px + tri.g4 * py + tri.g5 - 0.5
                    output[row + x] = Self.sample(source, width: width, height: height,
                                                  x: sx, y: sy, bilinear: bilinear, fill: fillColor)
                }
            }
        }
        return GrayscaleImage(pixels: output, width: width, height: height)
    }

    // MARK: 几何辅助

    /// 求把 p0,p1,p2 映射到 q0,q1,q2 的仿射系数 (a,b,c,d,e,f)
    private static func affine(
        from p0: CV.PointF, _ p1: CV.PointF, _ p2: CV.PointF,
        to q0: CV.PointF, _ q1: CV.PointF, _ q2: CV.PointF
    ) -> (Double, Double, Double, Double, Double, Double)? {
        let denom = (p1.x - p0.x) * (p2.y - p0.y) - (p2.x - p0.x) * (p1.y - p0.y)
        guard abs(denom) > 1e-9 else { return nil }
        let a = ((q1.x - q0.x) * (p2.y - p0.y) - (q2.x - q0.x) * (p1.y - p0.y)) / denom
        let b = ((q2.x - q0.x) * (p1.x - p0.x) - (q1.x - q0.x) * (p2.x - p0.x)) / denom
        let c = q0.x - a * p0.x - b * p0.y
        let d = ((q1.y - q0.y) * (p2.y - p0.y) - (q2.y - q0.y) * (p1.y - p0.y)) / denom
        let e = ((q2.y - q0.y) * (p1.x - p0.x) - (q1.y - q0.y) * (p2.x - p0.x)) / denom
        let f = q0.y - d * p0.x - e * p0.y
        return (a, b, c, d, e, f)
    }

    /// 重心坐标判断点是否落在三角形内（含边界容差）
    private static func contains(
        _ a: CV.PointF, _ b: CV.PointF, _ c: CV.PointF, x: Double, y: Double
    ) -> Bool {
        let v0x = b.x - a.x, v0y = b.y - a.y
        let v1x = c.x - a.x, v1y = c.y - a.y
        let v2x = x - a.x, v2y = y - a.y
        let denom = v0x * v1y - v1x * v0y
        guard abs(denom) > 1e-9 else { return false }
        let inv = 1.0 / denom
        let u = (v2x * v1y - v1x * v2y) * inv
        let v = (v0x * v2y - v2x * v0y) * inv
        let eps = 1e-6
        return u >= -eps && v >= -eps && u + v <= 1 + eps
    }

    private static func circumcircle(
        _ a: CV.PointF, _ b: CV.PointF, _ c: CV.PointF
    ) -> (cx: Double, cy: Double, r2: Double)? {
        let d = 2 * (a.x * (b.y - c.y) + b.x * (c.y - a.y) + c.x * (a.y - b.y))
        guard abs(d) > 1e-9 else { return nil }
        let aa = a.x * a.x + a.y * a.y
        let bb = b.x * b.x + b.y * b.y
        let cc = c.x * c.x + c.y * c.y
        let cx = (aa * (b.y - c.y) + bb * (c.y - a.y) + cc * (a.y - b.y)) / d
        let cy = (aa * (c.x - b.x) + bb * (a.x - c.x) + cc * (b.x - a.x)) / d
        let r2 = (a.x - cx) * (a.x - cx) + (a.y - cy) * (a.y - cy)
        return (cx, cy, r2)
    }

    /// Bowyer–Watson 增量式 Delaunay 三角剖分，返回输入点下标三元组
    private static func delaunay(_ input: [CV.PointF]) -> [(Int, Int, Int)] {
        let n = input.count
        guard n >= 3 else { return [] }
        var minX = input[0].x, maxX = input[0].x
        var minY = input[0].y, maxY = input[0].y
        for p in input {
            minX = min(minX, p.x); maxX = max(maxX, p.x)
            minY = min(minY, p.y); maxY = max(maxY, p.y)
        }
        let dx = max(maxX - minX, 1)
        let dy = max(maxY - minY, 1)
        let margin = max(dx, dy) * 20
        // 超级三角形，包住全部输入点；完成后移除与超级顶点相连的三角形
        let points = input + [
            CV.PointF(minX - margin, minY - margin),
            CV.PointF(minX + dx / 2, maxY + margin * 2),
            CV.PointF(maxX + margin, minY - margin)
        ]

        func makeTriangle(_ a: Int, _ b: Int, _ c: Int) -> RawTriangle? {
            guard let circle = circumcircle(points[a], points[b], points[c]) else { return nil }
            return RawTriangle(a: a, b: b, c: c, cx: circle.cx, cy: circle.cy, r2: circle.r2)
        }

        var triangles: [RawTriangle] = []
        if let superTriangle = makeTriangle(n, n + 1, n + 2) {
            triangles.append(superTriangle)
        }

        for i in 0..<n {
            let p = points[i]
            var bad: [RawTriangle] = []
            var good: [RawTriangle] = []
            for tri in triangles {
                let ddx = p.x - tri.cx
                let ddy = p.y - tri.cy
                if ddx * ddx + ddy * ddy < tri.r2 + 1e-7 {
                    bad.append(tri)
                } else {
                    good.append(tri)
                }
            }

            // 坏三角形集合的外边界：只出现一次的边
            var boundary: [(Int, Int)] = []
            for tri in bad {
                for edge in [(tri.a, tri.b), (tri.b, tri.c), (tri.c, tri.a)] {
                    if let index = boundary.firstIndex(where: {
                        ($0.0 == edge.0 && $0.1 == edge.1) || ($0.0 == edge.1 && $0.1 == edge.0)
                    }) {
                        boundary.remove(at: index)
                    } else {
                        boundary.append(edge)
                    }
                }
            }

            triangles = good
            for edge in boundary {
                if let tri = makeTriangle(edge.0, edge.1, i) {
                    triangles.append(tri)
                }
            }
        }

        return triangles.compactMap { tri in
            guard tri.a < n, tri.b < n, tri.c < n else { return nil }
            return (tri.a, tri.b, tri.c)
        }
    }

    private static func sample(
        _ pixels: [UInt8], width: Int, height: Int,
        x: Double, y: Double, bilinear: Bool, fill: UInt8
    ) -> UInt8 {
        guard x >= -0.5, x <= Double(width) - 0.5,
              y >= -0.5, y <= Double(height) - 0.5 else { return fill }
        let cx = min(max(x, 0), Double(width - 1))
        let cy = min(max(y, 0), Double(height - 1))
        if !bilinear {
            let ix = min(width - 1, max(0, Int(cx.rounded())))
            let iy = min(height - 1, max(0, Int(cy.rounded())))
            return pixels[iy * width + ix]
        }
        let x0 = Int(cx.rounded(.down))
        let y0 = Int(cy.rounded(.down))
        let x1 = min(x0 + 1, width - 1)
        let y1 = min(y0 + 1, height - 1)
        let fx = cx - Double(x0)
        let fy = cy - Double(y0)
        let p00 = Double(pixels[y0 * width + x0])
        let p01 = Double(pixels[y0 * width + x1])
        let p10 = Double(pixels[y1 * width + x0])
        let p11 = Double(pixels[y1 * width + x1])
        let top = p00 * (1 - fx) + p01 * fx
        let bottom = p10 * (1 - fx) + p11 * fx
        let value = top * (1 - fy) + bottom * fy
        return UInt8(min(255, max(0, value.rounded())))
    }
}

// MARK: - StaffDewarping

/// Port of `StaffDewarping`.
///
/// Wraps an optional `PiecewiseAffineTransform`. With `nil` (homr's
/// `StaffDewarping(None)`) both operations are pass-through; with the identity
/// transform above they are likewise pass-through (see file header).
final class StaffDewarping {
    private let tform: PiecewiseAffineTransform?

    init(_ tform: PiecewiseAffineTransform?) {
        self.tform = tform
    }

    /// Port of `dewarp`: warp the image, or return it unchanged when there is no
    /// transform.
    func dewarp(_ image: GrayscaleImage, fillColor: UInt8 = 255, order: Int = 1) -> GrayscaleImage {
        guard let tform = tform else { return image }
        return tform.warpImage(image, fillColor: fillColor, order: order)
    }

    /// Port of `dewarp_point`: transform a point, or return it unchanged when
    /// there is no transform.
    func dewarpPoint(_ point: CV.PointF) -> CV.PointF {
        guard let tform = tform else { return point }
        return tform.transformPoint(point)
    }
}

// MARK: - Geometry helpers (ported faithfully)

/// Port of `is_point_on_image`: a point counts as "on the image" only if it sits
/// at least `margin` (10) pixels inside every edge.
func isPointOnImage(_ pts: CV.Point, _ image: GrayscaleImage) -> Bool {
    let margin = 10
    let width = image.width
    let height = image.height
    if pts.x < margin || pts.x > width - margin || pts.y < margin || pts.y > height - margin {
        return false
    }
    return true
}

/// Port of `calculate_span_and_optimal_points`.
///
/// Walks a coarse grid of rows; for each row samples the staff's 3rd line
/// (`get_at(x).y[2]`) every 80 px, offset so the sampled rows track the staff's
/// vertical drift relative to the first sampled offset. Rows with more than two
/// on-image points contribute a "span" line (actual points) and an "optimal"
/// line (same x, flattened to the row's average y).
///
/// Bug-for-bug: Python's `if not first_y_offset:` is truthy for BOTH `None` and
/// `0.0`, so a first offset of exactly 0 keeps re-seeding; replicated here.
func calculateSpanAndOptimalPoints(
    staff: Staff, image: GrayscaleImage
) -> (span: [[CV.Point]], optimal: [[CV.Point]]) {
    var spanPoints: [[CV.Point]] = []
    var optimalPoints: [[CV.Point]] = []
    var firstYOffset: Double?
    let numberOfYIntervals = 6

    // `int(image.shape[0] / number_of_y_intervals)` — integer step; bail if 0.
    let step = image.height / numberOfYIntervals
    if step == 0 {
        return (spanPoints, optimalPoints)
    }

    var y = 2
    while y < image.height - 2 {
        var linePoints: [CV.Point] = []
        var x = 2
        while x < image.width {
            if let yValues = staff.getAt(Double(x)) {
                let yOffset = yValues.y[2]
                let yDelta: Int
                // Truthy on None OR 0.0 (replicated quirk).
                if firstYOffset == nil || firstYOffset == 0.0 {
                    firstYOffset = yOffset
                    yDelta = 0
                } else {
                    yDelta = homrInt(yOffset - firstYOffset!)
                }
                let point = CV.Point(x, y + yDelta)
                if isPointOnImage(point, image) {
                    linePoints.append(point)
                }
            }
            x += 80
        }

        let minimumNumberOfPoints = 2
        if linePoints.count > minimumNumberOfPoints {
            let averageY = Double(linePoints.reduce(0) { $0 + $1.y }) / Double(linePoints.count)
            spanPoints.append(linePoints)
            optimalPoints.append(linePoints.map { CV.Point($0.x, homrInt(averageY)) })
        }
        y += step
    }

    return (spanPoints, optimalPoints)
}

/// Port of `calculate_dewarp_transformation`.
///
/// Extends every line to the full image width, prepends/appends the top/bottom
/// image edges, concatenates the lines into flat control-point lists, and
/// estimates the (identity) piecewise-affine transform from source → destination.
func calculateDewarpTransformation(
    image: GrayscaleImage,
    source: [[CV.Point]],
    destination: [[CV.Point]]
) -> StaffDewarping {
    // Mirrors the nested `add_first_and_last_point_to_every_line`: clamp every
    // line to x = 0 ... width using that line's first / last y.
    func addFirstAndLastPointToEveryLine(_ lines: inout [[CV.Point]]) {
        for i in lines.indices {
            let firstY = lines[i][0].y
            let lastY = lines[i][lines[i].count - 1].y
            lines[i].insert(CV.Point(0, firstY), at: 0)
            lines[i].append(CV.Point(image.width, lastY))
        }
    }

    // Mirrors the nested `add_image_edges_to_lines`: add the top and bottom
    // image borders as their own lines so the warp is anchored at the frame.
    func addImageEdgesToLines(_ lines: inout [[CV.Point]]) {
        lines.insert([CV.Point(0, 0), CV.Point(image.width, 0)], at: 0)
        lines.append([CV.Point(0, image.height), CV.Point(image.width, image.height)])
    }

    var src = source
    var dst = destination

    addFirstAndLastPointToEveryLine(&src)
    addFirstAndLastPointToEveryLine(&dst)

    addImageEdgesToLines(&src)
    addImageEdgesToLines(&dst)

    // np.concatenate → flatten into single point lists, as CV.PointF for estimate.
    let srcConc = src.flatMap { $0 }.map { CV.PointF(Double($0.x), Double($0.y)) }
    let dstConc = dst.flatMap { $0 }.map { CV.PointF(Double($0.x), Double($0.y)) }

    let tform = PiecewiseAffineTransform()
    tform.estimate(src: srcConc, dst: dstConc)
    return StaffDewarping(tform)
}

/// Port of `dewarp_staff_image` (debug drawing dropped).
///
/// Builds the span / optimal control points for the staff and returns the
/// dewarping transform. Python wraps this in a try/except that falls back to
/// `StaffDewarping(None)`; the pure-Swift port cannot throw here, and the
/// transform it returns is the identity fallback regardless (see file header).
func dewarpStaffImage(image: GrayscaleImage, staff: Staff, index: Int) -> StaffDewarping {
    _ = index
    let (spanPoints, optimalPoints) = calculateSpanAndOptimalPoints(staff: staff, image: image)
    return calculateDewarpTransformation(image: image, source: spanPoints, destination: optimalPoints)
}
