import SwiftUI

#if os(iOS)
import PencilKit

// MARK: 套索（仿 Notability）
//
// 以前用的是 PencilKit 自带的套索：只能挪，点一下才出系统菜单，画布不接收触摸的地方（笔记整页的涂鸦层）还拖不动。
// 现在自己做：用笔圈一圈（圈的这一笔不留，和“圈出来问”一样走书写手势），圈住的笔迹“拿起来”——
// 从画布上拿掉、画成一张图放在浮层里，四周一个虚线框。拖框里面是挪，拖四个角是放大缩小，拖下面的圆钮是旋转，
// 上面一条操作条：颜色、复制、拷贝、剪切、删除。挪的时候动的只是这张图，松手才把笔迹改掉，所以跟手、不闪。
//
// 笔迹以 HandwritingModel.drawing 为准（每次松手就改它、记撤销、存盘）；选着的时候画布上显示的是“去掉选中那几笔”的笔迹。
// 别处只要用代码换了画布上的笔迹（撤销、擦掉全部、排版挪动……），选框就作废（见 PadCanvasView.paperDrawing）

/// App 里自己的笔迹剪贴板：拷贝 / 剪切放这里，换一页、换一篇笔记也能粘贴
enum InkClipboard {
    static var strokes: [PKStroke] = []
}

/// 套索选中的几笔
final class InkSelection {
    private(set) weak var pad: PadCanvasView?
    private weak var model: HandwritingModel?
    private weak var coordinator: NotebookCanvas.Coordinator?
    /// 选中的是 model.drawing 里的第几笔
    private var indices: [Int]
    /// 选中的笔画现在的样子（纸的坐标）
    private(set) var strokes: [PKStroke]
    /// 选中的笔画占的地方（纸的坐标）
    private(set) var bounds: CGRect
    private let overlay = InkSelectionOverlay()
    private var dropped = false
    /// 选中的笔迹已经从画布上拿掉、换成浮层里的图（见 pickUp）
    private var pickedUp = false
    /// 换下来的上一个选框留着的图：这一份拿起来（那几笔回到画布上）以后再拿掉
    private var heldGhosts: [InkSelectionOverlay] = []
    /// 最近一次放下选框的时间：点空白处放下选框的那一下，不再弹“粘贴”
    static var lastDropAt: CFTimeInterval = 0

    /// 圈里的笔画：一笔有一半以上在圈里就算
    static func indices(in drawing: PKDrawing, inside polygon: [CGPoint]) -> [Int] {
        guard polygon.count >= 3 else { return [] }
        let path = CGMutablePath()
        path.addLines(between: polygon)
        path.closeSubpath()
        let box = path.boundingBox
        // 笔画只取一次：PKDrawing.strokes 每取一次都把整份笔迹的笔画复制一遍，按下标一笔一笔取，
        // 白板上几千笔时光是挑出框里的笔画就要一秒多（选框迟迟不出来）
        let strokes = drawing.strokes
        return strokes.indices.filter { i in
            let stroke = strokes[i]
            guard stroke.renderBounds.intersects(box) else { return false }
            let points = stroke.path.interpolatedPoints(by: .distance(6)).map { $0.location.applying(stroke.transform) }
            guard !points.isEmpty else { return false }
            let inside = points.reduce(0) { $0 + (path.contains($1) ? 1 : 0) }
            return inside * 2 >= points.count
        }
    }

    static func union(_ strokes: [PKStroke]) -> CGRect {
        guard let first = strokes.first else { return .zero }
        let box = strokes.dropFirst().reduce(first.renderBounds) { $0.union($1.renderBounds) }
        // 一个点、一条横线：也留出拿得住的大小
        return box.insetBy(dx: min(0, (box.width - 8) / 2), dy: min(0, (box.height - 8) / 2))
    }

    init?(pad: PadCanvasView, model: HandwritingModel, coordinator: NotebookCanvas.Coordinator, indices: [Int]) {
        let all = model.drawing.strokes
        let valid = indices.filter { all.indices.contains($0) }
        guard !valid.isEmpty else { return nil }
        self.pad = pad
        self.model = model
        self.coordinator = coordinator
        self.indices = valid
        strokes = valid.map { all[$0] }
        bounds = Self.union(strokes)
    }

    /// 画布上该显示的：去掉选中的那几笔
    private var base: PKDrawing {
        guard let model else { return PKDrawing() }
        let lifted = Set(indices)
        var drawing = model.drawing
        drawing.strokes = drawing.strokes.enumerated().filter { !lifted.contains($0.offset) }.map(\.element)
        return drawing
    }

