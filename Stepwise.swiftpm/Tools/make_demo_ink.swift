// 生成演示题（Sources/App/Demo.swift）自带的手写：Resources/Demo/demo-q1.drawing … demo-q3.drawing
//
// 用法（在 Mac 上，要有 PencilKit）。要先编译成带 bundle id 的程序再运行：直接 `swift make_demo_ink.swift` 会崩，
// PencilKit 建 PKDrawing 时要读 bundle id，脚本没有。在 Stepwise.swiftpm 里：
//   printf '<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>local.stepwise.make-demo-ink</string></dict></plist>' > /tmp/demo-ink-Info.plist
//   swiftc -O Tools/make_demo_ink.swift -o /tmp/make_demo_ink \
//     -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker /tmp/demo-ink-Info.plist
//   /tmp/make_demo_ink Sources/App/Resources/Demo [预览图文件夹]
// 第二个参数给了就另外画出带横线和行号的 PNG，看字是不是清楚、是不是落在行里。
//
// 文件就是 PKDrawing.dataRepresentation()，和 App 里 DrawingStore 存的一样；墨水是 App 的签字笔（PKInk .pen，#1C1C1E）。
// 字是一套手工定的单线“字体”（数字、x、=、+、−），每个字稍微歪一点、大小高低差一点，看起来像工整的手写。
// 行的位置和 App 一致（Views/Notebook.swift RuledPaper）：行高 44，第 n 行是 y ∈ [(n−1)·44, n·44)，横线在 n·44；
// 字落在横线上面 6 点，数字高约 25 点。Demo.swift 里预录的批改标的行号（第 2 题标第 2 行）就是这里的行号，改了行要一起改。

import AppKit
import Foundation
import PencilKit

// MARK: 每道题写的几行（Demo.swift 里题目、预录的批改要和这里对得上）

let pages: [(file: String, rows: [String])] = [
    // 第 1 题 3x − 5 = 16：全对
    ("demo-q1", ["3x − 5 = 16", "3x = 21", "x = 7"]),
    // 第 2 题 5x − 6 = 2x + 9：第 2 行移项时 −6 没变号（应为 9 + 6）
    ("demo-q2", ["5x − 6 = 2x + 9", "5x − 2x = 9 − 6", "3x = 3", "x = 1"]),
    // 第 3 题 4(x − 1) = 2x + 10：前两行对，没写完
    ("demo-q3", ["4x − 4 = 2x + 10", "4x − 2x = 10 + 4"])
]

// MARK: 字形。坐标：x 向右，y 向上，基线 y = 0，数字高 1。一笔由几段组成，段内是光滑曲线，段和段之间是折角

typealias P = (Double, Double)
struct Glyph {
    var strokes: [[[P]]]
    var advance: Double
}

let glyphs: [Character: Glyph] = [
    "0": Glyph(strokes: [[[(0.30, 1.00), (0.12, 0.84), (0.06, 0.48), (0.14, 0.12), (0.30, 0.00), (0.46, 0.14), (0.53, 0.50), (0.46, 0.86), (0.31, 1.00), (0.24, 0.96)]]], advance: 0.70),
    "1": Glyph(strokes: [[[(0.10, 0.76), (0.30, 1.00)], [(0.30, 1.00), (0.29, 0.50), (0.30, 0.00)]]], advance: 0.56),
    "2": Glyph(strokes: [[[(0.07, 0.78), (0.17, 0.95), (0.33, 1.00), (0.47, 0.90), (0.48, 0.70), (0.34, 0.44), (0.05, 0.02)], [(0.05, 0.02), (0.30, 0.04), (0.56, 0.03)]]], advance: 0.72),
    "3": Glyph(strokes: [[[(0.08, 0.88), (0.26, 1.00), (0.46, 0.90), (0.44, 0.66), (0.24, 0.54)], [(0.24, 0.54), (0.46, 0.44), (0.50, 0.20), (0.32, 0.01), (0.07, 0.10)]]], advance: 0.70),
    "4": Glyph(strokes: [[[(0.38, 1.00), (0.20, 0.64), (0.04, 0.34)], [(0.04, 0.34), (0.30, 0.33), (0.58, 0.34)]],
                         [[(0.42, 0.68), (0.41, 0.34), (0.42, 0.00)]]], advance: 0.74),
    "5": Glyph(strokes: [[[(0.14, 0.98), (0.11, 0.56)], [(0.11, 0.56), (0.30, 0.64), (0.48, 0.50), (0.50, 0.24), (0.32, 0.01), (0.06, 0.10)]],
                         [[(0.14, 0.99), (0.32, 1.00), (0.50, 0.99)]]], advance: 0.70),
    "6": Glyph(strokes: [[[(0.46, 0.99), (0.24, 0.78), (0.10, 0.44), (0.12, 0.14), (0.28, 0.00), (0.46, 0.12), (0.48, 0.34), (0.34, 0.52), (0.18, 0.46), (0.10, 0.30)]]], advance: 0.70),
    "7": Glyph(strokes: [[[(0.06, 0.98), (0.30, 0.97), (0.54, 0.98)], [(0.54, 0.98), (0.36, 0.52), (0.26, 0.00)]]], advance: 0.68),
    "8": Glyph(strokes: [[[(0.44, 0.86), (0.30, 1.00), (0.14, 0.88), (0.16, 0.68), (0.30, 0.54), (0.46, 0.38), (0.48, 0.16), (0.30, 0.00), (0.11, 0.16), (0.14, 0.38), (0.30, 0.54), (0.44, 0.70), (0.44, 0.88)]]], advance: 0.70),
    "9": Glyph(strokes: [[[(0.47, 0.76), (0.34, 0.98), (0.16, 0.92), (0.09, 0.70), (0.22, 0.52), (0.40, 0.58), (0.47, 0.78)], [(0.47, 0.78), (0.46, 0.38), (0.34, 0.00)]]], advance: 0.70),
    "x": Glyph(strokes: [[[(0.04, 0.66), (0.25, 0.35), (0.50, 0.00)]],
                         [[(0.50, 0.68), (0.27, 0.35), (0.02, 0.01)]]], advance: 0.70),
    "=": Glyph(strokes: [[[(0.04, 0.56), (0.34, 0.57), (0.64, 0.56)]],
                         [[(0.04, 0.28), (0.34, 0.29), (0.64, 0.28)]]], advance: 0.86),
    "+": Glyph(strokes: [[[(0.02, 0.42), (0.32, 0.43), (0.62, 0.42)]],
                         [[(0.32, 0.74), (0.31, 0.42), (0.32, 0.10)]]], advance: 0.84),
    "−": Glyph(strokes: [[[(0.03, 0.42), (0.33, 0.43), (0.63, 0.42)]]], advance: 0.85),
    " ": Glyph(strokes: [], advance: 0.26)
]

