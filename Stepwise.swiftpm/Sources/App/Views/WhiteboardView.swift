import SwiftUI
#if os(iOS)
import PencilKit
import PhotosUI
import VisionKit
#endif

// MARK: - 纸的点阵、方格

/// 笔记手写块的纸：点阵或方格，纸色不变（白板的纸跟着滚动、缩放画，见 BoardPatternView）
struct PaperPattern: View {
    let style: PaperStyle

    var body: some View {
        Canvas { context, size in
            let s = PaperStyle.spacing
            switch style {
            case .blank:
                break
            case .dots:
                var path = Path()
                var y = s
                while y < size.height {
                    var x = s
                    while x < size.width {
                        path.addEllipse(in: CGRect(x: x - 1.2, y: y - 1.2, width: 2.4, height: 2.4))
                        x += s
                    }
                    y += s
                }
                context.fill(path, with: .color(Color.primary.opacity(0.2)))
            case .grid:
                var path = Path()
                var x = s
                while x < size.width {
                    path.move(to: CGPoint(x: x, y: 0))
                    path.addLine(to: CGPoint(x: x, y: size.height))
                    x += s
                }
                var y = s
                while y < size.height {
                    path.move(to: CGPoint(x: 0, y: y))
                    path.addLine(to: CGPoint(x: size.width, y: y))
                    y += s
                }
                context.stroke(path, with: .color(Color.primary.opacity(0.09)), lineWidth: 0.7)
            }
        }
        .allowsHitTesting(false)
    }
}

/// 对话栏里一条回复的结论图标：对了、再看看、提示、提问
struct BoardVerdictIcon: View {
    let note: BoardNote
    var streaming = false

    var body: some View {
        if streaming && note.verdict == nil && note.text.isEmpty {
            ProgressView().controlSize(.mini).frame(width: 18)
        } else {
            Image(systemName: Self.icon(note)).foregroundStyle(Self.color(note)).frame(width: 18)
        }
    }

    static func icon(_ note: BoardNote) -> String {
        guard note.isCheck else { return "bubble.left.fill" }
        switch note.verdict {
        case "correct": return "checkmark.circle.fill"
        case "wrong": return "exclamationmark.circle.fill"
        default: return "lightbulb.fill"
        }
    }

    static func color(_ note: BoardNote) -> Color {
        guard note.isCheck else { return Ink.blue }
        switch note.verdict {
        case "correct": return Ink.green
        case "wrong": return Ink.red
        default: return .orange
        }
    }

    static func title(_ note: BoardNote) -> String {
        if let q = note.question { return q }
        switch note.verdict {
        case "correct": return L("对了")
        case "wrong": return L("再看看")
        case "unsure": return L("提示")
        default: return L("检查")
        }
    }
}

#if os(iOS)

// MARK: - 白板

/// 白板现在显示的位置：画布坐标 p 在屏幕上是 p × zoom − offset。滚动时每一帧都变，单独放，只有画布上面那一层（题目、标记）跟着刷新
final class BoardViewport: ObservableObject {
    @Published var offset: CGPoint = .zero
    @Published var zoom: CGFloat = 1
    /// 对话栏里点了某一条：画布上它圈的地方闪两下（每点一次加一）。放在这里，只有画布上面那一层跟着刷新，对话栏不重画
    @Published var pulse = 0

    func screen(_ p: CGPoint) -> CGPoint {
        CGPoint(x: p.x * zoom - offset.x, y: p.y * zoom - offset.y)
    }

    func screen(_ r: CGRect) -> CGRect {
        CGRect(origin: screen(r.origin), size: CGSize(width: r.width * zoom, height: r.height * zoom))
    }
}

/// 圈出来（或框选）的笔迹和贴在纸上的题目，等着发给 AI
struct BoardSelection: Equatable {
    let id = UUID()
    var strokes: [PKStroke]
    var bounds: CGRect
    /// 要不要画虚线框。框选（套索）出来的自己有选框（见 InkLasso.swift），不再画一个
    var showsFrame = true
    /// 圈到的题目块（拍照导入、贴在纸上的）
    var questionIDs: [UUID] = []

    static func == (a: BoardSelection, b: BoardSelection) -> Bool { a.id == b.id }
}

/// 框选出来的那一块，单独一个对象，只有画布上面那一层（BoardOverlay）看着它。
/// 放在 BoardState 上时每框选、挪一次，整个白板页面连对话栏都要重画：对话栏里公式多的时候要几百毫秒，选框出来以后还卡一下
final class BoardPicked: ObservableObject {
    @Published var current: BoardSelection?
}

/// 一块白板的画布状态：框选、滚动位置、画布有多大、题目块和对话栏
final class BoardState: ObservableObject {
    let picked = BoardPicked()
    var selection: BoardSelection? {
        get { picked.current }
        set { picked.current = newValue }
    }
    let viewport = BoardViewport()
    weak var canvas: PadCanvasView?
    weak var pattern: BoardPatternView?
    weak var model: HandwritingModel?
    /// 对话栏里选中的那一条（画布上只标它圈的地方和红线）；nil 是最新的一条
    @Published var focusedNote: UUID?
    /// 对话栏输入框里打了一半的字：对话栏在“右边一栏”和“浮着”之间换的时候（转屏、拉左栏）不丢
    @Published var draft = ""
    /// 题目块按这个缩放排版：缩放的手势停下来才换（重排网页里的字要一会儿），拖的时候先整块放大缩小着看
    @Published var layoutZoom: CGFloat = 1
    /// 贴在纸上的题目块（圈的时候要知道圈没圈到）
    var blocks: [BoardQuestion] = []
    /// 量到的每个题目块的高度（纸的坐标）
    var questionHeights: [UUID: CGFloat] = [:]
    /// 题目块最低到哪里（纸的坐标）：画布至少要这么高，才滚得到
    var contentBottom: CGFloat = 0
    /// 窄屏时对话栏浮在白板右边，盖住了这么宽（屏幕上的点）：翻过去露出来时不算这一块
    var coveredRight: CGFloat = 0
    /// 打开时回到上次的位置和缩放：白板第一次有了尺寸时用上
    var pendingRestore: ReadingPosition?
    /// 这块白板；打开以后才设，之前的滚动（画布刚排版、还没回到上次的位置）不存
    var boardID: UUID?
    private let autosave = PositionAutosave()
    /// 上次看到的最下沿（纸的坐标）：画布至少要这么高，才滚得回去
    private var restoredBottom: CGFloat = 0

    /// 现在的位置和缩放，下次打开回到这里
    var position: ReadingPosition? {
        guard let canvas, canvas.zoomScale > 0 else { return nil }
        return ReadingPosition(x: canvas.contentOffset.x, y: canvas.contentOffset.y, zoom: canvas.zoomScale)
    }

    /// 滚动、缩放了：停下来以后存下位置
    func viewportChanged() {
        syncViewport()
        guard let boardID, pendingRestore == nil else { return }
        autosave.changed(boardID) { [weak self] in
            guard let self, self.pendingRestore == nil, self.canvas?.window != nil else { return nil }
            return self.position
        }
    }

    func syncViewport() {
        guard let canvas else { return }
        let offset = canvas.contentOffset, zoom = canvas.zoomScale
        if viewport.offset != offset { viewport.offset = offset }
        if viewport.zoom != zoom { viewport.zoom = zoom }
        pattern?.update(offset: offset, zoom: zoom)
    }

    /// 缩放停下来了：题目块按新的大小重新排版（字才清楚）。放到 2 倍以上不再跟着排大，网页太大很占内存
    func zoomSettled() {
        guard let canvas else { return }
        let target = min(max(canvas.zoomScale, 0.2), 2)
        if abs(target - layoutZoom) / max(layoutZoom, 0.01) > 0.03 { layoutZoom = target }
    }

    /// 屏幕上看得见的白板有多大。画布本身固定是一个大方块（见 BoardContainerView），比看得见的大，多出来的被裁掉
    var visibleSize: CGSize = .zero

    /// 看得见的那一块（纸的坐标），不算浮着的对话栏盖住的地方
    var visibleRect: CGRect {
        guard let canvas, canvas.zoomScale > 0, visibleSize.width > 1 else { return .zero }
        let z = canvas.zoomScale
        return CGRect(x: canvas.contentOffset.x / z, y: canvas.contentOffset.y / z,
                      width: max(1, visibleSize.width - coveredRight) / z, height: visibleSize.height / z)
    }

    /// 画布每次加长这么多（纸的坐标）：一次加一大截，不会每写一行就改一次大小
    private static let growStep: CGFloat = 1200

    /// 画布的大小跟着写的内容加长；PencilKit 的 contentSize 是缩放后的大小
    func updateContentSize() {
        guard let canvas, let model else { return }
        let zoom = max(canvas.zoomScale, 0.01)
        // 不用 drawing.bounds：套索挪过几笔以后它要把整份笔迹重新量一遍
        let bottom = model.inkBottom
        let needed = max(2400, bottom + 1200, contentBottom + 1200, visibleSize.height / zoom, restoredBottom)
        let height = (needed / Self.growStep).rounded(.up) * Self.growStep
        let size = CGSize(width: Whiteboard.canvasWidth * zoom, height: height * zoom)
        if abs(canvas.contentSize.width - size.width) > 0.5 || abs(canvas.contentSize.height - size.height) > 0.5 {
            // 写字时改画布大小也可能打断这一笔：等抬笔
            canvas.whenIdle { [weak canvas] in canvas?.contentSize = size }
        }
    }