    /// 摆出选框。waitForCanvas：抬笔就选的，PencilKit 还没把圈的这一笔放进笔迹，这时换画布上的笔迹会出错，
    /// 画布上拿掉这几笔等它放进去以后再做（whenIdle）；在那之前画布上还画着这几笔，图先不显示
    func install(waitForCanvas: Bool = false) {
        guard let pad, let model, let window = pad.window else { return }
        pad.lasso = self
        model.tools.selection = self
        overlay.selection = self
        overlay.belowOnly = model.onLassoSelection != nil
        overlay.colors = Self.colorChoices(model.tools)
        overlay.showsInk = false
        overlay.attach(to: window)
        overlay.refresh()
        // 别处（白板上方“检查”那一条）稍后再告诉：SwiftUI 第一次排那一条要几十毫秒，先让选框画到屏幕上
        // （main.async 会在这一帧提交之前就跑，所以隔一小会儿）。那时已经放下、换了别的选框就不说了
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in
            guard let self, !self.dropped, let model = self.model, self.pad?.lasso === self else { return }
            model.onLassoSelection?((self.strokes, self.bounds))
        }
        if waitForCanvas {
            pad.whenIdle { [weak self] in self?.pickUp() }
        } else {
            pickUp()
        }
    }

    /// 拿起来：画布上去掉选中的几笔，浮层里的图显示出来。挪、改之前一定先拿起来
    func pickUp() {
        guard !pickedUp, !dropped, let pad, pad.lasso === self else { return }
        pickedUp = true
        pad.setForLasso(base)
        overlay.showsInk = true
        releaseGhosts()
    }

    /// PencilKit 后来又把圈的那一笔放进了画布：画布照选框该有的样子摆
    func settleCanvas() {
        guard !dropped, let pad, pad.lasso === self else { return }
        if pickedUp { pad.setForLasso(base) } else { pickUp() }
    }

    /// 上一个选框留着的图交给这一份：拿起来以后再拿掉
    func hold(_ ghosts: [InkSelectionOverlay]) {
        heldGhosts += ghosts
        if pickedUp || dropped { releaseGhosts() }
    }

    private func releaseGhosts() {
        heldGhosts.forEach { $0.releaseGhost() }
        heldGhosts = []
    }

    /// 放下：笔迹回到画布上，浮层拿掉。
    /// restore：画布换回完整的笔迹（接下来别处马上会自己换的不用）；
    /// ghost：浮层里的图多留一小会儿，等画布把这几笔画出来再拿掉，中间不会空一下
    /// holdGhost：图留到画布把这几笔放回去（换成新选的时，新的拿起来）以后
    func drop(restore: Bool = true, ghost: Bool = true, holdGhost: Bool = false) {
        guard !dropped else { return }
        dropped = true
        Self.lastDropAt = CACurrentMediaTime()
        var ghosts = heldGhosts
        heldGhosts = []
        if holdGhost, ghost { ghosts.append(overlay) }
        if let pad, pad.lasso === self {
            pad.lasso = nil
            if restore {
                let waiting = ghosts
                ghosts = []
                pad.whenIdle { [weak pad, weak model] in
                    guard let pad, let model else { waiting.forEach { $0.releaseGhost() }; return }
                    if let next = pad.lasso {
                        // 已经换成新选的了：它拿起来时这几笔回到画布上
                        next.hold(waiting)
                    } else {
                        pad.setForLasso(model.drawing)
                        waiting.forEach { $0.releaseGhost() }
                    }
                }
            }
        }
        ghosts.forEach { $0.releaseGhost() }
        model?.onLassoSelection?(nil)
        overlay.dismiss(ghost: ghost, hold: holdGhost)
    }

    // MARK: 改选中的笔迹

    /// 选中的笔画按 t 变（纸的坐标）：挪、放大缩小、旋转
    func apply(_ t: CGAffineTransform) {
        pickUp()
        var moved = PKDrawing(strokes: strokes).transformed(using: t).strokes
        guard moved.count == strokes.count else { overlay.refresh(); return }
        // 不挪到纸外面去（画布画不出来，就找不回来了）
        if let pad {
            let shift = Self.shift(Self.union(moved), into: pad.paperArea)
            if shift != .zero {
                moved = PKDrawing(strokes: moved).transformed(using: CGAffineTransform(translationX: shift.width, y: shift.height)).strokes
            }
        }
        strokes = moved
        commit()
    }

    func recolor(_ hex: String) {
        pickUp()
        let color = UIColor(hex: hex)
        strokes = strokes.map { stroke in
            var changed = stroke
            // 荧光笔原来有多透还是多透
            changed.ink = PKInk(stroke.ink.inkType, color: color.withAlphaComponent(stroke.ink.color.cgColor.alpha))
            return changed
        }
        commit()
    }

    /// 复制一份放在右下一点，选中的换成新的这一份
    func duplicate() {
        pickUp()
        guard let pad, let model, let coordinator else { return }
        var copies = PKDrawing(strokes: strokes).transformed(using: CGAffineTransform(translationX: 24, y: 24)).strokes
        let shift = Self.shift(Self.union(copies), into: pad.paperArea)
        if shift != .zero {
            copies = PKDrawing(strokes: copies).transformed(using: CGAffineTransform(translationX: shift.width, y: shift.height)).strokes
        }
        let old = model.drawing
        var new = old
        new.strokes.append(contentsOf: copies)
        coordinator.lassoChanged(pad, from: old, to: new, changed: Self.union(copies))
        // 原来的那几笔回到画布上：画布画出来之前，图先留着
        overlay.leaveGhost()
        indices = Array(old.strokes.count..<new.strokes.count)
        strokes = copies
        bounds = Self.union(strokes)
        pad.setForLasso(base)
        overlay.refresh()
        model.onLassoSelection?((strokes, bounds))
    }

    func copy() {
        InkClipboard.strokes = strokes
    }

    func cut() {
        copy()
        delete()
    }

    func delete() {
        pickUp()
        guard let pad, let model, let coordinator else { return }
        let old = model.drawing
        // 画布上本来就没有这几笔：不用换，放下选框就行
        coordinator.lassoChanged(pad, from: old, to: base, changed: bounds)
        drop(restore: false, ghost: false)
    }

    private func commit() {
        guard let pad, let model, let coordinator else { return }
        let old = model.drawing
        // 在一份笔画数组上改完再放回去（每改一笔都读写 new.strokes 的话，每次都复制整份笔迹）
        var changed = old.strokes
        for (k, i) in indices.enumerated() where changed.indices.contains(i) { changed[i] = strokes[k] }
        var new = old
        new.strokes = changed
        coordinator.lassoChanged(pad, from: old, to: new, changed: Self.union(strokes))
        bounds = Self.union(strokes)
        overlay.refresh()
        model.onLassoSelection?((strokes, bounds))
    }

    // MARK: 不出纸

    /// rect 要挪多少才回到 area 里（比 area 还大的那个方向不管）
    static func shift(_ rect: CGRect, into area: CGRect) -> CGSize {
        var dx: CGFloat = 0, dy: CGFloat = 0
        if rect.width <= area.width {
            if rect.minX < area.minX { dx = area.minX - rect.minX } else if rect.maxX > area.maxX { dx = area.maxX - rect.maxX }
        }
        if rect.height <= area.height {
            if rect.minY < area.minY { dy = area.minY - rect.minY } else if rect.maxY > area.maxY { dy = area.maxY - rect.maxY }
        }
        return CGSize(width: dx, height: dy)
    }

    /// 拖动时最多能挪多少（纸的坐标）
    func clampedMove(_ d: CGSize) -> CGSize {
        guard let pad else { return d }
        let moved = bounds.offsetBy(dx: d.width, dy: d.height)
        let shift = Self.shift(moved, into: pad.paperArea)
        return CGSize(width: d.width + shift.width, height: d.height + shift.height)
    }

    /// 选中笔迹的图（浮层里显示的）。onScreen：纸上一个点在屏幕上多大
    func image(onScreen: CGFloat) -> UIImage? {
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        // 圈了一整页也不画成几千万像素的大图
        let limit = (12_000_000 / (bounds.width * bounds.height)).squareRoot()
        let scale = max(0.5, min(UIScreen.main.scale * max(onScreen, 0.25), limit))
        var image: UIImage?
        let drawing = PKDrawing(strokes: strokes)
        UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
            image = drawing.image(from: bounds, scale: scale)
        }
        return image
    }

    /// 改颜色时可以选的：笔的预设颜色、两支笔现在的颜色，再加两个常用的
    private static func colorChoices(_ tools: InkTools) -> [String] {
        var colors = InkTools.penColors
        for hex in tools.penSlotColors + ["#E67E22", "#7D3C98"] where !colors.contains(hex) { colors.append(hex) }
        return colors
    }
}

