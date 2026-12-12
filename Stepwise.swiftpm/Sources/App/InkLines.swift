import CoreGraphics

/// 把手写笔画按上下分成一行一行。AI 白板发给模型的图左边按这里的行印行号，回复里说第几行有问题，就在这一行下面画红色波浪线
/// （BoardExport.textLines）。只看每一笔的外框：
/// 1. 字的笔画（不太扁、不太高）：两笔上下重叠够多就算同一行，连得上的都是一行。和笔画的先后顺序无关
/// 2. 分数线：正上方、正下方紧挨着字（分子、分母），同一高度旁边还有 =、+ 或居中的字，分子、分母和旁边的字算一行
/// 3. 扁的笔画（=、− 的横，5、7 的顶横，点，上下标、积分上下限这类小字）：挂到上下离得最近的那一行；
///    离哪一行都远的（单独写的减号、画的长横线）撑到一个字高，自己连成行
/// 4. 跨好几行的长笔画（方程组的大括号、长积分号、画的图）不算进哪一行；只有长笔画时每笔各算一行
///
/// 以前是按中心从上往下一笔一笔并，扁的笔画先撑成一个字高再比：5 的顶横先开了一行，“=” 的上横和它的重叠只差一点，
/// 自己又开了一行；后面的字只并进最先碰到的那一行，两行以后不再合并，“=” 就单独成了一行，红线只画在 “=” 下面。
/// 检查：Tools/check_ink_lines.swift（读随包的演示笔迹，再试分数、积分号、大括号、下划线这些情况）
enum InkLines {
    /// 每一行的外框，从上到下，最多 60 行
    static func lines(_ input: [CGRect]) -> [CGRect] {
        let rects = input.filter { !$0.isNull && !$0.isInfinite }
        guard !rects.isEmpty else { return [] }
        // 字有多高：不算横线、点这些扁的笔画
        let heights = rects.map(\.height).filter { $0 > 10 }.sorted()
        let typical = heights.isEmpty ? 24 : max(heights[heights.count / 2], 14)
        // 比一个字高出 2.6 倍的是跨行的长笔画
        let usable = rects.filter { $0.height <= typical * 2.6 }
        // 字的笔画按上沿排好，下面找重叠时碰到第一个完全在下面的就可以停
        let solid = usable.filter { $0.height >= typical * 0.5 }.sorted { $0.minY < $1.minY }
        let flat = usable.filter { $0.height < typical * 0.5 }

        // 连在一起的字是一行（并查集）
        var parent = Array(solid.indices)
        func root(_ i: Int) -> Int {
            var i = i
            while parent[i] != i {
                parent[i] = parent[parent[i]]
                i = parent[i]
            }
            return i
        }
        func join(_ a: Int, _ b: Int) { parent[root(b)] = root(a) }

        // 1. 两笔上下重叠超过矮的那一笔（最多按一个字高算）的 35%
        for i in solid.indices {
            for j in (i + 1)..<solid.count {
                let a = solid[i], b = solid[j]
                if b.minY >= a.maxY { break }
                if min(a.maxY, b.maxY) - b.minY > min(a.height, b.height, typical) * 0.35 { join(i, j) }
            }
        }

        // 2. 分数线。旁边要有居中的字或运算符号，答案下面的下划线、5 和 7 的顶横才不会把挨得近的上下两行连起来
        let reach = typical * 0.4
        func spans(_ bar: CGRect, _ s: CGRect) -> Bool { s.midX >= bar.minX && s.midX <= bar.maxX }
        func below(_ bar: CGRect) -> Int? {
            solid.indices.first { spans(bar, solid[$0]) && solid[$0].midY > bar.maxY && solid[$0].minY - bar.maxY <= reach }
        }
        for bar in flat {
            guard let up = solid.indices.first(where: {
                spans(bar, solid[$0]) && solid[$0].midY < bar.minY && bar.minY - solid[$0].maxY <= reach
            }), let down = below(bar) else { continue }
            func level(_ s: CGRect) -> Bool {
                (s.maxX <= bar.minX || s.minX >= bar.maxX) && abs(s.midY - bar.midY) <= typical * 0.3
            }
            let centred = solid.indices.filter { level(solid[$0]) }
            // 下面连着字的扁笔画（5、7 的顶横）不算运算符号
            guard !centred.isEmpty || flat.contains(where: { $0 != bar && level($0) && below($0) == nil }) else { continue }
            for i in [down] + centred { join(up, i) }
        }

        var slot: [Int: Int] = [:]
        var base: [CGRect] = []
        for i in solid.indices {
            let r = root(i)
            if let k = slot[r] {
                base[k] = base[k].union(solid[i])
            } else {
                slot[r] = base.count
                base.append(solid[i])
            }
        }

        // 3. 扁的笔画：中心在哪一行里或离它不到半个字高，就算那一行的（几行一样近时挑中心更近的）
        var lines = base
        var loose: [CGRect] = []
        for r in flat {
            func distance(_ line: CGRect) -> CGFloat { max(0, line.minY - r.midY, r.midY - line.maxY) }
            let nearest = base.indices.min { a, b in
                let da = distance(base[a]), db = distance(base[b])
                return da != db ? da < db : abs(base[a].midY - r.midY) < abs(base[b].midY - r.midY)
            }
            if let nearest, distance(base[nearest]) <= typical * 0.5 {
                lines[nearest] = lines[nearest].union(r)
            } else {
                loose.append(r)
            }
        }
        // 离哪一行都远的：撑到一个字高（才有地方印行号、画红线），中心挨着的连成一行
        let band = typical * 0.8
        var run: (rect: CGRect, mid: CGFloat)?
        for r in loose.sorted(by: { $0.midY < $1.midY }) {
            let tall = r.insetBy(dx: 0, dy: -(band - r.height) / 2)
            if let last = run, r.midY - last.mid < band * 0.65 {
                run = (last.rect.union(tall), r.midY)
            } else {
                if let last = run { lines.append(last.rect) }
                run = (tall, r.midY)
            }
        }
        if let last = run { lines.append(last.rect) }

        // 4. 只有长笔画（画了一个图）：每笔各算一行
        if lines.isEmpty { lines = rects }
        return Array(lines.sorted { $0.minY < $1.minY }.prefix(60))
    }
}