    /// 白板有了尺寸（或变了大小）：最小缩放到能看见整个宽度
    func layout() {
        guard let canvas, visibleSize.width > 1 else { return }
        let minZoom = max(0.25, min(1, visibleSize.width / Whiteboard.canvasWidth))
        if abs(canvas.minimumZoomScale - minZoom) > 0.001 { canvas.minimumZoomScale = minZoom }
        if canvas.maximumZoomScale != 3 { canvas.maximumZoomScale = 3 }
        updateContentSize()
        if let restore = pendingRestore {
            pendingRestore = nil
            apply(restore)
        }
        syncViewport()
        zoomSettled()
    }

    /// 回到上次的位置和缩放
    private func apply(_ position: ReadingPosition) {
        guard let canvas else { return }
        let zoom = min(max(CGFloat(position.zoom), canvas.minimumZoomScale), canvas.maximumZoomScale)
        if abs(canvas.zoomScale - zoom) > 0.001 { canvas.zoomScale = zoom }
        restoredBottom = (CGFloat(position.y) + visibleSize.height) / zoom
        updateContentSize()
        var offset = CGPoint(x: position.x, y: position.y)
        offset.x = min(max(0, offset.x), max(0, canvas.contentSize.width - visibleSize.width))
        offset.y = min(max(0, offset.y), max(0, canvas.contentSize.height - visibleSize.height))
        if offset != canvas.contentOffset { canvas.contentOffset = offset }
    }

    /// 下面笔的工具条盖住白板的高度（屏幕上的点）：翻过去露出来时不算这一块
    static let paletteHeight: CGFloat = 84

    /// 让纸上这一块（纸的坐标）露出来；已经看得见就不动，太大时先露出左上角。
    /// centered：露不全的那个方向把它挪到正中间（“在白板上看”），不是刚好贴着边。
    /// 返回要不要滚（滚的时候有动画）
    @discardableResult
    func reveal(_ rect: CGRect, centered: Bool = false) -> Bool {
        guard let canvas, visibleSize.width > 1 else { return false }
        let z = canvas.zoomScale
        let target = CGRect(x: rect.minX * z, y: rect.minY * z, width: rect.width * z, height: rect.height * z)
            .insetBy(dx: -24, dy: -24)
        let width = max(1, visibleSize.width - coveredRight)
        let height = max(1, visibleSize.height - Self.paletteHeight)
        // 画布比看得见的大，scrollRectToVisible 会把裁掉的那块也当成看得见：按看得见的大小自己算
        var offset = canvas.contentOffset
        if centered {
            if target.minX < offset.x || target.maxX > offset.x + width {
                offset.x = target.width <= width ? target.midX - width / 2 : target.minX
            }
            if target.minY < offset.y || target.maxY > offset.y + height {
                offset.y = target.height <= height ? target.midY - height / 2 : target.minY
            }
        } else {
            if target.maxX > offset.x + width { offset.x = target.maxX - width }
            if target.minX < offset.x { offset.x = target.minX }
            if target.maxY > offset.y + height { offset.y = target.maxY - height }
            if target.minY < offset.y { offset.y = target.minY }
        }
        offset.x = min(max(0, offset.x), max(0, canvas.contentSize.width - visibleSize.width))
        offset.y = min(max(0, offset.y), max(0, canvas.contentSize.height - visibleSize.height))
        guard abs(offset.x - canvas.contentOffset.x) > 0.5 || abs(offset.y - canvas.contentOffset.y) > 0.5 else { return false }
        canvas.setContentOffset(offset, animated: true)
        return true
    }

    /// “在白板上看”：选中这一条，翻到它圈的地方（看得见就不翻），再闪两下，看得见也知道是哪一块
    func show(_ note: BoardNote) {
        if focusedNote != note.id { focusedNote = note.id }
        if reveal(note.region.rect, centered: true) {
            // 滚完再闪，不然闪的时候还在动
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) { [weak self] in self?.viewport.pulse += 1 }
        } else {
            viewport.pulse += 1
        }
    }

    /// 笔迹变了（写了、擦了、拖动了选中的笔迹）：框选作废，画布可能要加长
    func drawingChanged() {
        if selection != nil { selection = nil }
        updateContentSize()
    }

    /// 题目块在纸上占的地方
    func frame(of block: BoardQuestion) -> CGRect {
        block.frame(height: questionHeights[block.id])
    }

    /// 按圈出的形状选出里面的笔迹（一笔有一半以上在圈里就算）和题目块（一大半在圈里就算）
    func select(polygon: [CGPoint]) {
        guard polygon.count >= 3, let model else { selection = nil; return }
        let path = CGMutablePath()
        path.addLines(between: polygon)
        path.closeSubpath()
        let box = path.boundingBox
        guard box.width > 16 || box.height > 16 else { selection = nil; return }
        let chosen = model.drawing.strokes.filter { stroke in
            guard stroke.renderBounds.intersects(box) else { return false }
            let points = stroke.path.interpolatedPoints(by: .distance(6)).map { $0.location.applying(stroke.transform) }
            guard !points.isEmpty else { return false }
            let inside = points.reduce(0) { $0 + (path.contains($1) ? 1 : 0) }
            return inside * 2 >= points.count
        }
        // 题目块：均匀取 9 个点，5 个以上在圈里
        let picked = blocks.filter { block in
            let f = frame(of: block)
            guard f.intersects(box) else { return false }
            var inside = 0
            for i in 0..<3 {
                for j in 0..<3 {
                    let p = CGPoint(x: f.minX + f.width * (CGFloat(i) + 0.5) / 3, y: f.minY + f.height * (CGFloat(j) + 0.5) / 3)
                    if path.contains(p) { inside += 1 }
                }
            }
            return inside >= 5
        }
        let rects = chosen.map(\.renderBounds) + picked.map(frame(of:))
        guard let first = rects.first else { selection = nil; return }
        let bounds = rects.dropFirst().reduce(first) { $0.union($1) }
        selection = BoardSelection(strokes: chosen, bounds: bounds, questionIDs: picked.map(\.id))
    }

    /// 圈出来问画的那一笔：沿着它的形状选
    func select(circle stroke: PKStroke) {
        let points = stroke.path.interpolatedPoints(by: .distance(4)).map { $0.location.applying(stroke.transform) }
        select(polygon: points)
    }

    /// 之前圈过的那一处现在的笔迹（重新批改、接着问时用）：一笔有一半以上落在那一块（四周放宽一点）里就算
    func strokes(in rect: CGRect) -> [PKStroke] {
        guard let model else { return [] }
        let area = rect.insetBy(dx: -40, dy: -40)
        return model.drawing.strokes.filter { stroke in
            guard stroke.renderBounds.intersects(area) else { return false }
            let points = stroke.path.interpolatedPoints(by: .distance(6)).map { $0.location.applying(stroke.transform) }
            guard !points.isEmpty else { return false }
            return points.filter(area.contains).count * 2 >= points.count
        }
    }

    /// 对话栏里那一处的小图：现在那一块的笔迹，高不超过 height、宽不超过 width（屏幕上的点）
    func thumbnail(of rect: CGRect, width: CGFloat, height: CGFloat) -> UIImage? {
        // 只截那一块里的笔迹（圈的地方可能还包着很宽的题目块，整块截下来字就太小了）
        let strokes = strokes(in: rect)
        guard let first = strokes.first else { return nil }
        let area = strokes.dropFirst().reduce(first.renderBounds) { $0.union($1.renderBounds) }.insetBy(dx: -10, dy: -10)
        guard area.width > 1, area.height > 1 else { return nil }
        let fit = min(width / area.width, height / area.height)
        let scale = min(2, max(0.02, fit * 2))
        var image: UIImage?
        UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
            image = PKDrawing(strokes: strokes).image(from: area, scale: scale)
        }
        return image
    }

    /// 拍照导入的题目放在哪里：看得见的地方靠左上，往下找一块没写字、没有别的题目的空地方
    func spotForQuestion() -> (origin: CGPoint, width: CGFloat) {
        let visible = visibleRect
        let margin: CGFloat = 32
        let left = visible.width > 1 ? visible.minX + margin : margin
        let width = min(1000, max(420, (visible.width > 1 ? visible.width : 900) - margin * 2), Whiteboard.canvasWidth - left - margin)
        let y = freeY(x: left, width: width, height: 320, from: max(margin, visible.minY + margin))
        return (CGPoint(x: left, y: y), width)
    }

    /// 从 from 往下找第一个放得下 width × height、不压着笔迹和别的题目块的位置（纸的坐标）
    func freeY(x: CGFloat, width: CGFloat, height: CGFloat, from: CGFloat, excluding: UUID? = nil) -> CGFloat {
        let column = CGRect(x: x, y: 0, width: width, height: .greatestFiniteMagnitude)
        let obstacles = (model?.drawing.strokes.map(\.renderBounds) ?? []).filter { $0.intersects(column) }
            + blocks.filter { $0.id != excluding }.map(frame(of:))
        var y = from
        for _ in 0..<200 {
            let candidate = CGRect(x: x, y: y, width: width, height: height)
            guard let hit = obstacles.filter({ $0.intersects(candidate) }).max(by: { $0.maxY < $1.maxY }) else { break }
            y = hit.maxY + 40
        }
        return y
    }

    /// 对话栏里打字问、又没有之前圈过的地方时，问的是哪道题：看得见的里面最靠上的，都看不见就最近的
    func visibleBlock() -> BoardQuestion? {
        let visible = visibleRect
        let shown = blocks.filter { frame(of: $0).intersects(visible) }
        if let top = shown.min(by: { $0.y < $1.y }) { return top }
        return blocks.min { abs(frame(of: $0).midY - visible.midY) < abs(frame(of: $1).midY - visible.midY) }
    }
}

