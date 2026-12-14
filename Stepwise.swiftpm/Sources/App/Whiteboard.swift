import Foundation
import CoreGraphics

// MARK: - AI 白板：数据操作、提示词和回复解析

extension Whiteboard {
    /// 画布的宽度（纸的坐标）；高度随写的内容往下加长
    static let canvasWidth: CGFloat = 2400
    /// 贴在纸上的题目排版时的字号倍数（1 倍缩放时和正文一样大）
    static let questionTextScale: Double = 1.0
    /// 题目块的内边距（纸的坐标）
    static let questionPadding: CGFloat = 14

    var boardQuestions: [BoardQuestion] { questions ?? [] }

    /// 对话栏里每一条是第几处：圈出来的一条算新的一处，重新批改、接着问跟着它问的那一处。
    /// 没圈过、直接问贴在纸上的题目的那几条没有号；问的那一处那条被删了的，几条一起另算一个号，不和别的处重号
    var placeNumbers: [UUID: Int] {
        var result: [UUID: Int] = [:]
        var places: [UUID: Int] = [:]
        var count = 0
        for note in notes {
            let place = note.placeID
            if note.noteKind != .circle && note.about == nil { continue }
            if let n = places[place] {
                result[note.id] = n
            } else {
                count += 1
                places[place] = count
                result[note.id] = count
            }
        }
        return result
    }

    /// 题目块下面多远以内写的，才算这道题的解答（纸的坐标）
    static let answerReach: CGFloat = 1600

    /// 圈出的这块地方配哪道题：和圈的地方叠在一起的题目块；不然是紧挨在上面的那一块
    /// （左右要对得上，离得不远，中间没有隔着别的题目）。找不到就不配题目。
    /// heights：量到的题目块的高度（纸的坐标），没量到的估一个
    func question(near region: CGRect, heights: [UUID: CGFloat] = [:]) -> BoardQuestion? {
        let blocks = boardQuestions
        guard !blocks.isEmpty else { return nil }
        let frames = blocks.map { ($0, $0.frame(height: heights[$0.id])) }
        if let hit = frames.filter({ $0.1.intersects(region) })
            .max(by: { $0.1.intersection(region).area < $1.1.intersection(region).area }) {
            return hit.0
        }
        func overlapsSideways(_ r: CGRect) -> Bool { min(r.maxX, region.maxX) - max(r.minX, region.minX) > 0 }
        // 在圈的地方上面、左右对得上、离得不远的，取最下面的一块（中间隔着的题目块会比它更靠下，取到的就是最近的）
        return frames
            .filter { $0.1.maxY <= region.minY + 20 && region.minY - $0.1.maxY <= Self.answerReach && overlapsSideways($0.1) }
            .max(by: { $0.1.maxY < $1.1.maxY })?.0
    }

    /// 题目块最低到哪里（纸的坐标）
    func questionsBottom(heights: [UUID: CGFloat] = [:]) -> CGFloat {
        boardQuestions.map { $0.frame(height: heights[$0.id]).maxY }.max() ?? 0
    }
}

private extension CGRect {
    var area: CGFloat { isNull ? 0 : width * height }
}

extension BoardNote {
    var isCheck: Bool { question == nil }
    var noteKind: BoardNoteKind { kind.flatMap(BoardNoteKind.init(rawValue:)) ?? .circle }
    /// 问的是哪一处：圈出来的那条自己；重新批改、接着问是它问的那条
    var placeID: UUID { noteKind == .circle ? id : (about ?? id) }
}

extension BoardQuestion {
    /// 在纸上占的地方（纸的坐标）；没量到高度时按字数估
    func frame(height: CGFloat? = nil) -> CGRect {
        CGRect(x: x, y: y, width: width, height: height ?? estimatedHeight)
    }

    var imageIDs: [String] { items.flatMap(\.imageIDs) }

    /// 估一下有多高（纸的坐标）：一行大约 width / 17 个字，图按 300 算
    var estimatedHeight: CGFloat {
        let perLine = max(10, Int(width / 17))
        let lines = displayText.components(separatedBy: "\n").reduce(0) { $0 + max(1, ($1.count + perLine - 1) / perLine) }
        return CGFloat(lines) * 30 + CGFloat(imageIDs.count) * 300 + Whiteboard.questionPadding * 2 + 30
    }

    /// 排在纸上的文字（Markdown + LaTeX）：共用题干只写一次，每道题前面写题号
    var displayText: String {
        var parts: [String] = []
        var lastStem: String?
        for q in items {
            if let stem = q.stem?.trimmingCharacters(in: .whitespacesAndNewlines), !stem.isEmpty, stem != lastStem {
                parts.append(stem)
                lastStem = stem
            }
            let content = q.content.trimmingCharacters(in: .whitespacesAndNewlines)
            parts.append(items.count > 1 || !q.label.isEmpty ? Self.labelPrefix(q.label) + content : content)
        }
        return parts.joined(separator: "\n\n")
    }

