import Foundation
import SwiftUI

/// 演示模式：没有任何可用的模型（没填 Key，Apple 端侧模型也用不了）时，也能看到 App 是怎么批改的。
///
/// App 自带一个“示例题（演示）”题集：三道一元一次方程，每道题的手写区里已经写好了作答（Resources/Demo/demo-q*.drawing，
/// 由 Tools/make_demo_ink.swift 生成），批改是预先录好的。点“检查”时把录好的回复一小段一小段放出来，
/// 走的是和真的回复同一条路（AppStore.run → Tutor.parseVerdict / extractMarks → 红色波浪线和页边的 ①），
/// 所以看到的就是真实批改的样子。什么都不发送出去，不需要 Key，不需要同意数据发送说明。
///
/// 示例题就是普通的题集，只是 id 固定，靠 id 认出来；只要有一个模型可用，它们就和别的题一样真的检查。
enum Demo {
    static let setID = UUID(uuidString: "00000000-0000-0000-0000-00000000DE00")!
    static let questionIDs = [
        UUID(uuidString: "00000000-0000-0000-0000-00000000DE01")!,
        UUID(uuidString: "00000000-0000-0000-0000-00000000DE02")!,
        UUID(uuidString: "00000000-0000-0000-0000-00000000DE03")!
    ]
    /// 自动加过一次示例题了（第一次打开、没有可用的模型时）；之后只在点按钮时才加
    static let addedKey = "demoSetAdded"

    static func isDemoQuestion(_ id: UUID) -> Bool { questionIDs.contains(id) }

    /// 录好的回复存在消息里的“模型”：固定的记号，显示时换成 modelLabel（ProviderCatalog.modelLabel），跟着界面语言走
    static let modelID = "demo-recorded"
    /// 回复旁边“… 秒 · 模型”里的模型名
    static var modelLabel: String { L("演示（预录）") }
    /// 演示模式下点了检查以外的 AI 功能
    static var checkOnlyMessage: String { L("演示模式只能播放预先录好的检查。想问问题，请先在设置里选一个模型。") }

    // MARK: 题目

    /// 一种语言的三道题：题目、参考答案（和 Tools/make_demo_ink.swift 里写的那几行手写对应）
    private struct Content {
        let questions: [(content: String, answer: String)]
    }

    private static let equations = ["3x - 5 = 16", "5x - 6 = 2x + 9", "4(x - 1) = 2x + 10"]
    private static let solutions = [
        ["3x = 21", "x = 7"],
        ["5x - 2x = 9 + 6", "3x = 15", "x = 5"],
        ["4x - 4 = 2x + 10", "4x - 2x = 10 + 4", "2x = 14", "x = 7"]
    ]

    /// 题目按界面语言写（加进题库的那一刻的界面语言）
    private static func content(for code: String) -> Content {
        let ask: (String) -> String
        switch code {
        case "zh-Hans": ask = { "解方程：$\($0)$" }
        case "zh-Hant": ask = { "解方程：$\($0)$" }
        case "ko": ask = { "다음 방정식을 푸시오.\n\n$\($0)$" }
        default: ask = { "Solve the equation: $\($0)$" }
        }
        return Content(questions: zip(equations, solutions).map { equation, steps in
            (ask(equation), steps.map { "$\($0)$" }.joined(separator: "\n\n"))
        })
    }

    /// 新的一份示例题（题目是现在的界面语言）
    static func makeSet() -> QuestionSet {
        let content = content(for: UILanguage.code)
        let questions = zip(questionIDs, content.questions).enumerated().map { index, pair in
            Question(id: pair.0, label: "\(index + 1)", content: pair.1.content, referenceAnswer: pair.1.answer)
        }
        return QuestionSet(id: setID, title: L("示例题（演示）"), questions: questions)
    }

    // MARK: 自带的手写

    private static func bundledInk(_ index: Int) -> Data? {
        let name = "demo-q\(index + 1)"
        // 资源一般直接在 App 里；有的打包方式放在 App 里的一个 .bundle 里，也找一下
        // （不用 Bundle.module：找不到那个 bundle 时它会直接崩）
        let nested = (Bundle.main.urls(forResourcesWithExtension: "bundle", subdirectory: nil) ?? []).compactMap(Bundle.init(url:))
        for bundle in [Bundle.main] + nested {
            if let url = bundle.url(forResource: name, withExtension: "drawing")
                ?? bundle.url(forResource: name, withExtension: "drawing", subdirectory: "Demo") {
                return try? Data(contentsOf: url)
            }
        }
        return nil
    }

    /// 把自带的手写放到三道示例题的手写区（和学生自己写的存在同一个地方、同一种格式）。
    /// 文件找不到时那道题的手写区是空的，录好的批改照样能放
    static func installInk() {
        for (index, id) in questionIDs.enumerated() {
            DrawingStore.save(bundledInk(index), for: id)
        }
    }