/// 发给 AI 的图片：框住的笔迹放在白底上，左边按行印上行号，AI 才能说出是哪一行
enum BoardExport {
    struct Result {
        var image: Data
        /// 每一行在画布上的位置，行号从 1 开始
        var lines: [CGRect]
    }

    static func make(_ strokes: [PKStroke]) -> Result? {
        guard let first = strokes.first else { return nil }
        let bounds = strokes.dropFirst().reduce(first.renderBounds) { $0.union($1.renderBounds) }
        let lines = textLines(strokes)
        let area = bounds.insetBy(dx: -16, dy: -16)
        // 图片最长一边 1800 像素左右，字小的时候放大一点
        let scale = min(2, max(0.5, 1800 / max(area.width, area.height)))
        var ink: UIImage!
        UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
            ink = PKDrawing(strokes: strokes).image(from: area, scale: scale)
        }
        // 行号的字和左边留白：图片缩小时按比例放大，缩小后还看得清
        let grow = 1 / min(scale, 1)
        let gutter: CGFloat = lines.isEmpty ? 0 : 40 * grow
        let size = CGSize(width: area.width + gutter, height: area.height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            let attributes: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedDigitSystemFont(ofSize: 15 * grow, weight: .semibold),
                .foregroundColor: UIColor.gray
            ]
            for (i, line) in lines.enumerated() {
                let label = "\(i + 1)" as NSString
                let labelSize = label.size(withAttributes: attributes)
                label.draw(at: CGPoint(x: gutter - 8 * grow - labelSize.width, y: line.midY - area.minY - labelSize.height / 2),
                           withAttributes: attributes)
            }
            if gutter > 0 {
                UIColor.gray.withAlphaComponent(0.4).setFill()
                // fill(_:) 默认是 copy 混合，半透明会变成深色竖线
                context.fill(CGRect(x: gutter - 2, y: 0, width: 1, height: size.height), blendMode: .normal)
            }
            ink.draw(in: CGRect(x: gutter, y: 0, width: area.width, height: area.height))
        }
        guard let cg = image.cgImage, let normalized = ImageUtil.jpeg(cg, maxPixel: 1800) else { return nil }
        return Result(image: normalized, lines: lines)
    }

    /// 把笔画按上下分成一行一行：上下有一大半重叠的算同一行。跨好几行的长笔画（分数线旁的大括号、积分号）不单独算一行
    static func textLines(_ strokes: [PKStroke]) -> [CGRect] {
        let rects = strokes.map(\.renderBounds).filter { !$0.isNull && !$0.isInfinite }
        guard !rects.isEmpty else { return [] }
        // 字有多高：不算横线、点这些扁的笔画
        let heights = rects.map(\.height).filter { $0 > 10 }.sorted()
        let typical = heights.isEmpty ? 24 : max(heights[heights.count / 2], 14)
        // 扁的笔画（“=”“+”的横、减号、点）按一个字的高度算，才会和同一行的字连上
        func band(_ r: CGRect) -> CGRect {
            let h = typical * 0.8
            return r.height >= h ? r : r.insetBy(dx: 0, dy: -(h - r.height) / 2)
        }
        let normal = rects.filter { $0.height <= typical * 2.6 }.map(band).sorted { $0.midY < $1.midY }
        var lines: [CGRect] = []
        for r in normal {
            if let i = lines.firstIndex(where: { line in
                min(line.maxY, r.maxY) - max(line.minY, r.minY) > min(r.height, typical) * 0.35
            }) {
                lines[i] = lines[i].union(r)
            } else {
                lines.append(r)
            }
        }
        // 只有长笔画（画了一个图）：每笔各算一行
        if lines.isEmpty { lines = rects }
        return Array(lines.sorted { $0.minY < $1.minY }.prefix(60))
    }
}

/// 白板的纸：点阵或方格，跟着画布滚动、缩放。
/// 纸画在比看得见的地方大一格的一块上：滚动时只把这一块挪一挪（挪不到一格），缩放、换纸、改大小时才重画。
/// 以前每滚一帧都把整屏的点（上千个）重新画一遍
final class BoardPatternView: UIView {
    var style: PaperStyle = .dots
    private(set) var offset: CGPoint = .zero
    private(set) var zoom: CGFloat = 1
    private let tile = BoardPatternTile()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
        clipsToBounds = true
        tile.owner = self
        addSubview(tile)
        layoutTile()
    }

    required init?(coder: NSCoder) { fatalError() }

    /// 画出来的那一块比看得见的大出这么多
    static let margin: CGFloat = 96

    /// 点（格子）的间距：缩得很小时点太密，隔一个画一个
    var step: CGFloat {
        // 缩放不是正常的数（0、负数、NaN）时下面的循环停不下来
        guard zoom.isFinite, zoom > 0.001 else { return PaperStyle.spacing }
        var step = PaperStyle.spacing * zoom
        while step < 14 { step *= 2 }
        return step
    }

    func update(offset: CGPoint, zoom: CGFloat) {
        guard offset != self.offset || zoom != self.zoom else { return }
        let zoomChanged = zoom != self.zoom
        self.offset = offset
        self.zoom = zoom
        if zoomChanged {
            layoutTile()
            tile.setNeedsDisplay()
        }
        shiftTile()
    }

    /// 换了纸（或深浅色）：重画
    override func setNeedsDisplay() {
        super.setNeedsDisplay()
        tile.isHidden = style == .blank
        tile.setNeedsDisplay()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutTile()
    }

    private func layoutTile() {
        // 多出来的一圈按最大的间距留（放到最大 3 倍时一格 84），大小不跟着缩放变。
        // 以前多出一格，缩放时每一帧这一块的大小都不一样，每一帧都要另开一张整屏的位图
        let margin = max(Self.margin, (step / 32).rounded(.up) * 32)
        let size = CGSize(width: bounds.width + margin, height: bounds.height + margin)
        if tile.bounds.size != size {
            tile.bounds = CGRect(origin: .zero, size: size)
            tile.center = CGPoint(x: size.width / 2, y: size.height / 2)
            tile.setNeedsDisplay()
        }
        tile.isHidden = style == .blank
        shiftTile()
    }

    /// 纸上 (offset + x) 是间距的整数倍的地方有点：这一块从 0 开始每隔一格画一个点，往左上挪 offset 除以间距的余数
    private func shiftTile() {
        let s = step
        func phase(_ v: CGFloat) -> CGFloat { v - (v / s).rounded(.down) * s }
        tile.transform = CGAffineTransform(translationX: -phase(offset.x), y: -phase(offset.y))
    }
}

/// 白板纸实际画出来的那一块
final class BoardPatternTile: UIView {
    weak var owner: BoardPatternView?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
        contentMode = .redraw
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: BoardPatternTile, _) in view.setNeedsDisplay() }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ rect: CGRect) {
        guard let owner, owner.style != .blank, let ctx = UIGraphicsGetCurrentContext() else { return }
        let step = owner.step, zoom = owner.zoom
        switch owner.style {
        case .dots:
            ctx.setFillColor(UIColor.label.withAlphaComponent(0.2).cgColor)
            let r: CGFloat = min(1.6, max(0.9, 1.2 * zoom))
            var y: CGFloat = 0
            while y < bounds.height + r {
                var x: CGFloat = 0
                while x < bounds.width + r {
                    ctx.fillEllipse(in: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2))
                    x += step
                }
                y += step
            }
        case .grid:
            ctx.setStrokeColor(UIColor.label.withAlphaComponent(0.09).cgColor)
            ctx.setLineWidth(0.7)
            var x: CGFloat = 0
            while x < bounds.width {
                ctx.move(to: CGPoint(x: x, y: 0))
                ctx.addLine(to: CGPoint(x: x, y: bounds.height))
                x += step
            }
            var y: CGFloat = 0
            while y < bounds.height {
                ctx.move(to: CGPoint(x: 0, y: y))
                ctx.addLine(to: CGPoint(x: bounds.width, y: y))
                y += step
            }
            ctx.strokePath()
        case .blank:
            break
        }
    }
}

