import SwiftUI

#if os(iOS)
import PencilKit
import Combine

extension PKDrawing {
    /// 中心在 y 以下的笔画往下挪 dy
    func shifted(below y: CGFloat, by dy: CGFloat) -> PKDrawing {
        // 下面没有笔迹就原样返回：重新赋过 strokes 的 PKDrawing 和原来的比不相等，会白白重画、重存一次
        guard dy != 0, strokes.contains(where: { $0.renderBounds.midY > y }) else { return self }
        var result = self
        result.strokes = strokes.map { stroke in
            guard stroke.renderBounds.midY > y else { return stroke }
            var moved = stroke
            moved.transform = stroke.transform.concatenating(CGAffineTransform(translationX: 0, y: dy))
            return moved
        }
        return result
    }
}

extension DrawingStore {
    /// 直接改存下的笔迹（笔记页没开着时用）
    static func shiftStrokes(_ id: UUID, below y: CGFloat, by dy: CGFloat) {
        guard let data = load(id), let drawing = try? PKDrawing(data: data) else { return }
        save(drawing.shifted(below: y, by: dy).dataRepresentation(), for: id)
    }
}

/// 不让“随手写”在手写的地方开始。
///
/// 打开了“随手写”时，笔落下的地方附近有输入框（手写区下面的打字框、提问框；输入框正聚焦着时范围更大），
/// 系统会把这一笔当成往输入框里写字拿走：纸上这一笔就没了，看起来像断触、写几笔少一笔。
/// 系统落笔前会问落笔处的视图（连同它的各层父视图）让不让开始，这里一律说不让
final class ScribbleBlocker: NSObject, UIScribbleInteractionDelegate {
    static let shared = ScribbleBlocker()

    func scribbleInteraction(_ interaction: UIScribbleInteraction, shouldBeginAt location: CGPoint) -> Bool { false }
}

extension UIView {
    /// 笔落在这个视图上时，不当成“随手写”。系统只问落笔时真正命中的那一层视图，不看它的父视图：
    /// 要连里面的每一层都挂上（blockScribbleInSubtree），或者在 hitTest 里给命中的那一层挂上
    func blockScribble() {
        guard !interactions.contains(where: { $0 is UIScribbleInteraction }) else { return }
        addInteraction(UIScribbleInteraction(delegate: ScribbleBlocker.shared))
    }

    /// 这个视图连同里面的每一层都不让“随手写”开始
    func blockScribbleInSubtree() {
        blockScribble()
        subviews.forEach { $0.blockScribbleInSubtree() }
    }
}

/// 能手写的那些视图（画布，和笔记涂鸦层挂书写手势的文字视图）。别的全窗口手势用它认出“这一下是在写字”，不去碰
enum InkSurfaces {
    private static let views = NSHashTable<UIView>.weakObjects()

    static func add(_ view: UIView) { views.add(view) }

    /// 这个视图在手写的地方里面
    static func contains(_ view: UIView?) -> Bool {
        var current = view
        while let v = current {
            if v is PKCanvasView || views.contains(v) { return true }
            current = v.superview
        }
        return false
    }
}

/// 框选后画布会成为第一响应者（用于剪切 / 拷贝 / 撤销），这里阻止它顺带弹出键盘
final class PadCanvasView: PKCanvasView {
    private let noKeyboard = UIView(frame: .zero)
    /// 恢复的笔迹要等画布显示到屏幕上再放进去，否则 PencilKit 不会绘制
    var pendingDrawing: PKDrawing?
    /// 正在重新放入笔迹（不是用户在写），这时的变化不算
    private(set) var isRefreshing = false
    /// 最后挂上来的是哪一份笔迹（见 HandwritingModel.attach）
    weak var inkOwner: AnyObject?

    override init(frame: CGRect) {
        super.init(frame: frame)
        blockScribble()
        observePageMoves()
        // 每一笔写完时，把写的时候推迟的换笔迹补上
        drawingGestureRecognizer.addTarget(self, action: #selector(strokeGestureChanged(_:)))
        drawingGestureRecognizer.addTarget(self, action: #selector(trackAskOutline(_:)))
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        blockScribble()
        observePageMoves()
        drawingGestureRecognizer.addTarget(self, action: #selector(strokeGestureChanged(_:)))
        drawingGestureRecognizer.addTarget(self, action: #selector(trackAskOutline(_:)))
    }

    // MARK: 圈出来问的虚线

    /// 正在用“圈出来问”：PencilKit 的笔画不了虚线，这时笔的墨水是透明的（见 InkTools.pkTool），
    /// 由这里沿着笔尖画一条深蓝色虚线；抬笔就拿掉（圈的这一笔本来就不留在纸上）
    /// rect：虚线画成矩形（套索的矩形框选），从落笔的地方到笔尖拉一个框
    enum AskOutline: UInt8 { case none, free, rect }
    var askOutlineKind = AskOutline.none {
        didSet { if askOutlineKind == .none { askPath = nil; askOutline.path = nil } }
    }
    var drawsAskOutline: Bool { askOutlineKind != .none }
    private var askPath: UIBezierPath?
    /// 落笔的位置：书写手势挪了一小段才开始，虚线从落笔的地方画起
    private var askStart: CGPoint?
    private lazy var askOutline: CAShapeLayer = {
        let outline = CAShapeLayer()
        outline.fillColor = nil
        outline.lineWidth = 2.5
        outline.lineDashPattern = [7, 5]
        outline.lineCap = .round
        outline.lineJoin = .round
        outline.zPosition = 1000
        layer.addSublayer(outline)
        return outline
    }()

    /// 这一笔走过的点（画布自己的坐标）和落笔的时间。抬笔时交给 Coordinator：套索马上就选，
    /// 不等 PencilKit 把圈的这一笔放进笔迹、报告变化再选（真机上这要等一会儿，选框迟迟不出来）
    private var askTrail: [CGPoint] = []
    private var askStartedAt: Date?

    @objc private func trackAskOutline(_ gesture: UIGestureRecognizer) {
        guard drawsAskOutline else { return }
        let point = gesture.location(in: self)
        switch gesture.state {
        case .began:
            let path = UIBezierPath()
            // 落笔的位置留到这一笔画完：矩形框选要从它拉框
            if askStart == nil { askStart = point }
            if askStartedAt == nil { askStartedAt = Date() }
            path.move(to: askStart ?? point)
            path.addLine(to: point)
            askPath = path
            askTrail = [askStart ?? point, point]
            askOutline.strokeColor = UIColor(Ink.blue).resolvedColor(with: traitCollection).cgColor
        case .changed:
            askPath?.addLine(to: point)
            askTrail.append(point)
        default:
            // 抬笔（很快的一笔可能只收到“结束”）：走过的点换成纸的坐标交出去；被取消的一笔不算
            if gesture.state == .ended {
                let trail = (askTrail.isEmpty ? [askStart ?? point] : askTrail) + [point]
                let paper = trail.map { paperPoint(fromWindow: convert($0, to: nil)) }
                (delegate as? NotebookCanvas.Coordinator)?.lassoLifted(paper, startedAt: askStartedAt ?? Date(), on: self)
            }
            askPath = nil
            askStart = nil
            askStartedAt = nil
            askTrail = []
        }
        if askOutlineKind == .rect, askPath != nil, let origin = askStart {
            askPath = UIBezierPath(rect: CGRect(x: min(origin.x, point.x), y: min(origin.y, point.y),
                                                width: abs(point.x - origin.x), height: abs(point.y - origin.y)))
        }
        // 不要隐式动画：虚线要紧跟着笔尖
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        askOutline.path = askPath?.cgPath
        CATransaction.commit()
    }

    // MARK: 写字时不换笔迹
    //
    // 正在写的一笔还没落下时，用代码给 drawing 赋值（放回恢复的笔迹、清空再放回逼 PencilKit 重画、换成整理后的笔画……），
    // PencilKit 会把这一笔取消，只留下最后一个点：写字时纸上冒出来的小点、偶尔整笔不见，都是这么来的。
    // 所以所有用代码换笔迹的地方都走 whenIdle：没在写就马上做，正在写就等这一笔抬起来再做

    /// 笔（或手指）正落在纸上写着。笔一碰到纸就算，不等书写手势开始：
    /// 刚落笔、书写手势还没开始的那一下换笔迹，这一笔也会被取消
    var isStroking: Bool {
        let state = drawingGestureRecognizer.state
        return state == .began || state == .changed || touchWatcher.isDown
    }

    /// 有笔落在纸上
    var isPencilDown: Bool { touchWatcher.pencilDown }

    /// 最近写的这一笔是 Apple Pencil 写的（飞线只有笔才有，手指写的不查）
    var strokeHadPencil: Bool {
        #if targetEnvironment(simulator)
        // 模拟器里没有笔：测试时把手指当成笔
        if UserDefaults.standard.bool(forKey: "inkTestFingerIsPencil") { return true }
        #endif
        return touchWatcher.strokeHadPencil
    }

    /// 看着落在纸上的笔和手指（只看不拦）
    private lazy var touchWatcher: InkTouchWatcher = {
        let watcher = InkTouchWatcher()
        // 手指只有在能写字（打开了手指书写）时才算；手掌、滑动页面的手指不算
        watcher.canDraw = { [weak self] touch in touch.type == .pencil || self?.drawingPolicy == .anyInput }
        watcher.onPencilDown = { [weak self] in self?.pencilTouchedDown() }
        watcher.onDrawTouchBegan = { [weak self] touch in
            guard let self, self.drawsAskOutline else { return }
            self.askStart = touch.location(in: self)
            self.askStartedAt = Date()
        }
        // 换完笔迹 PencilKit 还没重画好就又落笔了：这时才把垫着的截图露出来（见 coverWhileRedrawing）
        watcher.onTouchDown = { [weak self] in
            self?.redrawIfResizedJustNow()
            guard let self, self.touchWatcher.isDown, self.awaitingRender else { return }
            // 橡皮擦：截图里还有要擦的字，露出来的话擦掉的字在画布下面还看得见，拿掉
            if self.tool is PKEraserTool { self.removeRedrawCover(); return }
            self.redrawCovers.forEach { $0.isHidden = false }
        }
        watcher.onAllLifted = { [weak self] in
            guard let self else { return }
            self.lastLift = CACurrentMediaTime()
            // 写的时候 PencilKit 不重画别处：抬笔后等它画完再拿掉垫在下面的截图
            if !self.redrawCovers.isEmpty { self.armCoverDeadline() }
            guard !self.deferredWork.isEmpty else { return }
            self.scheduleFlush()
        }
        return watcher
    }()

    /// 看笔悬在纸上方（Apple Pencil 悬停）：悬着就是马上要落笔
    private lazy var hoverWatcher: InkHoverWatcher = InkHoverWatcher(target: self, action: #selector(hovered(_:)))

    /// 书写手势挂在哪个视图上（笔记的涂鸦层挂在下面的文字上），看触摸的也挂在那里
    private func syncTouchWatcher() {
        guard let target = drawingGestureRecognizer.view else { return }
        // 防误触收走手掌时认得出书写手势，不去拦它（见 PalmGuard.swift）
        drawingGestureRecognizer.name = PalmGuard.drawingGestureName
        // 笔记的涂鸦层：笔落在下面的文字上，那里（连同里面每一层）也不让“随手写”开始
        if !target.isDescendant(of: self) {
            target.blockScribbleInSubtree()
            InkSurfaces.add(target)
        }
        if hoverWatcher.view !== target { target.addGestureRecognizer(hoverWatcher) }
        guard touchWatcher.view !== target else { return }
        target.addGestureRecognizer(touchWatcher)
    }

    // MARK: 换上的笔迹没画出来就补画

    // 用代码换上笔迹以后 PencilKit 要过一会儿才画出来。这中间再换一次笔迹（“清空再放回”逼它重画也算）、
    // 或者系统的外观特征变了（刚启动、弹出收起面板时会连着来几次），它有时把画到一半的丢掉，之后也不补画：
    // 纸上是空的，接着写的字也看不见，笔迹其实都在（重开 App 有时又好了）。什么时候会丢说不准，
    // 所以换完笔迹、等它该画完了，直接看画布上有没有画出东西，没有就再逼它重画一遍。
    // 模拟器里反复重启 App 试：不处理时十几次里有一半多不显示

    private var renderCheck: DispatchWorkItem?
    /// 连着补画了几次（还画不出来就不再试，免得没完没了）
    private var renderRetries = 0
    private var lastRetryAt: CFTimeInterval = 0

    override var drawing: PKDrawing {
        didSet { checkRenderedSoon() }
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        checkRenderedSoon()
    }

    private func checkRenderedSoon() {
        renderCheck?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.checkRendered() }
        renderCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    private func checkRendered() {
        guard let window, !isHidden, alpha > 0, pendingDrawing == nil, bounds.width > 1, bounds.height > 1 else { return }
        // 正在写：等这一笔写完再看
        guard !isStroking else { checkRenderedSoon(); return }
        // 屏幕上该看得见笔迹的那一块（画布自己的坐标）
        let zoom = max(zoomScale, 0.01)
        var inked = CGRect.null
        for stroke in drawing.strokes where stroke.ink.color.cgColor.alpha > 0.05 {
            inked = inked.union(stroke.renderBounds)
        }
        guard !inked.isNull else { return }
        // 笔迹的坐标 → 画布自己的坐标（bounds 的原点就是滚到的位置）
        let shown = CGRect(x: inked.minX * zoom, y: inked.minY * zoom, width: inked.width * zoom, height: inked.height * zoom)
        let onScreen = convert(window.bounds, from: nil)
        let region = shown.intersection(bounds).intersection(onScreen).integral
        guard !region.isNull, region.width >= 2, region.height >= 2 else { return }
        if CACurrentMediaTime() - lastRetryAt > 5 { renderRetries = 0 }
        guard !hasPixels(in: region) else { renderRetries = 0; return }
        guard renderRetries < 4 else { return }
        renderRetries += 1
        lastRetryAt = CACurrentMediaTime()
        refreshRendering()
    }

    /// 画布上这一块现在有没有画出东西
    private func hasPixels(in region: CGRect) -> Bool {
        // 大的画布缩小了看，够判断有没有就行
        let scale = min(1, 400 / max(region.width, region.height))
        let size = CGSize(width: max(1, (region.width * scale).rounded()), height: max(1, (region.height * scale).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        // 每个颜色分量 8 位：广色域的屏幕上默认给的是 16 位浮点的图，下面按字节找透明度就找错了地方
        //（读到的是绿色的高位字节：黑、蓝这些颜色碰巧还读得出，自选的不带绿色的墨水会被当成“什么也没画”，白白重画好几遍）
        format.preferredRange = .standard
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            context.cgContext.scaleBy(x: scale, y: scale)
            context.cgContext.translateBy(x: -region.minX, y: -region.minY)
            drawHierarchy(in: bounds, afterScreenUpdates: false)
        }
        guard let cg = image.cgImage, let data = cg.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return true }
        let step = max(1, cg.bitsPerPixel / 8)
        guard step >= 4 else { return true }
        // 透明度在每个像素的哪一个字节
        let alphaAt: Int
        switch cg.alphaInfo {
        case .premultipliedFirst, .first, .noneSkipFirst: alphaAt = cg.byteOrderInfo == .order32Little ? 3 : 0
        default: alphaAt = cg.byteOrderInfo == .order32Little ? 0 : 3
        }
        for row in 0..<cg.height {
            let base = row * cg.bytesPerRow
            for column in 0..<cg.width where bytes[base + column * step + alphaAt] > 30 { return true }
        }
        return false
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        syncTouchWatcher()
        blockScribbleInSubtree()
        // 画布从页面上拿掉了：垫着的截图一起拿掉，不留在原来的地方
        if window == nil { removeRedrawCover() }
        if window == nil { unfreezeAfterPinch() }
        removeSystemEditMenu()
    }

    // MARK: 不弹 PencilKit 自带的菜单

    /// 手指点一下空白处，PencilKit 会弹出自己的“全选 / 插入空行”（挂在画布里画笔迹的那一层上）。
    /// 白板用 App 自己的框选、粘贴，不要这个菜单：打开后把那一层的编辑菜单拿掉
    var hidesSystemEditMenu = false {
        didSet { removeSystemEditMenu() }
    }

    private func removeSystemEditMenu() {
        guard hidesSystemEditMenu else { return }
        for view in subviews {
            for interaction in view.interactions where interaction is UIEditMenuInteraction {
                view.removeInteraction(interaction)
            }
        }
    }

    /// 系统决定这一笔归不归“随手写”时，会先做一次命中测试，只问命中的那一层视图：命中的是谁就给谁挂上“不让”
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        hit?.blockScribble()
        return hit
    }

    // MARK: 写字时手掌、别的手指不滚动、不缩放画布
    //
    // 白板的画布自己就能滚动、缩放。笔在写的时候手掌碰到屏幕、拖动了一点，画布就滚起来（或者两点一捏就缩放），
    // PencilKit 会把正在写的这一笔取消：这就是写着写着“断触”。笔落在纸上时不让画布开始滚动、缩放；
    // 笔落下时画布已经在被手掌拖着滚，就把这次拖动停掉，让笔接着写

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if touchWatcher.pencilDown, gestureRecognizer === panGestureRecognizer || gestureRecognizer === pinchGestureRecognizer {
            return false
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    private func pencilTouchedDown() {
        // 开始手写了：之前要过屏幕键盘的输入框不再跟着每一笔去要键盘（那会在写字时动输入框和键盘）
        KeyboardSummon.writingBegan()
        for gesture in [panGestureRecognizer, pinchGestureRecognizer].compactMap({ $0 })
        where gesture.state == .began || gesture.state == .changed {
            // 关掉再打开会取消正在进行的手势
            gesture.isEnabled = false
            gesture.isEnabled = true
        }
    }

    private var deferredWork: [() -> Void] = []
    private var flushScheduled = false

    /// 没在写就马上做；正在写就等这一笔写完、PencilKit 把它放进笔迹再做（到时候再读当时的笔迹，不会把刚写的一笔弄丢）
    func whenIdle(_ work: @escaping () -> Void) {
        syncTouchWatcher()
        if isStroking || awaitingCommit || !deferredWork.isEmpty {
            deferredWork.append(work)
            scheduleFlush()
        } else {
            work()
        }
    }

    @objc private func strokeGestureChanged(_ gesture: UIGestureRecognizer) {
        switch gesture.state {
        case .began:
            reportedDuringEnd = false
        case .ended, .cancelled:
            lastLift = CACurrentMediaTime()
            // 写字的工具才会多出一笔；PencilKit 结束这一笔时当场报告过了就不用等
            if tool is PKInkingTool, !reportedDuringEnd { unreportedStrokeEnd = lastLift }
            reportedDuringEnd = false
        default:
            break
        }
        if [.ended, .cancelled, .failed].contains(gesture.state), !deferredWork.isEmpty { scheduleFlush() }
    }

    /// 稍等一下再做：PencilKit 要先把刚抬笔的这一笔放进笔迹；那时又开始写下一笔了就接着等
    private func scheduleFlush() {
        guard !flushScheduled else { return }
        flushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self else { return }
            self.flushScheduled = false
            guard !self.isStroking else { return }  // 抬笔（手）时还会再排
            // 刚抬笔的一笔 PencilKit 还没放进笔迹：等它报告（报告时也会再排），这里隔一会儿再看一次，最多等 commitTimeout
            guard !self.awaitingCommit else { self.scheduleFlush(); return }
            let work = self.deferredWork
            self.deferredWork = []
            work.forEach { $0() }
        }
    }

    // MARK: 刚抬笔、PencilKit 还没把这一笔放进笔迹
    //
    // 抬笔以后 PencilKit 要过一会儿才把这一笔放进 drawing、报告笔迹变了（多数时候一两帧，有时一百多毫秒，
    // 甚至等下一笔落下才报告上一笔）。这段时间里用代码给 drawing 赋值，刚写完的这一笔就没了：
    // 在屏幕上画出来、一抬笔就消失（录屏里“4”的那一竖就是这样丢的）。所以抬笔以后要等 PencilKit 报告过（或者等够 commitTimeout）才算空闲

    /// 最近一笔抬笔的时间，PencilKit 还没报告这一笔
    private var unreportedStrokeEnd: CFTimeInterval?
    /// PencilKit 在书写手势结束的那一下当场就报告了
    private var reportedDuringEnd = false
    /// PencilKit 一直不报告（这一笔被它丢掉了、橡皮没擦到东西）也不一直等
    private static let commitTimeout: CFTimeInterval = 0.6

    /// 抬笔了，PencilKit 还没把这一笔放进笔迹
    var awaitingCommit: Bool {
        guard let end = unreportedStrokeEnd else { return false }
        guard CACurrentMediaTime() - end < Self.commitTimeout else {
            unreportedStrokeEnd = nil
            return false
        }
        return true
    }

    /// PencilKit 报告笔迹变了（canvasViewDrawingDidChange，不算代码换的）：抬了笔的那一笔已经放进笔迹。
    /// 正在写下一笔时报告的是上一笔，正在写的这一笔由 isStroking 管着
    func drawingReported() {
        let state = drawingGestureRecognizer.state
        if state == .ended || state == .cancelled { reportedDuringEnd = true }
        unreportedStrokeEnd = nil
        if !deferredWork.isEmpty { scheduleFlush() }
    }

    // MARK: 停笔以后再整理
    //
    // 拿掉飞线要用代码换掉整份笔迹。抬笔后马上换，正好撞上很快接着写的下一笔：
    // PencilKit 正在换笔迹、重画的那一下落下的一笔，整笔都画不出来（录屏里 5 的横、8 的后半截就是这样没的）。
    // 所以连着写的时候不动笔迹，等笔停下来（抬笔一会儿、笔也没悬在纸上）再一起整理

    /// 最近一次抬笔（或手指）的时间
    private var lastLift: CFTimeInterval = 0
    /// 笔正悬在纸上方
    private var isHovering = false
    private var settleWork: [() -> Void] = []
    private var settleScheduled = false

    /// 抬笔后停多久算停下来
    private var settleDelay: CFTimeInterval {
        #if targetEnvironment(simulator)
        // 模拟器测试：工具一笔一笔地画，中间隔得久，拉长了才能连着写几笔再整理
        let test = UserDefaults.standard.double(forKey: "inkTestSettleDelay")
        if test > 0 { return test }
        #endif
        return 0.45
    }

    /// 笔一直悬在纸上方，停这么久也算停下来了（在想下一笔写什么）
    private static let hoverSettleDelay: CFTimeInterval = 1.2

    /// 笔停下来了：没在写、刚写的一笔已经放进笔迹，抬笔有一会儿了，笔也没悬在纸上（悬着就是马上要写）
    var isSettled: Bool {
        guard !isStroking, !awaitingCommit else { return false }
        // 正在缩放（或刚缩放完）不算停下来：见 isZoomingNow
        if isZoomingNow { lastZoomAt = CACurrentMediaTime(); return false }
        guard CACurrentMediaTime() - lastZoomAt >= 0.35 else { return false }
        let since = CACurrentMediaTime() - lastLift
        return since >= settleDelay && (!isHovering || since >= max(settleDelay, Self.hoverSettleDelay))
    }

    /// 画布正在被双指放大缩小（自己在缩放、缩过头正弹回来，或者整页被捏着缩放）。
    /// 这时不能动 PencilKit 的撤销记录：写完一笔马上捏着缩放，笔停下半秒后“整理笔迹”要撤掉 PencilKit 记的那一步，
    /// 它在缩放中重排贴图时访问了空指针，真机上直接闪退（-[PKTiledView performUndo:] →
    /// updateTilesForVisibleRectOffscreenOverrideAdditionalStrokes:withCallback:，白板缩放时“unknown crash”）。模拟器里不崩
    var isZoomingNow: Bool {
        if isZooming || isZoomBouncing || pinchSnapshot != nil { return true }
        if let state = pinchGestureRecognizer?.state, state == .began || state == .changed { return true }
        return false
    }
    private var lastZoomAt: CFTimeInterval = 0

    /// 等笔停下来再做（换整理过的笔迹）
    func whenSettled(_ work: @escaping () -> Void) {
        syncTouchWatcher()
        settleWork.append(work)
        scheduleSettle()
    }

    private func scheduleSettle() {
        guard !settleScheduled else { return }
        settleScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self else { return }
            self.settleScheduled = false
            guard !self.settleWork.isEmpty else { return }
            guard self.isSettled else { self.scheduleSettle(); return }
            let work = self.settleWork
            self.settleWork = []
            work.forEach { $0() }
        }
    }

    @objc private func hovered(_ hover: UIHoverGestureRecognizer) {
        switch hover.state {
        case .began, .changed: isHovering = true
        default: isHovering = false
        }
    }

    // MARK: 画布刚变高就落笔
    //
    // 画布变高以后 PencilKit 要把字重画一遍。这时笔马上落下，它顾着正在写的这一笔，
    // 别处的重画就停在半路、之后也不接着画：上面一截的字不显示，新写的一笔只露出半截（笔迹都在，只是没画出来，
    // 要等下一次画布变大小或者重开才回来）。落笔离画布变大小很近时，等笔停下来逼它重画一遍

    /// 画布最近一次变高的时间
    private var resizedAt: CFTimeInterval = 0

    /// 画布真的变高了（见 PadContainerView：画布平时比看得见的高出一截，手写区加长多半不用动它）
    func sizeChanged() { resizedAt = CACurrentMediaTime() }

    private func redrawIfResizedJustNow() {
        guard resizedAt > 0, touchWatcher.isDown else { return }
        let since = CACurrentMediaTime() - resizedAt
        resizedAt = 0
        guard since < 0.8 else { return }
        whenSettled { [weak self] in self?.refreshRendering() }
    }

    /// 清空再放回去，逼 PencilKit 把现有的笔迹重画一遍（尺寸、缩放变了它常常不重画）。写字时等抬笔再做
    ///
    /// 清空的那一下会空一帧，字就闪一下：先拍一张现在的样子垫在画布下面，PencilKit 重画完再拿掉
    func refreshRendering() {
        whenIdle { [weak self] in
            guard let self, self.pendingDrawing == nil, !self.drawing.strokes.isEmpty else { return }
            self.coverWhileRedrawing()
            let current = self.drawing
            self.isRefreshing = true
            self.drawing = PKDrawing()
            self.drawing = current
            self.isRefreshing = false
        }
    }

    /// 擦掉画布上的全部笔迹（擦掉全部、清空重做）。
    ///
    /// 直接把笔迹换成空的，真机上 PencilKit 有时不重画：擦掉的字还留在屏幕上，等下一笔落下才一起消失。
    /// 先拿掉垫着的截图（里面还有擦掉的字）和等着做的换笔迹，换成空的，过一会儿再逼它重画一遍。
    /// 空的笔迹再换成空的 PencilKit 可能当成没变：中间先放一笔看不见的，保证它真的重画
    func eraseAll() {
        // 等着做的换笔迹（拿掉飞线、放回恢复的笔迹……）都是对着擦掉之前的字的，做了会把擦掉的字放回来
        deferredWork = []
        removeRedrawCover()
        pendingDrawing = nil
        isRefreshing = true
        paperDrawing = PKDrawing()
        isRefreshing = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.whenIdle { [weak self] in
                guard let self, self.pendingDrawing == nil, self.drawing.strokes.isEmpty else { return }
                self.removeRedrawCover()
                self.isRefreshing = true
                    self.drawing = Self.invisibleDot
                self.drawing = PKDrawing()
                    self.isRefreshing = false
            }
        }
    }

    /// 一笔看不见的点：只用来让 PencilKit 觉得笔迹变了
    private static let invisibleDot: PKDrawing = {
        let point = PKStrokePoint(location: CGPoint(x: 1, y: 1), timeOffset: 0, size: CGSize(width: 1, height: 1),
                                  opacity: 0, force: 1, azimuth: 0, altitude: .pi / 2)
        let stroke = PKStroke(ink: PKInk(.pen, color: .clear), path: PKStrokePath(controlPoints: [point], creationDate: Date()))
        return PKDrawing(strokes: [stroke])
    }()

    // MARK: 收起、拉出栏时垫一张截图
    //
    // 收起、拉出左栏或目录时，PencilKit 一看到外面的排版在变就把画好的字丢掉，等外面停下来才重画：
    // 栏滑动的那零点几秒里手写的字整块不见（看起来像少了笔画、闪一下）。栏开始滑之前先拍一张垫在下面露着，重画好再拿掉

    static let pageWillMove = Notification.Name("PadCanvasPageWillMove")

    // 用 selector 的写法：画布释放时系统自动注销。以前用 block 的写法、没留下注销用的 token，
    // 每个建过的画布都留下一个观察者，越用越多，每次拉出、收起栏都要挨个跑一遍
    private func observePageMoves() {
        NotificationCenter.default.addObserver(self, selector: #selector(pageWillMove(_:)), name: Self.pageWillMove, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(freezeForPinch), name: Self.pagePinchBegan, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(unfreezeAfterPinch), name: Self.pagePinchEnded, object: nil)
    }

    // MARK: 两指捏合放大缩小页面时（PDF 笔记）
    //
    // 捏的时候整页是被整个拉大缩小的（scaleEffect），松手才按新的大小重排。PencilKit 画的笔迹不跟这个拉伸：
    // 它看到自己被放大了，就按自己的算法另外放大、挪位置，笔迹和下面的页面对不上，越捏离得越远，松手又跳回原处。
    // 所以开始捏的时候拍一张笔迹的截图垫在画布的位置上（普通的图，跟着页面一起拉伸），画布先藏起来；松手、页面按新大小排好再换回画布

    static let pagePinchBegan = Notification.Name("PadCanvasPagePinchBegan")
    static let pagePinchEnded = Notification.Name("PadCanvasPagePinchEnded")

    private var pinchSnapshot: UIView?

    @objc private func freezeForPinch() {
        guard fillsBounds, window != nil, pinchSnapshot == nil, let superview, bounds.width > 1, bounds.height > 1,
              pendingDrawing != nil || !drawing.strokes.isEmpty,
              let snapshot = snapshotView(afterScreenUpdates: false) else { return }
        // 之前垫着的截图（重画时用的）到时间会自己拿掉，这里不要它
        removeRedrawCover()
        snapshot.bounds = CGRect(origin: .zero, size: bounds.size)
        snapshot.center = center
        snapshot.transform = transform
        snapshot.isUserInteractionEnabled = false
        superview.insertSubview(snapshot, belowSubview: self)
        pinchSnapshot = snapshot
        alpha = 0
        // 万一收不到“松手”：不一直藏着
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self, weak snapshot] in
            guard let self, let snapshot, self.pinchSnapshot === snapshot else { return }
            self.unfreezeAfterPinch()
        }
    }

    @objc private func unfreezeAfterPinch() {
        guard let snapshot = pinchSnapshot else { return }
        pinchSnapshot = nil
        snapshot.removeFromSuperview()
        alpha = 1
    }

    @objc private func pageWillMove(_ note: Notification) {
        guard window != nil, pendingDrawing == nil, !isStroking, !drawing.strokes.isEmpty else { return }
        coverWhileRedrawing()
    }

    // MARK: 用代码换笔迹时垫一张截图
    //
    // 用代码给 drawing 赋值（撤销、拿掉飞线、排版变了挪笔迹、逼它重画……）后，PencilKit 要过几帧才把变了的地方重画好。
    // 这几帧里笔又落下开始写下一笔，PencilKit 会先顾着正在写的这一笔、停下别处的重画，直到这一笔写完：
    // 刚写的上一笔就在写下一笔时消失、抬笔后才回来。
    // 所以换笔迹前先拍一张现在的样子垫在画布下面（画布是透明的）：没重画好的地方露出来的是截图里的字，
    // 正在写的笔画在画布上，不会被挡住。PencilKit 重画完、笔也抬起来了再拿掉

    /// 撤销、重做、拿掉飞线这些换笔迹的时候，垫着的截图一开始就露出来（白板）。
    /// 白板的画布是一大块，真机上 PencilKit 换完笔迹要空一两帧才重画好，截图藏着的话字就闪一下
    var showsCoverWhileReplacing = false

    /// 垫在画布下面的截图（连着换了几次就有几张，一起拿掉）
    private var redrawCovers: [UIView] = []
    private var coverDeadline: DispatchWorkItem?
    /// 换了笔迹、PencilKit 还没报告重画好
    private var awaitingRender = false
    /// 拍截图时画布滚动到的位置：之后画布滚动、缩放了，截图就对不上，马上拿掉
    private var coverOffset: CGPoint = .zero
    private var coverZoom: CGFloat = 1

    /// visible 为 false：先藏着，PencilKit 重画好之前又落笔了才露出来。
    /// 截图和画布上的字叠在一起会画两遍（边缘发硬、对不准时像重影，看起来就是别的字一下变模糊），
    /// 所以只在真的需要它补位的时候才露出来：撤销、拿掉飞线时，PencilKit 不清空画布，直接换笔迹没有空白的一帧。
    ///
    /// changed / becoming：要换成的笔迹（纸的坐标）和变了的那一块。截图拍的是换之前的样子，
    /// 换之前、换之后这一块的笔画不一样，叠在画布上新的笔画下面，写下一笔时这一块就毛毛的、像糊了，
    /// 一抬笔截图拿掉才又清楚。所以截图上这一块挖掉，换成照着新笔迹画的图，和画布上的一模一样
    func coverWhileRedrawing(visible: Bool = true, changed: CGRect? = nil, becoming newDrawing: PKDrawing? = nil) {
        guard window != nil, let superview, bounds.width > 1, bounds.height > 1,
              let snapshot = snapshotView(afterScreenUpdates: false) else { return }
        if !redrawCovers.isEmpty, contentOffset != coverOffset || zoomScale != coverZoom { removeRedrawCover() }
        // 截图装在一层里：这一层和画布一样大、一样的位置。
        // 画布在正文的缩放里（scaleEffect）：frame 在有变换时不可靠，照着 bounds / center / transform 放，才和画布严丝合缝
        let cover = UIView()
        cover.bounds = CGRect(origin: .zero, size: bounds.size)
        cover.center = center
        cover.transform = transform
        cover.isUserInteractionEnabled = false
        snapshot.frame = cover.bounds
        cover.addSubview(snapshot)
        if let changed, let newDrawing { patch(snapshot, in: cover, at: changed, with: newDrawing) }
        cover.isHidden = !visible && !isStroking
        superview.insertSubview(cover, belowSubview: self)
        redrawCovers.append(cover)
        awaitingRender = true
        coverOffset = contentOffset
        coverZoom = zoomScale
        armCoverDeadline()
        // 不管怎样都不一直垫着：万一画布以为笔一直没抬起来（见 armCoverDeadline），截图就留在纸上，
        // 里面的字是画上去的图，橡皮擦不到、“擦掉全部”也擦不掉
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.coverLifetime) { [weak self, weak cover] in
            guard let cover else { return }
            cover.removeFromSuperview()
            guard let self else { return }
            self.redrawCovers.removeAll { $0 === cover }
            if self.redrawCovers.isEmpty { self.removeRedrawCover() }
        }
    }

