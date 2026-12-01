import SwiftUI

/// 直接导入的 PDF 笔记：原文件一页一页往下排，每一页上可以用笔写、画荧光笔。
/// 只有基础的书写工具（两支笔、荧光笔、橡皮、移动、撤销重做），没有“圈出来问”和别的 AI 功能。
/// 两指捏合放大缩小：笔迹记的是纸上的坐标，粗细跟着页面一起放大缩小（放大了写出来的字，回到原来大小就细）
struct PDFNoteView: View {
    @EnvironmentObject var store: AppStore
    let noteID: UUID

    @StateObject private var ink = NotebookInk()
    @State private var source: PDFPageSource?
    /// 放大以后一小块一小块画页面用的文档
    @State private var tiles: CGPDFDocument?
    /// 原文件找不到、打不开
    @State private var missing = false
    /// 先当作很窄：第一次排版不会把页面撑宽，量到实际宽度后再按实际排
    @State private var width: CGFloat = 0
    @State private var reading = Reading()
    @State private var showExport = false
    /// 放大了多少（1 是一页正好铺满页面的宽度）
    @State private var zoom: CGFloat = 1
    /// 正在捏：在 zoom 上再乘多少。捏的时候只把排好的页面整个拉大缩小（不重排），松手再按新的大小重排、重画清楚
    @State private var pinch: CGFloat = 1
    /// 捏的中心在页面内容里的位置（按内容大小的比例）
    @State private var pinchAnchor: UnitPoint = .top
    @State private var zoomer = PDFZoomController()
    @Environment(\.scenePhase) private var scenePhase

    static let zoomRange: ClosedRange<CGFloat> = 0.5...5

    /// 上次看到哪一页：屏幕上每一页的位置，离开时记下顶上那条线落在哪一页
    final class Reading {
        var frames: [UUID: CGRect] = [:]
        var ready = false
        static let line: CGFloat = 60

        var position: ReadingPosition? {
            let line = Self.line
            let hit = frames.first { $0.value.minY <= line && $0.value.maxY > line }
                ?? frames.filter { $0.value.minY > line }.min { $0.value.minY < $1.value.minY }
            return hit.map { ReadingPosition(item: $0.key, part: Double((line - $0.value.minY) / max($0.value.height, 1))) }
        }
    }