// MARK: 版面（点）

let lineSpacing = 44.0     // RuledPaper.lineSpacing
let digitHeight = 25.0
let baselineInset = 6.0    // 基线在横线上面多少
let leftMargin = 52.0      // 左边留出红色序号 ①②③ 的位置
let inkWidth = 2.9         // App 里笔尖粗细 3 的签字笔大约这么粗
let inkColor = NSColor(srgbRed: 0x1C / 255.0, green: 0x1C / 255.0, blue: 0x1E / 255.0, alpha: 1)

/// 固定种子的随机数：每次生成的文件一样
struct Random {
    var state: UInt64
    mutating func next() -> Double {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Double((state >> 33) & 0xFFFFFF) / Double(0xFFFFFF)
    }
    /// −1…1
    mutating func signed() -> Double { next() * 2 - 1 }
}

/// 过这几个点的光滑曲线（Catmull-Rom），每隔大约 step 点取一个点
func smooth(_ pts: [CGPoint], step: Double = 1.2) -> [CGPoint] {
    guard pts.count > 1 else { return pts }
    var out: [CGPoint] = []
    for i in 0..<(pts.count - 1) {
        let p0 = pts[max(i - 1, 0)], p1 = pts[i], p2 = pts[i + 1], p3 = pts[min(i + 2, pts.count - 1)]
        let n = max(2, Int((hypot(p2.x - p1.x, p2.y - p1.y) / step).rounded(.up)))
        for k in 0..<n {
            let t = Double(k) / Double(n), t2 = t * t, t3 = t2 * t
            func mix(_ a: Double, _ b: Double, _ c: Double, _ d: Double) -> Double {
                0.5 * ((2 * b) + (-a + c) * t + (2 * a - 5 * b + 4 * c - d) * t2 + (-a + 3 * b - 3 * c + d) * t3)
            }
            out.append(CGPoint(x: mix(p0.x, p1.x, p2.x, p3.x), y: mix(p0.y, p1.y, p2.y, p3.y)))
        }
    }
    out.append(pts[pts.count - 1])
    return out
}