/// 手指从窗口最左边向右划：只认手指（笔从最左边落下照样写字）。
/// 不是从最左边落下的手指马上失败，不耽误滚动画布
final class LeftEdgeSwipe: UIGestureRecognizer {
    /// 落在离窗口左边多近的地方才算
    static let edgeWidth: CGFloat = 24
    private var start: CGPoint?

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    // 书写手势认出来了也不挤掉它：笔不归它管，手指只有在“手指书写”关着时才会来（那时手指不写字）
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard start == nil, touches.count == 1, let touch = touches.first,
              touch.location(in: nil).x <= Self.edgeWidth else {
            state = .failed
            return
        }
        start = touch.location(in: nil)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let start, let touch = touches.first else { return }
        let p = touch.location(in: nil)
        let dx = p.x - start.x, dy = abs(p.y - start.y)
        if dx < -8 || (dy > 40 && dy > dx) {
            state = .failed
        } else if dx > 50 && dx > dy * 1.5 {
            state = .ended
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        if state == .possible { state = .failed }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        if state == .possible { state = .failed }
    }

    override func reset() {
        start = nil
    }
}

/// 画布外面包一层：纸在下面，画布在上面。
///
/// 画布的大小固定不变：一个边长等于屏幕长边的方块，贴在左上角，看不见的部分被这一层裁掉，
/// 白板变大变小（全屏、收起左栏、分屏、转屏、弹出键盘）只改画布的 contentInset。
/// PencilKit 的画布一改大小常常不重画已有的笔迹，以前只能清空再放回逼它重画，字就会闪一下；
/// 画布大小不变，就不用再重画
final class BoardContainerView: UIView {
    weak var state: BoardState?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let canvas = state?.canvas, let window, bounds.width > 1, bounds.height > 1 else { return }
        let screen = window.screen.bounds.size
        let side = max(screen.width, screen.height, bounds.width, bounds.height).rounded(.up)
        if canvas.frame.size.width < side || canvas.frame.origin != .zero {
            let first = canvas.frame.width < 1
            canvas.frame = CGRect(x: 0, y: 0, width: side, height: side)
            // 只会在接上更大的屏幕时发生：这时才需要逼它重画
            if !first { canvas.refreshRendering() }
        }
        // 多出来、被裁掉的部分算作内边距：滚得到内容的最右边、最下边，滚动条也在看得见的边上
        let insets = UIEdgeInsets(top: 0, left: 0,
                                  bottom: max(0, canvas.bounds.height - bounds.height),
                                  right: max(0, canvas.bounds.width - bounds.width))
        if canvas.contentInset != insets {
            canvas.contentInset = insets
            canvas.verticalScrollIndicatorInsets = insets
            canvas.horizontalScrollIndicatorInsets = insets
        }
        state?.visibleSize = bounds.size
        state?.layout()
    }
}

/// 白板的画布：可以滚动、双指缩放；框选、圈出来问选中的笔迹交给 BoardState
struct BoardCanvas: UIViewRepresentable {
    @ObservedObject var model: HandwritingModel
    @ObservedObject var tools: InkTools
    let state: BoardState
    let paper: PaperStyle
    /// 全屏时从屏幕最左边用手指向右拽：拉回左栏。为 nil 时不响应
    var onEdgePull: (() -> Void)?

    func makeUIView(context: Context) -> BoardContainerView {
        let container = BoardContainerView()
        container.backgroundColor = .clear
        container.clipsToBounds = true
        container.state = state

        // 只认手指的屏幕边缘手势：笔从最左边落下照样写字
        let edge = LeftEdgeSwipe(target: context.coordinator, action: #selector(Coordinator.edgePan(_:)))
        edge.delegate = context.coordinator
        container.addGestureRecognizer(edge)
        context.coordinator.edgeGesture = edge

        let pattern = BoardPatternView(frame: container.bounds)
        pattern.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        pattern.style = paper

        // 大小固定，由 BoardContainerView 定，不跟着白板变
        let canvas = PadCanvasView(frame: .zero)
        canvas.backgroundColor = .clear
        canvas.isOpaque = false
        canvas.overrideUserInterfaceStyle = .light
        canvas.contentInsetAdjustmentBehavior = .never
        canvas.isScrollEnabled = true
        canvas.minimumZoomScale = 0.25
        canvas.maximumZoomScale = 3
        canvas.bouncesZoom = true
        canvas.showsCoverWhileReplacing = true
        canvas.delegate = context.coordinator
        // 手指从最左边向右拽是拉回左栏，不是滚动画布（不在边上落下的手指，边缘手势马上就失败，不耽误滚动）
        canvas.panGestureRecognizer.require(toFail: edge)
        let pencil = UIPencilInteraction()
        pencil.delegate = context.coordinator
        canvas.addInteraction(pencil)
        canvas.drawingGestureRecognizer.addTarget(context.coordinator, action: #selector(NotebookCanvas.Coordinator.drawingGesture(_:)))
        // 白板往下写会自己加长：框选的笔迹可以往下挪
        canvas.growsDown = true
        // 手指点空白处不弹 PencilKit 自带的“全选 / 插入空行”
        canvas.hidesSystemEditMenu = true

        container.addSubview(pattern)
        container.addSubview(canvas)
        state.canvas = canvas
        state.pattern = pattern
        state.model = model
        model.attach(canvas)
        return container
    }

    func updateUIView(_ uiView: BoardContainerView, context: Context) {
        context.coordinator.onEdgePull = onEdgePull
        context.coordinator.edgeGesture?.isEnabled = onEdgePull != nil
        if let canvas = state.canvas {
            if model.canvas !== canvas { model.attach(canvas) } else { model.applyTools() }
        }
        if let pattern = state.pattern, pattern.style != paper {
            pattern.style = paper
            pattern.setNeedsDisplay()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(model: model, state: state) }

    /// 在笔记画布的基础上：滚动、缩放时挪纸和上面一层（题目、标记）
    final class Coordinator: NotebookCanvas.Coordinator, UIGestureRecognizerDelegate {
        let state: BoardState
        var onEdgePull: (() -> Void)?
        weak var edgeGesture: LeftEdgeSwipe?

        init(model: HandwritingModel, state: BoardState) {
            self.state = state
            super.init(model: model)
        }

        /// 从最左边向右拽了一段：拉回左栏
        @objc func edgePan(_ gesture: LeftEdgeSwipe) {
            if gesture.state == .ended { onEdgePull?() }
        }

        /// 笔正在写的时候手掌碰到最左边、打开了手指书写（手指是来写字的）时，都不算拉左栏。
        /// 手指书写时不去取消已经开始的一笔：关掉再打开书写手势会让 PencilKit 有一块纸不再重画
        @objc func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer === edgeGesture else { return true }
            guard let canvas = state.canvas else { return false }
            return !canvas.isPencilDown && canvas.drawingPolicy != .anyInput
        }

        @objc func scrollViewDidScroll(_ scrollView: UIScrollView) { state.viewportChanged() }
        @objc func scrollViewDidZoom(_ scrollView: UIScrollView) { state.viewportChanged() }
        @objc func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
            state.updateContentSize()
            state.syncViewport()
            state.zoomSettled()
        }
    }
}

/// 白板页：大张的纸，写题目和解答（也可以拍照导入题目，排好版贴在纸上）；圈出一段发给 AI，
/// 回复都在右边的对话栏里，可以重新批改、接着问
struct WhiteboardView: View {
    @EnvironmentObject var store: AppStore
    let boardID: UUID

    @StateObject private var ink = NotebookInk()
    @StateObject private var state = BoardState()
    @State private var showSettings = false
    /// 白板（加上对话栏）有多宽：宽的时候对话栏放在右边一栏，窄的时候浮在白板上
    @State private var width: CGFloat = 0
    /// 还没有对话时，用工具栏按钮打开的对话栏（有了对话以后按白板的 notesHidden）
    @State private var emptyPanelOpen = false
    @State private var showScanner = false
    @State private var showPhotoPicker = false
    @State private var photoItems: [PhotosPickerItem] = []
    @Environment(\.scenePhase) private var scenePhase

    /// 宽到这么多，对话栏才放在右边一栏；再窄就浮在白板上
    private static let sideBySideWidth: CGFloat = 760

