import SwiftUI

/// 笔记本里每道题的手写区，按题目缓存：页面滚动回收视图时笔迹和高度都不丢
final class NotebookInk: ObservableObject {
    let tools = InkTools()
    private var models: [UUID: HandwritingModel] = [:]

    func model(for id: UUID) -> HandwritingModel {
        if let model = models[id] { return model }
        let model = HandwritingModel(questionID: id, tools: tools)
        models[id] = model
        return model
    }

    /// 笔记整页的涂鸦（页边、块和块之间的空白处），按笔记存
    func pageModel(for noteID: UUID) -> HandwritingModel {
        let model = model(for: noteID)
        model.pencilOnly = true
        return model
    }

    /// 存改过的笔迹。退到后台时 wait 为 true：等都写好再返回（之后可能被系统结束）；
    /// 离开页面、拉下控制中心时不用等：之后的读、写都排在同一条队列上，顺序不会乱，主线程不用卡着等编码写盘
    func saveAll(wait: Bool) {
        models.values.forEach { $0.saveIfChanged() }
        if wait { DrawingStore.flush() }
    }

    /// 已经建好的笔迹模型（没打开过的不新建）
    func existingModel(for id: UUID) -> HandwritingModel? { models[id] }

    private var pendingRedraw: DispatchWorkItem?

    /// 页面宽窄变了（收起、拉出左栏）：画布跟着正文一起缩放、挪位置，但画布本身留着不重建，
    /// PencilKit 常常只画出原来画过的那几块，文字上的笔迹缺一截。等宽度停下来，把屏幕上的画布都逼着重画一遍
    func redrawAfterResize() {
        pendingRedraw?.cancel()
        let work = DispatchWorkItem { [weak self] in
            #if os(iOS)
            // Mac 版没有 PencilKit 画布
            self?.models.values.compactMap(\.canvas).filter { $0.window != nil }.forEach { $0.refreshRendering() }
            #endif
        }
        pendingRedraw = work
        // 栏滑动时页面宽度先不变，滑完只变一次：不用等宽度再变，马上重画，免得截图拿掉以后字空一下
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03, execute: work)
    }
}

/// 做题的主界面：整个题集是一本可以一直往下写的笔记本。
/// 题目印在纸上，下面就是手写区；批改结果、提示写在页边，完整答案折叠在题目下方。
struct NotebookView: View {
    @EnvironmentObject var store: AppStore
    /// 题集；为 nil 时显示收藏
    let setID: UUID?

    struct Entry: Hashable {
        let setID: UUID
        let qID: UUID
    }

    /// 一道题在页面上的位置，和排它的时候页面多宽
    struct Placement: Equatable {
        var frame: CGRect
        var page: CGFloat
    }

    /// 要按住的一处：题目里的哪一点，按在屏幕上的哪条线上
    struct Anchor {
        var position: ReadingPosition
        /// 按在页面最顶上（导航栏下沿）；否则按在记“看到哪里”的那条线上
        var atTop: Bool
    }

    /// 各题在屏幕上的位置。滚动时每一帧都在变，不放进会刷新页面的状态里
    final class ScrollTracker {
        var frames: [UUID: CGRect] = [:]
        /// 各题的位置是第几次报上来的（越大越新）
        private var stamps: [UUID: Int] = [:]
        private var tick = 0

        /// 记下一道题刚报上来的位置
        func record(_ id: UUID, _ frame: CGRect) {
            tick += 1
            frames[id] = frame
            stamps[id] = tick
        }

        func forget(_ id: UUID) {
            frames[id] = nil
            stamps[id] = nil
        }

        // 滚出屏幕的题有时不报“消失”、也不再报位置，frames 里留下的还是它以前在屏幕上的位置。
        // 那条线正好落在这种旧位置里，就会认成正在看它：目录选到别的题，记下的位置也成了别的题，下次重排就跳过去。
        // 排好的页面上题和题不会叠在一起，所以两道题的位置叠着时，后报上来的那个才是现在的

        /// 这道题现在的位置；留下的是旧位置（有后来报的题叠在它上面）就当作量不到
        func frame(of id: UUID) -> CGRect? {
            guard let frame = frames[id], let stamp = stamps[id] else { return nil }
            let stale = frames.contains { other, rect in
                other != id && (stamps[other] ?? 0) > stamp && min(rect.maxY, frame.maxY) - max(rect.minY, frame.minY) > 1
            }
            return stale ? nil : frame
        }

        /// 那条线落在哪道题里；不在任何一道题里（题和题之间、第一题上面）就是线下面最近的那道
        func question(at line: CGFloat) -> UUID? {
            let inside = frames.filter { $0.value.minY <= line && $0.value.maxY > line }
            if let id = inside.max(by: { (stamps[$0.key] ?? 0) < (stamps[$1.key] ?? 0) })?.key { return id }
            return frames.filter { $0.value.minY > line && frame(of: $0.key) != nil }
                .min { $0.value.minY < $1.value.minY }?.key
        }

        /// 最近一次报给左边目录的题（或主动翻到的题）
        var reported: UUID?
        /// 主动翻页的动画期间不报
        var quietUntil = Date.distantPast
        /// 导航栏的高度
        var topInset: CGFloat = 0
        /// 刚打开时先翻到选中的那道题，翻完才开始报。
        /// 否则页面一排出来（第一题在最上面）就把“第一题”报上去，盖掉了要翻到的题，页面就停在第一题
        var ready = false
        /// 现在看到哪里（顶上那条线在哪道题的哪一段里），离开页面时存下来
        var position: ReadingPosition?
        /// 记下 position 时页面多宽。宽度不一样了说明题目正在重排（进出全屏、拉出收起左栏、转屏）：
        /// 这时要把原来看着的那一处按回去，不能拿新排版量出来的位置盖掉它。
        /// 和题目的位置一起量、一起报上来（见 Placement）：另外量的页面宽度可能晚一步才到
        var layoutWidth: CGFloat?
        /// 每道题里“作答”“批改”“笔记”几段的位置，从这道题的顶端算（只在重新排版时变，滚动时不变）。
        /// 题目滚出屏幕后也留着：再滚回来时排版没变就不会重新报
        var sections: [UUID: [QuestionSection: CGRect]] = [:]
        let restorer = ScrollRestorer()
        let autosave = PositionAutosave()
        /// 正在把哪一处按回去（见 hold）；按完为 nil
        var holding: Anchor?
        /// 主动翻了几次页（翻过去以后要不要再对一次顶端，看这期间有没有又翻去别处）
        var jump = 0
        /// 刚按回去的那一处，和按完时页面滚到哪里。之后页面没再滚过，下次重排还按它来，不重新量：
        /// 重排以后同一行上是哪些字、挨着哪一段都变了（宽的时候作答和批改还左右并排），重新量出来的不是原来那一处，
        /// 全屏、半屏来回切就回不到原位。clamped：页面已经到底、没对上，本来要对的是它
        var intent: (anchor: Anchor, offset: CGFloat, clamped: Bool)?
        /// 翻到某道题用。重排时要对的那道题被滚出屏幕收走了（量不到它的位置），先翻回它那里
        var proxy: ScrollViewProxy?
        /// 题目里有一段的位置要变了，传的是排它的时候页面多宽（做题页看是不是在重排）；变完以后（重新记看到哪里）
        var sectionWillChange: ((CGFloat) -> Void)?
        var sectionDidChange: (() -> Void)?

        /// 这道题从上到下各段现在在哪里（从题目顶端算）。canvasHeight：手写区的高度，没有手写区为 0
        func layout(of id: UUID, canvasHeight: CGFloat) -> [QuestionSection: CGRect] {
            guard let reported = sections[id], let work = reported[.work] else { return [:] }
            // 空的段（还没有批改结果、没记笔记）不算
            var all = reported.filter { $0.value.height > 1 }
            // 题目：从这道题的顶端到作答上面
            all[.head] = CGRect(x: 0, y: 0, width: work.width, height: max(0, work.minY))
            // 作答拆成手写区和它下面的打字框、按钮：手写区的高度不跟着页面宽窄变，下面那些会换行
            let canvas = min(max(0, canvasHeight), work.height)
            all[.canvas] = canvas > 1 ? CGRect(x: work.minX, y: work.minY, width: work.width, height: canvas) : nil
            all[.work] = work.height - canvas > 1
                ? CGRect(x: work.minX, y: work.minY + canvas, width: work.width, height: work.height - canvas) : nil
            return all
        }

        /// 离题目顶端 y 的那条线落在哪一段、这一段的几分之几处
        func locate(_ y: CGFloat, in item: UUID, canvasHeight: CGFloat) -> ReadingPosition {
            var position = ReadingPosition(item: item, y: y)
            let all = layout(of: item, canvasHeight: canvasHeight)
            guard !all.isEmpty else { return position }
            let order = QuestionSection.allCases
            // 线穿过的那一段；宽的时候作答和批改左右并排，先算左边的。
            // 落在两段之间的空隙、题目最底下的留白里：算它上面最近的那一段，另记过了段底多远
            let inside = order.first { all[$0].map { $0.minY <= y && y < $0.maxY } ?? false }
            let above = order.filter { all[$0].map { $0.maxY <= y } ?? false }
                .max { (all[$0]?.maxY ?? 0) < (all[$1]?.maxY ?? 0) }
            guard let section = inside ?? above, let rect = all[section] else {
                // 线还在这道题上面
                position.section = QuestionSection.head.rawValue
                position.part = 0
                position.past = y
                return position
            }
            position.section = section.rawValue
            if inside != nil {
                position.part = (y - rect.minY) / max(rect.height, 1)
            } else {
                position.part = 1
                position.past = y - rect.maxY
            }
            return position
        }

        /// 这个位置现在离题目顶端多远
        func offset(of position: ReadingPosition, canvasHeight: CGFloat) -> CGFloat {
            guard let item = position.item, let raw = position.section, let section = QuestionSection(rawValue: raw),
                  let part = position.part, let rect = layout(of: item, canvasHeight: canvasHeight)[section] else {
                return CGFloat(position.y)
            }
            return rect.minY + CGFloat(part) * rect.height + CGFloat(position.past ?? 0)
        }
    }

    @StateObject private var ink = NotebookInk()
    @State private var tracker = ScrollTracker()
    @State private var width: CGFloat = 800
    @State private var viewHeight: CGFloat = 0
    /// 最后一道题有多高：底下留够空白，翻到最后一道题时它也能到页面最顶上
    @State private var lastQuestionHeight: CGFloat = 0
    @State private var showSettings = false
    /// 收藏里显示的题：做对移出收藏后先留在页面上，免得正看着结果题目就消失了
    @State private var mistakeEntries: [Entry] = []
    @Environment(\.scenePhase) private var scenePhase