    /// 题号写成粗体：纯数字后面加点（“1.”），别的（“(2)”“二、”）照原样
    static func labelPrefix(_ label: String) -> String {
        let l = label.trimmingCharacters(in: .whitespaces)
        guard !l.isEmpty else { return "" }
        return l.allSatisfy(\.isNumber) ? "**\(l).** " : "**\(l)** "
    }
}

/// 圈出一处（或者在对话栏里点重新批改、接着问）要发给 AI 的东西
struct BoardAsk {
    var kind: BoardNoteKind = .circle
    /// 问的地方（画布坐标）
    var region: CGRect
    /// 圈住的笔迹按行分开后每一行的位置（行号从 1 开始）
    var lines: [CGRect] = []
    /// 圈住的笔迹，左边印了行号；只圈到题目、没有笔迹时为 nil
    var image: Data?
    /// 自己问的问题；nil 表示检查
    var question: String?
    /// 重新批改、接着问的是哪一处
    var about: UUID?
    /// 一起发给 AI 的题目（贴在纸上的那一块）
    var questionID: UUID?
    /// 题目是圈进来的（不是按位置猜的离得最近的那道）
    var questionCircled = false
}

extension AppStore {
    func board(_ id: UUID?) -> Whiteboard? {
        boards.first { $0.id == id }
    }

    func mutateBoard(_ id: UUID, _ change: (inout Whiteboard) -> Void) {
        guard let i = boards.firstIndex(where: { $0.id == id }) else { return }
        change(&boards[i])
    }

    func mutateBoardNote(_ boardID: UUID, _ noteID: UUID, _ change: (inout BoardNote) -> Void) {
        mutateBoard(boardID) { board in
            guard let i = board.notes.firstIndex(where: { $0.id == noteID }) else { return }
            change(&board.notes[i])
        }
    }

    func selectBoard(_ id: UUID?) {
        if id != nil {
            if activeNoteGuide != nil { activeNoteGuide = nil }
            selectedNoteID = nil
            selectedSetID = nil
            selectedQuestionID = nil
        }
        selectedBoardID = id
    }

    /// 新建一块白板并打开；纸用上次选的样式。放进 folderID 这个文件夹（nil 为最外层）
    @discardableResult
    func createBoard(in folderID: UUID? = nil) -> UUID {
        let count = boards.count + 1
        var board = Whiteboard(title: count == 1 ? L("白板") : String(localized: "白板 \(count)"))
        board.folderID = folder(folderID)?.id
        if let folderID { setCollapsed(folderID, false) }
        if let last = UserDefaults.standard.string(forKey: "boardPaper"), let style = PaperStyle(rawValue: last) {
            board.paper = style
        }
        boards.insert(board, at: 0)
        selectBoard(board.id)
        return board.id
    }

    func renameBoard(_ id: UUID, to title: String) {
        mutateBoard(id) { $0.title = title }
    }

    func setBoardPaper(_ id: UUID, _ style: PaperStyle) {
        UserDefaults.standard.set(style.rawValue, forKey: "boardPaper")
        mutateBoard(id) { $0.paper = style }
    }

    func deleteBoard(_ id: UUID) {
        stopBoardJob(id)
        stopBoardImport(id)
        let images = board(id)?.boardQuestions.flatMap(\.imageIDs) ?? []
        DrawingStore.delete([id])
        ReadingPosition.forget([id])
        boards.removeAll { $0.id == id }
        releaseBoardImages(images)
        if selectedBoardID == id { selectedBoardID = nil }
    }

    /// 删掉题目的图：别的白板（导入的副本）还在用的留着
    private func releaseBoardImages(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        let used = Set(boards.flatMap { $0.boardQuestions.flatMap(\.imageIDs) })
        ImageStore.delete(ids.filter { !used.contains($0) })
    }

    func deleteBoardNote(_ boardID: UUID, _ noteID: UUID) {
        if boardJobs[boardID] == noteID { stopBoardJob(boardID) }
        mutateBoard(boardID) { $0.notes.removeAll { $0.id == noteID } }
    }

    /// 清空对话栏
    func clearBoardNotes(_ boardID: UUID) {
        stopBoardJob(boardID)
        mutateBoard(boardID) { $0.notes.removeAll() }
    }

    func stopBoardJob(_ boardID: UUID) {
        boardTasks[boardID]?.cancel()
        boardTasks[boardID] = nil
        boardJobs[boardID] = nil
    }

    // MARK: 拍照导入的题目