    /// 垫着的截图最多留这么久
    private static let coverLifetime: CFTimeInterval = 4

    // MARK: 擦过以后不留影子
    //
    // 用橡皮擦过以后，纸上还留着擦掉的字淡淡的影子，再擦也擦不到（笔迹里已经没有它了）：
    // 留在屏幕上的不是笔迹，是垫在下面的截图，或者 PencilKit 没重画的那一块。
    // 所以橡皮擦一落下就拿掉垫着的截图；擦完、笔停下来以后，再逼 PencilKit 把整块画布照着现在的笔迹重画一遍

    /// 橡皮擦落在这块画布上、正在擦
    func erasing() {
        if !redrawCovers.isEmpty { removeRedrawCover() }
    }

    private var redrawAfterErasingQueued = false

    /// 橡皮擦这一下擦完了：等笔停下来，照着现在的笔迹重画一遍
    func erasingEnded() {
        guard !redrawAfterErasingQueued else { return }
        redrawAfterErasingQueued = true
        whenSettled { [weak self] in
            guard let self else { return }
            self.redrawAfterErasingQueued = false
            guard self.window != nil, self.pendingDrawing == nil else { return }
            self.removeRedrawCover()
            let current = self.drawing
            if current.strokes.isEmpty {
                // 空的换成空的 PencilKit 可能当成没变：中间先放一笔看不见的
                self.isRefreshing = true
                self.drawing = Self.invisibleDot
                self.drawing = current
                self.isRefreshing = false
            } else {
                self.refreshRendering()
            }
        }
    }

    /// 截图上 changed 这一块（纸的坐标）挖掉，放上照着新笔迹画的这一块
    private func patch(_ snapshot: UIView, in cover: UIView, at changed: CGRect, with newDrawing: PKDrawing) {
        guard !changed.isNull, !changed.isInfinite, !changed.isEmpty else { return }
        // 纸的坐标 → 画布笔迹的坐标：笔画边上留一点，抗锯齿的毛边也挖干净
        let rect = changed.offsetBy(dx: overflow, dy: overflow).insetBy(dx: -4, dy: -4).integral
        let zoom = zoomScale
        // 在画布看得见的这一块里的位置
        let local = CGRect(x: rect.minX * zoom - contentOffset.x, y: rect.minY * zoom - contentOffset.y,
                           width: rect.width * zoom, height: rect.height * zoom)
        guard local.intersects(cover.bounds) else { return }
        // 屏幕上实际放大了多少（正文的 scaleEffect 也算上），图按这个清晰度画
        let onScreen = convert(CGRect(x: 0, y: 0, width: 100, height: 100), to: nil).width / 100
        let scale = (window?.screen.scale ?? 2) * zoom * min(max(onScreen, 0.25), 4)
        // 只画和这一块挨着的笔画：写完一笔正要写下一笔时在主线程上做，满满一页时不用把所有笔画都挪一遍
        let near = changed.insetBy(dx: -8, dy: -8)
        let canvasDrawing = PKDrawing(strokes: newDrawing.strokes.filter { $0.renderBounds.intersects(near) }.map { stroke in
            var moved = stroke
            moved.transform = stroke.transform.concatenating(toCanvas)
            return moved
        })
        var image = UIImage()
        // 深色模式下 PencilKit 会把墨水颜色反过来画，图也按画布的深浅画
        traitCollection.performAsCurrent { image = canvasDrawing.image(from: rect, scale: scale) }
        let mask = CAShapeLayer()
        mask.frame = snapshot.layer.bounds
        let path = UIBezierPath(rect: mask.bounds)
        path.append(UIBezierPath(rect: local.offsetBy(dx: mask.bounds.minX, dy: mask.bounds.minY)))
        mask.path = path.cgPath
        mask.fillRule = .evenOdd
        snapshot.layer.mask = mask
        let piece = UIImageView(image: image)
        piece.frame = local
        cover.addSubview(piece)
    }