    private var entries: [Entry] {
        if let setID {
            return store.set(setID)?.questions.map { Entry(setID: setID, qID: $0.id) } ?? []
        }
        return mistakeEntries.filter { store.question($0.setID, $0.qID) != nil }
    }

    var body: some View {
        let items = entries
        // 不用 scrollPosition(id:)：它会在页面内容变高变矮（手写区自动加长、公式排好版、批改结果到了）时
        // 把“当前那道题”重新对齐到顶上，题目很长时它认的常常是下面一道，页面就突然跳到下面的答案。
        // 这里只在左边目录点题、点“下一题”时主动翻页；翻到哪道题由各题的位置算出来
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(items, id: \.qID) { entry in
                        QuestionBlock(setID: entry.setID, qID: entry.qID, model: ink.model(for: entry.qID),
                                      wide: width >= 760, mistakeMode: setID == nil,
                                      nextID: next(after: entry, in: items), tracker: tracker)
                            .id(entry.qID)
                            .onGeometryChange(for: CGFloat.self) { [last = items.last?.qID] in
                                entry.qID == last ? $0.size.height : -1
                            } action: { if $0 >= 0 { lastQuestionHeight = $0 } }
                            .onGeometryChange(for: Placement.self) {
                                Placement(frame: $0.frame(in: .named(Self.scrollSpace)),
                                          page: $0.bounds(of: .scrollView)?.width ?? 0)
                            } action: {
                                noteLayout(page: $0.page)
                                tracker.record(entry.qID, $0.frame)
                                reportScrolledQuestion()
                            }
                            .onDisappear { tracker.forget(entry.qID) }
                    }
                    // 给底部的工具条留位置；并且留够一屏减去最后一道题那么高：最后一道题很短时也能翻到页面最顶上
                    Color.clear.frame(height: max(110, viewHeight - lastQuestionHeight))
                }
                .findsScrollView(tracker.restorer)
                .padding(.horizontal, 28)
                .frame(maxWidth: 1100)
                .frame(maxWidth: .infinity)
            }
            .coordinateSpace(.named(Self.scrollSpace))
            // 页面从导航栏下面开始，翻到哪道题按导航栏下面那一条线算
            .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: { tracker.topInset = $0 }
            .onAppear {
                tracker.proxy = proxy
                tracker.sectionWillChange = { noteLayout(page: $0) }
                // 题目里的内容陆续排出来（公式、批改结果）：各段高度变了，同一条线落在哪一段要重新算
                tracker.sectionDidChange = { reportScrolledQuestion() }
                // 等页面排好版再翻到选中的题；上次就停在这道题，回到上次看到的地方
                DispatchQueue.main.async {
                    let target = store.selectedQuestionID
                    scroll(proxy, to: target, animated: false)
                    guard let saved = ReadingPosition.load(fileID), let target, saved.item == target else {
                        // 没有上次的位置：对到这道题的顶端
                        if let target { hold(Anchor(position: ReadingPosition(item: target), atTop: true)) } else { tracker.ready = true }
                        return
                    }
                    tracker.position = saved
                    hold(Anchor(position: saved, atTop: false))
                }
            }
            // 左边目录点了哪道题，就翻到哪道题（翻页时自己报上去的不算）
            .onChange(of: store.selectedQuestionID) {
                guard let id = store.selectedQuestionID, id != tracker.reported else { return }
                if tracker.restorer.restoring {
                    tracker.restorer.cancel()
                    tracker.ready = true
                }
                scroll(proxy, to: id, animated: true)
            }
        }
        .scrollDismissesKeyboard(.interactively)
        // 量的是外面给的宽度，不是里面内容的宽度：内容按上次量到的宽度排，页面变窄（左栏拉出来）时
        // 内容还是宽的，滚动视图跟着内容一样宽，量到的宽度就一直不变 —— 页面卡在原来的宽度，被挤出屏幕、整体歪到一边
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        .background(Ink.paper)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { viewHeight = $0 }
        // 收起、拉出左栏：手写区留着不重建，宽度停下来后逼画布重画一遍
        .onChange(of: width) {
            ink.redrawAfterResize()
            // 页面变宽变窄（进出全屏、拉出收起左栏）：题目重新排版，顶上还是原来看着的那一处。
            // 一般题目的位置先报上来、在 noteLayout 里就按住了；这里是没报上来时的后手
            if tracker.ready { holdThroughReflow() }
        }
        .overlay { InkOptionsDismissLayer(tools: ink.tools) }
        .overlay(alignment: .bottom) {
            if HandwritingModel.isAvailable && !items.isEmpty {
                // 不跟着键盘往上挪：键盘弹出的那一下它会被顶到输入框上面，双击输入框的第二下正好点到工具上
                InkPalette(tools: ink.tools)
                    .ignoresSafeArea(.keyboard, edges: .bottom)
            }
        }
        .overlay {
            // 说明文字在左边的收藏列表里，这里只留标题
            if items.isEmpty && setID == nil {
                ContentUnavailableView("还没有收藏的题目", systemImage: "star")
            }
        }
        .navigationTitle(setID.flatMap { store.set($0)?.title } ?? L("收藏"))
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                TopBarClock()
                Button {
                    store.setFullScreen(!store.isFullScreen)
                } label: {
                    Label(store.isFullScreen ? L("退出全屏") : L("全屏做题"),
                          systemImage: store.isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                }
                ModelMenu { showSettings = true }
            }
        }
        .sheet(isPresented: $showSettings) { SettingsView() }
        .onAppear {
            if setID == nil {
                mistakeEntries = store.starredEntries.map { Entry(setID: $0.setID, qID: $0.question.id) }
            }
        }
        // 新加入收藏的题接在后面
        // 只有收藏才算（每次刷新都要把所有题集翻一遍再排序）
        .onChange(of: setID == nil ? store.starredEntries.map(\.question.id) : []) {
            guard setID == nil else { return }
            for entry in store.starredEntries where !mistakeEntries.contains(where: { $0.qID == entry.question.id }) {
                mistakeEntries.append(Entry(setID: entry.setID, qID: entry.question.id))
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
            // 这两样里装着这一页自己，不放掉的话离开以后整页都留在内存里
            tracker.sectionWillChange = nil
            tracker.sectionDidChange = nil
            tracker.proxy = nil
        }
    }

    private static let scrollSpace = "notebookScroll"
    /// 页面最顶上（导航栏下沿）。滚动视图的坐标从导航栏下沿算起
    private static let topLine: CGFloat = 0
    /// 翻到哪道题按导航栏下面多远的一条线算：翻到某道题时题目顶端正好在导航栏下沿，线再往下一点，免得算成上一道
    private static let lineBelowBar: CGFloat = 80

    /// 位置按题集记；收藏用它固定的 id
    private var fileID: UUID { setID ?? AppStore.mistakeBookID }

    private func savePosition() {
        if let position = tracker.position { ReadingPosition.save(position, for: fileID) }
    }

    /// 把这一处按回去，等排版稳定下来；这期间不报题、不记新位置
    private func hold(_ anchor: Anchor, eager: Bool = false) {
        guard let item = anchor.position.item else { return }
        tracker.holding = anchor
        tracker.ready = false
        tracker.quietUntil = .distantFuture
        tracker.restorer.restore(eager: eager) { [tracker, ink] in
            // 量不到要对的那道题：它被滚出屏幕收走了（重排、内容排好以后页面短了一大截，
            // 原来的滚动位置已经在内容外面，屏幕上一片空白）。先翻回它那里，下一次再对准
            if tracker.frame(of: item) == nil { tracker.proxy?.scrollTo(item, anchor: .top) }
            return Self.gap(to: anchor, tracker, ink)
        } done: {
            tracker.holding = nil
            // 只记重排时按住的（页面最顶上的那一处）；打开题集回到上次位置时按的是另一条线，之后重排不沿用
            tracker.intent = !anchor.atTop ? nil : tracker.restorer.offset.map {
                (anchor, $0, clamped: abs(Self.gap(to: anchor, tracker, ink) ?? 0) > 1)
            }
            tracker.quietUntil = Date()
            tracker.ready = true
            reportScrolledQuestion()
        }
    }

    /// 还要往下滚多少，这一处才回到它的那条线上；量不到这道题（还没排出来、被收走了）为 nil
    private static func gap(to anchor: Anchor, _ tracker: ScrollTracker, _ ink: NotebookInk) -> CGFloat? {
        guard let item = anchor.position.item else { return nil }
        let line = anchor.atTop ? topLine : tracker.topInset + lineBelowBar
        return tracker.frame(of: item).map {
            tracker.offset(of: anchor.position, canvasHeight: canvasHeight(item, ink)) - (line - $0.minY)
        }
    }

    /// 页面最顶上现在是哪道题的哪一处
    private func topAnchor() -> Anchor? {
        guard let item = tracker.question(at: Self.topLine), let frame = tracker.frames[item] else { return nil }
        return Anchor(position: tracker.locate(Self.topLine - frame.minY, in: item, canvasHeight: Self.canvasHeight(item, ink)),
                      atTop: true)
    }

    /// 刚按回去的那一处还算不算数：之后页面没再滚过，它也还在原来那条线上（到底了没对上的不看这一条）
    private func intentHolds() -> Bool {
        guard let intent = tracker.intent, let offset = tracker.restorer.offset, abs(offset - intent.offset) < 1 else { return false }
        return intent.clamped || abs(Self.gap(to: intent.anchor, tracker, ink) ?? .infinity) < 1
    }

    /// 页面要重排了（变宽变窄）：把顶上看着的那一处按住。
    /// 正在按着的接着按（排版又变了一次）；刚按过、之后没滚动过的还按原来那一处；否则按现在页面最顶上的那一处
    private func holdThroughReflow() {
        if let anchor = tracker.holding ?? (intentHolds() ? tracker.intent?.anchor : nil) ?? topAnchor() {
            hold(anchor, eager: true)
        }
    }

    /// 这道题手写区的高度（没有手写区、还没打开过为 0）
    private static func canvasHeight(_ id: UUID, _ ink: NotebookInk) -> CGFloat {
        guard HandwritingModel.isAvailable else { return 0 }
        return ink.existingModel(for: id)?.height ?? 0
    }

    /// 主动翻到某道题。翻页动画经过的题不报给左边目录，免得目录跟着闪
    private func scroll(_ proxy: ScrollViewProxy, to id: UUID?, animated: Bool) {
        guard let id else { return }
        tracker.reported = id
        tracker.intent = nil
        tracker.quietUntil = Date().addingTimeInterval(animated ? 0.6 : 0.2)
        tracker.jump += 1
        if animated {
            withAnimation(.easeInOut(duration: 0.3)) { proxy.scrollTo(id, anchor: .top) }
            settle(on: id, after: 0.36)
        } else {
            proxy.scrollTo(id, anchor: .top)
        }
    }

    /// 翻过去以后把这道题的顶端对到页面最顶上。scrollTo 只是大概：题目是用到才排的，没排出来的题高度是估的，
    /// 上面的内容一排出来（或者比估的高、矮），停下来的地方就离题目顶端差一截，上一题的尾巴还露着
    private func settle(on id: UUID, after delay: Double) {
        let jump = tracker.jump
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [tracker] in
            // 这期间又翻去了别的题、页面已经离开、正在按别的位置：不管
            guard jump == tracker.jump, tracker.proxy != nil, !tracker.restorer.restoring else { return }
            hold(Anchor(position: ReadingPosition(item: id), atTop: true))
        }
    }

    /// 题目、题目里的一段报位置时先过这里（在记下它的新位置之前）。
    /// 页面的宽度变了：题目在重排。各题的高度都变了，原来的滚动位置上已经是别的内容，
    /// 把原来顶上看着的那一处按回去，不拿新排版量到的当成新位置。
    /// 这是新排版报上来的第一个位置，记着的各题、各段都还是重排之前的，正好用来量“原来顶上是哪一处”
    /// - Parameter page: 刚报上来的这一项是按页面多宽排的
    private func noteLayout(page: CGFloat) {
        guard page > 0 else { return }
        let last = tracker.layoutWidth
        tracker.layoutWidth = page
        if let last, abs(last - page) > 0.5 { holdThroughReflow() }
    }

    /// 翻到哪道题，左边目录就跟着选中哪道题：页面顶上那一条线落在哪道题里就是哪道
    private func reportScrolledQuestion() {
        guard tracker.ready else { return }
        let line = tracker.topInset + Self.lineBelowBar
        let current = tracker.question(at: line)
        // 翻页动画期间也记：动画停下来以后不会再报位置
        if let current, let frame = tracker.frames[current] {
            tracker.position = tracker.locate(line - frame.minY, in: current, canvasHeight: Self.canvasHeight(current, ink))
            tracker.autosave.changed(fileID) { [tracker] in tracker.position }
        }
        // 页面滚过了、内容变了：刚按回去的那一处不算数了
        if tracker.intent != nil, !intentHolds() { tracker.intent = nil }
        guard Date() >= tracker.quietUntil, let current, current != tracker.reported else { return }
        tracker.reported = current
        if store.selectedQuestionID != current { store.selectedQuestionID = current }
    }

    /// 做对后“下一题”跳到哪里：题集里是下一道没做完的题，收藏里是下一道错题
    private func next(after entry: Entry, in items: [Entry]) -> UUID? {
        if let setID { return store.nextQuestion(after: entry.qID, in: setID) }
        guard let i = items.firstIndex(of: entry), i + 1 < items.count else { return nil }
        return items[i + 1].qID
    }
}