    var body: some View {
        if let board = store.board(boardID) {
            let model = ink.model(for: boardID)
            let panelOpen = board.notes.isEmpty ? emptyPanelOpen : !board.notesHidden
            let side = width >= Self.sideBySideWidth
            let panelWidth = side ? min(400, max(320, (width * 0.3).rounded())) : max(260, min(width - 40, 360))
            HStack(spacing: 0) {
                boardArea(board, model: model, floatingPanel: panelOpen && !side ? panelWidth : nil)
                if panelOpen && side {
                    chatPanel(board, floating: false)
                        .frame(width: panelWidth)
                        .transition(.move(edge: .trailing))
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            // 导航栏下面（对话栏上方）也是纸的颜色，和白板连成一片
            .background(Ink.paper)
            .navigationTitle(board.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    TopBarClock()
                    importButton
                    if !board.notes.isEmpty || !board.boardQuestions.isEmpty {
                        Button {
                            withAnimation(.easeInOut(duration: 0.25)) { togglePanel(board) }
                        } label: {
                            Label(panelOpen ? L("收起对话") : L("显示对话"), systemImage: "sidebar.right")
                        }
                    }
                    Menu {
                        Picker("纸", selection: Binding(get: { board.paper }, set: { store.setBoardPaper(boardID, $0) })) {
                            ForEach(PaperStyle.allCases) { Label($0.title, systemImage: $0.icon).tag($0) }
                        }
                    } label: {
                        Label("纸", systemImage: board.paper.icon)
                    }
                    Button {
                        store.setFullScreen(!store.sidebarHidden)
                    } label: {
                        Label(store.sidebarHidden ? L("退出全屏") : L("全屏"),
                              systemImage: store.sidebarHidden ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    }
                    ModelMenu { showSettings = true }
                }
            }
            .sheet(isPresented: $showSettings) { SettingsView() }
            .fullScreenCover(isPresented: $showScanner) {
                DocumentScanner { images in
                    showScanner = false
                    if !images.isEmpty { importPhotos(images) }
                }
                .ignoresSafeArea()
            }
            .photosPicker(isPresented: $showPhotoPicker, selection: $photoItems, maxSelectionCount: 4, matching: .images)
            .onChange(of: photoItems) { loadPhotos() }
            .onAppear {
                let boardState = state
                model.onCircleStroke = { [weak boardState] stroke in boardState?.select(circle: stroke) }
                model.onDrawingChanged = { [weak boardState] in boardState?.drawingChanged() }
                // 框选（套索）选中的笔迹：旁边出“检查”的操作条；挪过、放大缩小以后跟着换
                model.onLassoSelection = { [weak boardState] picked in
                    guard let boardState else { return }
                    if let picked {
                        boardState.selection = BoardSelection(strokes: picked.strokes, bounds: picked.bounds, showsFrame: false)
                    } else if boardState.selection != nil {
                        boardState.selection = nil
                    }
                }
                syncBlocks(board)
                // 回到上次看到的地方
                state.pendingRestore = ReadingPosition.load(boardID)
                state.boardID = boardID
                state.layout()
            }
            .onChange(of: board.questions) { old, new in
                syncBlocks(board)
                state.updateContentSize()
                // 刚导入的题目：识别要一会儿，这段时间里那块地方可能写了字，压着就往下挪到空地方；
                // 再翻到看得见它的地方（画布加长要等一下）
                if (new?.count ?? 0) > (old?.count ?? 0), var block = new?.last {
                    let free = state.freeY(x: CGFloat(block.x), width: CGFloat(block.width), height: 320,
                                           from: CGFloat(block.y), excluding: block.id)
                    if free > CGFloat(block.y) + 1 {
                        store.moveBoardQuestion(boardID, block.id, to: CGPoint(x: block.x, y: Double(free)))
                        block.y = Double(free)
                    }
                    let rect = state.frame(of: block)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                        state.reveal(CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: min(rect.height, 360)))
                    }
                }
            }
            .onChange(of: board.notes.count) { old, new in
                // 新的一条：画布上标它
                if new > old { state.focusedNote = nil }
            }
            .onChange(of: panelOpen && !side ? panelWidth : 0) { _, covered in state.coveredRight = covered + (covered > 0 ? 10 : 0) }
            .onChange(of: scenePhase) {
                if scenePhase != .active {
                    ink.saveAll(wait: scenePhase == .background)
                    savePosition()
                }
            }
            .onDisappear {
                ink.saveAll(wait: false)
                savePosition()
            }
        } else {
            ContentUnavailableView("白板不存在", systemImage: "rectangle.and.pencil.and.ellipsis")
        }
    }

    /// floatingPanel：窄屏时浮在白板右边的对话栏有多宽（nil 是不浮着）。
    /// 放在识别进度、笔的工具条下面一层，不挡住它们
    private func boardArea(_ board: Whiteboard, model: HandwritingModel, floatingPanel: CGFloat?) -> some View {
        ZStack(alignment: .topLeading) {
            BoardCanvas(model: model, tools: ink.tools, state: state, paper: board.paper,
                        onEdgePull: store.sidebarHidden ? { store.setFullScreen(false) } : nil)
            BoardOverlay(boardID: boardID, board: board, state: state, viewport: state.viewport, picked: state.picked,
                         showsMarks: board.notes.isEmpty ? false : !board.notesHidden)
        }
        .overlay(alignment: .trailing) {
            if let floatingPanel {
                // 下面让出笔的工具条，浮着的对话栏不挡住“框选”“圈出来问”
                chatPanel(board, floating: true)
                    .frame(width: floatingPanel)
                    .padding(.top, 10)
                    .padding(.bottom, 84)
                    .padding(.trailing, 10)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .background(Ink.paper)
        .overlay(alignment: .top) {
            if let started = store.boardImports[boardID] {
                GeneratingBadge(label: L("正在识别题目…"), startedAt: started) { store.stopBoardImport(boardID) }
                    .padding(.top, 12)
            } else {
                BoardEmptyHint(model: model, hasContent: !board.notes.isEmpty || !board.boardQuestions.isEmpty)
            }
        }
        .overlay { InkOptionsDismissLayer(tools: ink.tools) }
        .overlay(alignment: .bottom) { InkPalette(tools: ink.tools, lassoTitle: L("框选"), alwaysOpen: true) }
    }

    private func chatPanel(_ board: Whiteboard, floating: Bool) -> some View {
        BoardChatPanel(boardID: boardID, board: board, state: state, floating: floating) {
            withAnimation(.easeInOut(duration: 0.25)) { togglePanel(board) }
        }
    }

    private func togglePanel(_ board: Whiteboard) {
        if board.notes.isEmpty {
            emptyPanelOpen.toggle()
        } else {
            store.mutateBoard(boardID) { $0.notesHidden.toggle() }
        }
    }

    // MARK: 拍照导入题目

    /// 点一下就打开相机扫描题目（文档扫描：自动找纸的边、校正歪斜，可以拖四个角只框住要的那道题）；
    /// 按住可以从相册选。模拟器、没有相机时直接从相册选
    private var importButton: some View {
        Menu {
            Button {
                if readyToImport() { showPhotoPicker = true }
            } label: {
                Label("从相册选择", systemImage: "photo.on.rectangle")
            }
        } label: {
            Label("拍照导入题目", systemImage: "camera.viewfinder")
        } primaryAction: {
            guard readyToImport() else { return }
            if VNDocumentCameraViewController.isSupported {
                showScanner = true
            } else {
                showPhotoPicker = true
            }
        }
        .disabled(store.boardImports[boardID] != nil)
    }

    /// 能不能导入：要先同意把内容发给 AI、选好云端模型（端侧模型做不了拆题）。不行就先说清楚，不去拍
    private func readyToImport() -> Bool {
        do {
            _ = try store.makeClient(for: .split)
            return true
        } catch {
            if !(error is ConsentRequired) { store.errorMessage = error.localizedDescription }
            return false
        }
    }

    private func importPhotos(_ images: [Data]) {
        let spot = state.spotForQuestion()
        store.importBoardPhoto(boardID, images: images, at: spot.origin, width: spot.width)
    }

    private func loadPhotos() {
        let items = photoItems
        guard !items.isEmpty else { return }
        photoItems = []
        Task {
            var images: [Data] = []
            for item in items {
                if let data = try? await item.loadTransferable(type: Data.self),
                   let jpeg = await Task.detached(priority: .userInitiated, operation: { ImageUtil.normalizedJPEG(data) }).value {
                    images.append(jpeg)
                }
            }
            if images.isEmpty {
                store.errorMessage = L("没有读取到图片")
            } else {
                importPhotos(images)
            }
        }
    }

    private func syncBlocks(_ board: Whiteboard) {
        state.blocks = board.boardQuestions
        state.contentBottom = board.questionsBottom(heights: state.questionHeights)
    }

    private func savePosition() {
        // 还没来得及排版（刚打开就离开）：留着原来记的位置
        if state.pendingRestore == nil, let position = state.position { ReadingPosition.save(position, for: boardID) }
    }
}

/// 空白板上的一句说明，写了、导入了题目就不显示
private struct BoardEmptyHint: View {
    @ObservedObject var model: HandwritingModel
    let hasContent: Bool

    var body: some View {
        if model.isEmpty && !hasContent {
            Label("写下题目和解答，或者点右上角的相机拍照导入题目；用“框选”圈住一段，点“检查”", systemImage: "lasso.badge.sparkles")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .padding(.top, 12)
                .padding(.horizontal, 16)
                .allowsHitTesting(false)
        }
    }
}

/// 画布上面的一层：贴在纸上的题目、对话栏选中的那一条圈的地方和指出的行、框选后的操作条。跟着滚动和缩放挪
private struct BoardOverlay: View {
    @EnvironmentObject var store: AppStore
    let boardID: UUID
    let board: Whiteboard
    @ObservedObject var state: BoardState
    @ObservedObject var viewport: BoardViewport
    /// 框选出来的那一块（见 BoardPicked）
    @ObservedObject var picked: BoardPicked
    /// 对话栏开着：标出选中的那一条
    let showsMarks: Bool
    /// 框选后操作条的大小：放的时候不超出看得见的白板
    @State private var barSize = CGSize(width: 220, height: 44)
    /// 正在拖的题目块和拖了多远（屏幕上的点）；手势被打断时自己回到 nil
    @GestureState private var dragging: (id: UUID, offset: CGSize)?

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(board.boardQuestions) { block in
                questionBlock(block)
            }
            if showsMarks {
                marks
                pulseHighlight
            }
            if let selection = picked.current {
                let rect = viewport.screen(selection.bounds).insetBy(dx: -8, dy: -8)
                if selection.showsFrame {
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Ink.blue.opacity(0.8), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                        .frame(width: rect.width, height: rect.height)
                        .offset(x: rect.minX, y: rect.minY)
                        .allowsHitTesting(false)
                }
                let room = state.visibleSize.width - state.coveredRight
                BoardActionBar(busy: store.boardJobs[boardID] != nil) { question in
                    send(selection, question: question)
                } cancel: {
                    state.selection = nil
                    state.model?.tools.selection?.drop()
                }
                .fixedSize()
                .onGeometryChange(for: CGSize.self) { $0.size } action: { barSize = $0 }
                // 放在框住的地方上面；太靠上就放下面。框在右边、框得很高时也整条留在看得见的地方（下面让出工具条）
                .offset(x: min(max(8, rect.minX), max(8, room - barSize.width - 8)),
                        y: min(max(8, rect.minY > 70 ? rect.minY - 56 : rect.maxY + 10),
                               max(8, state.visibleSize.height - barSize.height - 80)))
            }
        }
        // 最小给 0：题目块按纸的宽度排版、比白板宽时不撑大白板（不然对话栏被挤到屏幕外），多出来的裁掉
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
        .clipped()
    }

