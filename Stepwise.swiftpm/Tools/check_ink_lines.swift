// 检查 AI 白板把手写分成几行（Sources/App/InkLines.swift）：每一行写的字要分成完整的一行，不能多出只有 “=”、横线的碎行。
//
// 用法（在 Mac 上，要有 PencilKit）。和 make_demo_ink.swift 一样，要编译成带 bundle id 的程序：PencilKit 读笔迹时要读 bundle id。
// 在 Stepwise.swiftpm 里：
//   printf '<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>local.stepwise.check-ink-lines</string></dict></plist>' > /tmp/ink-lines-Info.plist
//   swiftc -parse-as-library Tools/check_ink_lines.swift Sources/App/InkLines.swift -o /tmp/check_ink_lines \
//     -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker /tmp/ink-lines-Info.plist
//   /tmp/check_ink_lines Sources/App/Resources/Demo
// 打出每道演示题分出来的行，再试几种情况；有不对的打 ✗，最后退出码是 1。
//
// 试的情况：
// - 随包的演示笔迹（demo-q1/q2/q3 各 3 / 4 / 2 行）：整页、打乱笔画顺序、只圈一行、圈相邻两行，
//   还有整体放大缩小、每笔每行上下错开一点（固定种子，每次一样）
// - 只看外框的合成情况：分数（分子分母和分数线隔 2–10 点）、积分号和上下限、跨三行的长积分号、括号围住分数、方程组的大括号、
//   写歪的一行、答案下面的下划线、挨得很近的两行（第二行有 5、7 的顶横）、÷、∑ 的上下限、只画了图

import Foundation
import PencilKit

@main
struct CheckInkLines {
    static var failures = 0

    static func check(_ ok: Bool, _ message: String) {
        print((ok ? "  ✓ " : "  ✗ ") + message)
        if !ok { failures += 1 }
    }

    static func describe(_ r: CGRect) -> String {
        String(format: "x %.0f–%.0f  y %.1f–%.1f（%.0f×%.0f）", r.minX, r.maxX, r.minY, r.maxY, r.width, r.height)
    }

    static func R(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect { CGRect(x: x, y: y, width: w, height: h) }

    /// 一行普通的字：每个位置一个数字（高 25）和一个 x（高 17），顶在 top
    static func plain(_ top: CGFloat, n: Int = 4) -> [CGRect] {
        (0..<n).flatMap { i -> [CGRect] in [R(CGFloat(i) * 40, top, 15, 25), R(CGFloat(i) * 40 + 18, top + 8, 13, 17)] }
    }

    /// x/2 + x/3 = 5：分数线中心在 mid，分子底到线、线到分母顶都隔 gap
    static func inlineFractions(mid: CGFloat, gap: CGFloat) -> [CGRect] {
        var r: [CGRect] = []
        for k in 0..<2 {
            let x0 = CGFloat(k) * 70
            r += [R(x0 + 4, mid - 1.5 - gap - 17, 13, 17), R(x0, mid - 1.5, 22, 3), R(x0 + 4, mid + 1.5 + gap, 14, 25)]
        }
        r += [R(30, mid - 1.5, 14, 3), R(38, mid - 8, 3, 15)]                                  // +
        r += [R(100, mid - 5, 15, 3), R(100, mid + 2, 15, 3), R(122, mid - 12.5, 15, 25)]     // = 5
        return r
    }

    /// (x+1)/2 = 3
    static func bigFraction(mid: CGFloat, gap: CGFloat) -> [CGRect] {
        let top = mid - 1.5 - gap - 25
        return [R(0, top, 10, 25), R(12, top + 8, 13, 17), R(28, top + 6, 12, 3), R(33, top + 2, 3, 14), R(44, top, 12, 25), R(58, top, 10, 25),
                R(0, mid - 1.5, 70, 3), R(28, mid + 1.5 + gap, 14, 25),
                R(78, mid - 5, 15, 3), R(78, mid + 2, 15, 3), R(100, mid - 12.5, 15, 25)]
    }

    /// 固定种子的随机数（和 make_demo_ink.swift 一样）
    struct Random {
        var state: UInt64
        mutating func next() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Double((state >> 33) & 0xFFFFFF) / Double(0xFFFFFF)
        }
        mutating func signed() -> CGFloat { CGFloat(next() * 2 - 1) }
    }