    /// PencilKit 没报告画完也不一直垫着；笔还在纸上就接着等
    private func armCoverDeadline() {
        coverDeadline?.cancel()
        let deadline = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.isStroking { self.armCoverDeadline() } else { self.removeRedrawCover() }
        }
        coverDeadline = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: deadline)
    }

    /// PencilKit 画完了：再等一帧拿掉截图，免得刚画完的那一帧还没上屏。
    /// 笔还在纸上时它报告的“画完”不算（只画了正在写的这一笔），等抬笔后下一次
    func renderingFinished() {
        guard !redrawCovers.isEmpty, !isStroking else { return }
        awaitingRender = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, !self.isStroking else { return }
            self.removeRedrawCover()
        }
    }

    func removeRedrawCover() {
        coverDeadline?.cancel()
        coverDeadline = nil
        redrawCovers.forEach { $0.removeFromSuperview() }
        redrawCovers = []
        awaitingRender = false
    }

    /// 画布在屏幕上且有了实际尺寸后再放入恢复的笔迹
    override func layoutSubviews() {
        // 画布大出文字的那一圈也要画得出来：PencilKit 只画内容范围里的笔迹
        if overflow > 0 || fillsBounds, contentSize != bounds.size { contentSize = bounds.size }
        // 铺满的画布不滚动，内容一直从左上角开始。改缩放的那一下画布还是原来的大小，系统为了让中心不动
        // 会把内容挪一点；之后画布变成新的大小，这一点却留着：笔迹整体偏几个点，等下一次重画才跳回去
        if fillsBounds, contentOffset != .zero { contentOffset = .zero }
        super.layoutSubviews()
        // PencilKit 换了画笔迹的那一层（或者后来才挂上菜单）也拿掉
        removeSystemEditMenu()
        // 画布滚动、缩放了：垫着的截图对不上了，拿掉。
        // 只是挪了位置、变宽变窄（收起拉出栏以后页面重排）：笔迹按画布左上角算，截图跟着左上角挪过去接着垫着，
        // 拿掉的话 PencilKit 重画好之前字会空一两帧
        if let first = redrawCovers.first {
            if contentOffset != coverOffset || zoomScale != coverZoom || first.transform != transform {
                removeRedrawCover()
            } else if first.bounds.size != bounds.size || first.center != center {
                let topLeft = CGPoint(x: center.x - bounds.width / 2, y: center.y - bounds.height / 2)
                for cover in redrawCovers {
                    cover.center = CGPoint(x: topLeft.x + cover.bounds.width / 2, y: topLeft.y + cover.bounds.height / 2)
                }
            }
        }
        guard pendingDrawing != nil, window != nil, bounds.width > 1, bounds.height > 1 else { return }
        DispatchQueue.main.async { [weak self] in
            self?.whenIdle { [weak self] in
                guard let self, let drawing = self.pendingDrawing else { return }
                self.pendingDrawing = nil
                self.isRefreshing = true
                self.paperDrawing = drawing
                self.isRefreshing = false
                // 布局动画结束后再刷新一次：PencilKit 刚放入的笔迹有时有一块不画（白板上也见过），
                // 刷新时盖着截图，不会闪
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in self?.refreshRendering() }
            }
        }
    }

    /// 用代码换掉笔迹（不算用户写的），再逼 PencilKit 重画一遍。写字时等抬笔再换
    func replaceDrawing(_ newDrawing: PKDrawing) {
        whenIdle { [weak self] in
            guard let self else { return }
            self.coverWhileRedrawing()
            self.isRefreshing = true
            self.paperDrawing = newDrawing
            self.isRefreshing = false
            DispatchQueue.main.async { [weak self] in
                guard let self, self.paperDrawing == newDrawing else { return }
                self.refreshRendering()
            }
        }
    }

    /// 画布比文字四周各大出这么多（笔记的涂鸦层）：从文字里写到页边、块和块之间的笔画不会在文字边上被截断。
    /// PencilKit 画不出坐标为负的笔迹，所以画布上的坐标比纸的坐标（文字左上角为原点）多出这么多；
    /// 存下的、圈出来问的位置都还是纸的坐标，进出画布时用 paperDrawing 换算
    var overflow: CGFloat = 0
    /// 画布用自己的缩放显示一整张纸（PDF 笔记的一页）：内容就是画布这么大，不滚动
    var fillsBounds = false

    private var toPaper: CGAffineTransform { CGAffineTransform(translationX: -overflow, y: -overflow) }
    private var toCanvas: CGAffineTransform { CGAffineTransform(translationX: overflow, y: overflow) }
    /// 上一次换算的结果：没变的笔画直接用，来回换算不会带来浮点误差
    private var converted: (canvas: PKDrawing, paper: PKDrawing)?

    // MARK: 套索选中的笔迹（见 InkLasso.swift）

    /// 套索选中、拿起来的几笔。这时画布上显示的是去掉它们的笔迹，完整的在 HandwritingModel.drawing 里
    var lasso: InkSelection?
    /// 手写区写到底会自己加长（做题的手写区、白板）：选中的笔迹可以往下挪出现在的范围
    var growsDown = false
    private var settingForLasso = false

    /// 套索自己换画布上的笔迹（拿起来、放回去）：不算用户写的，也不让选框作废
    func setForLasso(_ newDrawing: PKDrawing) {
        guard paperDrawing != newDrawing else { return }
        settingForLasso = true
        isRefreshing = true
        paperDrawing = newDrawing
        isRefreshing = false
        settingForLasso = false
    }

    /// 纸的坐标下的笔迹
    var paperDrawing: PKDrawing {
        get {
            guard overflow > 0 else { return drawing }
            let current = drawing
            var paper: PKDrawing
            if let converted, converted.canvas == current {
                return converted.paper
            } else if let converted, current.strokes.count > converted.canvas.strokes.count,
                      PKDrawing(strokes: current.strokes.prefix(converted.canvas.strokes.count)) == converted.canvas {
                // 平时写字：只是多了几笔，只换算新写的
                paper = converted.paper
                let added = PKDrawing(strokes: current.strokes.dropFirst(converted.canvas.strokes.count))
                paper.strokes.append(contentsOf: added.transformed(using: toPaper).strokes)
            } else {
                paper = current.transformed(using: toPaper)
            }
            converted = (current, paper)
            return paper
        }
        set {
            // 别处用代码换了画布上的笔迹（撤销、擦掉全部、排版挪动）：换上来的是完整的笔迹，选框作废
            if let lasso, !settingForLasso { lasso.drop(restore: false, ghost: false) }
            guard overflow > 0 else { drawing = newValue; return }
            let shown = newValue.transformed(using: toCanvas)
            converted = (shown, newValue)
            drawing = shown
        }
    }

    /// 纸以外大出来的那一圈不接收触摸（框选时）：下面的空白和别的块照常能写
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard overflow > 0 else { return super.point(inside: point, with: event) }
        return bounds.insetBy(dx: overflow, dy: overflow).contains(point)
    }

    override var inputView: UIView? { noKeyboard }
    override var inputAccessoryView: UIView? { nil }

    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        // 去掉键盘上方的快捷栏（撤销 / 重做 / 粘贴）
        inputAssistantItem.leadingBarButtonGroups = []
        inputAssistantItem.trailingBarButtonGroups = []
        return result
    }
}

/// 只看不拦：笔悬在纸上方。不挡 PencilKit 自己的悬停预览，也不挡别的手势
final class InkHoverWatcher: UIHoverGestureRecognizer, UIGestureRecognizerDelegate {
    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delegate = self
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}

/// 只看不拦：记下现在有几支笔、几根能写字的手指落在纸上。自己从不生效，不影响别的手势
final class InkTouchWatcher: UIGestureRecognizer, UIGestureRecognizerDelegate {
    var canDraw: (UITouch) -> Bool = { $0.type == .pencil }
    var onPencilDown: () -> Void = {}
    var onTouchDown: () -> Void = {}
    /// 能写字的笔或手指落下的那一下（书写手势要挪一点才开始，落笔的位置从这里拿）
    var onDrawTouchBegan: (UITouch) -> Void = { _ in }
    var onAllLifted: () -> Void = {}
    private var drawing = Set<ObjectIdentifier>()
    private var pencils = Set<ObjectIdentifier>()
    /// 最近落下的这一笔有 Apple Pencil 参与（手掌先碰到、笔跟着落下也算）
    private(set) var strokeHadPencil = false
    private var all = Set<ObjectIdentifier>()

    /// 有能写字的笔或手指落在纸上
    var isDown: Bool { !drawing.isEmpty }
    /// 有笔落在纸上
    var pencilDown: Bool { !pencils.isEmpty }

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        var pencil = false
        for touch in touches {
            let id = ObjectIdentifier(touch)
            all.insert(id)
            if canDraw(touch) {
                // 新的一笔：之前没有别的笔、手指在写
                if drawing.isEmpty { strokeHadPencil = false }
                drawing.insert(id)
                onDrawTouchBegan(touch)
            }
            if touch.type == .pencil { pencils.insert(id); pencil = true; strokeHadPencil = true }
        }
        onTouchDown()
        if pencil { onPencilDown() }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { lift(touches) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { lift(touches) }

    private func lift(_ touches: Set<UITouch>) {
        let wasDown = isDown
        for touch in touches {
            let id = ObjectIdentifier(touch)
            all.remove(id)
            drawing.remove(id)
            pencils.remove(id)
        }
        if wasDown && !isDown { onAllLifted() }
        // 所有触摸都离开了：这一轮结束（只在这时失败，之前一直看着）
        if all.isEmpty { state = .failed }
    }

    override func reset() {
        let wasDown = isDown
        all = []
        drawing = []
        pencils = []
        if wasDown { onAllLifted() }
    }
}

/// 笔记本里所有手写区共用的工具：换一次笔，每道题都生效
final class InkTools: ObservableObject {
    /// marker：荧光笔；ask：圈选提问，用笔圈出一步，圈的这一笔不留在纸上
    enum Tool { case pen, marker, eraser, lasso, ask }
    enum EraserKind: String { case area, stroke }

    @Published var tool: Tool = .pen {
        // 换了别的工具：套索选中的笔迹放下
        didSet { if tool != .lasso { selection?.drop(); InkPasteBubble.hide() } }
    }
    /// 套索怎么选：free 用笔圈一圈，rect 拉一个矩形框
    enum LassoShape: String { case free, rect }
    @Published var lassoShape: LassoShape {
        didSet { UserDefaults.standard.set(lassoShape.rawValue, forKey: "inkLassoShape") }
    }
    /// 套索现在选中的笔迹（整本只有一处）
    weak var selection: InkSelection?
    @Published var eraserKind: EraserKind {
        didSet { UserDefaults.standard.set(eraserKind.rawValue, forKey: "handwritingEraserKind") }
    }
    /// 没有 Apple Pencil 时可以打开，让手指也能书写（这时要在空白处滑动页面）
    @Published var allowFinger: Bool {
        didSet { UserDefaults.standard.set(allowFinger, forKey: "handwritingAllowFinger") }
    }
    /// 两支笔（默认黑、蓝），各记各的颜色和粗细，方便用不同颜色记笔记；笔型、压力等两支共用
    @Published var penSlotColors: [String] {
        didSet {
            UserDefaults.standard.set(penSlotColors[0], forKey: "inkPenColor")
            UserDefaults.standard.set(penSlotColors[1], forKey: "inkPen2Color")
        }
    }
    /// 正在用第几支笔（0 / 1）
    @Published var penSlot: Int { didSet { UserDefaults.standard.set(penSlot, forKey: "inkPenSlot") } }
    @Published var penSlotWidths: [Double] {
        didSet {
            UserDefaults.standard.set(penSlotWidths[0], forKey: "inkPenWidth")
            UserDefaults.standard.set(penSlotWidths[1], forKey: "inkPen2Width")
        }
    }
    /// 当前这支笔的颜色（十六进制）
    var penColor: String {
        get { penSlotColors[penSlot] }
        set { penSlotColors[penSlot] = newValue }
    }
    /// 当前这支笔的粗细
    var penWidth: Double {
        get { penSlotWidths[penSlot] }
        set { penSlotWidths[penSlot] = newValue }
    }
    /// 荧光笔的颜色、粗细，记住上次的选择
    @Published var markerColor: String { didSet { UserDefaults.standard.set(markerColor, forKey: "inkMarkerColor") } }
    @Published var markerWidth: Double { didSet { UserDefaults.standard.set(markerWidth, forKey: "inkMarkerWidth") } }
    /// 荧光笔的不透明度（0.15–1），1 就是荧光笔本来的样子
    @Published var markerOpacity: Double { didSet { UserDefaults.standard.set(markerOpacity, forKey: "inkMarkerOpacity") } }

    /// 笔型（仿 GoodNotes）：钢笔、签字笔按得重就粗一点，圆珠笔粗细均匀。
    /// 三种都直接用 PencilKit 自带的墨水，写的时候看到什么样，纸上就是什么样：
    /// 写完以后不再用代码把笔画换成“整理后”的样子（见 pkTool）
    enum PenKind: String, CaseIterable, Identifiable {
        case fountain, ballpoint, felt
        var id: String { rawValue }
        var title: String {
            switch self {
            case .fountain: return L("钢笔")
            case .ballpoint: return L("圆珠笔")
            case .felt: return L("签字笔")
            }
        }
    }
    @Published var penKind: PenKind { didSet { UserDefaults.standard.set(penKind.rawValue, forKey: "inkPenKind") } }
    /// 局部橡皮擦的大小
    @Published var eraserWidth: Double { didSet { UserDefaults.standard.set(eraserWidth, forKey: "inkEraserWidth") } }

    static let penWidthRange: ClosedRange<Double> = 1...12
    static let eraserWidthRange: ClosedRange<Double> = 6...60

    static let penColors = ["#1C1C1E", "#1F4FA8", "#C0392B", "#2E7D32"]
    static let markerColors = ["#FFE066", "#A5E887", "#FFA8C5", "#9CD3FF"]
    static let markerWidthRange: ClosedRange<Double> = 4...40
    static let markerOpacityRange: ClosedRange<Double> = 0.15...1

    /// 工具栏上方的参数面板开着没有。开着时页面上盖一层（InkOptionsDismissLayer），点别处先关面板
    @Published var optionsShown = false

    /// 当前是不是“按住侧边”的临时橡皮擦
    @Published private(set) var isTemporaryEraser = false

    /// 双击笔身切到橡皮擦前的工具，再双击时切回去
    private var toolBeforeEraser: Tool = .pen
    /// 按住笔身侧边（Apple Pencil Pro 捏住）时临时用橡皮擦，松开恢复的工具
    private var toolBeforeSqueeze: Tool?
    /// 最近写过的手写区，撤销 / 重做作用在它上面
    weak var active: HandwritingModel?
    /// 橡皮擦经过别的画布时一起擦（笔记页上文字、空白处的笔迹在不同的画布上）
    let eraserRelay = InkEraserRelay()

    init() {
        eraserKind = EraserKind(rawValue: UserDefaults.standard.string(forKey: "handwritingEraserKind") ?? "") ?? .area
        allowFinger = UserDefaults.standard.bool(forKey: "handwritingAllowFinger")
        let d = UserDefaults.standard
        lassoShape = LassoShape(rawValue: d.string(forKey: "inkLassoShape") ?? "") ?? .free
        penSlotColors = [d.string(forKey: "inkPenColor") ?? Self.penColors[0],
                         d.string(forKey: "inkPen2Color") ?? Self.penColors[1]]
        penSlot = min(max(d.integer(forKey: "inkPenSlot"), 0), 1)
        penSlotWidths = [d.object(forKey: "inkPenWidth") as? Double ?? 3,
                         d.object(forKey: "inkPen2Width") as? Double ?? 3]
        markerColor = d.string(forKey: "inkMarkerColor") ?? Self.markerColors[0]
        markerWidth = d.object(forKey: "inkMarkerWidth") as? Double ?? 16
        markerOpacity = d.object(forKey: "inkMarkerOpacity") as? Double ?? 1
        penKind = PenKind(rawValue: d.string(forKey: "inkPenKind") ?? "") ?? .felt
        eraserWidth = d.object(forKey: "inkEraserWidth") as? Double ?? 18
    }

    /// 应用到画布上的工具；key 变了才重新设置
    var styleKey: String { "\(tool)-\(eraserKind)-\(allowFinger)-\(penColor)-\(penWidth)-\(markerColor)-\(markerWidth)-\(markerOpacity)-\(penKind)-\(eraserWidth)-\(lassoShape)" }

    func pkTool() -> PKTool {
        switch tool {
        case .pen:
            // 写的时候的样子就是最后的样子：粗细变化都由 PencilKit 的墨水边写边画出来。
            // 以前钢笔（和压力灵敏度、扁平度、稳定性这些手感参数）是写完、笔停下半秒后用代码把这几笔整个换成整理过的：
            // 换的那一下 PencilKit 要把这一块重画一遍，刚写的字先变粗发糊、再变清楚，粗细也跟着变一下
            let ink: PKInkingTool.InkType
            switch penKind {
            // 钢笔和签字笔用同一种墨水（按轻重变粗细）。系统的钢笔墨水（.fountainPen）粗细变化的幅度调不了、
            // 有的方向细得像发丝，最细也只能到 1.5；用户试过以后要效果弱一些、最细再细一些
            case .fountain: ink = .pen
            case .ballpoint: ink = .monoline
            case .felt: ink = .pen
            }
            return PKInkingTool(ink, color: UIColor(hex: penColor), width: Self.inkWidth(penWidth, for: ink))
        case .marker:
            return PKInkingTool(.marker, color: UIColor(hex: markerColor).withAlphaComponent(markerOpacity), width: markerWidth)
        case .eraser: return eraserKind == .stroke ? PKEraserTool(.vector) : PKEraserTool(.bitmap, width: eraserWidth)
        // 墨水透明：纸上看到的是画布自己画的深蓝虚线（PadCanvasView.drawsAskOutline）。
        // 套索也是圈一笔、这一笔不留（见 InkLasso.swift），不用 PencilKit 自带的套索
        case .lasso, .ask: return PKInkingTool(.monoline, color: .clear, width: 2)
        }
    }

    /// “笔尖粗细”换成这种墨水的粗细：同一个滑块位置，几种笔写出来差不多粗，滑块最左边是这种墨水能给的最细。
    /// - 签字笔、钢笔（.pen）：滑块 1–12 对到 0.88（它的下限）–12，差不多就是滑块的数值
    /// - 圆珠笔（.monoline）同样的数值粗得多，能用的范围只有 0.5–4。模拟器里量过（同一块白板上各画一条横线）：
    ///   圆珠笔每 1 个单位约 4.9 像素粗，签字笔在滑块 1 / 3 / 6 / 12 时是 3.9 / 7.2 / 11.8 / 19.7 像素，
    ///   折成圆珠笔的数值是 0.8 / 1.5 / 2.4 / 4.0。滑块 3 以上照这个对（3 对 1.4，12 对上限 4）；
    ///   3 以下一路细到它的下限 0.5，最细一档比签字笔还细
    static func inkWidth(_ width: Double, for ink: PKInkingTool.InkType) -> CGFloat {
        let valid = ink.validWidthRange
        let low = penWidthRange.lowerBound, high = penWidthRange.upperBound
        let w = min(max(width, low), high)
        func between(_ a: Double, _ b: Double, _ from: CGFloat, _ to: CGFloat) -> CGFloat {
            from + CGFloat((w - a) / (b - a)) * (to - from)
        }
        let result: CGFloat
        if ink == .monoline {
            result = w < 3 ? between(low, 3, valid.lowerBound, 1.4) : between(3, high, 1.4, valid.upperBound)
        } else {
            result = between(low, high, valid.lowerBound, CGFloat(high))
        }
        return min(max(result, valid.lowerBound), valid.upperBound)
    }

    /// 圈选提问之前的工具，圈完一次就切回去
    private var toolBeforeAsk: Tool = .pen

    /// 选第几支笔
    func selectPen(_ slot: Int) {
        penSlot = slot
        select(.pen)
    }

    func select(_ newTool: Tool) {
        if newTool == .eraser && tool != .eraser { toolBeforeEraser = tool }
        if newTool == .ask && tool != .ask { toolBeforeAsk = tool }
        tool = newTool
    }

    /// 圈完一处：切回原来的工具，接着写
    func finishAsk() {
        if tool == .ask { tool = toolBeforeAsk }
    }

    /// Apple Pencil 双击：在橡皮擦和之前的工具之间切换
    func toggleEraser() {
        if tool == .eraser {
            tool = toolBeforeEraser
        } else {
            toolBeforeEraser = tool
            tool = .eraser
        }
    }

    /// 按住笔身侧边：临时切到橡皮擦
    func beginTemporaryEraser() {
        guard toolBeforeSqueeze == nil else { return }
        toolBeforeSqueeze = tool
        tool = .eraser
        isTemporaryEraser = true
    }

    /// 松开笔身侧边：恢复原来的工具
    func endTemporaryEraser() {
        guard let previous = toolBeforeSqueeze else { return }
        toolBeforeSqueeze = nil
        tool = previous
        isTemporaryEraser = false
    }