// MARK: - 一道题

/// 一道题从上到下的几段。做题页记“看到哪里”记到段里：页面变宽变窄时各段的高度变得不一样，
/// 记到段里，重排以后顶上还是原来那一处
enum QuestionSection: Int, CaseIterable {
    /// 题号、题干、题目、图
    case head
    /// 手写区
    case canvas
    /// 手写区下面的打字框、按钮（报上来的是整个作答，连手写区在内，用的时候再拆开，见 ScrollTracker.layout）
    case work
    /// 批改结果、提示、答案（窄的时候在作答下面，宽的时候在右边页边）
    case margin
    /// 题目下面记的笔记
    case notes
}

private extension View {
    /// 把这一段在题目里的位置报给做题页
    func reportsSection(_ section: QuestionSection, of id: UUID, to tracker: NotebookView.ScrollTracker?,
                        in space: String) -> some View {
        onGeometryChange(for: NotebookView.Placement.self) {
            NotebookView.Placement(frame: $0.frame(in: .named(space)), page: $0.bounds(of: .scrollView)?.width ?? 0)
        } action: {
            // 先让做题页看是不是在重排（要用重排之前记的位置），再记下新的
            tracker?.sectionWillChange?($0.page)
            tracker?.sections[id, default: [:]][section] = $0.frame
            tracker?.sectionDidChange?()
        }
    }
}

/// 题目贴在页面顶上。
///
/// 手写区写长了以后，题目滚出屏幕，要来回滚着看题。题目这一段（题号、题干、题目、图）滚到页面顶上就停在那里，
/// 下面的手写区、批改接着往上滚，从它后面过去；这道题快滚完时题目再跟着一起滚走，换下一道题的题目贴上来。
/// 只挪画出来的位置（visualEffect），排版不变：滚动时不刷新页面，记“看到哪里”的位置也不受影响。
/// 只要下面还剩得出写字的地方（writeRoom）就整道贴着，一行也不切；再长才把最上面的一截滚出去、
/// 留下面尽量多的一截贴着（切掉的那一截在导航栏后面，看着像被标题挡住，所以能不切就不切）。往上滚还是能看到整道题
enum QuestionPin {
    static let padTop: CGFloat = 10
    static let padBottom: CGFloat = 12
    /// 垫的纸左右多出来一点：盖住手写区的边框
    static let sideBleed: CGFloat = 16
    /// 贴着的题目下面至少给手写区留这么高：这个高度和屏幕高度的 writeShare，取大的
    static let writeRoom: CGFloat = 240
    static let writeShare: CGFloat = 1.0 / 3
    /// 贴着的题目下面至少还露出这道题这么高，再少就跟着滚走
    static let keepBelow: CGFloat = 90
    /// 盖在切掉的那一截上面的纸有多高（导航栏连同状态栏不到这么高）
    static let coverHeight: CGFloat = 240

    struct Placement {
        /// 题目这一段要往下挪多少才贴在顶上；没滚到顶、不用贴时为 0
        var offset: CGFloat = 0
        /// 贴着的时候上面切掉多高（太长的题目）；整道贴着为 0
        var cut: CGFloat = 0
        var pinned: Bool { offset > 0 }
    }

    /// - Parameter blockHeight: 这道题整块多高
    static func place(_ proxy: GeometryProxy, blockHeight: CGFloat, space: String) -> Placement {
        // 页面看得见的那一块（导航栏下面）在题目这一段自己的坐标里的位置
        guard let view = proxy.bounds(of: .scrollView), view.height > 0, blockHeight > 0 else { return Placement() }
        let height = proxy.size.height
        // 贴着的题目最多这么高；更高的：最上面超出的一截照常滚出去，剩下的贴着
        let limit = max(140, view.height - max(writeRoom, view.height * writeShare))
        let cut = max(0, height - limit)
        let travel = view.minY - cut
        guard travel > 0 else { return Placement() }
        let room = blockHeight - proxy.frame(in: .named(space)).maxY - keepBelow
        return Placement(offset: max(0, min(travel, room)), cut: cut)
    }
}

struct QuestionBlock: View {
    @EnvironmentObject var store: AppStore
    let setID: UUID
    let qID: UUID
    @ObservedObject var model: HandwritingModel
    /// 页面够宽时批改结果写在右边页边，否则写在手写区下面
    let wide: Bool
    let mistakeMode: Bool
    let nextID: UUID?
    /// 做题页：各段的位置报给它，用来记看到哪里（笔记里的练习题不用）
    var tracker: NotebookView.ScrollTracker?
    /// 夹在笔记里的练习纸上（底色比页面深一点）
    var inCard = false

    /// 这道题自己的坐标（各段的位置从题目顶端算）
    private static let space = "questionBlock"

    @State private var draft = ""
    @State private var loaded = false
    @State private var draftSaveTask: Task<Void, Never>?
    @State private var editing = false
    @State private var showHistory = false
    @State private var confirmReset = false
    @State private var confirmClearInk = false
    @State private var showAsk = false
    @State private var askText = ""
    /// 页边选中的批注；nil 表示最新一条
    @State private var selectedNote: UUID?
    /// 圈选提问的弹窗。等圈的那一笔抬起来再弹出，否则会被同一次触摸关掉
    @State private var showStepAsk = false
    /// 完整答案放大到题目下方（全宽显示），不放在页边
    @AppStorage("solutionBelow") private var solutionBelow = false
    /// 停笔多久（分钟）后提醒可以看下一步；0 表示不提醒
    @AppStorage(NextStepNudge.storageKey) private var nudgeMinutes = NextStepNudge.defaultMinutes
    @Environment(\.scenePhase) private var scenePhase
    /// 上次写字、打字或收到回复的时间。不放进 @State 的值里：写字时每一笔都会改它，放进去整道题会跟着重算
    @State private var activity = ActivityClock()
    /// 停笔太久：在按钮下面提醒可以让 AI 写出下一步
    @State private var showNudge = false
    /// 手写作答时点了“键盘”：打字框先显示出来（设置里没打开“键盘作答”也能打字）
    @State private var showTyping = false
    /// 打字框正在输入（键盘开着）
    @FocusState private var typing: Bool

    /// 完整答案放在页边：页面够宽、且没有选择放大到题目下方
    private var solutionInMargin: Bool { wide && !solutionBelow }

    /// 这道题整块多高：题目贴在顶上时最多跟到这道题快滚完
    @State private var blockHeight: CGFloat = 0

    /// 题目贴在顶上时垫在后面的纸：挡住从下面滚过去的手写区；没贴着时看不见。
    /// 往上多铺一截，导航栏后面也不透出滚过去的字（那一截不挡触摸）
    private var pinBackdrop: some View {
        Color.clear
            .overlay {
                ZStack(alignment: .bottom) {
                    Ink.paper
                    if inCard { Color.secondary.opacity(0.04) }
                    Rectangle().fill(Color.secondary.opacity(0.22)).frame(height: 1)
                }
                .overlay(alignment: .top) {
                    ZStack {
                        Ink.paper
                        if inCard { Color.secondary.opacity(0.04) }
                    }
                    .frame(height: 240)
                    .offset(y: -240)
                    .allowsHitTesting(false)
                }
                .padding(.horizontal, -QuestionPin.sideBleed)
            }
            .visualEffect { [blockHeight] content, proxy in
                let pin = QuestionPin.place(proxy, blockHeight: blockHeight, space: Self.space)
                return content.offset(y: pin.offset).opacity(pin.pinned ? 1 : 0)
            }
    }