    var body: some View {
        if let doc = store.note(noteID), let pdf = doc.pdf {
            ScrollViewReader { proxy in
                ScrollView([.vertical, .horizontal]) {
                    // 页和页之间、顶上的留白都跟着放大：整页内容等比例变大，捏的中心才对得准
                    LazyVStack(spacing: 14 * zoom) {
                        ForEach(Array(pdf.pages.enumerated()), id: \.element.id) { index, page in
                            pageView(page, index: index, count: pdf.pages.count, file: pdf.file)
                                .id(page.id)
                        }
                        // 给底部的工具条留位置
                        Color.clear.frame(height: 150)
                    }
                    .frame(width: max(columnWidth(zoom), 0))
                    .padding(.top, 20 * zoom)
                    .frame(width: contentWidth(zoom))
                    .scaleEffect(pinch, anchor: pinchAnchor)
                    .background { PDFZoomFinder(controller: zoomer).allowsHitTesting(false) }
                }
                .onAppear { restorePosition(proxy, pdf: pdf) }
                // 中间一栏的页码：点哪一页翻到哪一页
                .onChange(of: store.noteJump) {
                    guard let target = store.noteJump else { return }
                    reading.ready = true
                    withAnimation(.easeInOut(duration: 0.3)) { proxy.scrollTo(target, anchor: .top) }
                    store.noteJump = nil
                }
            }
            // 量的是外面给的宽度，不是里面内容的宽度（见 NoteDocView）
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            .background(Ink.paper)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .overlay(alignment: .top) {
                if missing {
                    Label("找不到这篇笔记的 PDF 原文件（可能还没从 iCloud 下载完）。写过的笔迹还在。", systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.secondary)
                        .padding(10)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                        .padding(12)
                }
            }
            .overlay { InkOptionsDismissLayer(tools: ink.tools) }
            .overlay(alignment: .bottom) {
                if HandwritingModel.isAvailable { InkPalette(tools: ink.tools, allowsAsk: false) }
            }
            .navigationTitle(doc.title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    TopBarClock()
                    // 放大、缩小了：显示现在的比例，点一下回到一页铺满宽度
                    if abs(zoom - 1) > 0.01 {
                        Button {
                            setZoom(1)
                        } label: {
                            Text("\(Int((zoom * 100).rounded()))%").monospacedDigit()
                        }
                        .accessibilityLabel("恢复原来的大小")
                    }
                    Button {
                        ink.saveAll(wait: false)
                        showExport = true
                    } label: {
                        Label("导出 PDF", systemImage: "square.and.arrow.up")
                    }
                    Button {
                        store.setFullScreen(!store.isFullScreen)
                    } label: {
                        Label(store.isFullScreen ? L("退出全屏") : L("全屏"),
                              systemImage: store.isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    }
                }
            }
            .sheet(isPresented: $showExport) {
                NavigationStack {
                    PDFExportView(notes: [noteID], sets: [], inSheet: true)
                }
            }
            .task(id: pdf.file) {
                let opened = PDFPageSource(file: pdf.file)
                source = opened
                missing = !(await opened.isReadable())
                tiles = await opened.tileDocument()
            }
            .onAppear {
                zoomer.onBegan = { point, size in
                    pinchAnchor = UnitPoint(x: point.x / max(size.width, 1), y: point.y / max(size.height, 1))
                }
                zoomer.onChanged = { scale in
                    let target = min(max(zoom * scale, Self.zoomRange.lowerBound), Self.zoomRange.upperBound)
                    pinch = target / zoom
                }
                zoomer.onEnded = { point, viewport in
                    var target = zoom * pinch
                    // 差一点点回到原来大小：就回到原来大小
                    if abs(target - 1) < 0.06 { target = 1 }
                    commitZoom(target, around: point, at: viewport)
                }
            }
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
            ContentUnavailableView("笔记不存在", systemImage: "doc.richtext")
        }
    }

    /// 页面左右留白
    private var pagePadding: CGFloat { width >= 1000 ? 32 : 16 }

    /// 没放大时一页显示多宽：占满页面，最宽 900（再宽字太大，一屏看不了几行）
    private var baseColumn: CGFloat {
        min(max(width - pagePadding * 2, 0), NotePDF.paperWidth * 1.25)
    }

    private func columnWidth(_ zoom: CGFloat) -> CGFloat { baseColumn * zoom }

    /// 滚动内容的宽度：页面放大到比屏幕宽就左右也能滚；没那么宽时页面居中
    private func contentWidth(_ zoom: CGFloat) -> CGFloat { max(width, columnWidth(zoom) + pagePadding * 2) }

    /// 纸（笔迹的坐标）缩放到页面上的比例
    private var paperScale: CGFloat { max(columnWidth(zoom) / NotePDF.paperWidth, 0.02) }