    /// 拍好的照片交给 AI 识别成题目（和“导入题目”一样拆分、公式写成 LaTeX、图形从照片上裁下来），
    /// 排成一块贴在纸上 origin 这个位置（纸的坐标），宽 width
    func importBoardPhoto(_ boardID: UUID, images: [Data], at origin: CGPoint, width: CGFloat) {
        guard boardImports[boardID] == nil, !images.isEmpty, board(boardID) != nil else { return }
        boardImports[boardID] = Date()
        boardImportTasks[boardID] = Task { [weak self] in
            guard let self else { return }
            do {
                let set = try await self.split(material: ImportedMaterial(name: L("拍照的题目"), images: images),
                                               requirement: "", title: "") { _ in }
                let ids = set.questions.flatMap(\.imageIDs)
                // 停止了，或者白板在识别时被删了：裁好的图不要了
                guard !Task.isCancelled, self.board(boardID) != nil else {
                    ImageStore.delete(ids)
                    throw CancellationError()
                }
                let block = BoardQuestion(x: Double(origin.x), y: Double(origin.y), width: Double(width),
                                          items: Self.withoutRepeatedFigures(set.questions))
                self.mutateBoard(boardID) { $0.questions = ($0.questions ?? []) + [block] }
            } catch {
                if !(error is CancellationError) && !(error is ConsentRequired) && !Task.isCancelled {
                    self.errorMessage = error.localizedDescription
                }
            }
            self.boardImports[boardID] = nil
            self.boardImportTasks[boardID] = nil
        }
    }

    /// 几小问共用题干里的图时，拆题时每一问都各存了一张一样的；照片上没框出图时整页也会每问存一张。
    /// 排在一块里只留第一张，多的文件删掉
    static func withoutRepeatedFigures(_ items: [Question]) -> [Question] {
        var seen: [Data] = []
        var result = items
        for i in result.indices {
            result[i].imageIDs = result[i].imageIDs.filter { id in
                guard let data = ImageStore.load(id) else { return false }
                if seen.contains(data) {
                    ImageStore.delete([id])
                    return false
                }
                seen.append(data)
                return true
            }
        }
        return result
    }

    func stopBoardImport(_ boardID: UUID) {
        boardImportTasks[boardID]?.cancel()
        boardImportTasks[boardID] = nil
        boardImports[boardID] = nil
    }

    func moveBoardQuestion(_ boardID: UUID, _ questionID: UUID, to origin: CGPoint) {
        mutateBoard(boardID) { board in
            guard let i = board.questions?.firstIndex(where: { $0.id == questionID }) else { return }
            board.questions?[i].x = Double(max(0, min(origin.x, Whiteboard.canvasWidth - 120)))
            board.questions?[i].y = Double(max(0, origin.y))
        }
    }

    func deleteBoardQuestion(_ boardID: UUID, _ questionID: UUID) {
        let images = board(boardID)?.boardQuestions.first { $0.id == questionID }?.imageIDs ?? []
        mutateBoard(boardID) { board in
            board.questions?.removeAll { $0.id == questionID }
            if board.questions?.isEmpty == true { board.questions = nil }
        }
        releaseBoardImages(images)
    }

    // MARK: 问 AI