    // MARK: 预录的批改

    /// 录好的回复用哪种语言：和真的回复一样跟着“AI 回答语言”走
    private enum ReplyLanguage {
        case chinese, cantonese, english, korean

        static var current: ReplyLanguage {
            if AILanguage.isKorean { return .korean }
            if AILanguage.isEnglish { return .english }
            return AILanguage.isCantonese ? .cantonese : .chinese
        }
    }

    /// 第 2 题手写里写错的那一行：手写图左边印的行号（第 1 行是题目抄下来的式子，第 2 行移项时 −6 没变号）。
    /// 和 Tools/make_demo_ink.swift 里 demo-q2 的行对应，改了手写要一起改
    static let wrongRow = 2

    /// 这道题录好的检查回复，格式和云端模型的回复一模一样：
    /// 第一行 <verdict>…</verdict>，然后是反馈、“下一步：”，判错时最后有 <mark line="行号">…</mark>
    static func recording(for qID: UUID) -> String? {
        guard let index = questionIDs.firstIndex(of: qID) else { return nil }
        let next = Tutor.nextStepLabel
        switch (index, ReplyLanguage.current) {
        // 第 1 题：全对
        case (0, .chinese):
            return "<verdict>correct</verdict>\n关键是把 $-5$ 移到等号右边时要变号成 $+5$，再两边同时除以 $3$。"
        case (0, .cantonese):
            return "<verdict>correct</verdict>\n關鍵係將 $-5$ 移去等號右邊嗰陣要變號做 $+5$，之後兩邊同時除以 $3$。"
        case (0, .english):
            return "<verdict>correct</verdict>\nThe key move is that $-5$ becomes $+5$ when it crosses the equals sign; after that you divide both sides by $3$."
        case (0, .korean):
            return "<verdict>correct</verdict>\n$-5$를 우변으로 이항할 때 부호가 바뀌어 $+5$가 된다는 점이 핵심이고, 그다음 양변을 $3$으로 나누면 돼요."

        // 第 2 题：第 2 行移项时 −6 没变号
        case (1, .chinese):
            return """
            <verdict>wrong</verdict>
            ① 移项时 $-6$ 没有变号：把 $-6$ 移到等号右边应该变成 $+6$，你写成了 $9 - 6$。

            \(next) 把这一行改成
            $$5x - 2x = 9 + 6$$
            然后两边合并同类项，接着往下算。
            <mark line="\(wrongRow)">$-6$ 移到右边要变成 $+6$，这里应该是 $9 + 6$</mark>
            """
        case (1, .cantonese):
            return """
            <verdict>wrong</verdict>
            ① 移項嗰陣 $-6$ 冇變號：將 $-6$ 移去等號右邊應該變成 $+6$，你寫咗 $9 - 6$。

            \(next) 將呢一行改成
            $$5x - 2x = 9 + 6$$
            之後兩邊合併同類項，再繼續計落去。
            <mark line="\(wrongRow)">$-6$ 移去右邊要變成 $+6$，呢度應該係 $9 + 6$</mark>
            """
        case (1, .english):
            return """
            <verdict>wrong</verdict>
            ① The sign of $-6$ didn't change when you moved it: taking $-6$ across the equals sign makes it $+6$, but you wrote $9 - 6$.

            \(next) Rewrite this line as
            $$5x - 2x = 9 + 6$$
            then collect like terms on each side and carry on.
            <mark line="\(wrongRow)">Moving $-6$ to the right makes it $+6$, so this should be $9 + 6$</mark>
            """
        case (1, .korean):
            return """
            <verdict>wrong</verdict>
            ① 이항할 때 $-6$의 부호를 바꾸지 않았어요. $-6$을 등호 오른쪽으로 옮기면 $+6$이 되어야 하는데 $9 - 6$이라고 썼어요.

            \(next) 이 줄을 이렇게 고치세요.
            $$5x - 2x = 9 + 6$$
            그다음 양변의 동류항을 정리해서 계속 풀어 보세요.
            <mark line="\(wrongRow)">$-6$을 우변으로 옮기면 $+6$이 되므로 여기는 $9 + 6$이어야 해요</mark>
            """

        // 第 3 题：前两行对，没写完
        case (2, .chinese):
            return """
            <verdict>unfinished</verdict>
            写到 $4x - 2x = 10 + 4$ 都没问题，去括号和移项都对。

            \(next) 两边分别合并同类项：
            $$2x = 14$$
            """
        case (2, .cantonese):
            return """
            <verdict>unfinished</verdict>
            寫到 $4x - 2x = 10 + 4$ 都冇問題，拆括號同移項都啱。

            \(next) 兩邊分別合併同類項：
            $$2x = 14$$
            """
        case (2, .english):
            return """
            <verdict>unfinished</verdict>
            Everything up to $4x - 2x = 10 + 4$ is right: the bracket is expanded and the terms are moved correctly.

            \(next) Collect like terms on each side:
            $$2x = 14$$
            """
        case (2, .korean):
            return """
            <verdict>unfinished</verdict>
            $4x - 2x = 10 + 4$까지 모두 맞아요. 괄호를 풀고 이항한 것이 다 맞았어요.

            \(next) 양변을 각각 동류항끼리 정리하세요.
            $$2x = 14$$
            """
        default:
            return nil
        }
    }