    /// 捏完松手：按新的大小重排，捏的中心（内容里的 point）还在屏幕上原来的地方（viewport）
    private func commitZoom(_ target: CGFloat, around point: CGPoint, at viewport: CGPoint) {
        let old = zoom
        let ratio = target / max(old, 0.01)
        // 横向：页面在内容里居中，按离页面左边多远来算
        let oldLeft = (contentWidth(old) - columnWidth(old)) / 2
        let newLeft = (contentWidth(target) - columnWidth(target)) / 2
        let offset = CGPoint(x: newLeft + (point.x - oldLeft) * ratio - viewport.x, y: point.y * ratio - viewport.y)
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            zoom = target
            pinch = 1
        }
        zoomer.scroll(to: offset, contentWidth: contentWidth(target))
    }

    /// 顶栏的比例按钮：回到指定大小，屏幕中间看着的地方不动
    private func setZoom(_ target: CGFloat) {
        guard let (point, viewport) = zoomer.center() else {
            zoom = target
            return
        }
        commitZoom(target, around: point, at: viewport)
    }

    private func pageView(_ page: NotePDF.Page, index: Int, count: Int, file: String) -> some View {
        let column = columnWidth(zoom)
        let size = CGSize(width: column, height: column * page.height / max(page.width, 1))
        return ZStack(alignment: .topLeading) {
            // 没放大时的整页图（清楚）；放大以后它被拉大垫在下面，上面一小块一小块按现在的大小重画
            PDFPageImage(source: source, file: file, index: index, size: size, renderWidth: baseColumn)
            #if os(iOS)
            if zoom > 1.01, let tiles {
                PDFTiledPage(document: tiles, index: index)
                    .frame(width: size.width, height: size.height)
                    .allowsHitTesting(false)
            }
            #endif
            if HandwritingModel.isAvailable {
                PDFPageInk(model: ink.model(for: page.id), scale: paperScale)
                    .frame(width: size.width, height: size.height)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .clipped()
        .overlay(Rectangle().stroke(Color.secondary.opacity(0.25), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.08), radius: 4, y: 1)
        // 页码写在这一页右下角外面（页和页之间的空里），不占版面
        .overlay(alignment: .bottomTrailing) {
            // 缩得很小的时候页和页之间放不下，不写
            if zoom > 0.9 {
                Text("\(index + 1) / \(count)")
                    .font(.caption2).monospacedDigit().foregroundStyle(.tertiary)
                    .fixedSize()
                    .offset(y: 13)
            }
        }
        // 这一页在不在屏幕上：中间一栏把正在显示的页码加深
        .onGeometryChange(for: Bool.self) { proxy in
            let frame = proxy.frame(in: .scrollView)
            let height = proxy.bounds(of: .scrollView)?.height ?? 0
            return height > 0 && frame.maxY > 40 && frame.minY < height - 80
        } action: { [noteID] isVisible in
            NoteViewport.shared.set(page.id, visible: isVisible, in: noteID)
        }
        // 在看得见区域里的位置：记下看到哪一页，下次打开回到这里
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .scrollView) } action: { frame in
            reading.frames[page.id] = frame
        }
        .onDisappear {
            reading.frames[page.id] = nil
            NoteViewport.shared.set(page.id, visible: false, in: noteID)
        }
    }

    /// 打开时回到上次看到的那一页
    private func restorePosition(_ proxy: ScrollViewProxy, pdf: NotePDF) {
        guard let item = ReadingPosition.load(noteID)?.item, pdf.pages.first?.id != item,
              pdf.pages.contains(where: { $0.id == item }) else {
            reading.ready = true
            return
        }
        // 等页面量好宽度、排好版再翻过去
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            proxy.scrollTo(item, anchor: .top)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { reading.ready = true }
        }
    }

    private func savePosition() {
        guard reading.ready, let position = reading.position else { return }
        ReadingPosition.save(position, for: noteID)
    }
}

/// 一页上的画布：和这一页在屏幕上一样大，不跟着笔迹加长
private struct PDFPageInk: View {
    @ObservedObject var model: HandwritingModel
    let scale: CGFloat

    var body: some View {
        PDFPageCanvas(model: model, tools: model.tools, scale: scale)
            // “擦掉全部”以后换一块新画布（见 HandwritingModel.canvasGeneration）
            .id(model.canvasGeneration)
    }
}

// MARK: - 两指捏合