    /// 圈出一处发给 AI（检查或提问），或者对之前的一处重新批改、接着问。回复写进对话栏里新的一条，
    /// 指出的问题按行号列在下面，画布上对应的那一行画红色波浪线
    func askBoard(_ boardID: UUID, _ ask: BoardAsk) {
        guard boardTasks[boardID] == nil, let board = board(boardID) else { return }
        let question = ask.question?.trimmingCharacters(in: .whitespacesAndNewlines)
        let purpose: RequestPurpose = question == nil ? .check : .chat
        let client: LLMClient
        do { client = try makeClient(for: purpose) } catch {
            if !(error is ConsentRequired) { errorMessage = error.localizedDescription }
            return
        }
        // Apple 端侧模型：看不了图就没法读手写（不去找云端的识图模型）。
        // 接着问之前的一处不一样：问的是那条回复，带上这一处之前的几条对话就答得了，不带手写图片照样问
        // （以前这里一律拒绝：在题目下面写了字再点“没看懂”，就会被拦下）
        let onDevice = client.config.isOnDevice
        var ask = ask
        if onDevice && ask.image != nil && !client.config.canSeeImages {
            if ask.kind == .followUp && question != nil {
                ask.image = nil
            } else {
                errorMessage = Self.cannotSeeInk.localizedDescription
                return
            }
        }
        let topic = ask.questionID.flatMap { id in board.boardQuestions.first { $0.id == id } }
        let earlier = board.notes
        let places = board.placeNumbers
        let place = ask.about.flatMap { places[$0] }
        var note = BoardNote(region: InkRegion(ask.region), x: Double(ask.region.minX), y: Double(ask.region.minY),
                             question: question)
        note.kind = ask.kind == .circle ? nil : ask.kind.rawValue
        note.about = ask.kind == .circle ? nil : ask.about
        note.questionID = topic?.id
        mutateBoard(boardID) { board in
            board.notes.append(note)
            // 新的回复一定要看得到
            board.notesHidden = false
        }
        boardJobs[boardID] = note.id

        // 端侧模型用短的提示词（TutorOnDevice）；检查按固定结构回答，行号只认圈住的这几行
        let lineCount = ask.lines.count
        let hasImage = ask.image != nil
        // 题目原文是繁体字：回答也用繁体。只在用中文回答时加：选了英文、韩语回答时，这句中文要求会和“用英文 / 韩语回答”打架
        // （做题页也是只在中文提示词里加）
        let system = (onDevice ? TutorOnDevice.boardSystem : Tutor.boardSystem())
            + (AILanguage.isEnglish ? "" : Tutor.traditionalRule(for: topic?.displayText ?? ""))
        let instruction: String
        // 接着问之前圈过的一处：对话栏下面的常用问题是针对回复的那一套（没看懂、讲详细点…）
        let followsPlace = ask.kind == .followUp && ask.about != nil
        if onDevice {
            instruction = question.map { TutorOnDevice.boardAsk($0, hasImage: hasImage, place: followsPlace ? .reply : .board) }
                ?? TutorOnDevice.boardCheck(lineCount: lineCount, hasImage: hasImage)
        } else if let question {
            instruction = followsPlace
                ? Tutor.boardFollowUpInstruction(question, place: place, lineCount: lineCount, hasImage: hasImage)
                : Tutor.boardAskInstruction(question, lineCount: lineCount, hasImage: hasImage)
        } else {
            instruction = Tutor.boardCheckInstruction(lineCount: lineCount, hasImage: hasImage)
        }
        // 题目里的图：看得了图的云端模型才发，放在手写图片后面
        let figures: [Data] = onDevice || !client.config.canSeeImages
            ? [] : (topic?.imageIDs.prefix(3).compactMap(ImageStore.load) ?? [])
        // 贴在纸上的题目、重新批改时上次的反馈，放在要求前面
        var background: [String] = []
        if let topic {
            background.append(Tutor.boardQuestionContext(topic, circled: ask.questionCircled, figures: figures.count,
                                                         hasHandwriting: hasImage, compact: onDevice))
        }
        if ask.kind == .recheck,
           let last = earlier.last(where: { $0.isCheck && $0.placeID == ask.about && !$0.text.isEmpty }) {
            background.append(Tutor.boardRecheckNote(last, compact: onDevice))
        }
        let prompt = (background + [instruction]).joined(separator: "\n\n")
        // 提问、接着问带上之前的对话（检查只看这一次写的，免得被之前的判断带偏）。
        // 接着问某一处：只带这一处的几条，别处的对话会让模型搞不清问的是哪里
        let related = followsPlace ? earlier.filter { $0.placeID == ask.about } : earlier
        let history = question == nil ? [] : Self.boardHistory(related, places: places, compact: onDevice)
        var messages = history + [LLMMessage(role: .user, parts: (ask.image.map { [LLMContent.image($0)] } ?? [])
                                             + figures.map(LLMContent.image) + [.text(prompt)])]
        let options = RequestOptions(fast: purpose.isGrading && quickGrading,
                                     structured: onDevice && question == nil ? .board(lineCount: lineCount) : nil)
        let modelName = client.config.model
        // 检查模型自己看圈出的手写图片（先转写成文字再检查，认错的字多，对的也会被判错）；
        // 只有检查模型看不了图时，才先交给识图模型（Haiku）逐行转写。
        // 提问不转写：问的可能是图形、示意图，文字表达不了
        let reader = question == nil && !client.config.canSeeImages ? ask.image.flatMap { _ in handwritingReader() } : nil

        // 端侧模型回答提问时直接写正文、不加标签：包成 <reply> 再读，公式里的小于号才不会被当成没写完的标签
        let plain = onDevice && question != nil
        func read(_ full: String) -> Tutor.BoardReply {
            Tutor.parseBoardReply(plain ? "<reply>" + OnDevice.escaped(full) + "</reply>" : full)
        }
        let lines = ask.lines
        let image = ask.image

        boardTasks[boardID] = Task { [weak self] in
            var full = ""
            var lastFlush = Date.distantPast
            do {
                if let reader, let image {
                    self?.mutateBoardNote(boardID, note.id) { $0.text = L("正在读手写…") }
                    let transcript = await AppStore.transcribe(image, with: reader)
                    try Task.checkCancellation()
                    self?.mutateBoardNote(boardID, note.id) { $0.text = "" }
                    if let transcript {
                        let text = Tutor.handwritingTranscript(transcript, title: Tutor.pick("我圈出的手写", "The handwriting I circled"))
                            + "\n\n" + Tutor.boardTranscriptNote + "\n\n" + prompt
                        messages = history + [LLMMessage(role: .user, parts: [.text(text)])]
                    }
                }
                for try await piece in client.stream(system: system, messages: messages, options: options) {
                    full += piece
                    if Date().timeIntervalSince(lastFlush) > 0.12 {
                        let shown = read(full).text
                        self?.mutateBoardNote(boardID, note.id) { $0.text = shown }
                        lastFlush = Date()
                    }
                }
                try Task.checkCancellation()
                let reply = read(full)
                if reply.text.isEmpty && reply.comments.isEmpty {
                    throw LLMError(message: L("模型没有返回内容，请重试。"))
                }
                self?.mutateBoardNote(boardID, note.id) { n in
                    n.text = reply.text
                    n.verdict = question == nil ? reply.verdict : nil
                    n.model = modelName
                    n.comments = reply.comments.map { c in
                        BoardComment(line: c.line, note: c.note,
                                     rect: lines.indices.contains(c.line - 1) ? InkRegion(lines[c.line - 1]) : nil)
                    }
                }
            } catch {
                if !(error is CancellationError) { self?.errorMessage = error.localizedDescription }
                // 没写出内容就撤掉这一条
                let shown = read(full).text
                if shown.isEmpty {
                    self?.mutateBoard(boardID) { $0.notes.removeAll { $0.id == note.id } }
                } else {
                    self?.mutateBoardNote(boardID, note.id) { $0.text = shown }
                }
            }
            // 停止后又马上问了下一处：不要把新的任务清掉
            if self?.boardJobs[boardID] == note.id {
                self?.boardJobs[boardID] = nil
                self?.boardTasks[boardID] = nil
            }
        }
    }

