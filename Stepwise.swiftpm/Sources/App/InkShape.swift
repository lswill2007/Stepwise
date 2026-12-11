import Foundation
import CoreGraphics

/// 笔画的几何计算：认出并去掉“飞线”。
/// 笔的粗细变化都由 PencilKit 的墨水边写边画（见 InkTools.pkTool），这里不再有写完以后重新整理笔画的算法
enum InkShape {}

// MARK: - 飞线

extension InkShape {
    /// 笔画上的一个点：位置，和从落笔算起过了多久（秒）
    struct Sample {
        var location: CGPoint
        var time: TimeInterval
    }

    /// 一步跨出去至少这么远才可能是飞线
    static let spikeMinJump: CGFloat = 120
    /// 手写不出这么快的一步（每秒多少 pt；约每秒六米。见过的飞线是十万以上；甩得再快的一笔也就每秒两三米）
    static let spikeMinSpeed: CGFloat = 25_000
    /// 两个点的时间一样、算不出快慢时，要跨得更远才算
    static let spikeMinJumpUntimed: CGFloat = 240
    /// 飞出去的那一头最多几个点
    static let spikeMaxPoints = 3

    /// 去掉笔画里的“飞线”：Apple Pencil 落笔（或抬笔）的那一下，偶尔会报来一个离得很远的点
    ///（手掌同时碰到屏幕、屏幕贴膜、充电干扰时都见过），PencilKit 照着画，纸上就多出一条从这一笔拉到远处的笔直细线。
    ///
    /// 认的是“不可能写出来的一步”：一步跨出很远、快得手写不出来，而且跨过去的那一头只有一两个点，
    /// 笔画的其余部分都在另一头正常地写着（或者跨出去马上又跨回来）。很快地划一条长线不会被认成飞线：
    /// 那样每一步都差不多长，不是只有孤零零的一步。
    ///
    /// 宁可留着一条飞线，也不能动写对了的笔画：整笔绝不删掉，去掉飞出去的点以后剩不下一笔像样的（不到两个点），
    /// 或者这一笔本来就只有两三个点（很快地划一条直线，PencilKit 只留两三个点，和飞线分不出来），都原样留着。
    ///
    /// 返回要留下的点的下标；没有飞线（或者拿不准）返回 nil
    static func withoutSpikes(_ points: [Sample]) -> [Int]? {
        guard points.count >= 4 else { return nil }
        var keep = Array(points.indices)
        var changed = false
        // 一次去掉一处，去掉以后再从头看；一笔里最多也就两三处
        for _ in 0..<6 {
            guard keep.count >= 2, let cut = spike(in: keep.map { points[$0] }) else { break }
            keep.removeSubrange(cut)
            changed = true
        }
        guard changed, keep.count >= 2 else { return nil }
        return keep
    }

    /// 找一处飞线：返回要去掉的那几个点
    private static func spike(in p: [Sample]) -> Range<Int>? {
        let n = p.count
        guard n >= 2 else { return nil }
        func length(_ i: Int) -> CGFloat { distance(p[i].location, p[i + 1].location) }
        func isJump(_ i: Int) -> Bool {
            let l = length(i)
            guard l >= spikeMinJump else { return false }
            let dt = CGFloat(p[i + 1].time - p[i].time)
            return dt > 0 ? l / dt >= spikeMinSpeed : l >= spikeMinJumpUntimed
        }
        /// 这几个点挤在一起（相对跨出去的那一步来说）
        func compact(_ range: ClosedRange<Int>, against jump: CGFloat) -> Bool {
            range.allSatisfy { distance(p[$0].location, p[range.lowerBound].location) <= jump * 0.25 }
        }
        let jumps = (0..<(n - 1)).filter(isJump)
        guard let first = jumps.first, let last = jumps.last else { return nil }

        // 跨出去又跨回来：中间那一两个点是飞出去的
        for (a, b) in zip(jumps, jumps.dropFirst()) where b - a <= spikeMaxPoints {
            let back = distance(p[a].location, p[b + 1].location)
            if back <= min(length(a), length(b)) * 0.35 { return (a + 1)..<(b + 1) }
        }
        // 开头的一两个点在远处，然后一步跨到真正落笔的地方接着写
        if first < spikeMaxPoints, n - (first + 1) >= first + 1, compact(0...first, against: length(first)),
           first + 2 >= n || length(first + 1) <= length(first) * 0.35 {
            return 0..<(first + 1)
        }
        // 写得好好的，最后一步跨到远处
        let tail = n - 1 - last
        if tail <= spikeMaxPoints, last + 1 >= tail, compact((last + 1)...(n - 1), against: length(last)),
           last == 0 || length(last - 1) <= length(last) * 0.35 {
            return (last + 1)..<n
        }
        return nil
    }

    private static func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = a.x - b.x, dy = a.y - b.y
        return (dx * dx + dy * dy).squareRoot()
    }
}