/// 页面的滚动视图上挂一个捏合手势（只认手指，笔不算）；松手以后把页面滚到该在的位置。
/// 用 UIKit 的手势：页面上盖着 PencilKit 的画布，SwiftUI 的捏合手势在它上面收不到
final class PDFZoomController: NSObject {
    /// 开始捏：捏的中心在页面内容里的位置、内容多大
    var onBegan: ((CGPoint, CGSize) -> Void)?
    /// 两指间的距离变成了开始时的几倍
    var onChanged: ((CGFloat) -> Void)?
    /// 松手：捏的中心在内容里的位置、在屏幕上（滚动视图看得见的这一块里）的位置
    var onEnded: ((CGPoint, CGPoint) -> Void)?

    #if os(iOS)
    private weak var scrollView: UIScrollView?
    private var anchor = CGPoint.zero
    private var viewport = CGPoint.zero
    private var scrollGeneration = 0

    func attach(to scroll: UIScrollView) {
        guard scroll !== scrollView else { return }
        scrollView = scroll
        let recognizer = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
        recognizer.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        recognizer.delegate = self
        scroll.addGestureRecognizer(recognizer)
    }

    @objc private func pinched(_ gesture: UIPinchGestureRecognizer) {
        guard let scroll = scrollView else { return }
        switch gesture.state {
        case .began:
            // 滚动视图自己的坐标就是内容的坐标（已经算上滚到哪里）
            anchor = gesture.location(in: scroll)
            viewport = CGPoint(x: anchor.x - scroll.contentOffset.x, y: anchor.y - scroll.contentOffset.y)
            // 捏的时候不跟着两指拖动滚：关掉再打开会停掉正在进行的拖动
            scroll.panGestureRecognizer.isEnabled = false
            // 捏的时候整页是被拉大缩小的：画布上的笔迹换成一张截图跟着页面走（见 PadCanvasView.freezeForPinch）
            NotificationCenter.default.post(name: PadCanvasView.pagePinchBegan, object: nil)
            onBegan?(anchor, scroll.contentSize)
        case .changed:
            onChanged?(gesture.scale)
        case .ended, .cancelled, .failed:
            scroll.panGestureRecognizer.isEnabled = true
            onEnded?(anchor, viewport)
            NotificationCenter.default.post(name: PadCanvasView.pagePinchEnded, object: nil)
        default:
            break
        }
    }
    #endif

    /// 屏幕中间这一点：在内容里的位置、在屏幕上的位置
    func center() -> (CGPoint, CGPoint)? {
        #if os(iOS)
        guard let scroll = scrollView else { return nil }
        let viewport = CGPoint(x: scroll.bounds.width / 2, y: scroll.bounds.height / 2)
        return (CGPoint(x: scroll.contentOffset.x + viewport.x, y: scroll.contentOffset.y + viewport.y), viewport)
        #else
        return nil
        #endif
    }

    /// 页面按新的大小排好以后滚到 offset。
    ///
    /// 新的大小要等这一轮刷新才排出来。等排好以后隔一帧再滚的话，中间那一帧是“新的大小、旧的滚动位置”：
    /// 页面连同上面写的字先闪到别处再跳回来。所以盯着内容大小：它一变成新的（排版的当场，还没画到屏幕上）就滚过去，
    /// 屏幕上看到的第一帧位置就是对的。之后一小段时间里内容的高度还可能再变（下面的页陆续排出来），变了再对一次
    func scroll(to offset: CGPoint, contentWidth: CGFloat) {
        #if os(iOS)
        scrollGeneration += 1
        let generation = scrollGeneration
        guard let scroll = scrollView else { return }
        pending = (offset, contentWidth)
        sizeObservation = scroll.observe(\.contentSize) { [weak self] _, _ in self?.applyPending() }
        applyPending()
        // 手指开始拖、或者过了一会儿：不再管
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, generation == self.scrollGeneration else { return }
            self.applyPending()
            self.endPending()
        }
        #endif
    }

    #if os(iOS)
    private var pending: (offset: CGPoint, contentWidth: CGFloat)?
    private var sizeObservation: NSKeyValueObservation?

    private func applyPending() {
        guard let pending, let scroll = scrollView else { return }
        if scroll.isTracking || scroll.isDragging { endPending(); return }
        // 内容还是旧的大小：等它变
        guard abs(scroll.contentSize.width - pending.contentWidth) <= 1 else { return }
        let inset = scroll.adjustedContentInset
        let maxX = max(-inset.left, scroll.contentSize.width - scroll.bounds.width + inset.right)
        let maxY = max(-inset.top, scroll.contentSize.height - scroll.bounds.height + inset.bottom)
        let target = CGPoint(x: min(max(pending.offset.x, -inset.left), maxX), y: min(max(pending.offset.y, -inset.top), maxY))
        if abs(target.x - scroll.contentOffset.x) > 0.5 || abs(target.y - scroll.contentOffset.y) > 0.5 {
            scroll.setContentOffset(target, animated: false)
        }
    }

    private func endPending() {
        pending = nil
        sizeObservation?.invalidate()
        sizeObservation = nil
    }
    #endif
}