    /// 一块题目：按 layoutZoom 排版，再整块缩放到现在的缩放；正文不接触摸（笔照样能在上面写、手指照样能滚动），
    /// 只有右上角的小标签能拖动、删除
    @ViewBuilder
    private func questionBlock(_ block: BoardQuestion) -> some View {
        let s = state.layoutZoom
        let drag = dragging?.id == block.id ? dragging?.offset ?? .zero : .zero
        let origin = viewport.screen(CGPoint(x: block.x, y: block.y))
        let screenWidth = CGFloat(block.width) * viewport.zoom
        BoardQuestionView(block: block, layoutZoom: s)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { h in
                let height = h / max(s, 0.01)
                if abs((state.questionHeights[block.id] ?? 0) - height) > 1 {
                    state.questionHeights[block.id] = height
                    state.contentBottom = board.questionsBottom(heights: state.questionHeights)
                    state.updateContentSize()
                }
            }
            .scaleEffect(viewport.zoom / max(s, 0.01), anchor: .topLeading)
            .offset(x: origin.x + drag.width, y: origin.y + drag.height)
        BoardQuestionHandle {
            store.deleteBoardQuestion(boardID, block.id)
        }
        .gesture(
            DragGesture(minimumDistance: 3, coordinateSpace: .global)
                .updating($dragging) { value, state, _ in state = (block.id, value.translation) }
                .onEnded { value in
                    let z = max(viewport.zoom, 0.01)
                    // 放下时位置和偏移同时换，不加动画，免得闪一下
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        store.moveBoardQuestion(boardID, block.id,
                                                to: CGPoint(x: block.x + value.translation.width / z,
                                                            y: block.y + value.translation.height / z))
                    }
                }
        )
        .fixedSize()
        // 靠题目块右上角：放进和题目块一样宽、靠右对齐的框里（改对齐线会把这一层别的东西一起挪开）
        .frame(width: max(screenWidth, 1), alignment: .trailing)
        .offset(x: origin.x + drag.width + 6, y: origin.y + drag.height - 14)
    }

    /// 对话栏选中的那一条（默认最新的）：圈的地方淡淡的虚线框和序号；指出的那一行下面一道红色波浪线，前面标号，和对话栏里的对上
    private var marks: some View {
        let places = board.placeNumbers
        let note = state.focusedNote.flatMap { id in board.notes.first { $0.id == id } } ?? board.notes.last
        return Canvas { context, _ in
            guard let note else { return }
            let r = viewport.screen(note.region.rect).insetBy(dx: -6, dy: -6)
            context.stroke(Path(roundedRect: r, cornerRadius: 8),
                           with: .color(Color.orange.opacity(0.6)), style: StrokeStyle(lineWidth: 1.3, dash: [5, 4]))
            if let n = places[note.id] {
                let label = context.resolve(Text("\(n)").font(.system(size: 12, weight: .bold)).foregroundColor(.orange))
                context.draw(label, at: CGPoint(x: r.minX + 4, y: r.minY - 3), anchor: .bottomLeading)
            }
            for (k, comment) in note.comments.enumerated() {
                guard let rect = comment.rect?.rect else { continue }
                let line = viewport.screen(rect)
                var wave = Path()
                let y = line.maxY + 3
                wave.move(to: CGPoint(x: line.minX, y: y))
                var x = line.minX
                var up = true
                while x < line.maxX {
                    let next = min(x + 6, line.maxX)
                    wave.addQuadCurve(to: CGPoint(x: next, y: y), control: CGPoint(x: (x + next) / 2, y: y + (up ? -3 : 3)))
                    up.toggle()
                    x = next
                }
                context.stroke(wave, with: .color(Ink.red.opacity(0.7)), lineWidth: 1.4)
                let center = CGPoint(x: line.minX - 12, y: line.midY)
                context.fill(Path(ellipseIn: CGRect(x: center.x - 8, y: center.y - 8, width: 16, height: 16)),
                             with: .color(Ink.red.opacity(0.85)))
                let n = context.resolve(Text("\(k + 1)").font(.system(size: 10, weight: .bold)).foregroundColor(.white))
                context.draw(n, at: center, anchor: .center)
            }
        }
        .allowsHitTesting(false)
    }

    /// 点了“在白板上看”（或对话栏里的一条）：圈的地方整块淡橙色、加粗的框闪两下，平时看不见
    @ViewBuilder
    private var pulseHighlight: some View {
        if let note = state.focusedNote.flatMap({ id in board.notes.first { $0.id == id } }) ?? board.notes.last {
            let r = viewport.screen(note.region.rect).insetBy(dx: -6, dy: -6)
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.orange.opacity(0.16))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.orange, lineWidth: 2.5))
                .frame(width: max(r.width, 1), height: max(r.height, 1))
                .keyframeAnimator(initialValue: 0.0, trigger: viewport.pulse) { view, value in
                    view.opacity(value)
                } keyframes: { _ in
                    LinearKeyframe(1, duration: 0.15)
                    LinearKeyframe(0.2, duration: 0.3)
                    LinearKeyframe(1, duration: 0.25)
                    LinearKeyframe(1, duration: 0.3)
                    LinearKeyframe(0, duration: 0.6)
                }
                .offset(x: r.minX, y: r.minY)
                .allowsHitTesting(false)
        }
    }

    private func send(_ selection: BoardSelection, question: String?) {
        let export = BoardExport.make(selection.strokes)
        guard export != nil || !selection.questionIDs.isEmpty else { return }
        let topic = selection.questionIDs.first
            ?? board.question(near: selection.bounds, heights: state.questionHeights)?.id
        store.askBoard(boardID, BoardAsk(region: selection.bounds, lines: export?.lines ?? [], image: export?.image,
                                         question: question, questionID: topic,
                                         questionCircled: !selection.questionIDs.isEmpty))
        state.selection = nil
        state.focusedNote = nil
        // 发出去了：框选的选框也放下
        state.model?.tools.selection?.drop()
    }
}

/// 贴在纸上的一块题目：题干、各小问（LaTeX 排版）、从照片上裁下来的图。按 layoutZoom 排版
private struct BoardQuestionView: View {
    let block: BoardQuestion
    let layoutZoom: CGFloat

    var body: some View {
        let s = layoutZoom
        VStack(alignment: .leading, spacing: 10 * s) {
            RichText(block.displayText, scale: Whiteboard.questionTextScale * Double(s))
            ForEach(block.imageIDs, id: \.self) { id in
                if let image = ImageStore.cgImage(id) {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: CGFloat(block.width) * s * 0.8, maxHeight: 320 * s, alignment: .leading)
                }
            }
        }
        .padding(Whiteboard.questionPadding * s)
        .frame(width: CGFloat(block.width) * s, alignment: .leading)
        // 按内容排多高就多高：不然图会被白板的高度挤小，甚至挤没
        .fixedSize(horizontal: false, vertical: true)
        .background(RoundedRectangle(cornerRadius: 10 * s).fill(Ink.blue.opacity(0.035)))
        .overlay(RoundedRectangle(cornerRadius: 10 * s).stroke(Ink.blue.opacity(0.28), lineWidth: 1))
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text("题目"))
    }
}

/// 题目块右上角的小标签：按住拖动题目，菜单里可以删除
private struct BoardQuestionHandle: View {
    let delete: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "line.3.horizontal")
            Text("题目")
            Menu {
                Button("删除题目", systemImage: "trash", role: .destructive, action: delete)
            } label: {
                Image(systemName: "ellipsis").frame(width: 22, height: 20).contentShape(Rectangle())
            }
            .accessibilityLabel("题目操作")
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(Ink.blue)
        .padding(.leading, 9).padding(.trailing, 4).padding(.vertical, 4)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().stroke(Ink.blue.opacity(0.25)))
        .contentShape(Capsule())
        .accessibilityHint("拖动可以移动题目")
    }
}