    /// 对话栏里之前的几条，按一问一答发给模型（只发文字）。端侧上下文小，只带最近两条
    static func boardHistory(_ notes: [BoardNote], places: [UUID: Int], compact: Bool) -> [LLMMessage] {
        let done = notes.filter { !$0.text.isEmpty }.suffix(compact ? 2 : 4)
        return done.flatMap { n in
            [LLMMessage(role: .user, parts: [.text(Tutor.boardRequestSummary(n, place: places[n.id]))]),
             LLMMessage(role: .assistant, parts: [.text(Tutor.boardReplySummary(n, limit: compact ? 400 : 1500))])]
        }
    }
}

// MARK: - 提示词

extension Tutor {
    static func boardSystem() -> String {
        pick("""
        你是一位耐心、严谨的学习辅导老师。学生在一块白板上手写题目和自己的解答（题目也可能是拍照导入、排好版贴在白板上的），会圈出其中一部分（图片）发给你，请你检查或回答问题。你的回复显示在白板旁边的对话栏里，所以要简短、直接。学生可能会在对话栏里接着问，也可能改好以后让你重新批改同一处。

        \(formatRule)
        """, """
        You are a patient, careful tutor. The student writes questions and their own working by hand on a whiteboard (a question may also have been photographed and typeset onto the whiteboard), and sends you a part they circled (an image) to check or ask about. Your reply appears in a chat panel next to the whiteboard, so keep it short and to the point. The student may ask follow-up questions in the panel, or fix their work and ask you to check the same place again.

        \(formatRule)
        """)
    }

    /// 圈到的是什么：手写图片，或者只有贴在纸上的题目
    private static func boardWhat(lineCount: Int, hasImage: Bool) -> String {
        guard hasImage else {
            return pick("我圈出的是上面这道题，还没有开始写解答。", "I circled the question above and haven't started writing my working yet.")
        }
        return pick("图片是我在白板上圈出的手写内容，可能有题目，也可能有我的解答。\(lineCount > 0 ? "图片左边的灰色数字是行号，只给你定位用，我在白板上看不到，回答里不要说“第几行”。" : "")",
                    "The image is handwriting I circled on my whiteboard. It may contain a question, my working, or both.\(lineCount > 0 ? " The gray numbers on the left of the image are line numbers, only for you to locate things; I can't see them on my whiteboard, so don't mention them." : "")")
    }