#if os(iOS)
extension PDFZoomController: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}

/// 放在滚动内容的底下：找到外面的滚动视图，把捏合手势挂上去
private struct PDFZoomFinder: UIViewRepresentable {
    let controller: PDFZoomController

    func makeUIView(context: Context) -> Probe {
        let view = Probe()
        view.controller = controller
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: Probe, context: Context) {
        uiView.controller = controller
        uiView.find()
    }

    final class Probe: UIView {
        var controller: PDFZoomController?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            find()
        }

        func find() {
            var view = superview
            while let v = view, !(v is UIScrollView) { view = v.superview }
            if let scroll = view as? UIScrollView { controller?.attach(to: scroll) }
        }
    }
}

// MARK: - 放大以后的页面

/// 放大以后的一页：分成一小块一小块，只画屏幕上看得见的几块，按现在的大小画（字是清楚的）。
/// 整页按放大后的大小画成一张图的话，放大到 3 倍一页就要一百多 MB
private struct PDFTiledPage: UIViewRepresentable {
    let document: CGPDFDocument
    let index: Int

    func makeUIView(context: Context) -> TiledView {
        let view = TiledView()
        view.set(document.page(at: index + 1))
        return view
    }

    func updateUIView(_ uiView: TiledView, context: Context) {}

    final class TiledLayer: CATiledLayer {
        // 一块画好就摆上去，不淡入：下面垫着拉大的整页图，淡入时两层字叠在一起发虚
        override class func fadeDuration() -> CFTimeInterval { 0 }
    }

    final class TiledView: UIView {
        override class var layerClass: AnyClass { TiledLayer.self }

        private let lock = NSLock()
        private var page: CGPDFPage?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isOpaque = false
            backgroundColor = .clear
            isUserInteractionEnabled = false
            contentMode = .redraw
            if let tiled = layer as? CATiledLayer {
                tiled.tileSize = CGSize(width: 512, height: 512)
                tiled.levelsOfDetail = 1
            }
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func set(_ page: CGPDFPage?) {
            lock.lock()
            self.page = page
            lock.unlock()
            layer.setNeedsDisplay()
        }

        // 有这个空的方法，系统才会来调 draw(_:in:)
        override func draw(_ rect: CGRect) {}