    /// 笔（或手指）落到画布上开始写：工具栏自动缩小。不用 @Published，免得每一笔都刷新整个页面
    let writingBegan = PassthroughSubject<Void, Never>()

    /// PencilKit 记“加了一笔”的撤销项叫什么（跟系统语言走，写字时从撤销记录里认出来）
    var pencilKitStrokeUndoName: String?

    func undo() { step(undo: true) }
    func redo() { step(undo: false) }

    /// 撤销 / 重做一步。被取消的一笔（手掌把页面带动了之类）PencilKit 也会记一条“加了一笔”，
    /// 撤销它纸上什么也不变，看起来就是按了没反应、最后一笔撤不掉：这种空的一步跳过，接着做下一步。
    /// 只跳过 PencilKit 自己的“加了一笔”，别的（比如输入框里的撤销）照常一次一步
    private func step(undo: Bool) {
        // 套索选着笔迹：先放下（画布换回完整的笔迹），再撤销
        selection?.drop(ghost: false)
        guard let canvas = active?.canvas, let manager = canvas.undoManager else { return }
        // 正在缩放时撤销 PencilKit 的一步会闪退（见 PadCanvasView.isZoomingNow）：这一下不做
        guard !canvas.isZoomingNow else { return }
        for _ in 0..<8 {
            guard undo ? manager.canUndo : manager.canRedo else { return }
            let name = undo ? manager.undoActionName : manager.redoActionName
            let before = canvas.drawing
            if undo { manager.undo() } else { manager.redo() }
            let wasEmptyStroke = canvas.drawing == before && !name.isEmpty && name == pencilKitStrokeUndoName
            if !wasEmptyStroke { return }
        }
    }
}

/// 橡皮擦跨画布擦。
///
/// 笔记页上的笔迹分在好几块画布上：每一块文字一块（书写手势挂在那块文字上），页边、块和块之间的空白处一块整页的。
/// PencilKit 的橡皮擦只擦落笔那块画布上的笔迹：一笔从文字擦到页边、从这一块擦到下一块，另一块画布上的字就留着 ——
/// 擦好几个字时有的擦不掉，就是这么来的。所以橡皮擦经过的路线也交给同一页上别的画布，按同样的大小把碰到的笔迹擦掉
final class InkEraserRelay {
    private let models = NSHashTable<HandwritingModel>.weakObjects()
    /// 这一笔橡皮擦落在哪块画布上（那块由 PencilKit 自己擦）
    private weak var origin: PadCanvasView?
    private weak var originModel: HandwritingModel?
    /// 上一次经过的位置（窗口坐标）
    private var last: CGPoint?
    /// 这一笔擦到的别的画布和擦之前的笔迹：抬笔时记撤销用
    private var touched: [(canvas: PadCanvasView, before: PKDrawing)] = []

    var isErasing: Bool { origin != nil }

    func register(_ model: HandwritingModel) { models.add(model) }

    func track(_ gesture: UIGestureRecognizer, from model: HandwritingModel, tools: InkTools) {
        switch gesture.state {
        case .began, .changed, .ended: break
        case .cancelled, .failed: finish(); return
        default: return
        }
        // 看画布上真正用着的工具：刚点了橡皮、画布还没换过来时，这一笔还是笔写的
        guard let canvas = model.canvas, let eraser = canvas.tool as? PKEraserTool,
              let window = canvas.window else { finish(); return }
        if gesture.state == .began || origin !== canvas {
            finish()
            origin = canvas
            originModel = model
        }
        let point = gesture.location(in: nil)
        erase(from: last ?? point, to: point, in: window, eraser: eraser, tools: tools)
        last = point
        if gesture.state == .ended { finish() }
    }

    private func erase(from a: CGPoint, to b: CGPoint, in window: UIWindow, eraser: PKEraserTool, tools: InkTools) {
        guard let origin else { return }
        let page = Self.screenRoot(of: origin)
        // 局部擦按橡皮的大小；整笔擦碰到就算
        let wholeStrokes = eraser.eraserType == .vector
        let screenRadius: CGFloat = wholeStrokes ? 3 : eraser.width / 2
        // 橡皮这一下扫过的范围（窗口坐标）：离得远的画布先跳过，不去翻它的每一笔
        let sweep = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
            .insetBy(dx: -screenRadius - 4, dy: -screenRadius - 4)
        for model in models.allObjects {
            guard let pad = model.canvas, pad !== origin, pad.window === window, !pad.isHidden,
                  pad.convert(pad.bounds, to: nil).intersects(sweep),
                  pad.pendingDrawing == nil, !pad.isStroking, !pad.drawing.strokes.isEmpty,
                  // 只擦同一页上的：盖在上面的白板、弹出的页面不会擦到下面笔记的字
                  Self.screenRoot(of: pad) === page else { continue }
            // 窗口坐标 → 这块画布笔迹的坐标（画布可能滚动过、缩放过，文字块的画布还整体缩放过）
            let zoom = max(pad.zoomScale, 0.0001)
            func local(_ p: CGPoint) -> CGPoint {
                let q = pad.convert(p, from: nil)
                return CGPoint(x: q.x / zoom, y: q.y / zoom)
            }
            let la = local(a), lb = local(b)
            let probe = local(CGPoint(x: a.x + 100, y: a.y))
            let radius = screenRadius * hypot(probe.x - la.x, probe.y - la.y) / 100
            let before = pad.drawing
            guard let erased = Self.erase(before, from: la, to: lb, radius: radius,
                                          wholeStrokes: wholeStrokes) else { continue }
            if !touched.contains(where: { $0.canvas === pad }) { touched.append((pad, before)) }
            // 垫着的截图里还有擦掉的字，拿掉
            pad.removeRedrawCover()
            pad.drawing = erased
        }
        // 撤销 / 重做还是作用在落笔的那块（别的画布擦掉的记在它上面，一起撤销）
        if let originModel { tools.active = originModel }
    }

    /// 抬笔：别的画布上擦掉的记一步撤销，记在落笔那块画布上。
    /// 和 PencilKit 记的“擦掉”在同一次事件里登记，撤销时一下全回来
    private func finish() {
        let changes = touched.compactMap { item -> Change? in
            let after = item.canvas.drawing
            return after == item.before ? nil : Change(canvas: item.canvas, before: item.before, after: after)
        }
        if let origin, let manager = origin.undoManager, !changes.isEmpty {
            Self.registerUndo(on: manager, changes: changes, origin: origin, backward: true, active: originModel)
        }
        origin = nil
        originModel = nil
        last = nil
        touched = []
    }

    private struct Change {
        weak var canvas: PadCanvasView?
        let before: PKDrawing
        let after: PKDrawing
    }

    private static func registerUndo(on manager: UndoManager, changes: [Change], origin: PadCanvasView,
                                     backward: Bool, active: HandwritingModel?) {
        manager.registerUndo(withTarget: manager) { [weak origin, weak active] manager in
            guard let origin else { return }
            registerUndo(on: manager, changes: changes, origin: origin, backward: !backward, active: active)
            for change in changes {
                guard let pad = change.canvas, pad.window != nil else { continue }
                pad.drawing = backward ? change.before : change.after
            }
            if let active { active.tools.active = active }
            // 撤销时放回来的笔画（连同落笔那块 PencilKit 自己放回的）PencilKit 常常不画，
            // 手写块还可能跟着变高：等这一下忙完逼它们重画一遍
            let pads = changes.compactMap(\.canvas) + [origin]
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                pads.forEach { $0.refreshRendering() }
            }
        }
    }

    /// 视图所在的这一页（窗口的根页面，或者弹出来盖在上面的那一页）
    private static func screenRoot(of view: UIView) -> UIViewController? {
        var responder: UIResponder? = view
        while let r = responder, !(r is UIViewController) { responder = r.next }
        var controller = responder as? UIViewController
        while let parent = controller?.parent { controller = parent }
        return controller
    }

    /// 擦掉 a 到 b 这一段碰到的笔迹（笔迹的坐标）；什么也没碰到时为 nil。
    /// wholeStrokes：整笔擦；否则只擦掉碰到的那一段，两边剩下的各留成一笔
    static func erase(_ drawing: PKDrawing, from a: CGPoint, to b: CGPoint, radius: CGFloat,
                      wholeStrokes: Bool) -> PKDrawing? {
        let reach = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
            .insetBy(dx: -radius, dy: -radius)
        let step = min(max(radius / 3, 0.5), 2)
        var strokes: [PKStroke] = []
        var changed = false
        for stroke in drawing.strokes {
            guard stroke.renderBounds.intersects(reach) else { strokes.append(stroke); continue }
            let points = Array(stroke.path.interpolatedPoints(by: .distance(step)))
            // 笔画有粗细：橡皮碰到墨迹的边就算
            let hit = points.map { p in
                distance(p.location.applying(stroke.transform), a, b) <= radius + p.size.width / 2
            }
            guard hit.contains(true) else { strokes.append(stroke); continue }
            changed = true
            if wholeStrokes { continue }
            var run: [PKStrokePoint] = []
            func keepRun() {
                if run.count > 1 {
                    var piece = PKStroke(ink: stroke.ink, path: PKStrokePath(controlPoints: run, creationDate: stroke.path.creationDate),
                                         transform: stroke.transform, mask: stroke.mask)
                    piece.randomSeed = stroke.randomSeed
                    strokes.append(piece)
                }
                run = []
            }
            for (point, isHit) in zip(points, hit) {
                if isHit { keepRun() } else { run.append(point) }
            }
            keepRun()
        }
        guard changed else { return nil }
        var result = drawing
        result.strokes = strokes
        return result
    }

    /// 点 p 到线段 ab 的距离
    private static func distance(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y
        let length2 = dx * dx + dy * dy
        guard length2 > 0.0001 else { return hypot(p.x - a.x, p.y - a.y) }
        let t = min(max(((p.x - a.x) * dx + (p.y - a.y) * dy) / length2, 0), 1)
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
    }
}

/// 一道题的手写区。笔迹（PKDrawing）保存在这里，画布视图可以随页面滚动被回收、重建
final class HandwritingModel: ObservableObject {
    @Published var isEmpty = true
    /// 手写区高度：写到下面时自动加长
    @Published var height: CGFloat
    /// 刚用“圈选提问”圈住的地方，等学生写下要问什么
    @Published var circledRegion: CGRect?
    /// 橡皮擦经过的位置（手写区坐标）：用来擦掉叠在纸上的批改标注，它们不是笔迹，PencilKit 的橡皮擦不到
    var onEraserTouch: ((CGPoint) -> Void)?
    /// 圈选提问画完一笔时交给这里（白板：按圈的形状选出里面的笔迹），不设就按圈住的方框处理
    var onCircleStroke: ((PKStroke) -> Void)?
    /// 套索选中的笔迹变了（选中、挪动之后；放下时为 nil）。白板：选中的这些可以发给 AI 检查
    var onLassoSelection: (((strokes: [PKStroke], bounds: CGRect)?) -> Void)?
    /// 手写区上要不要标出圈选提问的蓝框。一开始继续写字就藏起来，免得挡着书写；点页边的“问”再显示
    @Published var askRegionVisible = false

    let tools: InkTools
    /// 只认 Apple Pencil（打开了“手指书写”也一样）：笔记的空白处留给手指滑动页面
    var pencilOnly = false
    /// 用户写了、擦了（不是只换显示位置）
    var onDrawingChanged: (() -> Void)?
    /// 只换了显示位置（整页涂鸦跟着排版挪）时，存盘的还是原来记下的笔迹
    private var storedDrawing: PKDrawing?
    private(set) var drawing = PKDrawing()
    /// 笔迹最下面到哪儿（纸的坐标），没有笔迹是 0：手写区、白板按它加长。
    /// 套索挪、改了几笔以后整份笔迹的笔画都是新的，PKDrawing.bounds 要把几千笔全部重新量一遍（白板上几十毫秒），
    /// 这时只看改了的那一块（见 drawingChanged 的 changed）；挪上去、删掉时不往回缩，只会多留点空白
    private(set) var inkBottom: CGFloat = 0
    /// 纸上有几笔：用来判断上次求助以后有没有接着写
    var strokeCount: Int { drawing.strokes.count }
    /// 当前显示在屏幕上的画布
    weak var canvas: PadCanvasView?
    /// 第几块画布。“擦掉全部”以后加一：页面把旧画布整块拿掉、换一块新的（用的地方挂 .id）。
    /// 旧画布上不管还留着什么（PencilKit 没重画的字、垫着的截图），都跟着旧画布一起没了
    @Published private(set) var canvasGeneration = 0
    /// 挂过这份笔迹的所有画布。SwiftUI 重建视图时，旧画布可能还在屏幕上留一会儿，同时有两块画布挂着同一份笔迹：
    /// 擦掉全部只擦 canvas 那一块的话，另一块上的字还在，在它上面再写一笔，擦掉的字就跟着回来了
    private let attachedCanvases = NSHashTable<PadCanvasView>.weakObjects()

    /// 笔迹属于哪道题；为 nil 时不保存
    private let questionID: UUID?
    /// 建的时候这份笔迹是第几版（DrawingStore.epoch）：示例题重新加入以后版本变了，这一块就不再存盘
    private let epoch: Int
    private var pendingSave: DispatchWorkItem?
    /// 上次存盘以后笔迹改过（离开页面、退后台时只存改过的，不把打开过的每一块都重新编码一遍）
    private var unsaved = false

    static let isAvailable = true
    static let minHeight: CGFloat = 260
    /// 每次加长的高度
    static let growStep: CGFloat = 240

    init(questionID: UUID?, tools: InkTools) {
        self.questionID = questionID
        self.tools = tools
        epoch = questionID.map(DrawingStore.epoch) ?? 0
        // 恢复这道题上次写的笔迹
        if let questionID, let data = DrawingStore.load(questionID), let saved = try? PKDrawing(data: data) {
            drawing = saved
        }
        let empty = drawing.strokes.isEmpty
        inkBottom = empty ? 0 : drawing.bounds.maxY
        height = empty ? Self.minHeight : max(Self.minHeight, inkBottom + 160)
        isEmpty = empty
    }

    /// 新建或重建画布时调用：放入笔迹、应用当前工具
    func attach(_ canvas: PadCanvasView) {
        self.canvas = canvas
        canvas.inkOwner = self
        attachedCanvases.add(canvas)
        tools.eraserRelay.register(self)
        // 没有要恢复的笔迹就不用等画布排好版
        canvas.pendingDrawing = drawing.strokes.isEmpty ? nil : drawing
        appliedTools = nil
        applyTools()
    }

    /// 上次应用到画布上的工具；没变就不重复设置，免得打断正在写的一笔
    private var appliedTools: String?

    func applyTools() {
        let key = tools.styleKey
        guard let canvas, key != appliedTools else { return }
        appliedTools = key
        canvas.tool = tools.pkTool()
        switch tools.tool {
        case .ask: canvas.askOutlineKind = .free
        case .lasso:
            canvas.askOutlineKind = tools.lassoShape == .rect ? .rect : .free
            InkSelectionOverlay.prewarm()
        default: canvas.askOutlineKind = .none
        }
        var fingerWrites = tools.allowFinger && !pencilOnly
        #if targetEnvironment(simulator)
        // 模拟器里没有笔：测试整页涂鸦（只认笔）时让手指也能写
        if tools.allowFinger, UserDefaults.standard.bool(forKey: "inkTestPageInkFinger") { fingerWrites = true }
        #endif
        canvas.drawingPolicy = fingerWrites ? .anyInput : .pencilOnly
    }

    /// changed：只改了这一块（套索挪、改了几笔）时传进来，见 inkBottom
    func drawingChanged(_ newDrawing: PKDrawing, changed: CGRect? = nil) {
        drawing = newDrawing
        let empty = newDrawing.strokes.isEmpty
        if isEmpty != empty { isEmpty = empty }
        if empty {
            inkBottom = 0
        } else if let changed, !changed.isNull {
            inkBottom = max(inkBottom, changed.maxY)
        } else {
            inkBottom = newDrawing.bounds.maxY
        }
        // 写到靠近底部时自动加长，像翻到下一行纸
        if !empty, inkBottom > height - 100 {
            grow(to: inkBottom + Self.growStep)
        }
        tools.active = self
        // 只在变化时赋值，平时写字不会让整道题的页面跟着刷新
        if askRegionVisible { askRegionVisible = false }
        storedDrawing = nil
        onDrawingChanged?()
        scheduleSave()
    }