func makeDrawing(_ rows: [String], seed: UInt64) -> PKDrawing {
    var random = Random(state: seed)
    var strokes: [PKStroke] = []
    var time = 0.0
    let ink = PKInk(.pen, color: inkColor)
    for (index, text) in rows.enumerated() {
        // 第 index+1 行的横线
        let rule = Double(index + 1) * lineSpacing
        var x = leftMargin + random.signed() * 3
        // 一行字慢慢往上或往下飘一点
        let drift = random.signed() * 0.012
        for ch in text {
            guard let glyph = glyphs[ch] else { fatalError("没有这个字的字形：\(ch)") }
            let scale = digitHeight * (1 + random.signed() * 0.05)
            let slant = 0.10 + random.signed() * 0.05          // 向右歪一点
            let lift = random.signed() * 0.9
            let baseline = rule - baselineInset + lift + (x - leftMargin) * drift
            for stroke in glyph.strokes {
                var points: [CGPoint] = []
                for (k, run) in stroke.enumerated() {
                    let placed = run.map { p -> CGPoint in
                        let gx = p.0 + random.signed() * 0.012, gy = p.1 + random.signed() * 0.012
                        return CGPoint(x: x + (gx + gy * slant) * scale, y: baseline - gy * scale)
                    }
                    var sampled = smooth(placed)
                    if k > 0 { sampled.removeFirst() }
                    points += sampled
                }
                // 起笔、收笔细一点，中间粗一点，像签字笔写出来的
                let count = points.count
                let controls = points.enumerated().map { i, p -> PKStrokePoint in
                    let edge = Double(min(i, count - 1 - i))
                    let taper = 0.85 + 0.15 * min(1, edge / 3)
                    let w = inkWidth * taper
                    time += 0.008
                    return PKStrokePoint(location: p, timeOffset: time, size: CGSize(width: w, height: w),
                                         opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
                }
                strokes.append(PKStroke(ink: ink, path: PKStrokePath(controlPoints: controls, creationDate: Date(timeIntervalSince1970: 1_797_000_000))))
                time += 0.15
            }
            x += glyph.advance * scale + random.signed() * 0.6
        }
    }
    return PKDrawing(strokes: strokes)
}

/// 预览：白纸、横线、左边的行号（和 App 发给模型的手写图一个样子），上面是笔迹
func preview(_ drawing: PKDrawing, rows: Int, to url: URL) {
    let width = 420.0, height = Double(rows) * lineSpacing + 30, gutter = 40.0, scale = 3.0
    let ink = drawing.image(from: CGRect(x: 0, y: 0, width: width, height: height), scale: scale)
    let w = Int((width + gutter) * scale), h = Int(height * scale)
    guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
    ctx.scaleBy(x: scale, y: scale)
    ctx.setFillColor(.white)
    ctx.fill(CGRect(x: 0, y: 0, width: width + gutter, height: height))
    let graphics = NSGraphicsContext(cgContext: ctx, flipped: false)
    NSGraphicsContext.current = graphics
    for row in 1...rows {
        // CGContext 的 y 向上
        let y = height - Double(row) * lineSpacing
        ctx.setFillColor(CGColor(srgbRed: 0.62, green: 0.72, blue: 0.86, alpha: 0.6))
        ctx.fill(CGRect(x: gutter, y: y - 0.5, width: width, height: 1))
        let label = "\(row)" as NSString
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 15, weight: .semibold), .foregroundColor: NSColor.gray]
        let size = label.size(withAttributes: attrs)
        label.draw(at: CGPoint(x: gutter - 8 - size.width, y: y + lineSpacing / 2 - size.height / 2), withAttributes: attrs)
    }
    if let cg = ink.cgImage(forProposedRect: nil, context: nil, hints: nil) {
        ctx.draw(cg, in: CGRect(x: gutter, y: 0, width: width, height: height))
    }
    NSGraphicsContext.current = nil
    guard let image = ctx.makeImage() else { return }
    let rep = NSBitmapImageRep(cgImage: image)
    try? rep.representation(using: .png, properties: [:])?.write(to: url)
}

// MARK: 生成

let arguments = CommandLine.arguments
guard arguments.count >= 2 else {
    print("用法：swift make_demo_ink.swift <输出文件夹> [预览图文件夹]")
    exit(1)
}
let output = URL(fileURLWithPath: arguments[1], isDirectory: true)
let previews = arguments.count > 2 ? URL(fileURLWithPath: arguments[2], isDirectory: true) : nil
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
if let previews { try FileManager.default.createDirectory(at: previews, withIntermediateDirectories: true) }

for (index, page) in pages.enumerated() {
    let drawing = makeDrawing(page.rows, seed: UInt64(20261212 + index * 977))
    let data = drawing.dataRepresentation()
    try data.write(to: output.appendingPathComponent(page.file + ".drawing"))
    // 读回来核对：每一行的笔迹都落在自己那一行里（App 里按 y / 44 算行号）
    let loaded = try PKDrawing(data: data)
    var rowsHit = Set<Int>()
    for stroke in loaded.strokes {
        let b = stroke.renderBounds
        let top = Int((b.minY / lineSpacing).rounded(.down)) + 1, bottom = Int((b.maxY / lineSpacing).rounded(.down)) + 1
        precondition(top == bottom, "\(page.file)：有一笔跨了行 \(b)")
        rowsHit.insert(top)
    }
    precondition(rowsHit == Set(1...page.rows.count), "\(page.file)：行号不对 \(rowsHit.sorted())")
    let b = loaded.bounds
    print("\(page.file): \(loaded.strokes.count) 笔，\(data.count) 字节，行 \(rowsHit.sorted())，范围 x \(Int(b.minX))–\(Int(b.maxX)) y \(Int(b.minY))–\(Int(b.maxY))")
    if let previews { preview(loaded, rows: page.rows.count, to: previews.appendingPathComponent(page.file + ".png")) }
}