        /// 在后台线程上一块一块地调
        override func draw(_ layer: CALayer, in ctx: CGContext) {
            lock.lock()
            let page = self.page
            lock.unlock()
            guard let page else { return }
            let size = layer.bounds.size
            let box = page.getBoxRect(.cropBox)
            let turned = (page.rotationAngle / 90) % 2 != 0
            let natural = turned ? CGSize(width: box.height, height: box.width) : box.size
            guard size.width > 1, size.height > 1, natural.width > 1, natural.height > 1 else { return }
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(ctx.boundingBoxOfClipPath)
            ctx.saveGState()
            // 页面的原点在左上角，PDF 在左下角：翻过来，再从 PDF 的点放大到屏幕上的大小
            ctx.translateBy(x: 0, y: size.height)
            ctx.scaleBy(x: size.width / natural.width, y: -size.height / natural.height)
            // 页面的旋转、裁剪框的位置（这个变换只会缩小不会放大，所以按原来的大小要，放大在上面做）
            ctx.concatenate(page.getDrawingTransform(.cropBox, rect: CGRect(origin: .zero, size: natural), rotate: 0, preserveAspectRatio: true))
            ctx.clip(to: box)
            ctx.interpolationQuality = .high
            ctx.drawPDFPage(page)
            ctx.restoreGState()
        }
    }
}
#else
private struct PDFZoomFinder: View {
    let controller: PDFZoomController
    var body: some View { Color.clear }
}
#endif

/// 一页 PDF 画成的图：按屏幕上的大小画（清楚），画好的记着；页面变宽变窄时先把旧图拉伸着，停下来再重画
private struct PDFPageImage: View {
    let source: PDFPageSource?
    let file: String
    let index: Int
    /// 摆多大
    let size: CGSize
    /// 按多宽来画（没放大时一页的宽度）：放大以后图只是拉大垫在下面，不按放大后的大小重画
    let renderWidth: CGFloat
    @State private var image: CGImage?
    @Environment(\.displayScale) private var displayScale

    /// 要画多少像素宽：取整到 16 的倍数，宽度差一两个点不重画；再宽也不超过 2200（一页图十几 MB）
    private var pixelWidth: Int {
        let raw = Int((renderWidth * displayScale / 16).rounded()) * 16
        return min(max(raw, 64), 2200)
    }

    var body: some View {
        ZStack {
            Color.white
            if let image {
                Image(decorative: image, scale: 1).resizable().interpolation(.high)
            } else {
                ProgressView()
            }
        }
        .frame(width: size.width, height: size.height)
        .task(id: "\(pixelWidth)-\(source == nil)") {
            guard let source, renderWidth > 1 else { return }
            let key = PDFPageImageCache.key(file: file, page: index, pixelWidth: pixelWidth)
            if let cached = PDFPageImageCache.image(key) {
                image = cached
                return
            }
            // 宽度还在变（收起、拉出左栏）或者正飞快地翻页：停一下再画，不白画
            try? await Task.sleep(nanoseconds: image == nil ? 30_000_000 : 250_000_000)
            guard !Task.isCancelled, let drawn = await source.image(page: index, pixelWidth: pixelWidth) else { return }
            PDFPageImageCache.store(drawn, key)
            if !Task.isCancelled { image = drawn }
        }
    }
}

/// 资料库一格里的缩略图：PDF 笔记上次看到的那一页（没看过就是第一页），连同这一页的底色
struct PDFNoteThumbnail: View {
    let doc: NoteDoc
    @State private var image: CGImage?

    var body: some View {
        ZStack {
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
                    .overlay(Rectangle().stroke(Color.secondary.opacity(0.25), lineWidth: 0.5))
                    .padding(12)
            } else {
                Image(systemName: "doc.text.image").font(.largeTitle).foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: doc.id) {
            guard let pdf = doc.pdf else { return }
            let saved = ReadingPosition.load(doc.id)?.item
            let index = pdf.pages.firstIndex { $0.id == saved } ?? 0
            let key = PDFPageImageCache.key(file: pdf.file, page: index, pixelWidth: 480)
            if let cached = PDFPageImageCache.image(key) {
                image = cached
                return
            }
            guard let drawn = await PDFPageSource(file: pdf.file).image(page: index, pixelWidth: 480) else { return }
            PDFPageImageCache.store(drawn, key)
            image = drawn
        }
    }
}