    /// 某一块地方的笔迹图片（圈出来问时和下面的文字截图合在一起）
    func drawingImage(in rect: CGRect) -> UIImage? {
        guard !drawing.strokes.isEmpty, rect.width > 1, rect.height > 1 else { return nil }
        var image: UIImage?
        UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
            image = drawing.image(from: rect, scale: 2)
        }
        return image
    }

    /// 圈选提问画完一笔：交给白板，或者按圈住的方框处理
    func circled(stroke: PKStroke) {
        if let onCircleStroke {
            onCircleStroke(stroke)
            tools.finishAsk()
        } else {
            circled(stroke.renderBounds)
        }
    }

    /// 圈选提问画完一笔：这一笔不留在纸上，记下圈住的地方。只点了一下就当作圈住这一行
    func circled(_ bounds: CGRect) {
        var region = bounds
        if bounds.width < 30 && bounds.height < 30 {
            let row = RuledPaper.row(at: bounds.midY)
            let span = inkSpan(inRow: row) ?? (bounds.minX - 60)...(bounds.maxX + 60)
            region = CGRect(x: span.lowerBound, y: RuledPaper.top(ofRow: row),
                            width: span.upperBound - span.lowerBound, height: RuledPaper.lineSpacing)
        }
        circledRegion = region.insetBy(dx: -4, dy: -4)
        askRegionVisible = true
        tools.finishAsk()
    }

    /// 某一行（横线行，从 1 开始）里笔迹的左右范围；这一行没写字时为 nil。
    /// part：分栏写时只要这一行从左数的第几块（见 inkParts）；nil、这一行没分块、块数对不上时是整行
    func inkSpan(inRow row: Int, part: Int? = nil) -> ClosedRange<CGFloat>? {
        let parts = inkColumns(inRow: row)
        guard let first = parts.first, let last = parts.last else { return nil }
        if let part, let found = parts.first(where: { $0.column == part }) { return found.range }
        return first.range.lowerBound...last.range.upperBound
    }

    /// 第 2 栏、第 3 栏…各从哪里开始（没分栏写时为空）。至少有两行分了块才算分栏：
    /// 只有一行中间空得大（“x=3    或    x=5”）不算，别的缩进着写的行不会被当成右边一栏
    private func columnStarts() -> [CGFloat] {
        guard !drawing.strokes.isEmpty else { return [] }
        let bounds = drawing.bounds
        let first = RuledPaper.row(at: bounds.minY)
        let split = (first...max(first, RuledPaper.row(at: bounds.maxY))).map { inkParts(inRow: $0) }.filter { $0.count > 1 }
        guard split.count >= 2 else { return [] }
        var starts: [CGFloat] = []
        while true {
            let xs = split.compactMap { $0.count > starts.count + 1 ? $0[starts.count + 1].lowerBound : nil }.sorted()
            guard !xs.isEmpty else { break }
            starts.append(xs[xs.count / 2])
        }
        return starts
    }

    /// 某一行的几块各在第几栏（从 0 开始，手写图上印成 a、b、c）。分栏写时右边一栏里单独占一行的内容也算在它那一栏，
    /// 不然转写成文字以后分不清它接在哪一栏后面
    func inkColumns(inRow row: Int) -> [(column: Int, range: ClosedRange<CGFloat>)] {
        let starts = columnStarts()
        var result: [(column: Int, range: ClosedRange<CGFloat>)] = []
        for (i, part) in inkParts(inRow: row).enumerated() {
            let column = starts.isEmpty ? i : starts.filter { $0 <= part.lowerBound + 40 }.count
            result.append((max(column, (result.last?.column ?? -1) + 1), part))
        }
        return result
    }

    /// 同一行上隔得这么远的笔迹算两块：分成左右几栏写的时候，一行横线上其实是各栏里不相干的两步
    static let partGap: CGFloat = 60

    /// 某一行里的笔迹从左到右分成几块（中间空了 partGap 以上才分开）；一般只有一块，这一行没写字时为空
    func inkParts(inRow row: Int) -> [ClosedRange<CGFloat>] {
        let band = CGRect(x: -10_000, y: RuledPaper.top(ofRow: row) + 6, width: 20_000, height: RuledPaper.lineSpacing - 12)
        var hits = drawing.strokes.map(\.renderBounds).filter { $0.intersects(band) }
        // 跨好几行的长笔画（竖线、大括号）不算这一行的字，除非这一行只有它
        let short = hits.filter { $0.height < RuledPaper.lineSpacing * 2.5 }
        if !short.isEmpty { hits = short }
        var parts: [ClosedRange<CGFloat>] = []
        for rect in hits.sorted(by: { $0.minX < $1.minX }) {
            if let last = parts.last, rect.minX - last.upperBound < Self.partGap {
                parts[parts.count - 1] = last.lowerBound...max(last.upperBound, rect.maxX)
            } else {
                parts.append(rect.minX...rect.maxX)
            }
        }
        return parts
    }

    /// 手写图上、批改标注里第几块的记号：a、b、c…
    static func partLetter(_ part: Int) -> String {
        String(UnicodeScalar(UInt8(97 + min(max(part, 0), 25))))
    }

    func addSpace() {
        height += Self.growStep
    }

    /// 写字时推迟的加长：等正在写的这一笔写完再加长
    private var pendingHeight: CGFloat?

    /// 画布上有一笔正在写。PencilKit 常常在下一笔已经开始时才报告上一笔写完，
    /// 这时改画布大小会把正在写的这一笔打断
    private var strokeInProgress: Bool {
        guard let state = canvas?.drawingGestureRecognizer.state else { return false }
        return state == .began || state == .changed
    }

    private func grow(to newHeight: CGFloat) {
        guard newHeight > height else { return }
        if strokeInProgress {
            pendingHeight = max(pendingHeight ?? 0, newHeight)
        } else {
            pendingHeight = nil
            height = newHeight
        }
    }

    /// 一笔写完（或被取消）时调用：补上写的时候推迟的加长。
    /// 等 PencilKit 把刚写的这一笔放进笔迹再改画布大小，否则这一笔会在抬笔后消失
    func strokeEnded() {
        guard pendingHeight != nil else { return }
        DispatchQueue.main.async { [weak self] in
            let apply = { [weak self] in
                guard let self, !self.strokeInProgress, let pending = self.pendingHeight else { return }
                self.pendingHeight = nil
                if pending > self.height { self.height = pending }
            }
            if let canvas = self?.canvas { canvas.whenIdle(apply) } else { apply() }
        }
    }

    /// 笔迹变化后稍等片刻再写盘，连续书写时不会频繁保存
    func scheduleSave() {
        unsaved = true
        pendingSave?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.saveNow() }
        pendingSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    func saveNow() {
        pendingSave?.cancel()
        pendingSave = nil
        unsaved = false
        guard let questionID, DrawingStore.epoch(questionID) == epoch else { return }
        let toSave = storedDrawing ?? drawing
        DrawingStore.saveInBackground(for: questionID) { toSave.strokes.isEmpty ? nil : toSave.dataRepresentation() }
    }

    /// 改过还没存的才存
    func saveIfChanged() {
        if unsaved { saveNow() }
    }

    /// 笔记这一块中间插进了内容：y 以下的笔迹往下挪 dy，屏幕上和存下的一起改
    func shiftStrokes(below y: CGFloat, by dy: CGFloat) {
        let shifted = drawing.shifted(below: y, by: dy)
        guard shifted != drawing else { return }
        drawing = shifted
        if let canvas {
            // 恢复的笔迹还没放上画布：换成挪过的；已经在画布上：直接换（和模型一致，不算用户改的）
            if canvas.pendingDrawing != nil {
                canvas.pendingDrawing = shifted
            } else {
                canvas.whenIdle { [weak canvas, weak self] in
                    guard let canvas, let self else { return }
                    canvas.paperDrawing = self.drawing
                }
            }
        }
        saveNow()
    }

    /// 只换显示的位置，不算用户改的，存盘的还是原来的笔迹
    func display(_ shown: PKDrawing) {
        guard shown != drawing else { return }
        if storedDrawing == nil { storedDrawing = drawing }
        drawing = shown
        if let canvas {
            if canvas.pendingDrawing != nil {
                // 还没放上画布：换掉等着放的，并且让画布再排一次版，否则可能一直放不上去
                canvas.pendingDrawing = shown
                canvas.setNeedsLayout()
            } else {
                canvas.replaceDrawing(shown)
            }
        }
    }

    /// 擦掉全部笔迹。马上擦，不等“抬笔”：按钮在画布外面，这时不会正在写；
    /// 等抬笔的话，万一画布以为还有手指按着，就要等下一笔写完才擦掉。
    /// 手写区保持现在的长度：缩回最短的话，PencilKit 换笔迹的同时画布在变小，
    /// 真机上它重画到一半就停下（擦掉的字留在屏幕上，下一笔落下才消失）；接着往下写又马上自动加长回去
    func clear() {
        pendingHeight = nil
        drawing = PKDrawing()
        storedDrawing = nil
        if !isEmpty { isEmpty = true }
        // 挂着这份笔迹的画布都擦掉（SwiftUI 重建视图时旧画布可能还在屏幕上）
        canvas?.eraseAll()
        for other in attachedCanvases.allObjects where other !== canvas && other.inkOwner === self {
            other.eraseAll()
        }
        canvasGeneration += 1
        saveNow()
    }

    /// exportJPEG() 导出的图片左边印的行号范围（从第一行有笔迹的到最后一行）；没有笔迹时是 nil。
    /// 端侧模型标错的行只认这个范围里的（行号是它从图上读的，读错成别的数就不标）
    func exportRows(highlight: CGRect? = nil) -> ClosedRange<Int>? {
        guard !drawing.strokes.isEmpty else { return nil }
        var content = drawing.bounds
        if let highlight { content = content.union(highlight) }
        let firstRow = RuledPaper.row(at: content.minY)
        return firstRow...max(firstRow, RuledPaper.row(at: content.maxY))
    }

    /// 导出发给 AI 的手写图片：左边印上行号、画上横线，AI 才能说出错在哪一行。
    /// highlight：圈选提问时圈住的地方，用蓝框标出
    func exportJPEG(highlight: CGRect? = nil) -> Data? {
        guard !drawing.strokes.isEmpty else { return nil }
        let spacing = RuledPaper.lineSpacing
        var content = drawing.bounds
        if let highlight { content = content.union(highlight) }
        let firstRow = RuledPaper.row(at: content.minY)
        let lastRow = max(firstRow, RuledPaper.row(at: content.maxY))
        let top = RuledPaper.top(ofRow: firstRow)
        let left = max(0, content.minX - 24)
        let area = CGRect(x: left, y: top, width: content.maxX + 24 - left,
                          height: CGFloat(lastRow - firstRow + 1) * spacing)
        let gutter: CGFloat = 40
        let size = CGSize(width: area.width + gutter, height: area.height)
        // 宽不超过 1280 像素就够看清手写；写得多（图很高）时高度放宽到 2400，不然整张缩小后每行的字太小。
        // 识别时高的图会切成几段同时转写（ImageUtil.horizontalStrips），每段都不大。
        // 直接按最后的大小画：以前先按 2 倍画出整张大图（写得长时几千万像素）、压成 JPEG，再解开缩小、再压一次
        let scale = 2 * min(1, 1280 / (size.width * 2), 2400 / (size.height * 2))
        var ink: UIImage!
        // 固定浅色外观，避免深色模式下导出白色笔迹
        UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
            ink = drawing.image(from: area, scale: scale)
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            let attributes: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedDigitSystemFont(ofSize: 15, weight: .semibold),
                .foregroundColor: UIColor.gray
            ]
            let small: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold),
                .foregroundColor: UIColor.gray
            ]
            for row in firstRow...lastRow {
                let bottom = RuledPaper.top(ofRow: row) + spacing - top
                UIColor(red: 0.62, green: 0.72, blue: 0.86, alpha: 0.6).setFill()
                // fill(_:) 默认是 copy 混合，半透明颜色会变成很深的线；要 normal 才是浅色横线
                context.fill(CGRect(x: gutter, y: bottom - 0.5, width: area.width, height: 1), blendMode: .normal)
                // 分栏写的行：这一行上隔得远的几块各有自己的记号（3a、3b…），第一块的印在左边行号的位置，
                // 后面的印在那一块前面的空白里。模型按记号指出是哪一块，批注就只标那一块
                let parts = inkColumns(inRow: row)
                let split = parts.count > 1 && parts.first?.column == 0
                let label = (split ? "\(row)a" : "\(row)") as NSString
                let attrs = split ? small : attributes
                let labelSize = label.size(withAttributes: attrs)
                label.draw(at: CGPoint(x: gutter - (split ? 5 : 8) - labelSize.width, y: bottom - spacing / 2 - labelSize.height / 2),
                           withAttributes: attrs)
                // 右边一栏里单独占一行的：左边照常印行号，它前面再印自己的记号
                for part in parts where part.column > 0 {
                    let tag = "\(row)\(Self.partLetter(part.column))" as NSString
                    let tagSize = tag.size(withAttributes: small)
                    tag.draw(at: CGPoint(x: part.range.lowerBound - left + gutter - 8 - tagSize.width,
                                         y: bottom - spacing / 2 - tagSize.height / 2), withAttributes: small)
                }
            }
            UIColor.gray.withAlphaComponent(0.4).setFill()
            context.fill(CGRect(x: gutter - 2, y: 0, width: 1, height: size.height), blendMode: .normal)
            ink.draw(in: CGRect(x: gutter, y: 0, width: area.width, height: area.height))
            if let highlight {
                let box = UIBezierPath(roundedRect: highlight.offsetBy(dx: gutter - left, dy: -top), cornerRadius: 8)
                box.lineWidth = 3
                UIColor.systemBlue.setStroke()
                box.stroke()
            }
        }
        guard let cg = image.cgImage else { return nil }
        return ImageUtil.jpeg(cg)
    }
}

/// 笔记上的涂鸦层盖在文字上面：画布本身不接收触摸，书写手势挂到下面的文字视图上。
/// 这样手指照样能选字、翻页、点按钮，只有笔的触摸被认成书写
final class InkHost {
    weak var view: UIView?
}

/// 手写区的画布外面包一层。
///
/// 做题的手写区、笔记的手写块写到底会自己加长（每次 240 点）。画布要是跟着手写区一起变高，每加长一次
/// PencilKit 就要按新的大小把整块重画一遍：刚写的字先不见、过一下才回来（模拟器里录到大约 0.2 秒），
/// 写三四行就来一次，正好夹在两笔中间，页面加长带着动画时画好的字还会被拉长。所以画布比看得见的手写区高出一截，
/// 多出来的被这一层裁掉：手写区加长时只是多露出一截，画布不动；余量快用完了，等笔停下来再把画布加高一大截。
/// 用不着加长的手写区，画布一直不变大小
final class PadContainerView: UIView {
    let canvas = PadCanvasView()
    /// 写到底会自己加长的手写区：画布留出余量。笔记文字上的涂鸦层不加长，画布就和这一层一样大
    var keepsHeadroom = false {
        didSet {
            guard keepsHeadroom != oldValue else { return }
            clipsToBounds = keepsHeadroom
            setNeedsLayout()
        }
    }
    /// 画布变高以后逼 PencilKit 重画一遍：笔记的手写块是缩放过的，变高以后它有时不重画已有的笔迹
    var redrawsAfterResize = false
    private var growQueued = false
    /// 已经加高到留足余量过。还没加长过的手写区只留一点余量（一页上有好几块手写区，每块都留一大截太占显存），
    /// 也不去动它：只写几行、用不着加长的手写区，画布从头到尾不变大小
    private var toppedUp = false

    /// 加长过的手写区，画布加高到比看得见的高出这么多
    static let headroom: CGFloat = 960
    /// 加长过的手写区，余量少于这么多就该加高了。手写区一次加长 240 点：留够连着加长两次，中间总有停笔的时候
    static let minHeadroom: CGFloat = 480
    /// 还没加长过的手写区留的余量：够加长一次
    static let idleHeadroom: CGFloat = 240
    /// 画布最高到这么高还留大余量，再高就只留一点：PencilKit 按整块画布要贴图，太大了会要不出来（PDF 笔记也是按这个高度限制放大倍数的，见 PDFNoteView 里的 maxZoom）
    static let tallCanvas: CGFloat = 3600

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        addSubview(canvas)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }
        guard keepsHeadroom else {
            if canvas.frame != bounds { canvas.frame = bounds }
            return
        }
        let size = canvas.frame.size
        if canvas.frame.origin != .zero || size.width != bounds.width {
            // 第一次排版、宽度变了（转屏、收起左栏）
            resizeCanvas(topUp: false)
        } else if size.height < bounds.height {
            // 余量用完了：马上
            resizeCanvas(topUp: true)
        } else if size.height - bounds.height < (toppedUp ? Self.minHeadroom : Self.idleHeadroom), !growQueued {
            // 余量不多了：等笔停下来再加高，不夹在两笔中间
            growQueued = true
            canvas.whenSettled { [weak self] in
                guard let self else { return }
                self.growQueued = false
                let room = self.canvas.frame.height - self.bounds.height
                if room < (self.toppedUp ? Self.minHeadroom : Self.idleHeadroom) { self.resizeCanvas(topUp: true) }
            }
        }
    }

    private func resizeCanvas(topUp: Bool) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let first = canvas.frame.width < 1
        if topUp { toppedUp = true }
        // 已经很高的手写区只留一点余量
        let room = toppedUp && bounds.height + Self.headroom <= Self.tallCanvas ? Self.headroom : Self.idleHeadroom
        let wanted = (bounds.height + room).rounded(.up)
        // 只加高，不缩回去
        let target = CGRect(x: 0, y: 0, width: bounds.width, height: max(wanted, canvas.frame.height))
        guard canvas.frame != target else { return }
        let taller = !first && target.height != canvas.frame.height
        // 外面的排版正带着动画变（页面在加长）时也一下子变过去：带着动画变，画好的字会被拉长、挪位置
        UIView.performWithoutAnimation { canvas.frame = target }
        guard taller else { return }
        // 这时笔马上落下的话，等笔停下来逼它重画一遍（见 PadCanvasView.redrawIfResizedJustNow）
        canvas.sizeChanged()
        if redrawsAfterResize {
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.redrawDelay) { [weak canvas] in
                canvas?.whenSettled { [weak canvas] in canvas?.refreshRendering() }
            }
        }
    }

    /// 画布变高以后过这么久逼它重画（等这一次排版停下来）
    private static let redrawDelay: CFTimeInterval = 0.3
}

/// 笔记本里的一块手写区：横线纸背景；画布不自己滚动，手指拖动滚的是整本笔记
struct NotebookCanvas: UIViewRepresentable {
    @ObservedObject var model: HandwritingModel
    @ObservedObject var tools: InkTools
    /// 笔记上的涂鸦层：书写手势挂到这个视图（下面的文字）上
    var host: InkHost?
    /// 画布比文字四周各大出多少：从文字里写出去的笔画照样画得出来
    var overflow: CGFloat = 0
    /// 画布变高以后逼 PencilKit 重画一遍（笔记的手写块，见 PadContainerView）
    var redrawsAfterResize = false