extension PadCanvasView {
    /// 纸上的一块（纸的坐标）在窗口里的位置
    func windowRect(forPaper rect: CGRect) -> CGRect {
        let z = zoomScale
        let content = CGRect(x: (rect.minX + overflow) * z, y: (rect.minY + overflow) * z, width: rect.width * z, height: rect.height * z)
        return convert(content, to: nil)
    }

    /// 窗口里的一点在纸上的位置
    func paperPoint(fromWindow point: CGPoint) -> CGPoint {
        let z = max(zoomScale, 0.01)
        let p = convert(point, from: nil)
        return CGPoint(x: p.x / z - overflow, y: p.y / z - overflow)
    }

    /// 画得出笔迹的范围（纸的坐标）。会自己加长的手写区、白板，往下不限
    var paperArea: CGRect {
        let z = max(zoomScale, 0.01)
        let size = contentSize.width > 1 && contentSize.height > 1 ? contentSize : bounds.size
        var area = CGRect(x: -overflow, y: -overflow, width: size.width / z, height: size.height / z)
        if growsDown { area.size.height += 100_000 }
        return area
    }

    /// 选框浮层只显示在这一块里：页面的滚动区（不盖住导航栏），白板就是白板那一块
    var lassoViewport: UIView {
        var view = superview
        while let v = view {
            if v is UIScrollView, !(v is PKCanvasView), v.bounds.height > 0 { return v }
            view = v.superview
        }
        return superview ?? self
    }
}