    /// 太长的题目贴着时，上面切掉的那一截正好在导航栏后面：导航栏是半透明的，切掉的题目会从标题后面透出来，
    /// 看着像题目被标题挡住了。在切口上面盖一张纸，导航栏后面就是干净的纸色，和不长的题目贴着时一样
    private var pinCover: some View {
        Color.clear
            .overlay(alignment: .top) {
                ZStack {
                    Ink.paper
                    if inCard { Color.secondary.opacity(0.04) }
                }
                .frame(height: QuestionPin.coverHeight)
                .padding(.horizontal, -QuestionPin.sideBleed)
                .offset(y: -QuestionPin.coverHeight)
            }
            .allowsHitTesting(false)
            .visualEffect { [blockHeight] content, proxy in
                let pin = QuestionPin.place(proxy, blockHeight: blockHeight, space: Self.space)
                // 跟着题目一起挪，盖在切口（离题目顶端 cut）上面
                return content.offset(y: pin.offset + pin.cut).opacity(pin.pinned && pin.cut > 0 ? 1 : 0)
            }
    }

    var body: some View {
        if let q = store.question(setID, qID) {
            VStack(alignment: .leading, spacing: 14) {
                // 题号、题干、题目、图：往下滚着写的时候贴在页面顶上，不用来回滚着看题（见 QuestionPin）
                VStack(alignment: .leading, spacing: 14) {
                    header(q)
                    // 几道题共用的题干：排在这一问上面；上一题就是同一段题干时先收起，点一下展开
                    if let stem = q.stem, !stem.isEmpty {
                        SharedStemView(stem: stem, repeated: stemRepeats(q))
                    }
                    RichText(q.content, scale: 1.08)
                    ForEach(q.imageIDs, id: \.self) { id in
                        StoredImage(id: id, maxHeight: 420)
                    }
                    // 在“有疑问”里补充的、题目原文没有的条件：一直列在题目下面，批改都按它来
                    if let given = q.supplements, !given.isEmpty {
                        SupplementList(items: given) { store.removeSupplement(setID, qID, $0) }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, QuestionPin.padTop)
                .padding(.bottom, QuestionPin.padBottom)
                .visualEffect { [blockHeight] content, proxy in
                    content.offset(y: QuestionPin.place(proxy, blockHeight: blockHeight, space: Self.space).offset)
                }
                // 垫的纸放在挪位置的外面、自己跟着挪：放在里面的话它量到的是挪过以后的位置，以为没贴着
                .background { pinBackdrop }
                .overlay { pinCover }
                // 贴在顶上时四周留的边不占排版的位置
                .padding(.top, -QuestionPin.padTop)
                .padding(.bottom, -QuestionPin.padBottom)
                // 盖在手写区、页边上面
                .zIndex(1)
                if mistakeMode { reviewLine(q) }

                // 手写区和按钮在左，批改结果写在右边页边；页面窄时批改结果排在按钮下面
                let work = VStack(alignment: .leading, spacing: 12) {
                    writingArea(q)
                    actionRow(q)
                    if showNudge && q.status != .passed && !store.isBusy(qID) {
                        nextStepNudge(q)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                    // 做错了或者不会：笔记里有相关的知识点，先引导去看笔记
                    if q.status != .passed, let guide = store.noteGuides[qID] {
                        NoteGuideBanner(guide: guide)
                    }
                }
                // 宽窄只换排法（左右 / 上下），不换分支：换分支会把手写区（PencilKit 画布）和页边（排版的网页）整个重建，
                // 收起、拉出左栏时页面宽度跨过分界线，滑的时候就卡一下
                let arrange = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: 18))
                                   : AnyLayout(VStackLayout(alignment: .leading, spacing: 14))
                arrange {
                    work
                        .reportsSection(.work, of: qID, to: tracker, in: Self.space)
                    MarginNotes(setID: setID, qID: qID, mistakeMode: mistakeMode, wide: wide,
                                selection: $selectedNote, onSelect: showAskRegion)
                        .frame(width: wide ? 290 : nil)
                        .reportsSection(.margin, of: qID, to: tracker, in: Self.space)
                }

                QuestionNotes(setID: setID, qID: qID, wide: wide)
                    .reportsSection(.notes, of: qID, to: tracker, in: Self.space)
            }
            .padding(.vertical, 28)
            .coordinateSpace(.named(Self.space))
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { blockHeight = $0 }
            .overlay(alignment: .bottom) {
                // 题与题之间的分隔线，像笔记本上画的横线
                Rectangle().fill(Color.secondary.opacity(0.2)).frame(height: 1)
            }
            .onAppear { onAppear(q) }
            #if os(iOS)
            // 开始写这道题时先和检查用的服务商建好连接，写完点“检查”时不用再等握手
            .onReceive(model.tools.writingBegan) {
                store.warmUpGrading()
                noteActivity()
            }
            #endif
            // 停笔太久就提醒可以看下一步：每隔一会儿看一眼离上次动笔过了多久
            .task(id: nudgeMinutes) {
                activity.touch()
                guard nudgeMinutes > 0 else { showNudge = false; return }
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 10_000_000_000)
                    guard !Task.isCancelled else { return }
                    checkIdle()
                }
            }
            .onChange(of: scenePhase) { noteActivity() }
            .onChange(of: store.selectedQuestionID) { noteActivity() }
            .onChange(of: q.messages.count) { noteActivity() }
            .onDisappear {
                saveDraft()
                model.saveNow()
            }
            // 圈选提问的回答刚到：在手写区上标出问的是哪里。
            // 只看最新一条消息，答案换位置等原因让页边改选了别的批注时不弹出蓝框
            .onChange(of: q.messages.last?.id) { _, _ in
                if let last = q.messages.last, last.role == .assistant { showAskRegion(last) }
            }
            // 打字停顿 1 秒自动保存
            .onChange(of: draft) {
                noteActivity()
                draftSaveTask?.cancel()
                draftSaveTask = Task {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    guard !Task.isCancelled else { return }
                    saveDraft()
                }
            }
            .sheet(isPresented: $editing) { EditQuestionView(setID: setID, qID: qID) }
            .sheet(isPresented: $showHistory) { QuestionHistoryView(setID: setID, qID: qID) }
        }
    }

    private func onAppear(_ q: Question) {
        if !loaded {
            draft = q.draftAnswer
            loaded = true
        }
        // 趁做题的时间在后台把答案解出来，点批改时只需对答案
        if !q.status.isDone { store.presolve(setID, [qID]) }
    }

    // MARK: 题头

    private func header(_ q: Question) -> some View {
        HStack(spacing: 8) {
            Text("第 \(q.label) 题").font(.title3.bold())
            StatusPill(status: q.status)
            if q.isGenerated {
                Text("变式题").font(.caption).foregroundStyle(.secondary)
            }
            if mistakeMode, let title = store.set(setID)?.title {
                Text(title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { store.toggleStar(setID, qID) }
            } label: {
                Label(q.isStarred ? L("已收藏") : L("收藏"), systemImage: q.isStarred ? "star.fill" : "star")
                    .font(.callout)
                    .foregroundStyle(q.isStarred ? Ink.star : Color.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(q.isStarred ? L("取消收藏") : L("收藏"))
            Menu {
                // 做完之后的快捷操作（出新题、总结技巧……）收在这里，页面上只留批改、提示、看答案
                if q.status.isDone {
                    Section("做完之后") {
                        ForEach(store.followUps.filter { !$0.title.isEmpty && !$0.prompt.isEmpty }) { action in
                            Button(action.title) {
                                store.sendChat(setID, qID, text: action.prompt, makesQuestion: action.makesQuestion)
                            }
                        }
                        Button("提问…") { showAsk = true }
                    }
                    .disabled(store.isBusy(qID))
                }
                Button("编辑题目", systemImage: "square.and.pencil") { editing = true }
                Button("完整记录", systemImage: "clock.arrow.circlepath") { showHistory = true }
                    .disabled(q.messages.isEmpty && (q.previousAttempts ?? []).isEmpty)
                Button("清空这道题重做", systemImage: "arrow.counterclockwise", role: .destructive) { confirmReset = true }
            } label: {
                Image(systemName: "ellipsis").font(.title3).foregroundStyle(.secondary)
                    .frame(width: 32, height: 32)
            }
            .accessibilityLabel("这道题的更多操作")
            .popover(isPresented: $showAsk) { askPopover }
            // 确认框挂在按钮上：iPad 上它是从挂着的那个视图弹出来的，挂在整道题上会弹到很远的地方
            .confirmationDialog("清空这道题的作答、检查记录和手写，重新开始？", isPresented: $confirmReset, titleVisibility: .visible) {
                Button("清空并重做", role: .destructive) {
                    store.resetQuestion(setID, qID)
                    draft = ""
                    model.clear()
                }
            }
        }
    }

    /// 收藏里：做过的题可以重新练习
    @ViewBuilder
    private func reviewLine(_ q: Question) -> some View {
        if q.status.isDone {
            HStack(spacing: 12) {
                Label("可以重新练一遍，之前的作答会收起来留着", systemImage: "arrow.counterclockwise")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button {
                    withAnimation { store.startReview(setID, qID) }
                    draft = ""
                    model.clear()
                } label: {
                    Label("重新练习", systemImage: "play.fill")
                }
                .buttonStyle(.bordered)
            }
        }
    }

    // MARK: 手写区

    private func writingArea(_ q: Question) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if HandwritingModel.isAvailable {
                NotebookCanvas(model: model, tools: model.tools)
                    // “擦掉全部”以后换一块新画布（见 HandwritingModel.canvasGeneration）
                    .id(model.canvasGeneration)
                    .frame(height: model.height)
                    .background(RuledPaper())
                    // 批改标出的错误行、圈选提问圈住的地方
                    .overlay { annotations(q) }
                    .onAppear { model.onEraserTouch = { eraserTouched($0) } }
                    .overlay(alignment: .topLeading) { askAnchor }
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.secondary.opacity(0.2)))
                    // 写字时自动加长不加动画：画布大小在动的时候正在写的一笔会断

                HStack(spacing: 16) {
                    Button {
                        // 不加动画：画布大小在动的那零点几秒里落下的一笔，PencilKit 整笔都不认（写了等于没写）
                        model.addSpace()
                    } label: { Label("加长", systemImage: "arrow.down.to.line") }
                    // 手写也随时能打字：点一下打字框出现、键盘弹出；再点一下收起键盘
                    Button { toggleKeyboard() } label: {
                        Label(typing ? L("收起键盘") : L("键盘"),
                              systemImage: typing ? "keyboard.chevron.compact.down" : "keyboard")
                    }
                    Spacer()
                    Button(role: .destructive) { confirmClearInk = true } label: { Label("擦掉全部", systemImage: "trash") }
                        .disabled(model.isEmpty)
                        .confirmationDialog("擦掉这道题的全部手写？", isPresented: $confirmClearInk, titleVisibility: .visible) {
                            Button("全部擦掉", role: .destructive) { clearAll() }
                        }
                }
                .font(.caption)
                .buttonStyle(.borderless)
            }

            // 打字作答默认隐藏；以前打过的字仍然显示，不会丢
            if showsTypingField {
                TextField(model.isEmpty ? L("在这里打字作答…") : L("可以补充文字说明（可选）"), text: $draft, axis: .vertical)
                    .lineLimit(1...8)
                    .focused($typing)
                    .padding(10)
                    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                if draft.contains("$") || draft.contains("\\(") {
                    RichText(draft, scale: 0.95, remember: false)
                        .padding(8)
                        .background(Color.secondary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                }
            }
        }
        .frame(maxWidth: .infinity)
        // 点“键盘”临时显示的打字框：收起键盘时什么都没打，就再藏起来
        .onChange(of: typing) {
            if !typing && draft.isEmpty { showTyping = false }
        }
    }

    /// 上一道题用的也是这段题干（收藏里的题不挨着，不算）
    private func stemRepeats(_ q: Question) -> Bool {
        guard !mistakeMode, let group = q.stemGroup, let questions = store.set(setID)?.questions,
              let index = questions.firstIndex(where: { $0.id == qID }), index > 0 else { return false }
        return questions[index - 1].stemGroup == group
    }

    /// 打字框默认隐藏（手写作答）；设置里打开了“键盘作答”、点了“键盘”、或者以前打过字（不会丢）时显示
    private var showsTypingField: Bool {
        store.keyboardAnswer || !HandwritingModel.isAvailable || !draft.isEmpty || showTyping
    }

    /// 手写区下面的“键盘”按钮：弹出键盘打字；键盘开着时收起
    private func toggleKeyboard() {
        if typing {
            // 打字框有光标、屏幕键盘却没出来（刚用过笔时系统只给一条小工具条）：把键盘要出来，不是收起
            if KeyboardSummon.summonCurrentIfHeldBack() { return }
            typing = false
            return
        }
        let wasShown = showsTypingField
        showTyping = true
        // 用笔点的这一下，系统默认不弹屏幕键盘：明确告诉它要
        KeyboardSummon.summonNextFocus()
        // 打字框刚显示出来的那一下还不能聚焦，等它排进页面
        DispatchQueue.main.asyncAfter(deadline: .now() + (wasShown ? 0 : 0.1)) { typing = true }
    }

    /// 画在手写区上的标注：这一轮批改标出的错误行（红色波浪线），选中的圈选提问圈住的地方（蓝框）
    private func annotations(_ q: Question) -> some View {
        let items = MarginNotes.items(q, solutionInMargin: solutionInMargin)
        let verdict = items.last { $0.kind == .verdictWrong || $0.kind == .verdictCorrect }
        let marks = verdict.map(Self.visibleMarks) ?? []
        var region = model.circledRegion
        // 问过的地方：继续写字后就不再标出，免得蓝框挡着书写
        if region == nil, model.askRegionVisible, store.pending[qID]?.inMargin == true {
            region = q.messages.last { $0.role == .user && $0.region != nil }?.region?.rect
        }
        if region == nil, model.askRegionVisible, let selected = MarginNotes.selected(items, selectedNote), selected.kind == .chat {
            region = selected.region?.rect
        }
        return InkAnnotations(marks: marks, region: region, span: { model.inkSpan(inRow: $0, part: $1) })
            // 手写纸一直是白的，批注用浅色模式的红笔、蓝笔
            .environment(\.colorScheme, .light)
    }

    /// 手写区上还要画的批注：答错时的标注里没被橡皮擦掉的，序号保持原来的
    static func visibleMarks(_ verdict: ChatMessage) -> [InkAnnotations.Numbered] {
        guard verdict.kind == .verdictWrong else { return [] }
        let erased = Set(verdict.erasedMarks ?? [])
        return (verdict.marks ?? []).enumerated().compactMap { i, mark in
            erased.contains(i) ? nil : InkAnnotations.Numbered(index: i, mark: mark)
        }
    }

    /// 橡皮擦经过批注所在的那一行（波浪线、序号、短评）：擦掉这一处批注；经过圈选提问的蓝框：藏起蓝框
    private func eraserTouched(_ point: CGPoint) {
        guard let q = store.question(setID, qID) else { return }
        let items = MarginNotes.items(q, solutionInMargin: solutionInMargin)
        if model.askRegionVisible, let selected = MarginNotes.selected(items, selectedNote),
           let region = selected.region?.rect, region.insetBy(dx: -12, dy: -12).contains(point) {
            model.askRegionVisible = false
        }
        guard let verdict = items.last(where: { $0.kind == .verdictWrong || $0.kind == .verdictCorrect }) else { return }
        let spacing = RuledPaper.lineSpacing
        let hit = Self.visibleMarks(verdict).filter { item in
            let top = RuledPaper.top(ofRow: item.mark.line)
            // 这一行和它下面的波浪线
            guard point.y >= top - 4 && point.y <= top + spacing + 12 else { return false }
            // 分栏写时只标了这一行的一块：橡皮擦到这一块才算，擦旁边那一栏的字不动它
            guard item.mark.part != nil, let range = model.inkSpan(inRow: item.mark.line, part: item.mark.part) else { return true }
            return point.x >= range.lowerBound - 40 && point.x <= range.upperBound + 40
        }
        guard !hit.isEmpty else { return }
        store.mutate(setID, qID) { q in
            guard let i = q.messages.firstIndex(where: { $0.id == verdict.id }) else { return }
            q.messages[i].erasedMarks = Array(Set(q.messages[i].erasedMarks ?? []).union(hit.map(\.index))).sorted()
        }
    }

    /// 擦掉全部：手写和批改标注一起擦掉
    private func clearAll() {
        model.clear()
        model.askRegionVisible = false
        guard let q = store.question(setID, qID),
              let verdict = MarginNotes.items(q, solutionInMargin: solutionInMargin)
                .last(where: { $0.kind == .verdictWrong }), let marks = verdict.marks, !marks.isEmpty else { return }
        store.mutate(setID, qID) { q in
            guard let i = q.messages.firstIndex(where: { $0.id == verdict.id }) else { return }
            q.messages[i].erasedMarks = Array(marks.indices)
        }
    }

    /// 选中页边的圈选提问时，重新在手写区上标出问的是哪里
    private func showAskRegion(_ note: ChatMessage) {
        if note.kind == .chat, note.region != nil { model.askRegionVisible = true }
    }

    /// 圈选提问的弹窗从圈住的地方弹出
    private var askAnchor: some View {
        let r = model.circledRegion ?? .zero
        return Color.clear
            .frame(width: max(r.width, 1), height: max(r.height, 1))
            .padding(.leading, max(0, r.minX))
            .padding(.top, max(0, r.minY))
            .onChange(of: model.circledRegion) {
                guard model.circledRegion != nil else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    if model.circledRegion != nil { showStepAsk = true }
                }
            }
            .popover(isPresented: $showStepAsk) {
                StepAskPopover(disabled: store.isBusy(qID)) { text in
                    guard let region = model.circledRegion else { return }
                    store.askAboutStep(setID, qID, text: text, image: model.exportJPEG(highlight: region),
                                       region: InkRegion(region))
                    showStepAsk = false
                }
                .onDisappear { model.circledRegion = nil }
            }
    }

    // MARK: 操作

    private func actionRow(_ q: Question) -> some View {
        // 侧栏、笔记栏都打开时这一栏会很窄：先收紧间距，还放不下就把“看答案”收进“⋯”。
        // 每个按钮的字都不换行
        ViewThatFits(in: .horizontal) {
            actionButtons(q, spacing: 20, collapse: .none)
            actionButtons(q, spacing: 12, collapse: .none)
            actionButtons(q, spacing: 12, collapse: .solution)
            actionButtons(q, spacing: 12, collapse: .both)
        }
        .buttonStyle(InkTextButtonStyle())
    }

    /// 放不下时收进“⋯”的按钮
    private enum Collapse { case none, solution, both }

    private func actionButtons(_ q: Question, spacing: CGFloat, collapse: Collapse) -> some View {
        let busy = store.isBusy(qID)
        let empty = model.isEmpty && draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return HStack(spacing: spacing) {
            // 做对之前：检查、求助、看答案。只有“检查”是实心按钮，其余是文字
            if q.status != .passed {
                Button {
                    saveDraft()
                    model.saveNow()
                    store.check(setID, qID, answer: draft, handwriting: model.exportJPEG())
                } label: {
                    Text("检查").lineLimit(1).fixedSize().padding(.horizontal, 10)
                }
                .buttonStyle(.borderedProminent)
                .disabled(busy || empty)

                // 求助：以前分成“提示”和“卡了”两个按钮，学生要先想该点哪个。现在合成一个，按纸上写了没有来决定
                Button { requestHelp(empty: empty) } label: {
                    Text("求助").lineLimit(1).fixedSize()
                }
                .disabled(busy)
                .accessibilityHint(L("还没写时给下一档提示；写了一些时找出卡在哪一步"))

                // 下一步：卡太久写不下去，让 AI 接着写出一步
                if collapse != .both {
                    Button { requestNextStep() } label: {
                        Text("下一步").lineLimit(1).fixedSize()
                    }
                    .disabled(busy)
                    .accessibilityHint(L("AI 接着你写的，直接写出下一步"))
                }

                let solutionInMenu = collapse != .none && q.status != .revealed
                if collapse == .both || solutionInMenu {
                    Menu {
                        if collapse == .both {
                            Button(L("下一步"), systemImage: "arrow.turn.down.right") { requestNextStep() }
                        }
                        if solutionInMenu {
                            Button(L("看答案"), systemImage: "eye") { store.requestSolution(setID, qID) }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle").imageScale(.large)
                    }
                    .disabled(busy)
                } else if q.status != .revealed {
                    Button { store.requestSolution(setID, qID) } label: {
                        Text("看答案").lineLimit(1).fixedSize()
                    }
                    .disabled(busy)
                }
            } else if let nextID {
                // 做对了：“检查”的位置换成“下一题”，刚点完检查的地方就能接着往下做
                Button { store.selectedQuestionID = nextID } label: {
                    Text("下一题 ↓").lineLimit(1).fixedSize().padding(.horizontal, 10)
                }
                .buttonStyle(.borderedProminent)
            }
            Spacer(minLength: 8)
            if let pending = store.pending[qID] {
                GeneratingBadge(label: pending.statusLabel, startedAt: pending.startedAt) { store.cancelReply(qID) }
                    .transition(.scale(scale: 0.8).combined(with: .opacity))
            }
        }
    }

    /// 上次“求助”时纸上写到哪（几笔、打了什么字）
    @State private var lastHelpSnapshot: String?

    /// 求助：
    /// - 纸上还没写：给下一档提示（思路 → 关键一步 → 下一步写什么）
    /// - 写了一些：把现在写的发过去，找出卡在哪一步
    /// - 上次求助以后没有再写：不重复找卡在哪，改给下一档提示
    private func requestHelp(empty: Bool) {
        if empty {
            store.requestHint(setID, qID)
            return
        }
        let snapshot = "\(model.strokeCount)|\(draft)"
        if snapshot == lastHelpSnapshot {
            store.requestHint(setID, qID)
        } else {
            lastHelpSnapshot = snapshot
            reportStuck()
        }
    }

    private func reportStuck() {
        saveDraft()
        model.saveNow()
        store.reportStuck(setID, qID, answer: draft, handwriting: model.exportJPEG())
    }

    private func requestNextStep() {
        withAnimation(.easeOut(duration: 0.2)) { showNudge = false }
        saveDraft()
        model.saveNow()
        store.requestNextStep(setID, qID, answer: draft, handwriting: model.exportJPEG())
    }

    // MARK: 停笔太久

    /// 写字、打字、收到回复、换题、App 回到前台：重新计时，收起提醒
    private func noteActivity() {
        activity.touch()
        if showNudge { withAnimation(.easeOut(duration: 0.2)) { showNudge = false } }
    }

    private func checkIdle() {
        guard !showNudge, nudgeMinutes > 0, scenePhase == .active,
              store.selectedQuestionID == qID, !store.isBusy(qID),
              let q = store.question(setID, qID), q.status != .passed,
              Date().timeIntervalSince(activity.last) >= Double(nudgeMinutes) * 60 else { return }
        withAnimation(.easeOut(duration: 0.25)) { showNudge = true }
    }

    private func nextStepNudge(_ q: Question) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "pencil.and.outline").foregroundStyle(Ink.pen)
            Text(model.isEmpty && draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                 ? L("好一会儿没动笔了。不知道怎么开始的话，可以让 AI 写出第一步。")
                 : L("停在这里好一会儿了。写不下去的话，可以让 AI 接着写出一步。"))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button(L("写出下一步")) { requestNextStep() }
                .buttonStyle(InkTextButtonStyle())
                .lineLimit(1)
                .fixedSize()
            Button {
                noteActivity()
            } label: {
                Image(systemName: "xmark").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L("不用"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Ink.note)
        .shadow(color: .black.opacity(0.06), radius: 2, x: 0, y: 1)
    }

    private var askPopover: some View {
        notePopover(title: L("提问"), prompt: L("关于这道题想问什么…"), text: $askText,
                    button: L("发送"), tint: Ink.pen) {
            store.sendChat(setID, qID, text: askText)
            askText = ""
            showAsk = false
        }
    }

    private func notePopover(title: String, prompt: String, text: Binding<String>, button: String,
                             tint: Color, send: @escaping () -> Void) -> some View {
        NotePopover(title: title, prompt: prompt, text: text, button: button, tint: tint,
                    disabled: store.isBusy(qID), send: send)
    }

    private func saveDraft() {
        let text = draft
        store.mutate(setID, qID) { q in
            if q.draftAnswer != text { q.draftAnswer = text }
        }
    }
}