/// 框选之后浮在旁边的操作条：检查，或者问一句
private struct BoardActionBar: View {
    let busy: Bool
    let send: (String?) -> Void
    let cancel: () -> Void
    @State private var asking = false
    @State private var text = ""

    var body: some View {
        HStack(spacing: 14) {
            Button {
                send(nil)
            } label: {
                Label("检查", systemImage: "checkmark.seal")
                    .font(.callout.weight(.semibold))
            }
            Button {
                asking = true
            } label: {
                Label("提问…", systemImage: "bubble.left")
                    .font(.callout)
            }
            .popover(isPresented: $asking) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("问框住的这段").font(.headline)
                    TextField("想问什么…", text: $text, axis: .vertical)
                        .lineLimit(2...5)
                        .padding(10)
                        .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                    AskPresetChips(place: .board) { submit($0) }
                    Button {
                        submit(text)
                    } label: {
                        Text("发送").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding(18)
                .frame(width: 340)
            }
            Button(action: cancel) {
                Image(systemName: "xmark").font(.caption.weight(.semibold))
            }
            .foregroundStyle(.secondary)
            .accessibilityLabel("取消")
        }
        .buttonStyle(InkTextButtonStyle())
        .disabled(busy)
        .padding(.horizontal, 16).padding(.vertical, 9)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().stroke(Color.secondary.opacity(0.2)))
        .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
        .overlay(alignment: .bottom) {
            if busy {
                Text("正在回复上一处，稍等一下")
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize()
                    .offset(y: 18)
            }
        }
    }

    private func submit(_ q: String) {
        let q = q.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        asking = false
        text = ""
        send(q)
    }
}

// MARK: - 对话栏

/// 白板右边的对话栏：圈出来检查、提问的每一处，回复按先后排下来；每条检查都能重新批改，
/// 下面可以打字接着问。点哪一条，白板上就标出那一条圈的地方和红线
private struct BoardChatPanel: View {
    @EnvironmentObject var store: AppStore
    let boardID: UUID
    let board: Whiteboard
    @ObservedObject var state: BoardState
    /// 窄屏时浮在白板上（圆角、阴影）
    let floating: Bool
    let close: () -> Void
    @State private var confirmClear = false
    @FocusState private var inputFocused: Bool
    private let bottomID = "bottom"

    private var busy: Bool { store.boardJobs[boardID] != nil }
    /// 选中的那一条（默认最新的）
    private var focused: BoardNote? {
        state.focusedNote.flatMap { id in board.notes.first { $0.id == id } } ?? board.notes.last
    }

    var body: some View {
        let places = board.placeNumbers
        VStack(spacing: 0) {
            header
            Divider()
            if board.notes.isEmpty {
                emptyState
            } else {
                list(places)
            }
            if !board.notes.isEmpty || !board.boardQuestions.isEmpty {
                Divider()
                input(places)
            }
        }
        // 放在右边一栏时从导航栏下面开始，底色不铺到导航栏下面：右上角透明的按钮条只压在纸上，
        // 不会一半压着白板、一半压着对话栏；浮着时是一张圆角卡片
        .background(Ink.sidebar, in: RoundedRectangle(cornerRadius: floating ? 14 : 0))
        .clipShape(RoundedRectangle(cornerRadius: floating ? 14 : 0))
        // 下面一直铺到屏幕底边（裁剪之后再铺，不然被裁掉），不在底下留一条纸色
        .background { if !floating { Ink.sidebar.ignoresSafeArea(edges: .bottom) } }
        .overlay {
            if floating {
                RoundedRectangle(cornerRadius: 14).stroke(Color.secondary.opacity(0.2))
            } else {
                HStack { Rectangle().fill(Color.secondary.opacity(0.25)).frame(width: 0.5); Spacer() }
                    .allowsHitTesting(false)
            }
        }
        .shadow(color: .black.opacity(floating ? 0.18 : 0), radius: 12, y: 4)
        .confirmationDialog("清空这块白板上的所有对话？", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("清空对话", role: .destructive) { store.clearBoardNotes(boardID) }
        } message: {
            Text("白板上的笔迹和题目不受影响。")
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Label("对话", systemImage: "bubble.left.and.text.bubble.right")
                .font(.headline)
                .labelStyle(.titleAndIcon)
            Spacer()
            if !board.notes.isEmpty {
                Menu {
                    Button("清空对话", systemImage: "trash", role: .destructive) { confirmClear = true }
                } label: {
                    Image(systemName: "ellipsis.circle").frame(width: 30, height: 30).contentShape(Rectangle())
                }
                .accessibilityLabel("对话操作")
            }
            Button(action: close) {
                Image(systemName: "sidebar.right").frame(width: 30, height: 30).contentShape(Rectangle())
            }
            .accessibilityLabel("收起对话")
        }
        .padding(.leading, 16).padding(.trailing, 8)
        .frame(height: 48)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "lasso.badge.sparkles")
                .font(.system(size: 34))
                .foregroundStyle(.secondary)
            Text("用“框选”或“圈出来问”圈住一段，点“检查”或“提问”，回复会出现在这里。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if !board.boardQuestions.isEmpty {
                Text("也可以在下面直接问贴在白板上的题目。")
                    .font(.footnote)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
            }
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity)
    }

    private func list(_ places: [UUID: Int]) -> some View {
        let focusedID = focused?.id
        let streamingID = store.boardJobs[boardID]
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 22) {
                    ForEach(board.notes) { note in
                        BoardEntryView(boardID: boardID, note: note, place: places[note.id],
                                       focused: note.id == focusedID, streaming: streamingID == note.id, busy: busy,
                                       state: state,
                                       onFocus: { focus(note) },
                                       onRecheck: { recheck(note) })
                            .id(note.id)
                    }
                    Color.clear.frame(height: 1).id(bottomID)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 16)
            }
            .scrollDismissesKeyboard(.interactively)
            // 打开时停在最新的一条；回复排版时变高也保持在最下面
            .defaultScrollAnchor(.bottom)
            // 回复是网页排版的，排好以后才知道多高：过一会儿再滚一次，停在最下面
            .onAppear {
                proxy.scrollTo(bottomID, anchor: .bottom)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { proxy.scrollTo(bottomID, anchor: .bottom) }
            }
            .onChange(of: board.notes.count) { old, new in
                if new > old { withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo(bottomID, anchor: .bottom) } }
            }
            // 正在写的是最后一条：跟着往下滚
            .onChange(of: streamingID.flatMap { id in board.notes.last(where: { $0.id == id })?.text.count }) {
                if streamingID != nil, streamingID == board.notes.last?.id { proxy.scrollTo(bottomID, anchor: .bottom) }
            }
        }
    }

    /// 下面的输入框：接着问选中的那一处（没有对话时问贴在白板上的题目）
    private func input(_ places: [UUID: Int]) -> some View {
        let target = focused
        let place = target.flatMap { places[$0.id] }
        let empty = state.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        // 还没圈过（只问贴在纸上的题目）时用圈出来问的那一套常用问题
        let presets = AskPreset.presets(for: board.notes.isEmpty ? .board : .reply)
        return VStack(alignment: .leading, spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(presets) { preset in
                        Button(preset.label) { followUp(preset.label) }
                            .buttonStyle(.bordered)
                            .buttonBorderShape(.capsule)
                            .controlSize(.small)
                            .tint(Ink.blue)
                    }
                }
            }
            .disabled(busy)
            HStack(alignment: .bottom, spacing: 8) {
                TextField(place.map { String(localized: "接着问第 \($0) 处…") } ?? L("问白板上的题目…"),
                          text: $state.draft, axis: .vertical)
                    .lineLimit(1...4)
                    .focused($inputFocused)
                    .padding(.horizontal, 10).padding(.vertical, 8)
                    .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                    .onSubmit { send() }
                Button(action: send) {
                    Image(systemName: "arrow.up.circle.fill").font(.system(size: 28))
                }
                .disabled(empty || busy)
                .accessibilityLabel("发送")
            }
            if busy {
                Text("正在回复，稍等一下").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(12)
    }

    private func send() {
        let q = state.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !busy else { return }
        state.draft = ""
        inputFocused = false
        followUp(q)
    }

    // MARK: 动作

    /// 选中一条：白板上标它，翻到它圈的地方，闪两下
    private func focus(_ note: BoardNote) {
        state.show(note)
    }

    /// 这一处现在的样子：第一次圈的那块地方（四周放宽一点）里现在的笔迹。
    /// 每次都从第一次圈的地方找，不从上一次找到的范围找，不然范围一次比一次大。
    /// 第一次只圈了题目、没圈到笔迹：解答写在题目下面，到下面去找
    private func current(place placeID: UUID) -> (region: CGRect, export: BoardExport.Result?, bounds: CGRect?) {
        let origin = board.notes.first { $0.id == placeID } ?? board.notes.last { $0.placeID == placeID }
        var region = origin?.region.rect ?? .zero
        var strokes = state.strokes(in: region)
        if strokes.isEmpty, let id = origin?.questionID, let block = board.boardQuestions.first(where: { $0.id == id }) {
            let frame = state.frame(of: block)
            // 下面一直到下一道题（或者离得太远）为止
            let next = board.boardQuestions.map { state.frame(of: $0) }
                .filter { $0.minY > frame.maxY && min($0.maxX, frame.maxX) > max($0.minX, frame.minX) }
                .map(\.minY).min() ?? .greatestFiniteMagnitude
            let bottom = min(next - 20, frame.maxY + Whiteboard.answerReach)
            region = CGRect(x: frame.minX, y: frame.maxY, width: frame.width, height: max(1, bottom - frame.maxY))
            strokes = state.strokes(in: region)
        }
        let bounds = strokes.first.map { first in strokes.dropFirst().reduce(first.renderBounds) { $0.union($1.renderBounds) } }
        return (region, BoardExport.make(strokes), bounds)
    }

    /// 这一处第一次圈的时候，题目是不是圈进来的（不是按位置猜的）
    private func questionCircled(place placeID: UUID, questionID: UUID?) -> Bool {
        guard let id = questionID, let block = board.boardQuestions.first(where: { $0.id == id }),
              let region = board.notes.first(where: { $0.id == placeID })?.region.rect else { return false }
        let frame = state.frame(of: block)
        let overlap = frame.intersection(region)
        return !overlap.isNull && overlap.width * overlap.height >= frame.width * frame.height * 0.5
    }

    /// 重新批改这一处：按现在的笔迹再检查一次，回复接在最下面
    private func recheck(_ note: BoardNote) {
        guard !busy else { return }
        let placeID = note.placeID
        let now = current(place: placeID)
        guard let export = now.export, let bounds = now.bounds else {
            store.errorMessage = L("这一处的笔迹已经擦掉了，在白板上重新圈一下吧。")
            return
        }
        let topic = board.notes.first { $0.id == placeID }?.questionID ?? note.questionID
        store.askBoard(boardID, BoardAsk(kind: .recheck, region: bounds, lines: export.lines, image: export.image,
                                         question: nil, about: placeID, questionID: topic,
                                         questionCircled: questionCircled(place: placeID, questionID: topic)))
        state.focusedNote = nil
    }

    /// 接着问选中的那一处；还没有对话时问看得见的那道题
    private func followUp(_ question: String) {
        guard !busy else { return }
        if let target = focused {
            let placeID = target.placeID
            let now = current(place: placeID)
            let topic = target.questionID ?? board.notes.first { $0.id == placeID }?.questionID
            store.askBoard(boardID, BoardAsk(kind: .followUp, region: now.bounds ?? now.region,
                                             lines: now.export?.lines ?? [], image: now.export?.image,
                                             question: question, about: placeID, questionID: topic,
                                             questionCircled: questionCircled(place: placeID, questionID: topic)))
        } else if let block = state.visibleBlock() {
            store.askBoard(boardID, BoardAsk(kind: .followUp, region: state.frame(of: block), question: question,
                                             questionID: block.id, questionCircled: true))
        }
        state.focusedNote = nil
    }
}