    static func boardCheckInstruction(lineCount: Int, hasImage: Bool = true) -> String {
        let lines = lineCount > 0 && hasImage
        return pick("""
        \(boardWhat(lineCount: lineCount, hasImage: hasImage))
        请像老师坐在旁边一样帮我检查：
        - 先认清题目和我写的每一步。看不清的地方直接说哪里看不清（引用附近写的内容），不要猜。
        - 第一行只输出 <verdict>correct</verdict>、<verdict>wrong</verdict> 或 <verdict>unsure</verdict>（只给程序用，我看不到）：结果和必要的过程都对判 correct；有错判 wrong；只有题目还没开始做、没写完、或者看不清没法判断，判 unsure。
        - 然后在 <reply>…</reply> 里写给我的反馈，要短、要直接，2–4 句话加必要的算式：有错时第一句直接指出最先出错的那一步、错在哪（引用我写的式子），不要先表扬、不要复述做对的步骤；然后另起一行，以“\(nextStepLabel)”开头，写出这一步改正后的式子，改正以后不是一眼就能看出怎么接着算的，把紧接着的那一步算式也写出来（单独成行写成 $$...$$）。没写完时，一句话确认已经写的没问题，再以“\(nextStepLabel)”开头写出下一步的算式。只有题目时，说从哪里入手并写出第一步。“下一步”只写到紧接着的那一步，不要一路算到最终答案。
        - 不要因为字迹判错：潦草的地方结合上下文按最说得通的读法来读，同一个字既能读成对的也能读成错的，就按对的读。不要说教。
        \(lines ? "- 判 wrong 时，在 </reply> 后面为每一处需要改的地方单独写一行 <comment line=\"行号\">一句话说清这一行错在哪</comment>，行号是图片左边的数字，按从上到下的顺序写，最多 4 处；怎么改写在 <reply> 的“下一步”里，这里不用重复。判 correct 时不写 comment。这些地方会在白板上用红色波浪线标出，按 comment 的先后标上 ①②③④；<reply> 里提到它们时直接用 ①②③④ 指代，或者引用我写的式子，不要说“第几行”，comment 里也一样。\n" : "")标签外面不要写其他内容。
        """, """
        \(boardWhat(lineCount: lineCount, hasImage: hasImage))
        Please check it like a teacher sitting next to me:
        - First read the question and each step I wrote. If something is unreadable, say which part you can't read (quote what's nearby); don't guess.
        - On the first line, output only <verdict>correct</verdict>, <verdict>wrong</verdict> or <verdict>unsure</verdict> (for the app; I won't see it): correct when the result and the necessary working are right; wrong when something is wrong; unsure when there is only a question with no working yet, the working is unfinished, or it can't be read.
        - Then write your feedback to me inside <reply>…</reply>, short and direct, 2–4 sentences plus the necessary expressions. If something is wrong, the first sentence names the first step that goes wrong and what is wrong with it (quote what I wrote), with no praise first and no recap of the correct steps; then, on a new line starting with "\(nextStepLabel)", write the corrected version of that step, and if it is not obvious how to continue from there, also the expression for the step right after it (on its own line as $$...$$). If the working is unfinished, confirm in one sentence that what's there is fine, then write the expression for the next step after "\(nextStepLabel)". If there is only a question, say where to start and write the first step. The "next step" goes only as far as the very next step; don't carry on to the final answer.
        - Never judge wrong because of penmanship: read messy writing the way that makes sense in context, and if a character could be read either as right or as wrong, read it as right. Don't lecture.
        \(lines ? "- When the verdict is wrong, after </reply> write one separate line for each place that needs fixing: <comment line=\"line number\">one sentence on what is wrong in this line</comment>, using the numbers on the left of the image, in order from top to bottom, at most 4; how to fix it goes in the next-step part of <reply>, so don't repeat it here. No comment when the verdict is correct. These places get a red wavy underline on the whiteboard, labeled ①②③④ in the order of the comments; in <reply>, refer to them as ①②③④ or quote what I wrote, never as \"line 3\", and the same in the comments.\n" : "")Write nothing outside the tags.
        """)
    }

    static func boardAskInstruction(_ question: String, lineCount: Int, hasImage: Bool = true) -> String {
        let lines = lineCount > 0 && hasImage
        let (question, detailed) = AskPreset.resolve(question, in: .board)
        return pick("""
        \(hasImage ? boardWhat(lineCount: lineCount, hasImage: true) : "我圈出的是上面这道题。")

        【我的问题】\(question)

        在 <reply>…</reply> 里回答，像老师在旁边跟我说的话：紧扣我圈出的内容，\(detailed ? detailedAnswerRule : "几句话说清楚，必要时写出关键推导。")\(lines ? "要指出某一行时，可以在 </reply> 后面单独写 <comment line=\"行号\">一句话</comment>，最多 3 处，<reply> 里按先后用 ①②③ 指代它们。" : "")标签外面不要写其他内容。
        """, """
        \(hasImage ? boardWhat(lineCount: lineCount, hasImage: true) : "I circled the question above.")

        [My question] \(question)

        Answer inside <reply>…</reply>, like a teacher talking to me: stick to what I circled. \(detailed ? detailedAnswerRule : "A few sentences, with the key derivation if needed.")\(lines ? " To point at a particular line, after </reply> you may write <comment line=\"line number\">one sentence</comment> on its own line, at most 3, and refer to them in <reply> as ①②③ in that order." : "") Write nothing outside the tags.
        """)
    }