/// 弹出的小输入框：写一句话发给 AI
private struct NotePopover: View {
    let title: String
    let prompt: String
    @Binding var text: String
    let button: String
    let tint: Color
    let disabled: Bool
    let send: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            TextField(prompt, text: $text, axis: .vertical)
                .lineLimit(3...6)
                .focused($focused)
                .padding(10)
                .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
            Button(action: send) {
                Text(button).frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(tint)
            .disabled(disabled || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(18)
        .frame(width: 380)
        .onAppear { focused = true }
    }
}

/// 横线纸。第 n 行是第 n-1 条和第 n 条横线之间的那一格，批改时按行号标出错误
struct RuledPaper: View {
    static let lineSpacing: CGFloat = 44

    /// 手写区里 y 处是第几行（从 1 开始）
    static func row(at y: CGFloat) -> Int { max(1, Int((y / lineSpacing).rounded(.down)) + 1) }
    static func top(ofRow row: Int) -> CGFloat { CGFloat(row - 1) * lineSpacing }

    var body: some View {
        Canvas { context, size in
            var path = Path()
            var y = Self.lineSpacing
            while y < size.height {
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: size.width, y: y))
                y += Self.lineSpacing
            }
            context.stroke(path, with: .color(Color(red: 0.62, green: 0.72, blue: 0.86).opacity(0.45)), lineWidth: 0.8)
        }
        .background(Color.white)
    }
}