/// 对话栏里的一条：右边是问了什么（第几处、那一处的小图、问的话），下面是回复
private struct BoardEntryView: View {
    @EnvironmentObject var store: AppStore
    let boardID: UUID
    let note: BoardNote
    let place: Int?
    let focused: Bool
    let streaming: Bool
    let busy: Bool
    let state: BoardState
    let onFocus: () -> Void
    let onRecheck: () -> Void
    @State private var thumbnail: UIImage?
    @State private var enlarged = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            request
            reply
        }
        .sheet(isPresented: $enlarged) { enlargedView }
        .task(id: note.region) {
            thumbnail = note.noteKind == .followUp ? nil : state.thumbnail(of: note.region.rect, width: 220, height: 64)
        }
    }

    private var requestTitle: String {
        switch note.noteKind {
        case .circle: return note.isCheck ? L("检查") : L("提问")
        case .recheck: return L("重新批改")
        case .followUp: return L("接着问")
        }
    }

    /// 问了什么：点一下在白板上标出那一处
    private var request: some View {
        HStack {
            Spacer(minLength: 36)
            VStack(alignment: .trailing, spacing: 6) {
                Button(action: onFocus) {
                    VStack(alignment: .trailing, spacing: 6) {
                        HStack(spacing: 6) {
                            if let place {
                                Text("第 \(place) 处")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(.orange)
                                    .padding(.horizontal, 7).padding(.vertical, 2)
                                    .overlay(Capsule().stroke(Color.orange.opacity(0.6)))
                            } else {
                                Text("题目").font(.caption.weight(.bold)).foregroundStyle(Ink.blue)
                            }
                            Text(requestTitle).font(.caption).foregroundStyle(.secondary)
                        }
                        if let thumbnail {
                            Image(uiImage: thumbnail)
                                .resizable()
                                .scaledToFit()
                                .frame(maxWidth: 220, maxHeight: 64, alignment: .trailing)
                                .padding(6)
                                .background(Color.white, in: RoundedRectangle(cornerRadius: 8))
                                .overlay(RoundedRectangle(cornerRadius: 8).stroke(focused ? Color.orange.opacity(0.7) : Color.secondary.opacity(0.2)))
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityHint("在白板上标出这一处")
                if let q = note.question {
                    Text(q)
                        .font(.callout)
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(Ink.blue.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var reply: some View {
        VStack(alignment: .leading, spacing: 8) {
            if note.isCheck {
                HStack(spacing: 6) {
                    BoardVerdictIcon(note: note, streaming: streaming)
                    Text(BoardVerdictIcon.title(note))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(BoardVerdictIcon.color(note))
                }
            }
            if !note.text.isEmpty {
                RichText(note.text, scale: 0.9, remember: !streaming)
                    .fixedSize(horizontal: false, vertical: true)
                    // 文字在网页视图里，点击会被它吃掉：盖一层透明的来接，点了在白板上标出这一处
                    .overlay {
                        Color.clear.contentShape(Rectangle()).onTapGesture(perform: onFocus)
                    }
            }
            ForEach(Array(note.comments.enumerated()), id: \.offset) { k, comment in
                HStack(alignment: .top, spacing: 8) {
                    Text("\(k + 1)")
                        .font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                        .frame(width: 16, height: 16)
                        .background(Ink.red.opacity(0.85), in: Circle())
                        .padding(.top, 2)
                    RichText(comment.displayNote, scale: 0.82, remember: !streaming)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if streaming {
                GeneratingBadge(label: note.text.isEmpty ? (note.isCheck ? L("正在检查…") : L("正在写…")) : L("还在写…"),
                                startedAt: note.createdAt, compact: true) { store.stopBoardJob(boardID) }
            } else {
                footer
            }
        }
        .padding(.leading, 12)
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 1)
                .fill(note.isCheck ? BoardVerdictIcon.color(note).opacity(0.7) : Ink.blue.opacity(0.6))
                .frame(width: focused ? 3 : 2)
        }
    }

    /// 放不下（窄的对话栏、英文字长）时“在白板上看”只留图标，不折成两行
    private var footer: some View {
        ViewThatFits(in: .horizontal) {
            footerRow(compact: false)
            footerRow(compact: true)
        }
    }

    private func footerRow(compact: Bool) -> some View {
        HStack(spacing: 14) {
            if note.isCheck {
                Button(action: onRecheck) {
                    Label("重新批改", systemImage: "arrow.clockwise")
                }
                .disabled(busy)
            }
            Button(action: onFocus) {
                if compact {
                    Label("在白板上看", systemImage: "scope").labelStyle(.iconOnly)
                } else {
                    Label("在白板上看", systemImage: "scope")
                }
            }
            Spacer(minLength: 0)
            Menu {
                Button("放大查看", systemImage: "arrow.up.left.and.arrow.down.right") { enlarged = true }
                Button("删除这条", systemImage: "trash", role: .destructive) { store.deleteBoardNote(boardID, note.id) }
            } label: {
                Image(systemName: "ellipsis").frame(width: 28, height: 22).contentShape(Rectangle())
            }
            .accessibilityLabel("更多")
        }
        .font(.caption.weight(.medium))
        .lineLimit(1)
        .buttonStyle(InkTextButtonStyle(color: Ink.blue))
    }

    private var enlargedView: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let q = note.question {
                        Text(q).font(.title3.weight(.semibold))
                    } else {
                        Label(BoardVerdictIcon.title(note), systemImage: BoardVerdictIcon.icon(note))
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(BoardVerdictIcon.color(note))
                    }
                    RichText(note.text, scale: 1.15)
                    ForEach(Array(note.comments.enumerated()), id: \.offset) { k, comment in
                        HStack(alignment: .top, spacing: 10) {
                            Text("\(k + 1)")
                                .font(.caption.weight(.bold)).foregroundStyle(.white)
                                .frame(width: 22, height: 22)
                                .background(Ink.red.opacity(0.85), in: Circle())
                            RichText(comment.displayNote, scale: 1.05)
                        }
                    }
                }
                .padding(24)
            }
            .navigationTitle(place.map { String(localized: "第 \($0) 处") } ?? L("题目"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { enlarged = false } }
            }
        }
    }
}

#else

/// Mac 上只用于编译检查，没有手写
struct WhiteboardView: View {
    let boardID: UUID
    var body: some View {
        ContentUnavailableView("白板需要在 iPad 上使用", systemImage: "rectangle.and.pencil.and.ellipsis")
    }
}

#endif