/// 选框浮层：放在窗口最上面，每一帧照着画布现在的位置摆（页面滚动、缩放、收起左栏都跟着走）。
/// 不放在画布里面：笔记的涂鸦层不接收触摸，放在里面拖不动；放在外面，拖选框的手指也不会被当成写字、滚页面
final class InkSelectionOverlay: UIView, UIGestureRecognizerDelegate {
    weak var selection: InkSelection?
    /// 操作条只放在选框下面（白板：上面是“检查”那一条）
    var belowOnly = false
    var colors: [String] = []

    private enum Live {
        case none
        case move(CGSize)
        case scale(CGFloat, Int)
        case rotate(CGFloat)
    }
    private var live = Live.none
    /// 选中的笔迹没在拖的时候占的地方（浮层自己的坐标）
    private var baseRect = CGRect.zero
    /// 纸上一个点在屏幕上多大
    private var onScreen: CGFloat = 1
    private var renderedAt: CGFloat = 0

    private let box = UIView()
    private let imageView = UIImageView()
    private let border = CAShapeLayer()
    private var handles: [UIView] = []
    private let rotator = UIView()
    private let bar = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
    private var link: CADisplayLink?
    private var outsideTap: UITapGestureRecognizer?
    private var scaleStart: CGFloat = 1
    private var rotateStart: CGFloat = 0
    private var ghosting = false

    private static let tint = UIColor.systemBlue