    /// 在对话栏里打字接着问之前圈过的一处（place 是那一处的号；图片是那一处现在的笔迹）
    static func boardFollowUpInstruction(_ question: String, place: Int?, lineCount: Int, hasImage: Bool) -> String {
        let lines = lineCount > 0 && hasImage
        let (question, detailed) = AskPreset.resolve(question, in: .reply)
        let n = place.map { "\($0)" } ?? "?"
        return pick("""
        我接着问白板上的第 \(n) 处（上面的对话就是关于这一处的）。\(hasImage ? "图片是这一处现在的样子（我在白板上圈出的手写）。\(lineCount > 0 ? "图片左边的灰色数字是行号，只给你定位用，我在白板上看不到，回答里不要说“第几行”。" : "")" : "")
        【我接着问】\(question)

        接着上面的对话回答，在 <reply>…</reply> 里写，\(detailed ? detailedAnswerRule : "几句话说清楚，必要时写出关键推导。")\(lines ? "要指出某一行时，可以在 </reply> 后面单独写 <comment line=\"行号\">一句话</comment>，最多 3 处，<reply> 里按先后用 ①②③ 指代它们。" : "")标签外面不要写其他内容。
        """, """
        This is a follow-up about place \(n) on my whiteboard (the conversation above is about this place).\(hasImage ? " The image shows this place as it is now (handwriting I circled on my whiteboard).\(lineCount > 0 ? " The gray numbers on the left of the image are line numbers, only for you to locate things; I can't see them, so don't mention them." : "")" : "")
        [My follow-up question] \(question)

        Answer following on from our conversation above, inside <reply>…</reply>. \(detailed ? detailedAnswerRule : "A few sentences, with the key derivation if needed.")\(lines ? " To point at a particular line, after </reply> you may write <comment line=\"line number\">one sentence</comment> on its own line, at most 3, and refer to them in <reply> as ①②③ in that order." : "") Write nothing outside the tags.
        """)
    }

    /// 贴在纸上的题目（拍照导入时识别出来的原文）。原题上印的答案只给模型参考。
    /// circled：题目是我圈进来的；否则是按位置找的、紧挨在上面的那道，不一定就是这道题
    static func boardQuestionContext(_ block: BoardQuestion, circled: Bool, figures: Int, hasHandwriting: Bool,
                                     compact: Bool) -> String {
        let head: String
        if circled || !hasHandwriting {
            head = pick("【白板上的题目】（拍照导入的原题）", "[The question on my whiteboard] (photographed and typeset)")
        } else {
            head = pick("【白板上紧挨在我圈的地方上面的题目】（拍照导入的原题；我圈的手写多半是在做这道题，如果图片里写的和它对不上，就只按图片来）",
                        "[The question just above what I circled on my whiteboard] (photographed and typeset; my circled working is most likely for this question, but if what's in the image doesn't match it, go by the image only)")
        }
        var parts = [head]
        parts.append(clip(block.displayText, compact ? 1200 : 6000))
        if figures > 0 {
            parts.append(hasHandwriting
                ? pick("（题目里的图在我手写那张图片后面。）", "(The figures from the question come after the image of my handwriting.)")
                : pick("（题目里的图见图片。）", "(The figures from the question are in the images.)"))
        }
        let answers = block.items.compactMap { q -> String? in
            guard let a = q.referenceAnswer?.trimmingCharacters(in: .whitespacesAndNewlines), !a.isEmpty else { return nil }
            return block.items.count > 1 ? BoardQuestion.labelPrefix(q.label) + a : a
        }
        if !answers.isEmpty {
            parts.append(pick("【原题上印的答案】（只给你参考，不要直接告诉我）", "[Answer printed with the question] (for your reference only; don't just tell me)"))
            parts.append(clip(answers.joined(separator: "\n"), compact ? 400 : 2000))
        }
        return parts.joined(separator: "\n")
    }

    /// 重新批改：上次检查这一处时说的，帮模型看出改对了没有；但要按现在写的重新判
    static func boardRecheckNote(_ last: BoardNote, compact: Bool) -> String {
        let verdict: String
        switch last.verdict {
        case "correct": verdict = pick("判为正确", "judged correct")
        case "wrong": verdict = pick("判为有错", "judged wrong")
        default: verdict = pick("没写完或没法判断", "unfinished or couldn't be judged")
        }
        let marks = last.comments.enumerated().map { "\(circled($0.offset + 1)) \($0.element.displayNote)" }.joined(separator: "\n")
        let feedback = clip(last.text, compact ? 300 : 800) + (marks.isEmpty ? "" : "\n" + marks)
        return pick("""
        【上次检查这一处时（\(verdict)）的反馈】
        \(feedback)
        我按上次的反馈改过了。上面只用来了解我改了什么：请只根据图片里现在写的重新批改，改对了的地方不要再算错，新出的错也要指出来。
        """, """
        [Your feedback when you last checked this place (\(verdict))]
        \(feedback)
        I have revised my work based on that feedback. Use it only to see what I changed: check again based only on what is written in the image now; don't count places I have fixed as wrong, and point out any new mistakes.
        """)
    }