    /// 把录好的回复像模型流式输出那样一小段一小段放出来：先停一下（像在看作答），再每 20 毫秒放几个字，
    /// 一共 2–3 秒。取消（点了停止）时马上停
    static func stream(_ text: String) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let characters = Array(text)
                    // 最多分成 100 段左右
                    let size = max(1, (characters.count + 99) / 100)
                    let chunks = stride(from: 0, to: characters.count, by: size).map {
                        String(characters[$0..<min($0 + size, characters.count)])
                    }
                    let tick = 0.02
                    // 短的回复多等一会儿再开始，免得一闪就出完了
                    let lead = max(0.5, 2.2 - Double(chunks.count) * tick)
                    let start = Date()
                    for (index, chunk) in chunks.enumerated() {
                        // 按钟点放，不是每段固定睡 20 毫秒：睡过头的时间不会一段一段累加
                        let wait = lead + Double(index) * tick - Date().timeIntervalSince(start)
                        if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
                        try Task.checkCancellation()
                        continuation.yield(chunk)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

// MARK: - 题库里的示例题

extension AppStore {
    /// 现在一个能用的模型都没有：没有填过 Key 的服务商，Apple 端侧模型也用不了
    var noModelUsable: Bool { !providers.contains(where: \.isUsable) }

    /// 这道题现在点“检查”是放录好的批改：它是示例题，而且没有可用的模型。
    /// 只要有一个模型可用，示例题就和别的题一样真的检查
    func demoPlaybackActive(for qID: UUID) -> Bool {
        Demo.isDemoQuestion(qID) && noModelUsable
    }

    /// 加入示例题并打开。已经有了就换成新的一份：题目、自带的手写都恢复原样，之前的检查记录清掉
    func addDemoSet() {
        if set(Demo.setID) != nil { deleteSet(Demo.setID) }
        for id in Demo.questionIDs {
            cancelReply(id)
            noteGuides[id] = nil
            noteGuideChecked[id] = nil
        }
        // 还开着的旧页面离开时会存一次笔迹：让它存不进去，免得盖掉下面刚放好的自带手写
        DrawingStore.invalidate(Demo.questionIDs)
        Demo.installInk()
        ReadingPosition.forget([Demo.setID])
        UserDefaults.standard.set(true, forKey: Demo.addedKey)
        // 不走 addSet：示例题有参考答案，不用预先求解
        sets.insert(Demo.makeSet(), at: 0)
        selectedBoardID = nil
        selectedNoteID = nil
        selectedSetID = Demo.setID
        selectedQuestionID = Demo.questionIDs.first
        // 示例题的页面整个重建：已经打开着的手写区还拿着旧的笔迹
        demoGeneration += 1
    }

    /// 第一次遇到“没有可用的模型”时自动加一次示例题（不再直接带去设置）。返回这次有没有加
    func addDemoSetOnce() -> Bool {
        guard !UserDefaults.standard.bool(forKey: Demo.addedKey), noModelUsable else { return false }
        // 储存位置里已经有示例题（换了设备、重装以后指到原来的文件夹）：打开它就行，不换成新的，
        // 里面的检查记录和改过的手写都留着
        if let existing = set(Demo.setID) {
            UserDefaults.standard.set(true, forKey: Demo.addedKey)
            selectedBoardID = nil
            selectedNoteID = nil
            selectedSetID = Demo.setID
            selectedQuestionID = existing.questions.first?.id
            return true
        }
        addDemoSet()
        return true
    }
}

/// 做题页的身份：示例题重新加入一次就换一个（页面重建，手写区重新读自带的笔迹），别的题集只看 id
struct NotebookPageID: Hashable {
    let setID: UUID
    let generation: Int
}

/// 示例题页面顶上的一条说明：现在点“检查”放的是录好的批改。有可用的模型时不显示
struct DemoBanner: View {
    @State private var showSettings = false

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "play.rectangle")
                .foregroundStyle(Ink.blue)
            Text("演示模式：现在没有可用的模型，点“检查”会播放预先录好的批改。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("去设置") { showSettings = true }
                .font(.footnote.weight(.medium))
                .buttonStyle(.bordered)
                .fixedSize()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(.bar)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.secondary.opacity(0.2)).frame(height: 0.5)
        }
        .sheet(isPresented: $showSettings) { SettingsView() }
    }
}