    init() {
        super.init(frame: .zero)
        clipsToBounds = true
        backgroundColor = .clear

        imageView.contentMode = .scaleToFill
        box.addSubview(imageView)
        border.fillColor = UIColor.systemBlue.withAlphaComponent(0.05).cgColor
        border.strokeColor = Self.tint.cgColor
        border.lineWidth = 1.5
        border.lineDashPattern = [6, 4]
        box.layer.addSublayer(border)
        box.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(moved(_:))))
        box.accessibilityLabel = L("选中的笔迹")
        box.isAccessibilityElement = true
        addSubview(box)

        for _ in 0..<4 {
            let handle = Self.knob(symbol: nil)
            handle.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(scaled(_:))))
            handles.append(handle)
            addSubview(handle)
        }
        rotator.frame = CGRect(x: 0, y: 0, width: 40, height: 40)
        let rotateKnob = Self.knob(symbol: "arrow.triangle.2.circlepath")
        rotateKnob.isUserInteractionEnabled = false
        rotator.addSubview(rotateKnob)
        rotator.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(rotated(_:))))
        rotator.accessibilityLabel = L("旋转")
        rotator.isAccessibilityElement = true
        addSubview(rotator)

        bar.layer.cornerRadius = 14
        bar.layer.cornerCurve = .continuous
        bar.clipsToBounds = true
        bar.layer.borderWidth = 0.5
        bar.layer.borderColor = UIColor.separator.cgColor
        addSubview(bar)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 角上的小圆点 / 旋转的圆钮：看着小，能按到的地方有 40 点
    private static func knob(symbol: String?) -> UIView {
        let view = UIView(frame: CGRect(x: 0, y: 0, width: 40, height: 40))
        let size: CGFloat = symbol == nil ? 13 : 24
        let dot = UIView(frame: CGRect(x: (40 - size) / 2, y: (40 - size) / 2, width: size, height: size))
        dot.backgroundColor = .white
        dot.layer.cornerRadius = size / 2
        dot.layer.borderWidth = 1.5
        dot.layer.borderColor = tint.cgColor
        dot.layer.shadowColor = UIColor.black.cgColor
        dot.layer.shadowOpacity = 0.18
        dot.layer.shadowRadius = 2
        dot.layer.shadowOffset = CGSize(width: 0, height: 1)
        dot.isUserInteractionEnabled = false
        if let symbol {
            let icon = UIImageView(image: UIImage(systemName: symbol,
                                                  withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)))
            icon.tintColor = tint
            icon.contentMode = .center
            icon.frame = dot.bounds
            dot.addSubview(icon)
        }
        view.addSubview(dot)
        return view
    }

    // MARK: 操作条

    private let actionRow = UIStackView()
    private let colorRow = UIStackView()

    /// 第一次框选时建操作条（系统图标、按钮样式、毛玻璃第一次用）要一百多毫秒，选框跟着晚出来：
    /// 选上套索工具时先在空闲时建一份扔掉，真框选时就快了。每次启动只做一次
    private static var warmed = false

    static func prewarm() {
        guard !warmed else { return }
        warmed = true
        DispatchQueue.main.async {
            let overlay = InkSelectionOverlay()
            overlay.colors = InkTools.penColors
            overlay.buildBar()
        }
    }

    private func buildBar() {
        // 第一排：操作；点“颜色”换成一排色块（不用系统菜单：浮层直接放在窗口上，菜单弹不出来）
        actionRow.axis = .horizontal
        actionRow.addArrangedSubview(button("paintpalette", L("颜色")) { [weak self] in self?.showColors(true) })
        actionRow.addArrangedSubview(button("plus.square.on.square", L("复制")) { [weak self] in self?.selection?.duplicate() })
        actionRow.addArrangedSubview(button("doc.on.doc", L("拷贝")) { [weak self] in
            self?.selection?.copy()
            self?.flash(L("已拷贝"))
        })
        actionRow.addArrangedSubview(button("scissors", L("剪切")) { [weak self] in self?.selection?.cut() })
        actionRow.addArrangedSubview(button("trash", L("删除"), tint: .systemRed) { [weak self] in self?.selection?.delete() })

        colorRow.axis = .horizontal
        colorRow.alignment = .center
        colorRow.spacing = 2
        var back = UIButton.Configuration.plain()
        back.image = UIImage(systemName: "chevron.left", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold))
        back.baseForegroundColor = .secondaryLabel
        back.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 10, bottom: 12, trailing: 6)
        let backButton = UIButton(configuration: back, primaryAction: UIAction { [weak self] _ in self?.showColors(false) })
        backButton.accessibilityLabel = L("返回")
        colorRow.addArrangedSubview(backButton)
        for hex in colors {
            var config = UIButton.Configuration.plain()
            config.image = Self.swatch(hex)
            config.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 6, bottom: 10, trailing: 6)
            let swatch = UIButton(configuration: config, primaryAction: UIAction { [weak self] _ in
                self?.selection?.recolor(hex)
            })
            swatch.accessibilityLabel = L("颜色") + " " + hex
            colorRow.addArrangedSubview(swatch)
        }
        colorRow.isHidden = true
        for row in [actionRow, colorRow] {
            row.translatesAutoresizingMaskIntoConstraints = false
            bar.contentView.addSubview(row)
            NSLayoutConstraint.activate([
                row.leadingAnchor.constraint(equalTo: bar.contentView.leadingAnchor, constant: 4),
                row.topAnchor.constraint(equalTo: bar.contentView.topAnchor),
                row.bottomAnchor.constraint(equalTo: bar.contentView.bottomAnchor)
            ])
        }
        sizeBar()
    }

    private func sizeBar() {
        let row = colorRow.isHidden ? actionRow : colorRow
        let size = row.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
        let height = actionRow.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).height
        bar.bounds = CGRect(x: 0, y: 0, width: size.width + 8, height: max(size.height, height))
    }

    private func showColors(_ shown: Bool) {
        colorRow.isHidden = !shown
        actionRow.isHidden = shown
        sizeBar()
        place()
    }

    private func button(_ symbol: String, _ title: String, tint: UIColor = .label, action: @escaping () -> Void) -> UIButton {
        var config = UIButton.Configuration.plain()
        config.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .medium))
        config.title = title
        config.imagePlacement = .top
        config.imagePadding = 3
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = UIFont.systemFont(ofSize: 11)
            return outgoing
        }
        config.baseForegroundColor = tint
        config.contentInsets = NSDirectionalEdgeInsets(top: 7, leading: 9, bottom: 6, trailing: 9)
        let button = UIButton(configuration: config, primaryAction: UIAction { _ in action() })
        button.accessibilityLabel = title
        return button
    }

    private static func swatch(_ hex: String) -> UIImage {
        let size = CGSize(width: 26, height: 26)
        return UIGraphicsImageRenderer(size: size).image { context in
            UIColor(hex: hex).setFill()
            context.cgContext.fillEllipse(in: CGRect(origin: .zero, size: size).insetBy(dx: 2, dy: 2))
        }.withRenderingMode(.alwaysOriginal)
    }

    /// 操作条上方闪一句话（“已拷贝”）
    private func flash(_ text: String) {
        let label = UILabel()
        label.text = "  \(text)  "
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = .white
        label.backgroundColor = UIColor.black.withAlphaComponent(0.72)
        label.layer.cornerRadius = 9
        label.clipsToBounds = true
        label.sizeToFit()
        label.bounds.size.height = 22
        label.center = CGPoint(x: bar.center.x, y: bar.frame.minY - 16 < 12 ? bar.frame.maxY + 16 : bar.frame.minY - 16)
        addSubview(label)
        UIView.animate(withDuration: 0.25, delay: 0.9, options: []) { label.alpha = 0 } completion: { _ in label.removeFromSuperview() }
    }

    // MARK: 放上、拿掉

    func attach(to window: UIWindow) {
        buildBar()
        window.addSubview(self)
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.add(to: .main, forMode: .common)
        self.link = link
        // 点一下纸上别的地方：放下选框
        let tap = UITapGestureRecognizer(target: self, action: #selector(tappedOutside))
        tap.cancelsTouchesInView = false
        tap.delaysTouchesEnded = false
        tap.delegate = self
        window.addGestureRecognizer(tap)
        outsideTap = tap
        follow()
    }

    /// 选中笔迹的图显示不显示（画布上还画着这几笔时先藏着，不叠成两层）
    var showsInk = true { didSet { imageView.isHidden = !showsInk } }

    /// hold：留着的图等 releaseGhost 再拿掉（最多两秒）
    func dismiss(ghost: Bool, hold: Bool = false) {
        link?.invalidate()
        link = nil
        if let outsideTap { outsideTap.view?.removeGestureRecognizer(outsideTap) }
        outsideTap = nil
        selection = nil
        guard ghost, superview != nil else { removeFromSuperview(); return }
        ghosting = true
        isUserInteractionEnabled = false
        border.isHidden = true
        bar.isHidden = true
        rotator.isHidden = true
        handles.forEach { $0.isHidden = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + (hold ? 2 : 0.3)) { [weak self] in self?.removeFromSuperview() }
    }

    /// 画布刚把这几笔放回去：等它画出来再拿掉留着的图
    func releaseGhost() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.removeFromSuperview() }
    }

    /// 现在这张图在原地多留一小会儿（这几笔正要回到画布上，画布画出来之前不空着）
    func leaveGhost() {
        guard let image = imageView.image else { return }
        let ghost = UIImageView(image: image)
        ghost.frame = convert(imageView.bounds, from: imageView)
        insertSubview(ghost, belowSubview: box)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { ghost.removeFromSuperview() }
    }

    @objc private func tappedOutside() { selection?.drop() }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // 只认点在纸上的：点工具栏、颜色菜单不算
        guard let view = touch.view, !view.isDescendant(of: self) else { return false }
        return InkSurfaces.contains(view)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    /// 选框、圆点、操作条以外的地方不挡触摸
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }

    // MARK: 跟着画布摆

    @objc private func tick() { follow() }

    private func follow() {
        guard let selection else { return }
        guard let pad = selection.pad, let window, pad.window === window, pad.lasso === selection else {
            // 画布不在了（翻到别的页面）：选框跟着没了，笔迹早就改好存在 model 里
            selection.drop(restore: false, ghost: false)
            return
        }
        let viewport = pad.lassoViewport
        let visible = viewport.convert(viewport.bounds.inset(by: viewport.safeAreaInsets), to: nil)
        if !Self.close(frame, visible) { frame = visible }
        let rect = convert(pad.windowRect(forPaper: selection.bounds), from: nil)
        let scale = selection.bounds.width > 0 ? rect.width / selection.bounds.width : 1
        guard !Self.close(rect, baseRect) || abs(scale - onScreen) > 0.0001 else { return }
        baseRect = rect
        onScreen = scale
        place()
        // 页面放大了：图照着新的大小重画，不糊
        if renderedAt > 0, scale > renderedAt * 1.3 || scale < renderedAt / 3 { render() }
    }

    private static func close(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 0.01 && abs(a.minY - b.minY) < 0.01 && abs(a.width - b.width) < 0.01 && abs(a.height - b.height) < 0.01
    }

    /// 选中的笔迹变了：重画图，重新摆
    func refresh() {
        live = .none
        baseRect = .zero
        follow()
        render()
    }

    private func render() {
        guard let selection else { return }
        imageView.image = selection.image(onScreen: onScreen)
        renderedAt = onScreen
    }

    private static func corners(_ r: CGRect) -> [CGPoint] {
        [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY), CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)]
    }

    private func place() {
        var rect = baseRect
        var angle: CGFloat = 0
        var resting = false
        switch live {
        case .none: resting = true
        case .move(let d): rect = rect.offsetBy(dx: d.width, dy: d.height)
        case .scale(let s, let corner):
            let anchor = Self.corners(baseRect)[(corner + 2) % 4]
            rect = CGRect(x: anchor.x + (baseRect.minX - anchor.x) * s, y: anchor.y + (baseRect.minY - anchor.y) * s,
                          width: baseRect.width * s, height: baseRect.height * s)
        case .rotate(let a): angle = a
        }
        // 选的东西很小的时候框也有个起码的大小：四个角的圆点不会挤在一起、把中间挡住
        let frame = rect.insetBy(dx: -max(7, (64 - rect.width) / 2), dy: -max(7, (64 - rect.height) / 2))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        box.transform = .identity
        box.bounds = CGRect(origin: .zero, size: frame.size)
        box.center = CGPoint(x: frame.midX, y: frame.midY)
        imageView.frame = CGRect(x: (frame.width - rect.width) / 2, y: (frame.height - rect.height) / 2,
                                 width: rect.width, height: rect.height)
        border.path = UIBezierPath(roundedRect: box.bounds, cornerRadius: 8).cgPath
        box.transform = CGAffineTransform(rotationAngle: angle)
        CATransaction.commit()
        for (handle, corner) in zip(handles, Self.corners(frame)) { handle.center = corner }
        rotator.center = CGPoint(x: frame.midX, y: frame.maxY + 28)
        let rotating = angle != 0
        handles.forEach { $0.isHidden = ghosting || rotating }
        rotator.isHidden = ghosting || !resting
        // 选框滚出屏幕了：操作条不单独留在屏幕上
        let inView = frame.intersects(bounds)
        bar.isHidden = ghosting || !resting || !inView
        guard resting, inView else { return }
        // 操作条：放在选框上面，上面放不下放下面（让开旋转的圆钮）；白板上反过来（上面是“检查”那一条）。
        // 底下留出工具栏的地方：两头都放不下就贴着能放的最下沿
        let size = bar.bounds.size
        let lowest = max(8, bounds.height - size.height - 92)
        let above = frame.minY - size.height - 12
        let below = frame.maxY + 52
        var choices = [above, below]
        if belowOnly {
            // 选框贴着白板顶上时“检查”那一条也在下面：再往下让一让；下面放不下就放到“检查”上面
            choices = [frame.minY < 80 ? below + 58 : below, above - 60]
        }
        let y = choices.first { $0 >= 8 && $0 <= lowest } ?? min(max(8, choices[1]), lowest)
        let x = min(max(8, frame.midX - size.width / 2), max(8, bounds.width - size.width - 8))
        bar.frame = CGRect(origin: CGPoint(x: x, y: y), size: size)
    }

    // MARK: 拖

    @objc private func moved(_ gesture: UIPanGestureRecognizer) {
        guard let selection, onScreen > 0 else { return }
        if gesture.state == .began { selection.pickUp() }
        switch gesture.state {
        case .began, .changed:
            let t = gesture.translation(in: self)
            let d = selection.clampedMove(CGSize(width: t.x / onScreen, height: t.y / onScreen))
            live = .move(CGSize(width: d.width * onScreen, height: d.height * onScreen))
            place()
        case .ended:
            guard case .move(let d) = live else { return }
            live = .none
            selection.apply(CGAffineTransform(translationX: d.width / onScreen, y: d.height / onScreen))
        default:
            live = .none
            place()
        }
    }

    @objc private func scaled(_ gesture: UIPanGestureRecognizer) {
        guard let selection, let handle = gesture.view, let corner = handles.firstIndex(of: handle) else { return }
        if gesture.state == .began { selection.pickUp() }
        let anchor = Self.corners(baseRect)[(corner + 2) % 4]
        let p = gesture.location(in: self)
        switch gesture.state {
        case .began, .changed:
            if gesture.state == .began {
                let t = gesture.translation(in: self)
                scaleStart = max(12, hypot(p.x - t.x - anchor.x, p.y - t.y - anchor.y))
            }
            let side = max(baseRect.width, baseRect.height, 1)
            let s = min(max(hypot(p.x - anchor.x, p.y - anchor.y) / scaleStart, 14 / side), 8)
            live = .scale(s, corner)
            place()
        case .ended:
            guard case .scale(let s, _) = live else { return }
            live = .none
            let a = Self.corners(selection.bounds)[(corner + 2) % 4]
            selection.apply(CGAffineTransform(translationX: -a.x, y: -a.y)
                .concatenating(CGAffineTransform(scaleX: s, y: s))
                .concatenating(CGAffineTransform(translationX: a.x, y: a.y)))
        default:
            live = .none
            place()
        }
    }

    @objc private func rotated(_ gesture: UIPanGestureRecognizer) {
        guard let selection else { return }
        if gesture.state == .began { selection.pickUp() }
        let center = CGPoint(x: baseRect.midX, y: baseRect.midY)
        let p = gesture.location(in: self)
        switch gesture.state {
        case .began, .changed:
            if gesture.state == .began {
                let t = gesture.translation(in: self)
                rotateStart = atan2(p.y - t.y - center.y, p.x - t.x - center.x)
            }
            var angle = atan2(p.y - center.y, p.x - center.x) - rotateStart
            // 转到横平竖直、45° 附近吸过去
            let step = CGFloat.pi / 4
            let nearest = (angle / step).rounded() * step
            if abs(angle - nearest) < 0.045 { angle = nearest }
            live = .rotate(angle)
            place()
        case .ended:
            guard case .rotate(let angle) = live else { return }
            live = .none
            guard abs(angle) > 0.001 else { place(); return }
            let c = CGPoint(x: selection.bounds.midX, y: selection.bounds.midY)
            selection.apply(CGAffineTransform(translationX: -c.x, y: -c.y)
                .concatenating(CGAffineTransform(rotationAngle: angle))
                .concatenating(CGAffineTransform(translationX: c.x, y: c.y)))
        default:
            live = .none
            place()
        }
    }
}