// MARK: - 页边批注

extension InkRegion {
    init(_ rect: CGRect) {
        self.init(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height)
    }

    var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

/// 手写区上的标注：错的那一行下面一道淡淡的红色波浪线，前面一个序号。
/// 只做定位，不写字，免得和笔迹、和别的批注挤在一起；说明都写在页边，序号对得上
struct InkAnnotations: View {
    /// 一处批注和它原来的序号（擦掉前面几处后，后面的序号不变，和页边对得上）
    struct Numbered {
        let index: Int
        let mark: InkMark
    }

    let marks: [Numbered]
    let region: CGRect?
    /// 某一行笔迹的左右范围；第二个参数是分栏写时这一行的第几块（nil 是整行）
    let span: (Int, Int?) -> ClosedRange<CGFloat>?

    var body: some View {
        Canvas { context, size in
            let spacing = RuledPaper.lineSpacing
            // 同一行（分栏写时是同一行的同一块）的几处批注只画一道波浪线，序号并排
            let rows = Dictionary(grouping: marks) { [$0.mark.line, $0.mark.part ?? -1] }
            for (key, items) in rows {
                let line = key[0]
                let rowTop = RuledPaper.top(ofRow: line)
                guard rowTop < size.height else { continue }
                let range = span(line, items.first?.mark.part) ?? 40...(size.width * 0.5)
                let x0 = max(30, range.lowerBound)
                let x1 = min(size.width - 8, max(range.upperBound, x0 + 40))
                let y = rowTop + spacing + 2
                var wave = Path()
                wave.move(to: CGPoint(x: x0, y: y))
                var x = x0
                var up = true
                while x < x1 {
                    let next = min(x + 7, x1)
                    wave.addQuadCurve(to: CGPoint(x: next, y: y), control: CGPoint(x: (x + next) / 2, y: y + (up ? -3 : 3)))
                    x = next
                    up.toggle()
                }
                context.stroke(wave, with: .color(Ink.red.opacity(0.6)), style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
                let numbers = items.map(\.index).sorted().map { MarginNotes.circled($0 + 1) }.joined()
                let label = context.resolve(Text(numbers).font(.system(size: 15, weight: .semibold)).foregroundColor(Ink.red))
                // 序号放在这一行左边的空白处，靠右对齐到笔迹前面
                context.draw(label, at: CGPoint(x: max(6, x0 - 6), y: rowTop + spacing / 2 + 4), anchor: .trailing)
            }
            if let region {
                let box = Path(roundedRect: region, cornerRadius: 8)
                context.fill(box, with: .color(Ink.blue.opacity(0.05)))
                context.stroke(box, with: .color(Ink.blue.opacity(0.75)), style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
            }
        }
        .allowsHitTesting(false)
    }
}

/// 圈出一步之后弹出：点常用的问题，或者写下想问的
private struct StepAskPopover: View {
    let disabled: Bool
    let send: (String) -> Void
    @State private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("问圈出来的这一步").font(.headline)
            AskPresetChips(place: .step, disabled: disabled, send: send)
            // 输入框里可以直接用 Apple Pencil 写字，系统会转成文字
            TextField("或者写下想问的…", text: $text, axis: .vertical)
                .lineLimit(2...5)
                .padding(10)
                .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
            Button { send(text) } label: {
                Text("发送").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(disabled || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(18)
        .frame(width: 380)
    }
}

// MARK: - 页边批注

/// 页边只放一张当前的批注：最近一次批改、提示、圈选提问的回答（页面宽时还有完整答案）。
/// 之前的收成一排小标签，点哪个看哪个；新的一到就翻回最新一条
struct MarginNotes: View {
    @EnvironmentObject var store: AppStore
    let setID: UUID
    let qID: UUID
    let mistakeMode: Bool
    let wide: Bool
    /// 和手写区共用：选中圈选提问时，手写区上标出圈住的地方
    @Binding var selection: UUID?
    /// 点了某个小标签（包括点已经选中的那个），用来重新显示圈选提问的蓝框
    var onSelect: (ChatMessage) -> Void = { _ in }
    /// “对了”的说明默认展开（说明一般不长），学生可以自己点“收起”
    @State private var showCorrectDetail = true
    @State private var flash = false
    @AppStorage("solutionBelow") private var solutionBelow = false
    private var solutionInMargin: Bool { wide && !solutionBelow }

    var body: some View {
        if let q = store.question(setID, qID) {
            let items = Self.items(q, solutionInMargin: solutionInMargin)
            let current = Self.selected(items, selection)
            let pending = store.pending[qID].flatMap { showsInMargin($0) ? $0 : nil }
            VStack(alignment: .leading, spacing: 10) {
                if items.count > 1 { tabs(items, current: current, q: q) }
                if let pending {
                    PendingNote(qID: qID, pending: pending)
                } else if let current {
                    note(current, in: q)
                        // 新批注到了，像用荧光笔轻轻划过一下
                        .background(Self.tint(current).opacity(flash ? 0.1 : 0))
                    // 对这条回复有疑问、里面有没学过的知识点：直接在下面追问
                    if canFollowUp(current) {
                        ReplyFollowUpButtons(setID: setID, qID: qID, reply: current)
                    }
                }
                if items.isEmpty && pending == nil && wide && q.status != .passed {
                    Text("写完点“检查”，结果会标在这里")
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                        .padding(.top, 8)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // 新的批注到了：翻回最新一条，轻轻闪一下
            .onChange(of: items.last?.id) { _, newID in
                selection = nil
                showCorrectDetail = true
                guard newID != nil else { return }
                withAnimation(.easeIn(duration: 0.15)) { flash = true }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    withAnimation(.easeOut(duration: 0.8)) { flash = false }
                }
            }
        }
    }

    /// 页边的批注：这次作答的所有提示和圈选提问、最近一次提交的批改、（页面宽时）完整答案，按时间排
    static func items(_ q: Question, solutionInMargin: Bool) -> [ChatMessage] {
        let lastSubmission = q.messages.lastIndex { $0.kind == .submission }
        let lastSolution = q.messages.lastIndex { $0.kind == .solution }
        return q.messages.indices.compactMap { i in
            let m = q.messages[i]
            switch m.kind {
            case .hint: return m
            case .verdictCorrect, .verdictWrong: return lastSubmission.map { i > $0 } == true ? m : nil
            case .chat: return m.role == .assistant && (m.region != nil || m.about != nil) ? m : nil
            case .solution: return solutionInMargin && i == lastSolution ? m : nil
            default: return nil
            }
        }
    }

    /// 哪些批注下面放“有疑问 / 没学过”：盖住的答案、被手动收起的“对了”说明先不放
    private func canFollowUp(_ m: ChatMessage) -> Bool {
        switch m.kind {
        case .verdictWrong, .hint, .chat: return true
        case .verdictCorrect: return showCorrectDetail
        case .solution: return store.openSolutionQuestion == qID
        default: return false
        }
    }

    static func selected(_ items: [ChatMessage], _ selection: UUID?) -> ChatMessage? {
        items.first { $0.id == selection } ?? items.last
    }

    static func circled(_ n: Int) -> String {
        let digits = Array("①②③④⑤⑥⑦⑧⑨")
        return (1...digits.count).contains(n) ? String(digits[n - 1]) : "(\(n))"
    }

    private func showsInMargin(_ pending: PendingReply) -> Bool {
        switch pending.kind {
        case .verdictWrong, .verdictCorrect, .hint: return true
        case .chat: return pending.inMargin
        case .solution: return solutionInMargin
        default: return false
        }
    }

    /// 批改用红笔，答案和圈选提问用蓝笔，提示是便签
    private static func tint(_ m: ChatMessage) -> Color {
        switch m.kind {
        case .verdictCorrect, .verdictWrong: return Ink.red
        case .hint: return .orange
        default: return Ink.blue
        }
    }

    // MARK: 小标签

    /// 一行小字目录：选中的加粗、下面划一道线
    private func tabs(_ items: [ChatMessage], current: ChatMessage?, q: Question) -> some View {
        FlowLayout(spacing: 14) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, m in
                let selected = m.id == current?.id
                Button {
                    selection = m.id
                    onSelect(m)
                } label: {
                    Text(tabTitle(m, index: index, in: items))
                        .font(.caption.weight(selected ? .semibold : .regular))
                        .lineLimit(1)
                        .foregroundStyle(selected ? Color.primary : Color.secondary)
                        .padding(.vertical, 3)
                        .overlay(alignment: .bottom) {
                            if selected { Rectangle().fill(Self.tint(m)).frame(height: 1.5) }
                        }
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func tabTitle(_ m: ChatMessage, index: Int, in items: [ChatMessage]) -> String {
        let before = items[..<index]
        switch m.kind {
        case .verdictCorrect: return L("✓ 检查")
        case .verdictWrong: return L("检查")
        case .hint:
            if m.isStuckHelp { return L("卡了") }
            if m.isNextStep { return L("下一步") }
            let n = before.filter(\.isLeveledHint).count + 1
            return "\(n) " + Tutor.hintLevelShortName(m.hintLevel ?? n)
        case .chat:
            if m.about?.kind == .unlearned { return L("换方法") }
            return String(localized: "问 \(before.filter { $0.kind == .chat }.count + 1)")
        case .solution: return L("答案")
        default: return ""
        }
    }

    // MARK: 一张批注

    /// 第几档提示；旧版本的提示没有记档次，按是第几次提示算
    private func hintLevel(_ m: ChatMessage, in q: Question) -> Int {
        if let level = m.hintLevel { return level }
        guard let i = q.messages.firstIndex(where: { $0.id == m.id }) else { return 1 }
        return q.messages[...i].filter(\.isLeveledHint).count
    }

    /// 这条回复前面学生说的话（提问、提示时的补充说明）
    private func request(before m: ChatMessage, in q: Question) -> ChatMessage? {
        guard let i = q.messages.firstIndex(where: { $0.id == m.id }) else { return nil }
        return q.messages[..<i].last { $0.role == .user }
    }

    @ViewBuilder
    private func note(_ message: ChatMessage, in q: Question) -> some View {
        switch message.kind {
        case .verdictCorrect:
            // 做对了：红勾下面直接展开说明（一般不长），可以点“收起”
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { showCorrectDetail.toggle() }
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        PenMark(correct: true)
                        Text(showCorrectDetail ? L("收起") : L("说明"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        timing(message)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("做对了")
                .accessibilityHint(showCorrectDetail ? L("收起说明") : L("展开说明"))
                if showCorrectDetail {
                    RichText(message.text, scale: 0.92)
                }
                // “下一题”放在手写区下面原来“检查”的位置（实心按钮），这里不再重复
            }
        case .verdictWrong:
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    PenMark(correct: false)
                    Spacer()
                    timing(message)
                }
                let marks = message.marks ?? []
                let erased = Set(message.erasedMarks ?? [])
                if !marks.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(marks.enumerated()), id: \.offset) { i, mark in
                            // 序号和手写区上的对应，不用再写第几行；短评里的公式用 KaTeX 排版。手写区上擦掉的变淡
                            HStack(alignment: .top, spacing: 6) {
                                Text(Self.circled(i + 1))
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(Ink.red)
                                    .padding(.top, 2)
                                RichText(mark.note, scale: 0.98, tone: .red)
                            }
                            .opacity(erased.contains(i) ? 0.4 : 1)
                        }
                        HStack(spacing: 12) {
                            Text(erased.isEmpty ? L("改好了就用橡皮擦掉红笔批注") : String(localized: "已擦掉 \(erased.count) 处"))
                                .font(.caption).foregroundStyle(.secondary)
                            if !erased.isEmpty {
                                Button("全部显示") {
                                    store.mutate(setID, qID) { q in
                                        if let j = q.messages.firstIndex(where: { $0.id == message.id }) { q.messages[j].erasedMarks = nil }
                                    }
                                }
                                .buttonStyle(InkTextButtonStyle())
                                .font(.caption)
                            }
                        }
                        .padding(.top, 2)
                    }
                }
                RichText(message.text, scale: 0.92)
            }
            .marginRule(Ink.red)
        case .hint:
            // 便签：方角、淡淡的影子，像贴在页边
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(message.isStuckHelp ? L("卡住的地方")
                         : message.isNextStep ? L("下一步 · AI 写的")
                         : L("提示 · ") + Tutor.hintLevelName(hintLevel(message, in: q)))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    timing(message)
                }
                if let note = request(before: message, in: q)?.note {
                    Text("我卡在：\(note)").font(.callout).foregroundStyle(.secondary)
                }
                RichText(message.text, scale: 0.92)
            }
            .padding(12)
            .background(Ink.note)
            .shadow(color: .black.opacity(0.08), radius: 2, x: 0, y: 1)
        case .chat:
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(message.about?.kind == .unlearned ? L("换成学过的方法")
                         : message.about != nil ? L("我的疑问") : L("问这一步"))
                        .font(.caption.weight(.semibold)).foregroundStyle(Ink.blue)
                    Spacer()
                    timing(message)
                }
                if message.about?.kind == .unlearned {
                    Text(message.note.map { String(localized: "我还没学过：\($0)") } ?? L("这里有我没学过的知识点"))
                        .font(.callout).foregroundStyle(.secondary)
                } else if let asked = request(before: message, in: q) {
                    Text(asked.text).font(.callout).foregroundStyle(.secondary)
                }
                RichText(message.text, scale: 0.92)
            }
            .marginRule(Ink.blue)
        case .solution:
            // 和左边自己的作答并排对照。刚看的答案直接展开；之后再回到这道题时先盖住，免得重做时照着抄
            let open = store.openSolutionQuestion == qID
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("完整答案").font(.caption.weight(.semibold)).foregroundStyle(Ink.blue)
                    Spacer()
                    if open {
                        // 页边太窄，长的推导看不清时可以放大到题目下方
                        Button("放大到题目下方 ↓") {
                            withAnimation(.easeInOut(duration: 0.25)) { solutionBelow = true }
                        }
                        .buttonStyle(InkTextButtonStyle(color: Ink.blue))
                        .font(.caption)
                    }
                }
                if open {
                    RichText(message.text, scale: 0.92)
                    Button("盖住答案") {
                        withAnimation(.easeInOut(duration: 0.2)) { store.openSolutionQuestion = nil }
                    }
                    .buttonStyle(InkTextButtonStyle(color: Ink.blue))
                    .font(.caption)
                } else {
                    Text("答案先盖住了，自己再写一遍试试")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Button("再看答案") {
                        withAnimation(.easeInOut(duration: 0.2)) { store.openSolutionQuestion = qID }
                    }
                    .buttonStyle(InkTextButtonStyle(color: Ink.blue))
                    .font(.callout)
                }
            }
            .marginRule(Ink.blue)
        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private func timing(_ message: ChatMessage) -> some View {
        if store.showTiming, let duration = message.duration {
            Text(String(format: duration < 10 ? L("%.1f 秒") : L("%.0f 秒"), duration))
                .font(.caption2).monospacedDigit().foregroundStyle(.tertiary)
        }
    }

}