    func makeUIView(context: Context) -> PadContainerView {
        let container = PadContainerView()
        let canvas = container.canvas
        canvas.backgroundColor = .clear
        canvas.isOpaque = false
        canvas.overrideUserInterfaceStyle = .light
        canvas.isScrollEnabled = false
        // 画布本身是个滚动视图，滚到导航栏后面时系统可以给它留出导航栏那么高的边，里面的笔迹会跟着挪。
        // 模拟器里没见到它留边（内容大小是 0），真机上没法确认；画布不自己滚动，本来就不该留，明确关掉
        canvas.contentInsetAdjustmentBehavior = .never
        canvas.minimumZoomScale = 1
        canvas.maximumZoomScale = 1
        canvas.overflow = overflow
        // 做题的手写区写到底会自己加长
        canvas.growsDown = host == nil
        container.keepsHeadroom = host == nil
        container.redrawsAfterResize = redrawsAfterResize
        // 涂鸦层不挡触摸：这一层也不能挡
        container.isUserInteractionEnabled = host == nil
        canvas.delegate = context.coordinator
        // Apple Pencil 双击 / 捏合切换橡皮擦
        let pencil = UIPencilInteraction()
        pencil.delegate = context.coordinator
        canvas.addInteraction(pencil)
        // 跟着书写手势看橡皮擦经过哪里，好擦掉批改标注
        canvas.drawingGestureRecognizer.addTarget(context.coordinator, action: #selector(Coordinator.drawingGesture(_:)))
        model.attach(canvas)
        // 文字视图可能还没建好，下一轮再挂一次
        attachToHost(canvas)
        DispatchQueue.main.async { attachToHost(canvas) }
        return container
    }

    func updateUIView(_ uiView: PadContainerView, context: Context) {
        let canvas = uiView.canvas
        uiView.redrawsAfterResize = redrawsAfterResize
        attachToHost(canvas)
        // 工具在任何一块手写区换了，所有手写区跟着换
        if model.canvas !== canvas { model.attach(canvas) } else { model.applyTools() }
    }

    /// 涂鸦层：书写手势挂到文字视图上，画布不挡触摸（套索选中的笔迹在窗口上的浮层里拖，见 InkLasso.swift）
    private func attachToHost(_ canvas: PadCanvasView) {
        guard let host else { return }
        canvas.isUserInteractionEnabled = false
        if let target = host.view, canvas.drawingGestureRecognizer.view !== target {
            target.addGestureRecognizer(canvas.drawingGestureRecognizer)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    /// 白板的画布在这个基础上再看滚动、缩放和框选（BoardCanvas.Coordinator）
    class Coordinator: NSObject, PKCanvasViewDelegate, UIPencilInteractionDelegate {
        let model: HandwritingModel
        /// 用户正在用笔（或手指）写，下一次笔迹变化是用户写的
        private var penDown = false
        /// 正在用代码换画布上的笔迹（replace），这时的变化不是用户写的
        private var applying = false
        init(model: HandwritingModel) { self.model = model }

        /// 写字时锁住的页面：手掌碰到屏幕把页面滚动了，笔下的纸跟着动，会画出一条笔直的长线
        private weak var lockedScroll: UIScrollView?
        /// 这一笔已经告诉过别处“开始写了”
        private var announcedStroke = false

        private func lockScrolling(_ gesture: UIGestureRecognizer) {
            guard lockedScroll == nil else { return }
            var view = gesture.view?.superview
            while let v = view, !(v is UIScrollView && v.bounds.height > 0 && !(v is PKCanvasView)) { view = v.superview }
            guard let scroll = view as? UIScrollView, scroll.isScrollEnabled else { return }
            // 关掉再打开会取消正在进行的拖动
            scroll.isScrollEnabled = false
            lockedScroll = scroll
        }

        private func unlockScrolling() {
            lockedScroll?.isScrollEnabled = true
            lockedScroll = nil
        }

        @objc func drawingGesture(_ gesture: UIGestureRecognizer) {
            switch gesture.state {
            case .began, .changed: lockScrolling(gesture)
            case .ended, .cancelled, .failed: unlockScrolling()
            default: break
            }
            // 开始写：工具栏自动缩小。笔记上的涂鸦层把书写手势挂在文字视图上，
            // 不一定会走 canvasViewDidBeginUsingTool，手势也可能只收到“结束”，所以这里也发。
            // 一笔只发一次：以前笔每动一下都发，页面上每道题、工具栏都要跟着处理一遍，全压在写字的这条线程上
            switch gesture.state {
            case .began, .changed, .ended:
                if !announcedStroke { model.tools.writingBegan.send() }
                announcedStroke = gesture.state != .ended
            default:
                announcedStroke = false
            }
            // 写字时推迟的加长，这一笔写完再补上
            if [.ended, .cancelled, .failed].contains(gesture.state) { model.strokeEnded() }
            // 橡皮擦：垫着的截图拿掉；擦完等笔停下来把画布重画一遍，不留擦掉的字的影子
            if let pad = model.canvas, pad.tool is PKEraserTool {
                switch gesture.state {
                case .began, .changed: pad.erasing()
                case .ended, .cancelled, .failed: pad.erasing(); pad.erasingEnded()
                default: break
                }
            }
            // 橡皮擦经过的地方，别的画布上的笔迹也擦掉
            if model.canvas?.tool is PKEraserTool || model.tools.eraserRelay.isErasing {
                model.tools.eraserRelay.track(gesture, from: model, tools: model.tools)
            }
            // 很快的一笔可能只收到“结束”，也要算
            guard model.tools.tool == .eraser, [.began, .changed, .ended].contains(gesture.state),
                  let view = gesture.view else { return }
            model.onEraserTouch?(gesture.location(in: view))
        }

        func canvasViewDidBeginUsingTool(_ canvasView: PKCanvasView) {
            penDown = true
            model.tools.writingBegan.send()
        }

        func canvasViewDidEndUsingTool(_ canvasView: PKCanvasView) {
            model.strokeEnded()
        }

        /// 圈选提问圈的那几笔（按写下的时间和点数认）。用代码把它从纸上拿掉以后，PencilKit 心里还记着它：
        /// 下一笔写完时会连它一起放回来，蓝圈就一直留在纸上。认出来就再拿掉
        private var discardedCircles: [CircleKey] = []

        private struct CircleKey: Hashable {
            let created: Date
            let points: Int
            init(_ stroke: PKStroke) {
                created = stroke.path.creationDate
                points = stroke.path.count
            }
        }

        private func discard(_ stroke: PKStroke) {
            discardedCircles.append(CircleKey(stroke))
            if discardedCircles.count > 20 { discardedCircles.removeFirst() }
        }

        /// 去掉被 PencilKit 放回来的圈；没有就原样返回
        private func withoutCircles(_ drawing: PKDrawing) -> PKDrawing {
            // 改过 strokes 的 PKDrawing 和原来的不再相等，没有要去掉的就一定原样返回
            guard !discardedCircles.isEmpty,
                  drawing.strokes.contains(where: { discardedCircles.contains(CircleKey($0)) }) else { return drawing }
            var cleaned = drawing
            cleaned.strokes.removeAll { discardedCircles.contains(CircleKey($0)) }
            return cleaned
        }

        func canvasViewDidFinishRendering(_ canvasView: PKCanvasView) {
            (canvasView as? PadCanvasView)?.renderingFinished()
        }

        func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
            guard let pad = canvasView as? PadCanvasView else { return }
            // 我们自己用代码换笔迹（整理后的笔画、撤销 / 重做）：model 已经在 replace 里更新了，不当成用户写的
            guard !applying else { return }
            // 抬了笔的那一笔 PencilKit 已经放进笔迹了：这之后用代码换笔迹不会再把它弄丢
            if !pad.isRefreshing { pad.drawingReported() }
            // 恢复的笔迹还没放进去，用户就开始写了：把恢复的笔迹和新写的合在一起
            if let pending = pad.pendingDrawing, penDown {
                pad.pendingDrawing = nil
                var merged = pending
                merged.strokes.append(contentsOf: pad.paperDrawing.strokes)
                DispatchQueue.main.async {
                    pad.whenIdle { if pad.paperDrawing != merged { pad.paperDrawing = merged } }
                }
                let byPen = penDown
                penDown = false
                if byPen, model.tools.tool == .lasso, let stroke = pad.paperDrawing.strokes.last {
                    // 套索圈的这一笔不留：选出圈里的笔迹（画布到时候换成去掉选中那几笔的）
                    discard(stroke)
                    lassoed(stroke, on: pad)
                } else if byPen, model.tools.tool == .ask, let stroke = pad.paperDrawing.strokes.last {
                    // 圈的这一笔不留：只放回恢复的笔迹
                    discard(stroke)
                    DispatchQueue.main.async { pad.whenIdle { pad.paperDrawing = pending } }
                    model.circled(stroke: stroke)
                } else {
                    model.drawingChanged(merged)
                }
                return
            }
            // 恢复、重新放入笔迹时的变化不算；把圈选的一笔撤掉时也会进来，笔迹没变就不算
            guard pad.pendingDrawing == nil, !pad.isRefreshing else { return }
            let onCanvas = pad.paperDrawing
            // 套索：刚圈完一笔（墨水是透明的）—— 这一笔不留，选出圈里的笔迹
            if model.tools.tool == .lasso, let stroke = onCanvas.strokes.last, stroke.ink.color.cgColor.alpha == 0,
               !discardedCircles.contains(CircleKey(stroke)) {
                penDown = false
                discard(stroke)
                lassoed(stroke, on: pad)
                return
            }
            // 套索选着笔迹：画布上显示的不是完整的笔迹，这时的变化都不算；拿掉的圈被 PencilKit 放回来了就再拿掉
            if pad.lasso != nil {
                penDown = false
                let cleaned = withoutCircles(onCanvas)
                if cleaned != onCanvas {
                    DispatchQueue.main.async {
                        pad.whenIdle { if pad.lasso != nil, pad.paperDrawing == onCanvas { pad.setForLasso(cleaned) } }
                    }
                }
                return
            }
            // 已经拿掉的圈被 PencilKit 放回来了：不算，纸上也再拿掉
            let current = withoutCircles(onCanvas)
            /// 纸上换成去掉圈的笔迹（和交给 model 的是同一份，换完不会再算一次变化）
            func dropReturnedCircle() {
                guard current != onCanvas else { return }
                DispatchQueue.main.async { [weak self] in
                    pad.whenIdle { [weak self] in
                        guard let self else { return }
                        let shown = pad.paperDrawing
                        if shown == onCanvas {
                            pad.paperDrawing = current
                        } else {
                            let cleaned = self.withoutCircles(shown)
                            if cleaned != shown { pad.paperDrawing = cleaned }
                        }
                    }
                }
            }
            guard current != model.drawing else { dropReturnedCircle(); return }
            let byPen = penDown
            penDown = false
            // 刚写下一笔：这时撤销记录最上面是 PencilKit 的“加了一笔”，记下它叫什么，撤销时好认出空的一步
            if byPen, current.strokes.count > model.drawing.strokes.count,
               let name = pad.undoManager?.undoActionName, !name.isEmpty {
                model.tools.pencilKitStrokeUndoName = name
            }
            // 圈选提问：用户刚画的这一笔只用来圈出地方，不留在纸上
            if byPen, model.tools.tool == .ask, current.strokes.count == model.drawing.strokes.count + 1,
               let stroke = current.strokes.last {
                let saved = model.drawing
                discard(stroke)
                DispatchQueue.main.async { pad.whenIdle { pad.paperDrawing = saved } }
                model.circled(stroke: stroke)
                return
            }
            // 飞线（Apple Pencil 落笔、抬笔的那一下偶尔报来一个离得很远的点）：这一笔里真有飞线才记下来，
            // 等笔停下来把飞出去的点拿掉（见 tidy）。平时写的字写成什么样就是什么样，写完以后不用代码动画布上的笔迹
            let oldCount = model.drawing.strokes.count
            if byPen, current.strokes.count > oldCount {
                let inking = model.tools.tool == .pen || model.tools.tool == .marker
                let despike = inking && pad.strokeHadPencil
                for stroke in current.strokes[oldCount...] {
                    let spiky = despike && Self.withoutSpikes(stroke, scale: pad.zoomScale) != nil
                    // 已经有带飞线的一笔等着整理（包括上一次因为套索选着笔迹没整理成的）：它后面接着写的也记上，
                    // 整理时撤销记录才对得上（见 tidy 里的 isTail），也借这一笔再排一次整理
                    guard spiky || tidyQueued || !untidy.isEmpty else { continue }
                    untidy.append(TidyItem(key: CircleKey(stroke), despike: despike))
                    scheduleTidy(pad)
                }
                if untidy.count > 400 { untidy.removeFirst(untidy.count - 400) }
            }
            model.drawingChanged(current)
            dropReturnedCircle()
        }

        // MARK: 停笔以后拿掉飞线
        //
        // 只有带飞线的一笔才会走到这里（很少见）。拿掉飞线要把整份笔迹交给 PencilKit 换一次，正好撞上很快接着写的下一笔：
        // 下一笔还没放进笔迹就被换掉（写出来、一抬笔就消失），或者落笔时 PencilKit 正在换、整笔画不出来 ——
        // 所以连着写的时候一笔也不动，笔停下来再换

        /// 带飞线的一笔，和它后面接着写的几笔：要不要去飞线（看写的时候用的工具）
        private struct TidyItem {
            let key: CircleKey
            let despike: Bool
        }

        private var untidy: [TidyItem] = []
        private var tidyQueued = false

        private func scheduleTidy(_ pad: PadCanvasView) {
            guard !tidyQueued else { return }
            tidyQueued = true
            pad.whenSettled { [weak self, weak pad] in
                guard let self else { return }
                self.tidyQueued = false
                guard let pad else { self.untidy = []; return }
                self.tidy(pad)
            }
        }

        /// 笔停下来了：带飞线的那一笔拿掉飞出去的点，换上去。
        /// 撤销照样一笔一笔地撤：PencilKit 记的“加了原来那一笔”拿掉，换成自己记的，每一步撤掉一笔
        private func tidy(_ pad: PadCanvasView) {
            // 套索选着笔迹：画布上不是完整的笔迹，这时不整理（放下以后下一次再说）
            guard pad.lasso == nil else { return }
            let items = untidy
            untidy = []
            let shown = pad.paperDrawing
            guard !items.isEmpty, !shown.strokes.isEmpty else { return }
            var wanted: [CircleKey: TidyItem] = [:]
            for item in items { wanted[item.key] = item }
            // 纸上还在的这几笔（擦掉了的不管）
            // 笔画只取一次（每取一次 PKDrawing.strokes 都复制整份笔迹）
            let shownStrokes = shown.strokes
            let found = shownStrokes.indices.filter { wanted[CircleKey(shownStrokes[$0])] != nil }
            guard let first = found.first else { return }
            // 这几笔连成纸上最后一段（后面没有别的笔画）：撤销记录最上面就是 PencilKit 记的这几笔，能换成自己记的一笔一步。
            // 不是的话（中间框选挪过）飞线照样拿掉，撤销记录不动
            let isTail = found.count == shown.strokes.count - first
            var strokes = shown.strokes
            var originals: [PKStroke] = []
            var changed = false
            for i in found {
                guard let item = wanted[CircleKey(strokes[i])] else { continue }
                var stroke = strokes[i]
                if item.despike, let cleaned = Self.withoutSpikes(stroke, scale: pad.zoomScale) {
                    originals.append(stroke)
                    stroke = cleaned
                    changed = true
                }
                strokes[i] = stroke
            }
            guard changed else { return }
            var target = shown
            target.strokes = strokes
            // 带飞线的原样那一笔，PencilKit 以后要是又放回来（和圈出来问的圈一样），认出来再拿掉；
            // 过一会儿逼画布整个重画一遍（见 repaintSoon）
            originals.forEach(discard)
            if !originals.isEmpty { repaintSoon(pad) }
            // 换之前垫一张截图（先藏着）：PencilKit 重画好之前又落笔写下一笔时露出来，刚写的字也不会消失。
            // 变了的那几笔在截图上换成新的样子，露出来时和画布上的对得上，不会糊
            pad.coverWhileRedrawing(visible: pad.showsCoverWhileReplacing, changed: Self.changedBounds(shown, target), becoming: target)
            guard isTail, let manager = pad.undoManager else {
                // 只拿掉了飞线：别的笔画原样留着，撤销记录不动
                applying = true
                pad.paperDrawing = target
                applying = false
                model.drawingChanged(target)
                return
            }
            applying = true
            pad.paperDrawing = target
            // 再把 PencilKit 记下的“加了原来那一笔”拿掉：原来的那几笔已经不在纸上，撤销它们什么也不会改，只是从撤销记录里拿掉。
            // 撤了以后纸上变了（那一步不是这几笔的），马上重做回去、不再往下拿
            var dropped = 0
            while dropped < found.count, manager.canUndo,
                  let name = manager.undoActionName.nilIfEmpty, name == model.tools.pencilKitStrokeUndoName {
                let before = pad.drawing
                manager.undo()
                if pad.drawing != before {
                    manager.redo()
                    break
                }
                dropped += 1
            }
            applying = false
            model.drawingChanged(target)
            // 自己记撤销：从写这几笔之前开始，每一步多一笔
            let kept = Array(shown.strokes[..<first])
            let tail = Array(strokes[first...])
            let states = (0...tail.count).map { PKDrawing(strokes: kept + tail.prefix($0)) }
            registerSteps(on: manager, pad, states)
        }

        /// 记下一串撤销：撤一次回到上一个样子（少一笔），重做再放回来。每一步单独成组，撤销一次只撤一笔。
        /// 撤销管理器整个窗口共用：这一轮已经有别的改动开着组，就只能并在那一组里
        private func registerSteps(on manager: UndoManager, _ pad: PadCanvasView, _ states: [PKDrawing]) {
            guard states.count > 1 else { return }
            let separate = manager.groupingLevel == 0
            let byEvent = manager.groupsByEvent
            if separate { manager.groupsByEvent = false }
            for k in 1..<states.count {
                if separate { manager.beginUndoGrouping() }
                let previous = states[k - 1], drawing = states[k]
                // 不要拉着画布不放（关掉的页面、白板的画布一直留在内存里）
                manager.registerUndo(withTarget: self) { [weak pad] coordinator in
                    guard let pad else { return }
                    coordinator.replace(pad, with: previous, undoTo: drawing)
                }
                if separate { manager.endUndoGrouping() }
            }
            if separate { manager.groupsByEvent = byEvent }
        }

        /// 用代码换掉画布上的笔迹，PencilKit 不会记撤销，自己记：撤销回到写这一笔之前，重做再放回来
        // MARK: 套索（见 InkLasso.swift）

        /// 抬笔时就选好了的套索：落笔的时间。PencilKit 之后报告这一笔时认出来，只把它从画布上拿掉、不再选一次
        private var liftedLassos: [Date] = []

        /// 套索抬笔：用这一笔走过的点（纸的坐标）马上选，选框跟着就出来。
        /// 画布上拿掉选中的笔迹还是等 PencilKit 把圈的这一笔放进笔迹以后（见 InkSelection.install）
        func lassoLifted(_ trail: [CGPoint], startedAt: Date, on pad: PadCanvasView) {
            // 恢复的笔迹还没放进画布：照旧等 PencilKit 报告再选
            guard model.tools.tool == .lasso, pad.pendingDrawing == nil, !trail.isEmpty else { return }
            liftedLassos.append(startedAt)
            if liftedLassos.count > 8 { liftedLassos.removeFirst() }
            finishLasso(lassoShape(trail), on: pad, atLift: true)
        }

        /// 这一笔抬笔时已经选过了（按落笔时间认）
        private func takeLiftedLasso(_ stroke: PKStroke) -> Bool {
            let created = stroke.path.creationDate
            let gaps = liftedLassos.map { abs($0.timeIntervalSince(created)) }
            guard let gap = gaps.min(), gap < 0.5, let i = gaps.firstIndex(of: gap) else { return false }
            liftedLassos.remove(at: i)
            return true
        }

        /// 矩形框选：落笔和抬笔两个点拉出来的框
        private func lassoShape(_ points: [CGPoint]) -> [CGPoint] {
            guard model.tools.lassoShape == .rect, let a = points.first, let b = points.last else { return points }
            return [a, CGPoint(x: b.x, y: a.y), b, CGPoint(x: a.x, y: b.y)]
        }

        /// 套索圈完一笔（PencilKit 报告了）：抬笔时已经选好的，只把这一笔从画布上拿掉；没有的，等 PencilKit 忙完再选
        private func lassoed(_ stroke: PKStroke, on pad: PadCanvasView) {
            let polygon = lassoShape(stroke.path.interpolatedPoints(by: .distance(4)).map { $0.location.applying(stroke.transform) })
            DispatchQueue.main.async { [weak self, weak pad] in
                pad?.whenIdle { [weak self, weak pad] in
                    guard let self, let pad else { return }
                    if self.takeLiftedLasso(stroke) {
                        if let selection = pad.lasso { selection.settleCanvas() } else { pad.setForLasso(self.model.drawing) }
                        return
                    }
                    self.finishLasso(polygon, on: pad)
                }
            }
        }

        private func finishLasso(_ polygon: [CGPoint], on pad: PadCanvasView, atLift: Bool = false) {
            let xs = polygon.map(\.x), ys = polygon.map(\.y)
            let isTap = (xs.max() ?? 0) - (xs.min() ?? 0) < 12 && (ys.max() ?? 0) - (ys.min() ?? 0) < 12
            let hadSelection = pad.lasso != nil
            // 原来选着的先放下（画布下面马上换）。抬笔就选时画布要等一会儿才能换：放回去也等那时，图先留着
            if atLift { pad.lasso?.drop(restore: true, holdGhost: true) } else { pad.lasso?.drop(restore: false) }
            InkPasteBubble.hide()
            let chosen = isTap || model.tools.tool != .lasso ? [] : InkSelection.indices(in: model.drawing, inside: polygon)
            guard let selection = InkSelection(pad: pad, model: model, coordinator: self, indices: chosen) else {
                // 没圈到东西：只把圈的这一笔拿掉（抬笔就选时它还没放进笔迹，PencilKit 报告它时再拿，见 lassoed）
                if !atLift { pad.setForLasso(model.drawing) }
                // 点了一下空白处：剪贴板里有笔迹就问要不要粘贴（点一下是为了放下选框的不问）
                if isTap, !hadSelection, model.tools.tool == .lasso, !InkClipboard.strokes.isEmpty,
                   CACurrentMediaTime() - InkSelection.lastDropAt > 0.6, let spot = polygon.first {
                    InkPasteBubble.show(at: spot, on: pad) { [weak self, weak pad] in
                        guard let self, let pad else { return }
                        self.lassoPaste(at: spot, on: pad)
                    }
                }
                return
            }
            selection.install(waitForCanvas: atLift)
        }

        /// 剪贴板里的笔迹贴到这一点（纸的坐标），贴上来的直接选中，接着就能挪
        private func lassoPaste(at spot: CGPoint, on pad: PadCanvasView) {
            let source = InkClipboard.strokes
            guard !source.isEmpty, pad.window != nil, model.tools.tool == .lasso else { return }
            pad.whenIdle { [weak self, weak pad] in
                guard let self, let pad else { return }
                pad.lasso?.drop(ghost: false)
                let box = InkSelection.union(source)
                var move = CGSize(width: spot.x - box.midX, height: spot.y - box.midY)
                let shift = InkSelection.shift(box.offsetBy(dx: move.width, dy: move.height), into: pad.paperArea)
                move.width += shift.width
                move.height += shift.height
                let pasted = PKDrawing(strokes: source).transformed(using: CGAffineTransform(translationX: move.width, y: move.height)).strokes
                let old = self.model.drawing
                var new = old
                new.strokes.append(contentsOf: pasted)
                self.lassoChanged(pad, from: old, to: new, changed: InkSelection.union(pasted))
                InkSelection(pad: pad, model: self.model, coordinator: self,
                             indices: Array(old.strokes.count..<new.strokes.count))?.install()
            }
        }

        /// 套索改了笔迹（挪、缩放、改颜色、复制、删除、粘贴）：记到 model 里，记撤销。
        /// 画布上的笔迹由套索自己管（选着的那几笔在浮层里），这里不动
        /// changed：改了的笔画现在占的地方（加长手写区、白板时只看这一块，不用把整份笔迹重新量一遍）
        func lassoChanged(_ pad: PadCanvasView, from old: PKDrawing, to new: PKDrawing, changed: CGRect) {
            model.drawingChanged(new, changed: changed)
            pad.undoManager?.registerUndo(withTarget: self) { [weak pad] coordinator in
                guard let pad else { return }
                coordinator.replace(pad, with: old, undoTo: new)
            }
        }

        private func replace(_ canvasView: PadCanvasView, with drawing: PKDrawing, undoTo previous: PKDrawing) {
            let undoManager = canvasView.undoManager
            // 换之前垫一张截图（先藏着）：PencilKit 重画好之前又落笔写下一笔时露出来，刚写的字也不会消失。
            // 变了的那几笔在截图上换成新的样子，露出来时和画布上的对得上，不会糊
            canvasView.coverWhileRedrawing(visible: canvasView.showsCoverWhileReplacing, changed: Self.changedBounds(canvasView.paperDrawing, drawing),
                                           becoming: drawing)
            applying = true
            canvasView.paperDrawing = drawing
            applying = false
            model.drawingChanged(drawing)
            // 撤销记录在整个窗口共用的撤销管理器里：不要拉着画布不放（关掉的页面、白板的画布一直留在内存里）
            undoManager?.registerUndo(withTarget: self) { [weak canvasView] coordinator in
                guard let canvasView else { return }
                coordinator.replace(canvasView, with: previous, undoTo: drawing)
            }
        }

        /// 拿掉飞线以后，过一会儿逼 PencilKit 把整块画布重画一遍。
        /// 带飞线的一笔占的地方很大（从落笔处一直拉到远处），换掉它时要重画一大片；这一笔要是正好又把手写区撑长了，
        /// 画布同时在变大，PencilKit 重画到一半就停下，整块手写区的字都不见（笔迹还在，只是没画出来）。
        /// 等排版停下来再放回一次，垫着截图，不会闪
        private func repaintSoon(_ canvasView: PadCanvasView) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak canvasView] in canvasView?.refreshRendering() }
        }