    /// 发给模型的历史里，之前的一条请求写成什么
    static func boardRequestSummary(_ note: BoardNote, place: Int?) -> String {
        let n = place.map { "\($0)" } ?? "?"
        switch note.noteKind {
        case .circle:
            if let q = note.question {
                return pick("（我圈出白板上的第 \(n) 处问）\(AskPreset.resolve(q, in: .board).text)",
                            "(I circled place \(n) on my whiteboard and asked) \(AskPreset.resolve(q, in: .board).text)")
            }
            return pick("（我圈出白板上的第 \(n) 处，请你检查）", "(I circled place \(n) on my whiteboard and asked you to check it)")
        case .recheck:
            return pick("（我改过第 \(n) 处以后，请你重新批改）", "(I revised place \(n) and asked you to check it again)")
        case .followUp:
            guard note.about != nil else {
                return pick("（问白板上的题目）", "(about the question on my whiteboard) ") + AskPreset.resolve(note.question ?? "", in: .board).text
            }
            return pick("（接着问第 \(n) 处）", "(follow-up about place \(n)) ") + AskPreset.resolve(note.question ?? "", in: .reply).text
        }
    }

    /// 发给模型的历史里，之前的一条回复写成什么（结论、反馈、指出的几处）
    static func boardReplySummary(_ note: BoardNote, limit: Int) -> String {
        var head = ""
        if note.isCheck {
            switch note.verdict {
            case "correct": head = pick("（判为正确）", "(judged correct) ")
            case "wrong": head = pick("（判为有错）", "(judged wrong) ")
            default: head = pick("（没写完或没法判断）", "(unfinished or couldn't be judged) ")
            }
        }
        let marks = note.comments.enumerated().map { "\(circled($0.offset + 1)) \($0.element.displayNote)" }.joined(separator: "\n")
        return head + clip(note.text, limit) + (marks.isEmpty ? "" : "\n" + marks)
    }

    struct BoardReply: Equatable {
        /// correct / wrong / unsure；还没判出来是 nil
        var verdict: String?
        var text: String
        var comments: [InkMark]
    }

    /// 解析白板的回复；流式输出时也能调用：text 是到目前为止写好的反馈，没写完的标签不显示
    static func parseBoardReply(_ output: String) -> BoardReply {
        var verdict: String?
        if let v = tag("verdict", in: output)?.lowercased() {
            if v.hasPrefix("correct") || v.hasPrefix("正确") || v == "true" {
                verdict = "correct"
            } else if v.hasPrefix("wrong") || v.hasPrefix("错") || v == "false" {
                verdict = "wrong"
            } else {
                verdict = "unsure"
            }
        }
        let pattern = #"<comment\s+line\s*=\s*["'“”]?\s*(\d+)\s*["'“”]?\s*>([\s\S]*?)</comment>"#
        var comments: [InkMark] = []
        if let regex = try? NSRegularExpression(pattern: pattern) {
            let ns = output as NSString
            for match in regex.matches(in: output, range: NSRange(location: 0, length: ns.length)) {
                guard let line = Int(ns.substring(with: match.range(at: 1))), line > 0 else { continue }
                let note = unescapeEntities(ns.substring(with: match.range(at: 2))).trimmingCharacters(in: .whitespacesAndNewlines)
                if !note.isEmpty { comments.append(InkMark(line: line, note: note)) }
            }
        }

        var text: String
        if let open = output.range(of: "<reply>") {
            let rest = output[open.upperBound...]
            text = String(rest.range(of: "</reply>").map { rest[..<$0.lowerBound] } ?? rest)
        } else if output.contains("<reply") || (output.contains("<verdict") && !output.contains("</verdict>")) {
            // 还在写 <reply>、<verdict> 这个标签
            text = ""
        } else {
            // 没按格式写：标签外面的都算
            text = textOutsideTags(["verdict", "comment"], in: output)
        }
        // 写在反馈里的 comment、还没写完的标签不显示
        text = text.replacingOccurrences(of: #"<comment[\s\S]*?(</comment>|$)"#, with: "", options: .regularExpression)
        if let r = text.range(of: "<[^>]*$", options: .regularExpression) { text.removeSubrange(r) }
        text = text.replacingOccurrences(of: "</?(verdict|reply)>", with: "", options: .regularExpression)
        return BoardReply(verdict: verdict, text: unescapeEntities(text).trimmingCharacters(in: .whitespacesAndNewlines),
                          comments: Array(comments.prefix(6)))
    }
}