/// 红笔写的勾和叉：笔画有起笔收笔的粗细变化，不用系统图标
struct PenMark: View {
    let correct: Bool
    /// 没做对时的标题：说要改哪里，不说“不对”，免得打击信心
    static var needsWorkTitle: String { L("找到要改的地方") }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Canvas { context, size in
                let w = size.width, h = size.height
                var path = Path()
                if correct {
                    path.move(to: CGPoint(x: w * 0.08, y: h * 0.52))
                    path.addQuadCurve(to: CGPoint(x: w * 0.38, y: h * 0.9), control: CGPoint(x: w * 0.22, y: h * 0.66))
                    path.addQuadCurve(to: CGPoint(x: w * 0.95, y: h * 0.08), control: CGPoint(x: w * 0.55, y: h * 0.45))
                } else {
                    // 不画叉，也不画圈：一小段红色波浪线，和手写区上标出要改的地方的波浪线一样
                    let y = h * 0.62, x0 = w * 0.08, x1 = w * 0.92
                    let step = (x1 - x0) / 4
                    path.move(to: CGPoint(x: x0, y: y))
                    for k in 0..<4 {
                        let a = x0 + step * CGFloat(k)
                        path.addQuadCurve(to: CGPoint(x: a + step, y: y), control: CGPoint(x: a + step / 2, y: y + (k.isMultiple(of: 2) ? -h * 0.32 : h * 0.32)))
                    }
                }
                context.stroke(path, with: .color(Ink.red), style: StrokeStyle(lineWidth: correct ? 3.2 : 2.4, lineCap: .round, lineJoin: .round))
            }
            .frame(width: 30, height: 26)
            .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 4 }
            Text(correct ? L("对了") : PenMark.needsWorkTitle)
                .font(.headline)
                .foregroundStyle(Ink.red)
        }
        .accessibilityElement(children: .combine)
    }
}

/// AI 正在写的批注：判定一出来就先标上对错，说明随后补上
struct PendingNote: View {
    @EnvironmentObject var store: AppStore
    let qID: UUID
    let pending: PendingReply

    var body: some View {
        // 正在写的文字单独刷新，不让整道题、整本题跟着重算
        LiveTextReader(live: store.live(qID)) { text in
            content(text)
        }
    }