        /// 一笔里飞出去的点拿掉（见 InkShape.withoutSpikes）；没有飞线返回 nil。
        /// scale：画布的缩放，远近、快慢都按屏幕上的算
        static func withoutSpikes(_ stroke: PKStroke, scale: CGFloat) -> PKStroke? {
            let zoom = scale > 0 ? scale : 1
            let points = Array(stroke.path)
            let samples = points.map {
                InkShape.Sample(location: CGPoint(x: $0.location.x * zoom, y: $0.location.y * zoom), time: $0.timeOffset)
            }
            // 去掉以后至少还剩两个点（整笔绝不删掉）
            guard let keep = InkShape.withoutSpikes(samples), keep.count >= 2 else { return nil }
            let path = PKStrokePath(controlPoints: keep.map { points[$0] }, creationDate: stroke.path.creationDate)
            return PKStroke(ink: stroke.ink, path: path, transform: stroke.transform, mask: stroke.mask)
        }

        /// 两份笔迹里不一样的笔画占的地方（前面一样的笔画跳过）；变的太多就不算（返回 nil）
        static func changedBounds(_ old: PKDrawing, _ new: PKDrawing) -> CGRect? {
            func same(_ a: PKStroke, _ b: PKStroke) -> Bool {
                a.renderBounds == b.renderBounds && a.path.creationDate == b.path.creationDate
                    && a.path.count == b.path.count && a.ink.inkType == b.ink.inkType && a.ink.color == b.ink.color
            }
            let a = old.strokes, b = new.strokes
            var start = 0
            while start < a.count, start < b.count, same(a[start], b[start]) { start += 1 }
            let changed = a[start...] + b[start...]
            guard !changed.isEmpty, changed.count <= 40 else { return nil }
            return changed.reduce(CGRect.null) { $0.union($1.renderBounds) }
        }

        // iPadOS 17.0–17.4
        func pencilInteractionDidTap(_ interaction: UIPencilInteraction) {
            handleTap()
        }

        // iPadOS 17.5 起
        @available(iOS 17.5, *)
        func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) {
            handleTap()
        }

        /// Apple Pencil Pro：按住笔身侧边时是橡皮擦，松开恢复原来的工具
        @available(iOS 17.5, *)
        func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
            switch squeeze.phase {
            case .began:
                // 用户在“设置 › Apple Pencil”里关闭了捏合就不响应
                guard UIPencilInteraction.preferredSqueezeAction != .ignore else { return }
                model.tools.beginTemporaryEraser()
            case .ended, .cancelled:
                model.tools.endTemporaryEraser()
            default:
                break
            }
        }

        /// Apple Pencil 2 不能感知“按住”，双击笔身在笔和橡皮擦之间切换
        private func handleTap() {
            // 尊重系统设置：用户在“设置 › Apple Pencil”里关闭了双击就不响应
            guard UIPencilInteraction.preferredTapAction != .ignore else { return }
            model.tools.toggleEraser()
        }
    }
}

/// 笔记整页的涂鸦层：页边、块和块之间、页尾这些空白处也能写。
/// 画布固定盖在屏幕上看得见的那一块，页面滚动、缩放时改画布的滚动位置和缩放（PencilKit 只画看得见的部分，长笔记也不占内存）；
/// 书写手势挂在页面内容最底下一层（PageInkHost）上：笔落在空白处才写到这里，落在文字上的照旧写在那一块上。
/// 笔迹用纸的坐标存：x 从正文左边算、按正文的缩放比例缩放，页面变宽变窄、全屏时和正文一起挪
final class PageInkLayout {
    weak var canvas: PadCanvasView?
    weak var host: UIView?
    /// 正文左边在页面内容里的位置、正文缩放比例、纸宽
    var textLeft: CGFloat = 0
    var scale: CGFloat = 1
    var paper: CGFloat = 800
    /// 正文左边留出的纸面（纸的坐标）：正文左边的页边也能写
    static let leftMargin: CGFloat = 2000
    private var observation: NSKeyValueObservation?
    private weak var observedScroll: UIScrollView?
    private var pendingRefresh: DispatchWorkItem?

    /// 每一块在页面内容里的位置（上下边），和量的时候正文的缩放比例。
    /// 页面变宽变窄时缩放比例先变、块的位置后量到，两个要是同一次排版的才对得上
    var blockFrames: [UUID: (frame: CGRect, scale: CGFloat)] = [:]
    private var pendingSettle: DispatchWorkItem?