/// 套索工具点一下空白处：剪贴板里有笔迹就冒出一个“粘贴”
final class InkPasteBubble: UIButton {
    private static weak var current: InkPasteBubble?

    static func show(at paper: CGPoint, on pad: PadCanvasView, paste: @escaping () -> Void) {
        current?.removeFromSuperview()
        guard let window = pad.window else { return }
        var config = UIButton.Configuration.filled()
        config.title = L("粘贴")
        config.image = UIImage(systemName: "doc.on.clipboard", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .medium))
        config.imagePadding = 5
        config.cornerStyle = .capsule
        config.baseBackgroundColor = UIColor.label.withAlphaComponent(0.86)
        config.baseForegroundColor = .systemBackground
        config.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 14, bottom: 8, trailing: 14)
        let bubble = InkPasteBubble(configuration: config)
        bubble.addAction(UIAction { [weak bubble] _ in
            bubble?.removeFromSuperview()
            paste()
        }, for: .touchUpInside)
        bubble.sizeToFit()
        let spot = pad.windowRect(forPaper: CGRect(origin: paper, size: .zero)).origin
        let limits = window.bounds.insetBy(dx: bubble.bounds.width / 2 + 8, dy: bubble.bounds.height / 2 + 8)
        bubble.center = CGPoint(x: min(max(limits.minX, spot.x), limits.maxX),
                                y: min(max(limits.minY, spot.y - 34), limits.maxY))
        window.addSubview(bubble)
        current = bubble
        // 不点就自己消失
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak bubble] in bubble?.removeFromSuperview() }
    }

    static func hide() { current?.removeFromSuperview() }
}

#endif