    @ViewBuilder
    private func content(_ text: String) -> some View {
        let isVerdict = pending.kind == .verdictWrong || pending.kind == .verdictCorrect
        let verdict = isVerdict ? Tutor.parseVerdict(text) : nil
        let shown = Tutor.hideUnfinishedTags(verdict?.feedback ?? text)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if let correct = verdict?.correct {
                    // 判定已经出来：先标上对错，后面还在写说明
                    PenMark(correct: correct)
                    GeneratingBadge(label: L("还在写…"), startedAt: pending.startedAt, compact: true)
                } else {
                    GeneratingBadge(label: pending.statusLabel, startedAt: pending.startedAt)
                }
                Spacer(minLength: 0)
            }
            if !shown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                RichText(shown, scale: 0.92, remember: false)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .marginRule(.secondary)
    }

}

extension PendingReply {
    /// 正在生成时显示的文字
    var statusLabel: String {
        switch kind {
        case .verdictWrong, .verdictCorrect: return label ?? L("正在一步一步检查…")
        case .hint: return label ?? L("正在写提示…")
        case .solution: return L("正在写答案…")
        default: return label ?? L("正在写…")
        }
    }
}

// MARK: - 题目下方的笔记

/// 完整答案（折叠）和做完之后的笔记（总结技巧、讲思路、新题……）
struct QuestionNotes: View {
    @EnvironmentObject var store: AppStore
    let setID: UUID
    let qID: UUID
    /// 页面宽时完整答案放在页边，和自己的作答并排对照；选择放大后放在这里
    let wide: Bool
    @AppStorage("solutionBelow") private var solutionBelow = false
    private var solutionInMargin: Bool { wide && !solutionBelow }

    var body: some View {
        if let q = store.question(setID, qID) {
            let solution = solutionInMargin ? nil : q.messages.last { $0.kind == .solution }
            let pending = store.pending[qID]
            VStack(alignment: .leading, spacing: 12) {
                if let solution {
                    // 和页边共用一个“展开着”：刚看完、点了展开时打开；离开这道题再回来先盖住
                    DisclosureGroup(isExpanded: Binding(
                        get: { store.openSolutionQuestion == qID },
                        set: { store.openSolutionQuestion = $0 ? qID : nil })) {
                        VStack(alignment: .leading, spacing: 4) {
                            RichText(solution.text)
                            ReplyFollowUpButtons(setID: setID, qID: qID, reply: solution)
                        }
                        .padding(.top, 8)
                    } label: {
                        HStack {
                            Text("完整答案")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Ink.blue)
                            Spacer()
                            if wide {
                                Button("放回页边 →") {
                                    withAnimation(.easeInOut(duration: 0.25)) { solutionBelow = false }
                                }
                                .buttonStyle(InkTextButtonStyle(color: Ink.blue))
                                .font(.caption)
                            }
                        }
                    }
                    .tint(Ink.blue)
                    .marginRule(Ink.blue)
                }
                if let pending, pending.kind == .solution, !solutionInMargin {
                    PendingNote(qID: qID, pending: pending)
                }

                ForEach(Array(notes(q).enumerated()), id: \.element.answer.id) { _, note in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(note.title)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        RichText(note.answer.text)
                        ForEach(note.answer.generatedQuestionIDs, id: \.self) { id in
                            if let generated = store.question(setID, id) { NewQuestionCard(question: generated) }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .marginRule(Ink.pen)
                }
                if let pending, pending.kind == .chat, !pending.inMargin {
                    PendingNote(qID: qID, pending: pending)
                }
            }
        }
    }

    /// 做完之后的每一问一答；标题用快捷操作的名字，自由提问就用问题本身
    private func notes(_ q: Question) -> [(title: String, answer: ChatMessage)] {
        var result: [(String, ChatMessage)] = []
        var lastQuestion: String?
        // 圈出一步来问的写在页边
        for m in q.messages where m.kind == .chat && m.region == nil && m.about == nil {
            if m.role == .user {
                lastQuestion = store.followUps.first { $0.prompt == m.text }?.title ?? m.text
            } else {
                result.append((lastQuestion ?? L("笔记"), m))
                lastQuestion = nil
            }
        }
        return result
    }
}

// MARK: - 完整记录

/// 一道题的全部作答、批改、提示和对话（包括收藏重新练习之前的记录）
struct QuestionHistoryView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    let setID: UUID
    let qID: UUID

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let q = store.question(setID, qID) {
                        let attempts = q.previousAttempts ?? []
                        ForEach(Array(attempts.enumerated()), id: \.offset) { index, messages in
                            Text("第 \(index + 1) 次练习").font(.headline)
                            ForEach(messages) { MessageRow(message: $0, setID: setID) }
                            Divider()
                        }
                        if !attempts.isEmpty && !q.messages.isEmpty {
                            Text("这一次").font(.headline)
                        }
                        ForEach(q.messages) { MessageRow(message: $0, setID: setID) }
                    }
                }
                .padding(20)
            }
            .navigationTitle("完整记录")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
        }
    }
}

/// 题目下面：“笔记里讲过这个”，点一下去看笔记
struct NoteGuideBanner: View {
    @EnvironmentObject var store: AppStore
    let guide: NoteGuide

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "book")
                .foregroundStyle(Ink.blue)
            VStack(alignment: .leading, spacing: 2) {
                Text("先看看笔记：\(guide.summary)")
                    .font(.callout.weight(.medium))
                if let title = store.note(guide.noteID)?.title {
                    Text("《\(title)》里讲过").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            Button("去看笔记 →") { store.openNoteGuide(guide) }
                .buttonStyle(InkTextButtonStyle(color: Ink.blue))
            Button {
                store.dismissNoteGuide(guide)
            } label: {
                Image(systemName: "xmark").font(.caption.weight(.semibold))
            }
            .buttonStyle(InkTextButtonStyle(color: .secondary))
            .accessibilityLabel("不用了")
        }
        .padding(.vertical, 4)
        .marginRule(Ink.blue)
    }
}

/// 停笔多久后提醒看下一步
enum NextStepNudge {
    static let storageKey = "nextStepNudgeMinutes"
    static let defaultMinutes = 3
    static let choices = [0, 2, 3, 5, 10]
}

/// 记下上次动笔的时间。是个引用，写字时改它不会让界面重算
final class ActivityClock {
    private(set) var last = Date()
    func touch() { last = Date() }
}

// MARK: - 追问一条回复

/// 几道题共用的题干。一组里的第一道题整段显示；后面的题默认收起（题干就在上一题上面），点一下展开
struct SharedStemView: View {
    let stem: String
    /// 上一道题用的也是这段题干
    let repeated: Bool
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if repeated {
                Button {
                    withAnimation(.easeOut(duration: 0.2)) { expanded.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        title(L("共用题干（同上一题）"))
                        Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption2)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(expanded ? L("收起题干") : L("展开题干"))
            } else {
                title(L("共用题干"))
            }
            if !repeated || expanded {
                RichText(stem, scale: 1.08)
            }
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
    }

    private func title(_ text: String) -> some View {
        Label(text, systemImage: "text.quote").font(.caption.weight(.semibold))
    }
}

/// 学生在“有疑问”里补充的题目条件：列在题目下面，可以删
struct SupplementList: View {
    let items: [String]
    let remove: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(L("补充的条件"), systemImage: "plus.bubble")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(items, id: \.self) { item in
                HStack(alignment: .top, spacing: 8) {
                    RichText(item, scale: 0.95)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button { remove(item) } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L("删掉这条补充的条件"))
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
    }
}

/// AI 回复下面的两个小按钮：有疑问（直接写下哪里不明白）、没学过（换成学过的方法重讲）
struct ReplyFollowUpButtons: View {
    @EnvironmentObject var store: AppStore
    let setID: UUID
    let qID: UUID
    let reply: ChatMessage
    @State private var asking: ReplyFollowUp.Kind?
    @State private var text = ""

    var body: some View {
        HStack(spacing: 18) {
            Button { open(.doubt) } label: { Label(L("有疑问"), systemImage: "questionmark.bubble") }
                .accessibilityHint(L("写下对这条回复哪里不明白"))
            Button { open(.unlearned) } label: { Label(L("没学过"), systemImage: "graduationcap") }
                .accessibilityHint(L("里面有还没学过的知识点，换成学过的方法重讲"))
        }
        .labelStyle(.titleAndIcon)
        .buttonStyle(InkTextButtonStyle(color: .secondary))
        .font(.caption)
        .disabled(store.isBusy(qID))
        .popover(isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } })) {
            if let asking { popover(asking) }
        }
    }

    private func open(_ kind: ReplyFollowUp.Kind) {
        text = ""
        asking = kind
    }

    @ViewBuilder
    private func popover(_ kind: ReplyFollowUp.Kind) -> some View {
        switch kind {
        case .doubt:
            FollowUpPopover(title: L("对这条回复有疑问"), prompt: L("哪里不明白？例如：这一步为什么要两边平方"),
                            footnote: L("题目里没写出来的数据或条件（比如图上的数值、漏掉的已知条件）也可以写在这里：AI 会当作已知条件，记在题目下面，之后批改都按它来。"),
                            text: $text, button: L("发送"), allowsEmpty: false, presets: { question in
                store.askAboutReply(setID, qID, about: reply, text: question)
                asking = nil
            }) {
                store.askAboutReply(setID, qID, about: reply, text: text)
                asking = nil
            }
        case .unlearned:
            FollowUpPopover(title: L("里面有没学过的知识点"), prompt: L("哪个知识点？例如：洛必达法则（说不出名字可以空着）"),
                            footnote: L("AI 会换成你学过的方法重讲。这个知识点会记下来，以后检查、提示和答案都不再用它；学过以后可以在设置 → 做题里删掉。"),
                            text: $text, button: L("换成学过的方法"), allowsEmpty: true) {
                store.reexplainWithoutTopic(setID, qID, about: reply, topic: text)
                asking = nil
            }
        }
    }
}

private struct FollowUpPopover: View {
    let title: String
    let prompt: String
    let footnote: String?
    @Binding var text: String
    let button: String
    let allowsEmpty: Bool
    /// 有疑问：上面一排常用的问题，点一下直接问，不用打字
    var presets: ((String) -> Void)? = nil
    let send: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            if let presets {
                AskPresetChips(place: .reply, send: presets)
            }
            TextField(prompt, text: $text, axis: .vertical)
                .lineLimit(2...6)
                .focused($focused)
                .padding(10)
                .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
            if let footnote {
                Text(footnote).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button(action: send) {
                Text(button).frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(Ink.pen)
            .disabled(!allowsEmpty && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(18)
        .frame(width: 380)
        .onAppear { focused = true }
    }
}