    /// 块的位置变了：等排版停下来再挪笔迹，排版过程中的中间状态不算
    func scheduleSettle(_ action: @escaping () -> Void) {
        pendingSettle?.cancel()
        let work = DispatchWorkItem(block: action)
        pendingSettle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    /// 记下的笔迹，和记下时每一块的上下边（纸的坐标）。排版变了只改显示的位置，记下的不动：
    /// 排版中途的样子（文字还没排好、高度一下变小）不会把笔迹挤坏
    private var reference: PKDrawing?
    /// 上次放到画布上时每一笔挪了多少；nil 是都没挪（显示的就是 reference）
    private var lastShifts: [CGFloat]?
    private var referenceAnchors: [String: [Double]]?

    /// 现在每一块的上下边（纸的坐标）；还没排好版（高度是 0、有的块还是上一次排版量的）时为 nil
    func measure(_ blocks: [UUID]) -> [String: [Double]]? {
        guard let scale = blocks.first.flatMap({ blockFrames[$0]?.scale }), scale > 0 else { return nil }
        var current: [String: [Double]] = [:]
        for id in blocks {
            guard let measured = blockFrames[id], measured.frame.height > 4,
                  abs(measured.scale - scale) < 0.0001 else { return nil }
            let frame = measured.frame
            current[id.uuidString] = [Double(frame.minY / scale), Double(frame.maxY / scale)].map { ($0 * 10).rounded() / 10 }
        }
        return current
    }

    /// 排版停下来以后：空白处的笔迹按记下时的位置放到现在的排版上。
    /// 一块旁边的笔迹按它在这一块里的比例放到这一块现在的位置；块和块之间的笔迹按比例放到现在两块之间
    /// （中间插进了新的块，就跟着上面一块的下边走）。saved 是存下的位置；要存新的位置时返回
    func settle(_ model: HandwritingModel, blocks: [UUID], saved: [String: [Double]]?) -> [String: [Double]]? {
        guard let current = measure(blocks) else { return nil }
        if reference == nil {
            reference = model.drawing
            referenceAnchors = saved
            lastShifts = nil
        }
        // 第一次记下排版（以前没写过）
        guard let reference, let referenceAnchors else {
            referenceAnchors = current
            return current
        }
        guard !reference.strokes.isEmpty else { return nil }
        let map = Self.mapping(blocks: blocks.map(\.uuidString), saved: referenceAnchors, current: current)
        let strokes = reference.strokes
        let shifts: [CGFloat] = strokes.map { stroke in
            let y = Double(stroke.renderBounds.midY)
            let dy = CGFloat(map(y) - y)
            return abs(dy) > 0.01 ? dy : 0
        }
        // 每一笔挪的和上次一样（排版动了但笔迹附近没变）：不重画整页涂鸦
        let key: [CGFloat]? = shifts.contains { $0 != 0 } ? shifts : nil
        guard key != lastShifts else { return nil }
        lastShifts = key
        var shown = reference
        shown.strokes = zip(strokes, shifts).map { stroke, dy in
            guard dy != 0 else { return stroke }
            var moved = stroke
            moved.transform = stroke.transform.concatenating(CGAffineTransform(translationX: 0, y: dy))
            return moved
        }
        model.display(shown)
        return nil
    }

    /// 用户写了、擦了：现在显示的就是要记下的，按现在的排版记；返回要存的位置
    func userChanged(_ model: HandwritingModel, blocks: [UUID]) -> [String: [Double]]? {
        reference = model.drawing
        lastShifts = nil   // 现在显示的就是新的参照，一笔都没挪
        if let current = measure(blocks) { referenceAnchors = current }
        return referenceAnchors
    }

    /// 旧排版里的 y 对应到新排版里的哪里
    static func mapping(blocks: [String], saved: [String: [Double]], current: [String: [Double]]) -> (Double) -> Double {
        let index = Dictionary(blocks.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        // 两次都有的块，按原来的上下顺序
        let old = blocks.filter { (saved[$0]?.count ?? 0) == 2 && (current[$0]?.count ?? 0) == 2 }
            .sorted { saved[$0]![0] < saved[$1]![0] }
        func lerp(_ y: Double, _ a: Double, _ b: Double, _ a2: Double, _ b2: Double) -> Double {
            b - a > 0.5 ? a2 + (y - a) / (b - a) * (b2 - a2) : a2 + (y - a)
        }
        return { y in
            guard let first = old.first else { return y }
            let o0 = saved[first]!, n0 = current[first]!
            // 第一块上面（标题旁边）
            if y < o0[0] { return index[first] == 0 ? lerp(y, 0, o0[0], 0, n0[0]) : y }
            for (i, id) in old.enumerated() {
                let o = saved[id]!, n = current[id]!
                if y <= o[1] { return lerp(y, o[0], o[1], n[0], n[1]) }
                guard i + 1 < old.count else { return y + n[1] - o[1] }
                let next = old[i + 1]
                let on = saved[next]!, nn = current[next]!
                if y < on[0] {
                    // 两块现在还挨着：按比例放到两块之间；中间插进了别的块（或挪开了）：跟着上面一块的下边
                    return index[next] == index[id]! + 1 ? lerp(y, o[1], on[0], n[1], nn[0]) : y + n[1] - o[1]
                }
            }
            return y
        }
    }

    /// 书写手势挂到页面内容最底下一层，画布本身不挡触摸
    func attach() {
        guard let canvas, let host else { return }
        if canvas.drawingGestureRecognizer.view !== host {
            host.addGestureRecognizer(canvas.drawingGestureRecognizer)
        }
        // 页面滚动时跟着挪
        var view = host.superview
        while let v = view, !(v is UIScrollView) { view = v.superview }
        if let scroll = view as? UIScrollView, scroll !== observedScroll {
            observedScroll = scroll
            observation = scroll.observe(\.contentOffset) { [weak self] _, _ in self?.sync() }
        }
    }

    /// 让画布显示页面内容的这一块：(textLeft + x * scale, y * scale) 是纸上 (x, y) 在页面内容里的位置
    func sync() {
        guard let canvas, let host, let container = canvas.superview,
              host.window != nil, canvas.window != nil, scale > 0 else { return }
        if abs(canvas.zoomScale - scale) > 0.0001 {
            canvas.minimumZoomScale = min(canvas.minimumZoomScale, scale)
            canvas.maximumZoomScale = max(canvas.maximumZoomScale, scale)
            canvas.zoomScale = scale
            // 缩放变了 PencilKit 不一定重画：放回一次笔迹逼它重画。
            // 收起、拉出左栏时缩放跟着动画一帧一帧变，每帧都重画（还要拍截图垫着）会让滑动卡顿：等缩放停下来再重画一次
            pendingRefresh?.cancel()
            let work = DispatchWorkItem { [weak canvas] in canvas?.refreshRendering() }
            pendingRefresh = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
        }
        // 页面内容的原点在画布上的位置
        let origin = container.convert(CGPoint.zero, from: host)
        let dx = origin.x - canvas.frame.minX
        let dy = origin.y - canvas.frame.minY
        let size = CGSize(width: (Self.leftMargin * 2 + paper) * scale, height: max(host.bounds.height, canvas.bounds.height))
        if canvas.contentSize != size { canvas.contentSize = size }
        let offset = CGPoint(x: Self.leftMargin * scale - textLeft - dx, y: -dy)
        if canvas.contentOffset != offset { canvas.contentOffset = offset }
    }
}

/// 页面内容最底下的一层，整页涂鸦的书写手势挂在这里：只收到落在空白处的触摸
final class PageInkHostView: UIView {
    var layout: PageInkLayout?
    override func didMoveToWindow() {
        super.didMoveToWindow()
        layout?.attach()
        layout?.sync()
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        layout?.sync()
    }
}

struct PageInkHost: UIViewRepresentable {
    let layout: PageInkLayout

    func makeUIView(context: Context) -> PageInkHostView {
        let view = PageInkHostView()
        view.backgroundColor = .clear
        view.layout = layout
        layout.host = view
        layout.attach()
        return view
    }

    func updateUIView(_ uiView: PageInkHostView, context: Context) {
        uiView.layout = layout
        layout.host = uiView
        layout.attach()
        layout.sync()
    }
}

/// 整页涂鸦的画布外面包一层：画布大小跟着它，排版变了重新对位置
final class PageInkContainer: UIView {
    var layout: PageInkLayout?
    override func layoutSubviews() {
        super.layoutSubviews()
        layout?.sync()
    }
}

/// PDF 笔记一页上的画布：和这一页在屏幕上一样大，用画布自己的缩放把纸（笔迹的坐标）铺满。
/// 页面放大缩小时改的是画布的缩放，不是把画好的图拉大：放大以后笔迹照样清楚，粗细跟着页面一起变大
struct PDFPageCanvas: UIViewRepresentable {
    @ObservedObject var model: HandwritingModel
    @ObservedObject var tools: InkTools
    /// 纸缩放到屏幕上的比例
    let scale: CGFloat

    func makeUIView(context: Context) -> PadCanvasView {
        let canvas = PadCanvasView()
        canvas.backgroundColor = .clear
        canvas.isOpaque = false
        canvas.overrideUserInterfaceStyle = .light
        canvas.isScrollEnabled = false
        canvas.pinchGestureRecognizer?.isEnabled = false
        canvas.showsVerticalScrollIndicator = false
        canvas.showsHorizontalScrollIndicator = false
        canvas.contentInsetAdjustmentBehavior = .never
        canvas.minimumZoomScale = 0.05
        canvas.maximumZoomScale = 16
        canvas.fillsBounds = true
        canvas.delegate = context.coordinator
        let pencil = UIPencilInteraction()
        pencil.delegate = context.coordinator
        canvas.addInteraction(pencil)
        canvas.drawingGestureRecognizer.addTarget(context.coordinator, action: #selector(NotebookCanvas.Coordinator.drawingGesture(_:)))
        apply(to: canvas, coordinator: context.coordinator)
        model.attach(canvas)
        return canvas
    }

    func updateUIView(_ uiView: PadCanvasView, context: Context) {
        apply(to: uiView, coordinator: context.coordinator)
        if model.canvas !== uiView { model.attach(uiView) } else { model.applyTools() }
    }

    private func apply(to canvas: PadCanvasView, coordinator: Coordinator) {
        guard scale > 0, abs(canvas.zoomScale - scale) > 0.0001 else { return }
        canvas.zoomScale = scale
        // 改缩放时系统会把内容挪一下（保持中心不动）：这块画布的内容永远从左上角开始，挪回去
        canvas.contentOffset = .zero
        canvas.setNeedsLayout()
        // 缩放变了 PencilKit 不一定重画：等缩放停下来放回一次笔迹逼它重画
        coordinator.pendingRefresh?.cancel()
        let work = DispatchWorkItem { [weak canvas] in canvas?.refreshRendering() }
        coordinator.pendingRefresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    final class Coordinator: NotebookCanvas.Coordinator {
        var pendingRefresh: DispatchWorkItem?
    }
}

/// 整页涂鸦的画布：盖在笔记页看得见的那一块上，不接收触摸
struct PageInkCanvas: UIViewRepresentable {
    @ObservedObject var model: HandwritingModel
    @ObservedObject var tools: InkTools
    let layout: PageInkLayout
    let textLeft: CGFloat
    let scale: CGFloat
    let paper: CGFloat

    func makeUIView(context: Context) -> PageInkContainer {
        let container = PageInkContainer()
        container.backgroundColor = .clear
        container.isUserInteractionEnabled = false
        container.clipsToBounds = true
        let canvas = PadCanvasView()
        canvas.frame = container.bounds
        canvas.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        canvas.backgroundColor = .clear
        canvas.isOpaque = false
        canvas.overrideUserInterfaceStyle = .light
        canvas.isScrollEnabled = false
        canvas.pinchGestureRecognizer?.isEnabled = false
        canvas.showsVerticalScrollIndicator = false
        canvas.showsHorizontalScrollIndicator = false
        canvas.contentInsetAdjustmentBehavior = .never
        canvas.minimumZoomScale = 0.25
        canvas.maximumZoomScale = 4
        canvas.isUserInteractionEnabled = false
        canvas.delegate = context.coordinator
        canvas.drawingGestureRecognizer.addTarget(context.coordinator,
                                                  action: #selector(NotebookCanvas.Coordinator.drawingGesture(_:)))
        container.addSubview(canvas)
        container.layout = layout
        layout.canvas = canvas
        update(canvas)
        model.attach(canvas)
        layout.attach()
        return container
    }

    func updateUIView(_ uiView: PageInkContainer, context: Context) {
        guard let canvas = layout.canvas else { return }
        update(canvas)
        if model.canvas !== canvas { model.attach(canvas) } else { model.applyTools() }
        layout.attach()
        layout.sync()
    }

    private func update(_ canvas: PadCanvasView) {
        layout.textLeft = textLeft
        layout.scale = scale
        layout.paper = paper
    }

    func makeCoordinator() -> NotebookCanvas.Coordinator { NotebookCanvas.Coordinator(model: model) }
}

/// 浮在页面底部的工具栏（仿 Notability）：大按钮，可以收起成一个小胶囊；
/// 再点一次已选中的工具（或点右边的调节按钮），上方展开这个工具的参数
struct InkPalette: View {
    @ObservedObject var tools: InkTools
    /// 套索工具的名字：做题、笔记页上它只用来挪笔迹，叫“移动”，免得和“圈出来问”分不清；
    /// 白板上框住的笔迹还能发给 AI 检查，仍叫“框选”
    var lassoTitle: String = L("移动")
    /// 一直展开：不能收起，写字时也不缩小（白板）
    var alwaysOpen = false
    /// 有没有“圈出来问”。直接导入的 PDF 笔记只有笔、荧光笔、橡皮、移动这些基础工具
    var allowsAsk = true
    /// 手动收起（记住）；shrunk 是开始书写时自动缩小（临时的，下次打开还是展开）
    @AppStorage("inkPaletteCollapsed") private var collapsed = false
    @State private var shrunk = false

    private var isSmall: Bool { !alwaysOpen && (collapsed || shrunk) }
    /// 屏幕键盘开着：工具条先让开。它贴在页面底边，键盘弹出时会被顶到键盘上面，正好盖住正在打字的输入框
    @State private var keyboardUp = false

    var body: some View {
        VStack(spacing: 8) {
            if !keyboardUp { bar }
        }
        // 让开时马上拿掉、不做淡出：淡出的那一小会儿它正被键盘顶到输入框上面，还接得到触摸，
        // 双击输入框的第二下会点到工具上（换了工具）。回来时照常淡入
        .allowsHitTesting(!keyboardUp)
        .animation(keyboardUp ? nil : .easeOut(duration: 0.2), value: keyboardUp)
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
            // 接着硬件键盘时只有底边一条快捷栏，不算；浮动的小键盘不占页面，也不算
            let screen = UIScreen.main.bounds
            keyboardUp = frame.minY < screen.maxY && frame.height > 150 && frame.width >= screen.width - 1
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            keyboardUp = false
        }
    }

    @ViewBuilder
    private var bar: some View {
        VStack(spacing: 8) {
            if tools.isTemporaryEraser {
                Text("正在用橡皮擦 · 松开笔身侧边恢复书写")
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 12).padding(.vertical, 5)
                    .background(.regularMaterial, in: Capsule())
            }
            if tools.optionsShown && !isSmall {
                InkOptionsPanel(tools: tools)
                    .padding(.horizontal, 12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if isSmall {
                collapsedBar
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else {
                // 贴在页面最下沿的一整条；页面窄（侧栏打开、分屏）时去掉文字、按钮小一点
                ViewThatFits(in: .horizontal) {
                    fullBar(labels: true)
                    fullBar(labels: false)
                    // 分屏 1/3、侧拉、iPad mini 竖屏开着左栏时放不下：左右滑着用，两头的按钮不会被切掉
                    ScrollView(.horizontal, showsIndicators: false) { fullBar(labels: false) }
                }
                .padding(.top, 6).padding(.bottom, 2)
                .frame(maxWidth: .infinity)
                .background {
                    Rectangle().fill(.regularMaterial)
                        .shadow(color: .black.opacity(0.06), radius: 6, y: -2)
                        .ignoresSafeArea(edges: .bottom)
                }
                .overlay(alignment: .top) { Divider() }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(duration: 0.25), value: tools.optionsShown)
        .animation(.spring(duration: 0.25), value: isSmall)
        // 开始书写：缩成底边的小标签，把纸面让出来；点一下再展开
        .onReceive(tools.writingBegan) {
            guard !isSmall else { return }
            if tools.optionsShown { tools.optionsShown = false }
            if !alwaysOpen { shrunk = true }
        }
        // 换到别的页面，面板不跟过去
        .onDisappear { tools.optionsShown = false }
    }

    /// 收起：贴在底边中间的小标签，所有功能都在上面（只有图标）。点工具直接换（不展开）；
    /// 再点已选中的工具或调节按钮，展开并打开它的参数；点向上箭头展开
    private var collapsedBar: some View {
        let tab = UnevenRoundedRectangle(topLeadingRadius: 14, topTrailingRadius: 14)
        let row = HStack(spacing: 2) {
            compactPen(0)
            compactPen(1)
            compactTool(.marker, title: L("荧光笔"))
            compactTool(.eraser, title: L("橡皮"))
            compactTool(.lasso, title: lassoTitle)
            if allowsAsk { compactTool(.ask, title: L("圈出来问")) }
            Divider().frame(height: 24).padding(.horizontal, 4)
            compactIcon("arrow.uturn.backward", L("撤销")) { tools.undo() }
            compactIcon("arrow.uturn.forward", L("重做")) { tools.redo() }
            compactIcon("slider.horizontal.3", L("调节")) { expand(options: true) }
            compactIcon("chevron.up", L("展开工具栏")) { expand(options: false) }
        }
        .padding(.horizontal, 10).padding(.top, 5).padding(.bottom, 2)
        // 页面太窄放不下时可以左右滑
        return ViewThatFits(in: .horizontal) {
            row
            ScrollView(.horizontal, showsIndicators: false) { row }
        }
        .background {
            tab.fill(.regularMaterial)
                .shadow(color: .black.opacity(0.1), radius: 6, y: -2)
                .ignoresSafeArea(edges: .bottom)
        }
    }

    private func expand(options: Bool) {
        collapsed = false
        shrunk = false
        tools.optionsShown = options
    }

    private func compactPen(_ slot: Int) -> some View {
        compactTool(.pen, title: penTitle(slot), selected: tools.tool == .pen && tools.penSlot == slot,
                    color: tools.penSlotColors[slot]) { tools.selectPen(slot) }
    }

    private func compactTool(_ tool: InkTools.Tool, title: String) -> some View {
        compactTool(tool, title: title, selected: tools.tool == tool,
                    color: tool == .marker ? tools.markerColor : nil) { tools.select(tool) }
    }

    /// 收起的小标签上的一个工具：图标 + 颜色圆点，选中的有底色
    private func compactTool(_ tool: InkTools.Tool, title: String, selected: Bool,
                             color: String?, choose: @escaping () -> Void) -> some View {
        Button {
            if selected { expand(options: true) } else { choose() }
        } label: {
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: icon(tool)).font(.title3)
                    .foregroundStyle(selected ? Color.accentColor : Color.primary)
                if let color {
                    Circle().fill(Color(UIColor(hex: color)))
                        .frame(width: 8, height: 8)
                        .overlay(Circle().stroke(Color.white, lineWidth: 1))
                        .offset(x: 3, y: 2)
                }
            }
            .frame(width: 38, height: 34)
            .background(selected ? Color.accentColor.opacity(0.13) : Color.clear, in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func compactIcon(_ name: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name).font(.body.weight(.medium)).foregroundStyle(.secondary)
                .frame(width: 34, height: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(InkPressStyle())
        .accessibilityLabel(label)
    }

    private func penTitle(_ slot: Int) -> String { slot == 0 ? L("笔 1") : L("笔 2") }

    private func fullBar(labels: Bool) -> some View {
        HStack(spacing: labels ? 6 : 2) {
            penButton(0, label: labels)
            penButton(1, label: labels)
            toolButton(.marker, title: L("荧光笔"), label: labels)
            toolButton(.eraser, title: L("橡皮"), label: labels)
            toolButton(.lasso, title: lassoTitle, label: labels)
            if allowsAsk { toolButton(.ask, title: L("圈出来问"), label: labels) }

            Divider().frame(height: 30).padding(.horizontal, labels ? 4 : 2)

            iconButton("arrow.uturn.backward", L("撤销")) { tools.undo() }
            iconButton("arrow.uturn.forward", L("重做")) { tools.redo() }
            iconButton(tools.optionsShown ? "slider.horizontal.below.square.filled.and.square" : "slider.horizontal.3", L("调节")) {
                tools.optionsShown.toggle()
            }
            if !alwaysOpen {
                iconButton("chevron.down", L("收起工具栏")) {
                    tools.optionsShown = false
                    collapsed = true
                }
            }
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, labels ? 12 : 8)
    }

    private func icon(_ tool: InkTools.Tool) -> String {
        switch tool {
        case .pen: return "pencil.tip"
        case .marker: return "highlighter"
        case .eraser: return tools.eraserKind == .stroke ? "eraser.line.dashed" : "eraser"
        case .lasso: return tools.lassoShape == .rect ? "rectangle.dashed" : "lasso"
        case .ask: return "questionmark.bubble"
        }
    }

    /// 两支笔各一个按钮；再点一次正在用的这支：展开或收起它的参数
    private func penButton(_ slot: Int, label: Bool) -> some View {
        toolButton(.pen, title: penTitle(slot), label: label,
                   selected: tools.tool == .pen && tools.penSlot == slot,
                   color: tools.penSlotColors[slot]) {
            tools.selectPen(slot)
        }
    }

    private func toolButton(_ tool: InkTools.Tool, title: String, label: Bool) -> some View {
        toolButton(tool, title: title, label: label, selected: tools.tool == tool,
                   color: tool == .marker ? tools.markerColor : nil) {
            tools.select(tool)
        }
    }

    private func toolButton(_ tool: InkTools.Tool, title: String, label: Bool, selected: Bool,
                            color: String?, choose: @escaping () -> Void) -> some View {
        Button {
            // 再点一次已选中的工具：展开或收起它的参数
            if selected {
                tools.optionsShown.toggle()
            } else {
                choose()
            }
        } label: {
            VStack(spacing: 2) {
                ZStack(alignment: .bottomTrailing) {
                    Image(systemName: icon(tool))
                        .font(.title2)
                        .foregroundStyle(selected ? Color.accentColor : Color.primary)
                    if let color {
                        // 小圆点是这支笔的颜色
                        Circle()
                            .fill(Color(UIColor(hex: color)))
                            .frame(width: 9, height: 9)
                            .overlay(Circle().stroke(Color.white, lineWidth: 1))
                            .offset(x: 4, y: 2)
                    }
                }
                if label {
                    Text(title).font(.caption2).foregroundStyle(selected ? Color.accentColor : Color.secondary)
                }
            }
            .frame(width: label ? 58 : 46, height: label ? 52 : 44)
            .background(selected ? Color.accentColor.opacity(0.13) : Color.clear, in: RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func iconButton(_ name: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name).font(.title3).frame(width: 44, height: 44)
        }
        .accessibilityLabel(label)
    }
}

/// 收起的小工具条上的图标按钮（撤销、重做……）：按下去有底色、图标变深缩一点，知道点到了
private struct InkPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(configuration.isPressed ? Color.accentColor : Color.secondary)
            .background(configuration.isPressed ? Color.accentColor.opacity(0.16) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 10))
            .scaleEffect(configuration.isPressed ? 0.88 : 1)
            .animation(.easeOut(duration: configuration.isPressed ? 0.05 : 0.2), value: configuration.isPressed)
    }
}

/// 参数面板开着时盖在页面上（工具栏下面）的透明层：笔或手指点一下别处就关掉面板，
/// 这一下被这层接住，不会在纸上写出一点
struct InkOptionsDismissLayer: View {
    @ObservedObject var tools: InkTools

    var body: some View {
        if tools.optionsShown {
            Color.clear
                .contentShape(Rectangle())
                // 一碰到就关，不等抬起；这一笔剩下的部分也还是这层的，不会传到画布上
                .gesture(DragGesture(minimumDistance: 0).onChanged { _ in
                    if tools.optionsShown { tools.optionsShown = false }
                })
                .accessibilityHidden(true)
        }
    }
}

/// 当前工具的参数：笔（颜色、笔型、粗细），荧光笔（颜色、粗细、不透明度），橡皮（方式、大小）
private struct InkOptionsPanel: View {
    @ObservedObject var tools: InkTools
    @AppStorage(PalmGuard.storageKey) private var palmGuard = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch tools.tool {
            case .pen: penOptions
            case .marker: markerOptions
            case .eraser: eraserOptions
            case .ask:
                Text("用笔圈住想问的地方，圈的这一笔不会留下，圈完弹出输入框。")
                    .font(.callout).foregroundStyle(.secondary)
            case .lasso:
                Picker("选择方式", selection: $tools.lassoShape) {
                    Label("自由圈选", systemImage: "lasso").tag(InkTools.LassoShape.free)
                    Label("矩形框选", systemImage: "rectangle.dashed").tag(InkTools.LassoShape.rect)
                }
                .pickerStyle(.segmented)
                Text(tools.lassoShape == .rect ? L("用笔斜着拉一个框，框住的笔迹可以挪动、缩放、旋转、改颜色、复制、删除。")
                                               : L("用笔圈一圈，圈住的笔迹可以挪动、缩放、旋转、改颜色、复制、删除。"))
                    .font(.callout).foregroundStyle(.secondary)
            }
            Divider()
            Toggle(isOn: $tools.allowFinger) {
                Label("允许手指书写", systemImage: "hand.draw").font(.callout)
            }
            Toggle(isOn: $palmGuard) {
                VStack(alignment: .leading, spacing: 2) {
                    Label("手指防误触", systemImage: "hand.raised.slash").font(.callout)
                    Text("笔靠近屏幕、正在写、刚抬起时，手掌和手指碰到屏幕不算")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: 420)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).stroke(Color.secondary.opacity(0.2)))
        .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
    }

    // MARK: 笔

    private var penOptions: some View {
        VStack(alignment: .leading, spacing: 12) {
            colorRow(InkTools.penColors, color: $tools.penColor)
            Picker("笔型", selection: $tools.penKind) {
                ForEach(InkTools.PenKind.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            slider(L("笔尖粗细"), $tools.penWidth, InkTools.penWidthRange, String(format: "%.1f", tools.penWidth))
            HStack {
                // 留两行：三种笔的说明长短不一，面板不跟着变高变矮
                Text(penKindHint).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2, reservesSpace: true)
                Spacer()
                Button("恢复默认") { tools.penWidth = 3 }
                    .font(.caption)
            }
        }
    }

    /// 这种笔写出来什么样
    private var penKindHint: String {
        switch tools.penKind {
        case .fountain: return L("钢笔：按得重一点就粗一点，轻一点就细。")
        case .ballpoint: return L("圆珠笔：粗细均匀。")
        case .felt: return L("签字笔：按得重一点就粗一点。")
        }
    }

    // MARK: 荧光笔

    private var markerOptions: some View {
        VStack(alignment: .leading, spacing: 12) {
            colorRow(InkTools.markerColors, color: $tools.markerColor)
            ZStack(alignment: .leading) {
                // 真正的荧光笔是正片叠底，字在下面也看得清：预览里把色块放在字后面
                Capsule()
                    .fill(Color(UIColor(hex: tools.markerColor)).opacity(0.75 * tools.markerOpacity))
                    .frame(width: 220, height: min(tools.markerWidth, 40))
                Text("荧光笔预览 Aa 你好").font(.callout).foregroundStyle(.primary).padding(.leading, 8)
            }
            .frame(height: 44)
            slider(L("粗细"), $tools.markerWidth, InkTools.markerWidthRange, "\(Int(tools.markerWidth.rounded()))")
            slider(L("不透明度"), $tools.markerOpacity, InkTools.markerOpacityRange, percent(tools.markerOpacity))
        }
    }

    // MARK: 橡皮

    private var eraserOptions: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("橡皮擦类型", selection: $tools.eraserKind) {
                Text("局部擦除").tag(InkTools.EraserKind.area)
                Text("整笔擦除").tag(InkTools.EraserKind.stroke)
            }
            .pickerStyle(.segmented)
            if tools.eraserKind == .area {
                slider(L("大小"), $tools.eraserWidth, InkTools.eraserWidthRange, "\(Int(tools.eraserWidth.rounded()))")
            }
        }
    }

    // MARK: 共用

    /// 预设颜色，最后一个是自选颜色
    private func colorRow(_ presets: [String], color: Binding<String>) -> some View {
        HStack(spacing: 14) {
            ForEach(presets, id: \.self) { hex in
                Button {
                    color.wrappedValue = hex
                } label: {
                    Circle()
                        .fill(Color(UIColor(hex: hex)))
                        .frame(width: 30, height: 30)
                        .overlay(Circle().stroke(Color.primary, lineWidth: color.wrappedValue == hex ? 2.5 : 0).padding(-4))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("颜色")
            }
            Divider().frame(height: 26)
            // 自选颜色
            ColorPicker("自选颜色", selection: Binding(
                get: { Color(UIColor(hex: color.wrappedValue)) },
                set: { color.wrappedValue = UIColor($0).hexString }), supportsOpacity: false)
                .labelsHidden()
                .overlay(alignment: .bottom) {
                    if !presets.contains(color.wrappedValue) {
                        Circle().fill(Color.primary).frame(width: 5, height: 5).offset(y: 9)
                    }
                }
            Spacer(minLength: 0)
        }
    }

    private func slider(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>, _ label: String) -> some View {
        HStack(spacing: 10) {
            Text(title).font(.callout).frame(width: 84, alignment: .leading)
            Slider(value: value, in: range)
            Text(label).font(.caption).monospacedDigit().foregroundStyle(.secondary).frame(width: 42, alignment: .trailing)
        }
    }

    private func percent(_ v: Double) -> String { "\(Int((v * 100).rounded()))%" }
}

extension UIColor {
    /// "#RRGGBB"
    var hexString: String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        getRed(&r, green: &g, blue: &b, alpha: &a)
        let clamp = { (v: CGFloat) in max(0, min(255, Int((v * 255).rounded()))) }
        return String(format: "#%02X%02X%02X", clamp(r), clamp(g), clamp(b))
    }
}

#else

/// Mac 上仅用于编译检查，不提供手写
final class InkTools: ObservableObject {}

final class HandwritingModel: ObservableObject {
    @Published var isEmpty = true
    @Published var height: CGFloat = 260
    let tools: InkTools
    static let isAvailable = false
    var pencilOnly = false
    let canvasGeneration = 0
    var strokeCount: Int { 0 }
    var onDrawingChanged: (() -> Void)?
    init(questionID: UUID?, tools: InkTools) { self.tools = tools }
    func clear() {}
    func saveNow() {}
    func saveIfChanged() {}
    @Published var circledRegion: CGRect?
    @Published var askRegionVisible = false
    var onEraserTouch: ((CGPoint) -> Void)?
    func addSpace() {}
    func inkSpan(inRow row: Int, part: Int? = nil) -> ClosedRange<CGFloat>? { nil }
    func inkParts(inRow row: Int) -> [ClosedRange<CGFloat>] { [] }
    func inkColumns(inRow row: Int) -> [(column: Int, range: ClosedRange<CGFloat>)] { [] }
    static func partLetter(_ part: Int) -> String { "" }
    func exportRows(highlight: CGRect? = nil) -> ClosedRange<Int>? { nil }
    func exportJPEG(highlight: CGRect? = nil) -> Data? { nil }
    func shiftStrokes(below y: CGFloat, by dy: CGFloat) {}
}

extension DrawingStore {
    static func shiftStrokes(_ id: UUID, below y: CGFloat, by dy: CGFloat) {}
}

final class InkHost {}

struct NotebookCanvas: View {
    @ObservedObject var model: HandwritingModel
    @ObservedObject var tools: InkTools
    var host: InkHost?
    var overflow: CGFloat = 0
    var redrawsAfterResize = false
    var body: some View { Color.clear }
}

struct PDFPageCanvas: View {
    @ObservedObject var model: HandwritingModel
    @ObservedObject var tools: InkTools
    let scale: CGFloat
    var body: some View { Color.clear }
}

struct InkPalette: View {
    @ObservedObject var tools: InkTools
    var lassoTitle: String = ""
    var alwaysOpen = false
    var allowsAsk = true
    var body: some View { EmptyView() }
}

struct InkOptionsDismissLayer: View {
    @ObservedObject var tools: InkTools
    var body: some View { EmptyView() }
}

final class PageInkLayout {
    var blockFrames: [UUID: (frame: CGRect, scale: CGFloat)] = [:]
    func scheduleSettle(_ action: @escaping () -> Void) {}
    func settle(_ model: HandwritingModel, blocks: [UUID], saved: [String: [Double]]?) -> [String: [Double]]? { nil }
    func userChanged(_ model: HandwritingModel, blocks: [UUID]) -> [String: [Double]]? { nil }
}

struct PageInkHost: View {
    let layout: PageInkLayout
    var body: some View { Color.clear }
}

struct PageInkCanvas: View {
    @ObservedObject var model: HandwritingModel
    @ObservedObject var tools: InkTools
    let layout: PageInkLayout
    let textLeft: CGFloat
    let scale: CGFloat
    let paper: CGFloat
    var body: some View { Color.clear }
}

#endif

#if os(iOS)
extension UIColor {
    /// "#RRGGBB"
    convenience init(hex: String) {
        let value = UInt64(hex.trimmingCharacters(in: CharacterSet(charactersIn: "#")), radix: 16) ?? 0
        self.init(red: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255,
                  blue: CGFloat(value & 0xFF) / 255, alpha: 1)
    }
}
#endif

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
