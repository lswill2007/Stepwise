import SwiftUI

/// 直接导入的 PDF 笔记：原文件一页一页往下排，每一页上可以用笔写、画荧光笔。
/// 只有基础的书写工具（两支笔、荧光笔、橡皮、移动、撤销重做），没有“圈出来问”和别的 AI 功能
struct PDFNoteView: View {
    @EnvironmentObject var store: AppStore
    let noteID: UUID

    @StateObject private var ink = NotebookInk()
    @State private var source: PDFPageSource?
    /// 原文件找不到、打不开
    @State private var missing = false
    /// 先当作很窄：第一次排版不会把页面撑宽，量到实际宽度后再按实际排
    @State private var width: CGFloat = 0
    @State private var reading = Reading()
    @State private var showExport = false
    @Environment(\.scenePhase) private var scenePhase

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
                ScrollView {
                    LazyVStack(spacing: 14) {
                        if missing {
                            Label("找不到这篇笔记的 PDF 原文件（可能还没从 iCloud 下载完）。写过的笔迹还在。", systemImage: "exclamationmark.triangle")
                                .font(.callout).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        ForEach(Array(pdf.pages.enumerated()), id: \.element.id) { index, page in
                            pageView(page, index: index, count: pdf.pages.count, file: pdf.file)
                                .id(page.id)
                        }
                        // 给底部的工具条留位置
                        Color.clear.frame(height: 150)
                    }
                    .frame(width: max(columnWidth, 0))
                    .padding(.top, 20)
                    .frame(maxWidth: .infinity)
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
            // 页面变宽变窄，画布跟着整页缩放：逼屏幕上的画布重画一遍，笔迹不会缺一截
            .onChange(of: width) { ink.redrawAfterResize() }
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

    /// 一页显示多宽：占满页面，最宽 900（再宽字太大，一屏看不了几行）
    private var columnWidth: CGFloat {
        min(max(width - pagePadding * 2, 0), NotePDF.paperWidth * 1.25)
    }

    /// 纸（笔迹的坐标）缩放到页面上的比例
    private var paperScale: CGFloat { max(columnWidth / NotePDF.paperWidth, 0.05) }

    private func pageView(_ page: NotePDF.Page, index: Int, count: Int, file: String) -> some View {
        let size = CGSize(width: columnWidth, height: columnWidth * page.height / max(page.width, 1))
        return VStack(alignment: .trailing, spacing: 4) {
            ZStack(alignment: .topLeading) {
                PDFPageImage(source: source, file: file, index: index, size: size)
                if HandwritingModel.isAvailable {
                    PDFPageInk(model: ink.model(for: page.id), height: NotePDF.paperHeight(page))
                        .modifier(NotePaper(width: NotePDF.paperWidth, scale: paperScale))
                }
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .clipped()
            .overlay(Rectangle().stroke(Color.secondary.opacity(0.25), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.08), radius: 4, y: 1)
            Text("\(index + 1) / \(count)")
                .font(.caption2).monospacedDigit().foregroundStyle(.tertiary)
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

/// 一页上的画布：和这一页的纸一样大（纸的坐标），不跟着笔迹加长
private struct PDFPageInk: View {
    @ObservedObject var model: HandwritingModel
    let height: CGFloat

    var body: some View {
        NotebookCanvas(model: model, tools: model.tools)
            // “擦掉全部”以后换一块新画布（见 HandwritingModel.canvasGeneration）
            .id(model.canvasGeneration)
            .frame(width: NotePDF.paperWidth, height: height)
    }
}

/// 一页 PDF 画成的图：按屏幕上的大小画（清楚），画好的记着；页面变宽变窄时先把旧图拉伸着，停下来再重画
private struct PDFPageImage: View {
    let source: PDFPageSource?
    let file: String
    let index: Int
    let size: CGSize
    @State private var image: CGImage?
    @Environment(\.displayScale) private var displayScale

    /// 要画多少像素宽：取整到 16 的倍数，宽度差一两个点不重画；再宽也不超过 2200（一页图十几 MB）
    private var pixelWidth: Int {
        let raw = Int((size.width * displayScale / 16).rounded()) * 16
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
            guard let source, size.width > 1 else { return }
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