    static func main() throws {
        let arguments = CommandLine.arguments
        guard arguments.count >= 2 else {
            print("用法：check_ink_lines <Sources/App/Resources/Demo>")
            exit(2)
        }
        let folder = URL(fileURLWithPath: arguments[1], isDirectory: true)
        var random = Random(state: 20261212)

        // MARK: 演示笔迹。make_demo_ink.swift 按行高 44 写的：第 n 行在 y ∈ [(n−1)·44, n·44)
        for (file, rows) in [("demo-q1", 3), ("demo-q2", 4), ("demo-q3", 2)] {
            let drawing = try PKDrawing(data: Data(contentsOf: folder.appendingPathComponent(file + ".drawing")))
            let rects = drawing.strokes.map(\.renderBounds)
            let lines = InkLines.lines(rects)
            print("\(file)：\(rects.count) 笔，分成 \(lines.count) 行")
            lines.enumerated().forEach { print("    \($0.offset + 1)  " + describe($0.element)) }
            check(lines.count == rows, "\(file) 整页 \(rows) 行")

            var shuffled = 0
            for _ in 0..<50 where InkLines.lines(rects.shuffled()) != lines { shuffled += 1 }
            check(shuffled == 0, "打乱笔画顺序 50 次，结果都一样（不一样 \(shuffled) 次）")

            let byRow = Dictionary(grouping: rects) { Int($0.midY / 44) }
            let keys = byRow.keys.sorted()
            let single = keys.filter { InkLines.lines(byRow[$0]!).count != 1 }
            check(single.isEmpty, "每一行单独圈都是 1 行\(single.isEmpty ? "" : "（第 \(single.map { $0 + 1 }) 行不是）")")
            let pairs = keys.dropLast().filter { InkLines.lines(byRow[$0]! + byRow[$0 + 1]!).count != 2 }
            check(pairs.isEmpty, "相邻两行一起圈都是 2 行\(pairs.isEmpty ? "" : "（第 \(pairs.map { $0 + 1 }) 行开始的两行不是）")")

            var jittered = 0
            for _ in 0..<300 {
                let scale = 1.1 + random.signed() * 0.5
                let shift = (0..<rows).map { _ in random.signed() * 6 }
                let moved = rects.map { r in
                    R(r.minX * scale, (r.minY + shift[min(Int(r.midY / 44), rows - 1)] + random.signed() * 3) * scale, r.width * scale, r.height * scale)
                }
                if InkLines.lines(moved).count != rows { jittered += 1 }
            }
            check(jittered == 0, "放大缩小 0.6–1.6 倍、每行上下错开 ±6、每笔 ±3，300 次都是 \(rows) 行（不对 \(jittered) 次）")
        }

        // MARK: 合成的情况（只看外框；数字高 25）
        print("合成的情况")
        func expect(_ name: String, _ rects: [CGRect], _ count: Int) {
            let lines = InkLines.lines(rects)
            check(lines.count == count, "\(name)：\(count) 行" + (lines.count == count ? "" : "，实际 \(lines.count) 行"))
            if lines.count != count { lines.forEach { print("      " + describe($0)) } }
        }
        for gap in stride(from: 2.0, through: 10.0, by: 2.0) {
            expect("x/2 + x/3 = 5 上下各有一行，分数线隔 \(Int(gap))", plain(-70) + inlineFractions(mid: 60, gap: gap) + plain(130), 3)
            expect("(x+1)/2 = 3 上下各有一行，分数线隔 \(Int(gap))", plain(-70) + bigFraction(mid: 60, gap: gap) + plain(130), 3)
        }
        expect("∫₀¹ x dx（积分号高 55，上下限小字）夹在两行中间",
               plain(0) + [R(0, 30, 14, 55), R(16, 28, 8, 11), R(16, 76, 8, 11), R(30, 44, 15, 25), R(50, 44, 15, 25), R(70, 44, 15, 25)] + plain(88), 3)
        expect("跨三行的长积分号（高 110）", plain(0) + plain(44) + plain(88) + [R(-20, 0, 16, 110)], 3)
        expect("括号（高 62）围住分数，上下各有一行",
               [R(0, 0, 10, 62), R(14, 0, 15, 25), R(14, 29, 30, 3), R(14, 36, 15, 25), R(48, 0, 10, 62), R(64, 25, 16, 3), R(64, 33, 16, 3), R(84, 17, 14, 25)]
               + plain(-60) + plain(80), 3)
        expect("方程组：大括号（高 69）跨两行，下面再一行", [R(0, 0, 14, 69)] + plain(0).map { $0.offsetBy(dx: 20, dy: 0) } + plain(44).map { $0.offsetBy(dx: 20, dy: 0) } + plain(120), 3)
        expect("一行写歪了（12 个字往下飘 30 点）", (0..<12).flatMap { i -> [CGRect] in
            let x = CGFloat(i) * 30, t = x * 0.08
            return [R(x, t, 15, 25), R(x + 18, t + 11, 10, 3)]
        }, 1)
        for gap in [10.0, 14, 18, 22] {
            expect("两行隔 \(Int(gap))，中间画了一道下划线", plain(0) + [R(0, 25 + gap / 2 - 1.5, 150, 3)] + plain(25 + gap), 2)
        }
        expect("离字很远的分隔长线", plain(0) + [R(0, 50, 200, 3)] + plain(80), 3)
        for gap in [8.0, 12, 16] {
            expect("第一行最后的答案下面一道短线，第二行隔 \(Int(gap))", plain(0) + [R(120, 28, 40, 3)] + plain(25 + gap), 2)
        }
        for gap in [4.0, 6, 8, 10] {
            // 第二行 “75 − 57”：7、5 的顶横正上方就是第一行的字
            var rects = plain(0)
            let top = 25 + gap
            for x in [0.0, 18, 60, 78] { rects += [R(x + 1, top, 13, 3), R(x, top + 3, 14, 22)] }
            rects.append(R(38, top + 11, 12, 3))
            expect("两行只隔 \(Int(gap))，第二行有 5、7 的顶横", rects, 2)
        }
        expect("5 的顶横比字高出一截", [R(0, 4, 15, 21), R(2, 0, 13, 3)] + plain(0).map { $0.offsetBy(dx: 30, dy: 0) }, 1)
        expect("上标 x²，下面一行", [R(0, 8, 15, 17), R(17, 0, 9, 12), R(30, 0, 15, 25)] + plain(44), 2)
        expect("÷（横线上下各一个点），下面一行", [R(0, 0, 15, 25), R(20, 11, 14, 3), R(25, 4, 4, 4), R(25, 17, 4, 4), R(40, 0, 15, 25)] + plain(44), 2)
        expect("∑（高 30）和上下限，下面一行", [R(0, -2, 22, 30), R(6, -14, 9, 10), R(4, 30, 12, 10), R(28, 0, 15, 25), R(48, 8, 13, 17)] + plain(60), 2)
        expect("三行挨得很近（行距 30）", plain(0) + plain(30) + plain(60), 3)
        expect("只有减号、等号", [R(0, 10, 12, 3), R(20, 8, 12, 3), R(20, 14, 12, 3)], 1)
        expect("什么都没有", [], 0)

        print(failures == 0 ? "全部通过" : "有 \(failures) 项不对")
        exit(failures == 0 ? 0 : 1)
    }
}
