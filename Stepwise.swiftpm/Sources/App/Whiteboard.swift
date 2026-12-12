import Foundation
import CoreGraphics

// MARK: - AI 白板：数据操作、提示词和回复解析

extension Whiteboard {
    /// 画布的宽度（纸的坐标）；高度随写的内容往下加长
    static let canvasWidth: CGFloat = 2400
    /// 便签的宽度（屏幕上的点，不随缩放变）；拖右下角放大缩小以后乘上便签自己的倍数
    static let stickyWidth: CGFloat = 280
    /// 便签能拖到多小、多大（倍数）
    static let stickyScales: ClosedRange<CGFloat> = 0.75...2.5

    /// 框住一处后，便签放在哪里：右边放得下放右边，放不下放左边，再放不下放下面；和已有的便签叠在一起时往下挪。
    /// 便签按屏幕大小画，不随缩放变，所以位置一律按 1 倍缩放来排（heights 是量到的每张便签的高度，屏幕上的点）。
    /// 以前按放便签那一刻的缩放换算：缩得很小时，上面一张高的便签在纸上折算成几千，新便签被推到老远，离框住的字很远
    static func stickySpot(for region: CGRect, avoiding notes: [BoardNote] = [],
                           heights: [UUID: CGFloat] = [:]) -> CGPoint {
        let z: CGFloat = 1
        let gap: CGFloat = 28 / z
        let width = stickyWidth / z
        var spot: CGPoint
        if region.maxX + gap + width <= canvasWidth {
            spot = CGPoint(x: region.maxX + gap, y: region.minY)
        } else if region.minX - gap - width >= 0 {
            spot = CGPoint(x: region.minX - gap - width, y: region.minY)
        } else {
            spot = CGPoint(x: max(0, region.minX), y: region.maxY + gap)
        }
        // 收起的便签只是一个小标签
        let others = notes.map { note in
            let h = note.minimized ? 34 : (heights[note.id] ?? estimatedHeight(note))
            let w = note.minimized ? 70 : note.width
            return CGRect(x: note.x, y: note.y, width: Double(w / z), height: Double(h / z))
        }
        for _ in 0..<30 {
            let mine = CGRect(x: spot.x, y: spot.y, width: width, height: 160 / z)
            guard let hit = others.first(where: { $0.intersects(mine) }) else { break }
            spot.y = hit.maxY + 16 / z
        }
        return spot
    }

    /// 没量到时估一下便签有多高（屏幕上的点）：每段按一行 16 个字折行，段与段之间留空
    static func estimatedHeight(_ note: BoardNote) -> CGFloat {
        func height(_ text: String, perLine: Int, lineHeight: CGFloat) -> CGFloat {
            text.components(separatedBy: "\n").reduce(0) { sum, line in
                let n = line.trimmingCharacters(in: .whitespaces).count
                return sum + (n == 0 ? 6 : CGFloat((n + perLine - 1) / perLine) * lineHeight + 8)
            }
        }
        let body = height(note.text, perLine: 16, lineHeight: 23)
        let comments = note.comments.reduce(0) { $0 + height($1.note, perLine: 17, lineHeight: 20) + 6 }
        return 60 + max(body, 46) + comments
    }
}

extension BoardNote {
    var isCheck: Bool { question == nil }
    /// 拖右下角放大缩小的倍数
    var sizeScale: CGFloat { CGFloat(scale ?? 1) }
    /// 便签现在的宽度（屏幕上的点）
    var width: CGFloat { Whiteboard.stickyWidth * sizeScale }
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
        DrawingStore.delete([id])
        ReadingPosition.forget([id])
        boards.removeAll { $0.id == id }
        if selectedBoardID == id { selectedBoardID = nil }
    }

    func deleteBoardNote(_ boardID: UUID, _ noteID: UUID) {
        if boardJobs[boardID] == noteID { stopBoardJob(boardID) }
        mutateBoard(boardID) { $0.notes.removeAll { $0.id == noteID } }
    }

    func stopBoardJob(_ boardID: UUID) {
        boardTasks[boardID]?.cancel()
        boardTasks[boardID] = nil
        boardJobs[boardID] = nil
    }

    /// 便签放回它框住的地方旁边（离得太远、找不到时用），避开别的便签。返回放好的位置（画布坐标），好翻过去
    @discardableResult
    func returnBoardNote(_ boardID: UUID, _ noteID: UUID, stickyHeights: [UUID: CGFloat] = [:]) -> CGPoint? {
        guard let board = board(boardID), let note = board.notes.first(where: { $0.id == noteID }) else { return nil }
        let others = board.notes.filter { $0.id != noteID }
        let spot = Whiteboard.stickySpot(for: note.region.rect, avoiding: others, heights: stickyHeights)
        mutateBoardNote(boardID, noteID) { n in
            n.x = spot.x
            n.y = spot.y
        }
        return spot
    }

    /// 框选一处发给 AI。image：框住的笔迹，左边印了行号；lines：每一行在画布上的位置（行号从 1 开始）；
    /// question 为 nil 时是检查。回复写在一张便签上，指出的问题按行号列在下面
    func askBoard(_ boardID: UUID, region: CGRect, lines: [CGRect], image: Data, question: String?,
                  stickyHeights: [UUID: CGFloat] = [:]) {
        guard boardTasks[boardID] == nil, board(boardID) != nil else { return }
        let purpose: RequestPurpose = question == nil ? .check : .chat
        let client: LLMClient
        do { client = try makeClient(for: purpose) } catch {
            if !(error is ConsentRequired) { errorMessage = error.localizedDescription }
            return
        }
        // Apple 端侧模型：白板上只有手写，看不了图就没法回答（不去找云端的识图模型）
        let onDevice = client.config.isOnDevice
        if onDevice && !client.config.canSeeImages {
            errorMessage = Self.cannotSeeHandwriting.localizedDescription
            return
        }
        let spot = Whiteboard.stickySpot(for: region, avoiding: board(boardID)?.notes ?? [], heights: stickyHeights)
        let note = BoardNote(region: InkRegion(region), x: spot.x, y: spot.y,
                             question: question?.trimmingCharacters(in: .whitespacesAndNewlines))
        mutateBoard(boardID) { board in
            board.notes.append(note)
            // 新的回复一定要看得到
            board.notesHidden = false
        }
        boardJobs[boardID] = note.id
        // 端侧模型用短的提示词（TutorOnDevice）；检查按固定结构回答，行号只认框住的这几行
        let system = onDevice ? TutorOnDevice.boardSystem : Tutor.boardSystem()
        let instruction: String
        if onDevice {
            instruction = question.map { TutorOnDevice.boardAsk($0) } ?? TutorOnDevice.boardCheck(lineCount: lines.count)
        } else {
            instruction = question.map { Tutor.boardAskInstruction($0, lineCount: lines.count) }
                ?? Tutor.boardCheckInstruction(lineCount: lines.count)
        }
        var messages = [LLMMessage(role: .user, parts: [.image(image), .text(instruction)])]
        let options = RequestOptions(fast: purpose.isGrading && quickGrading,
                                     structured: onDevice && question == nil ? .board(lineCount: lines.count) : nil)
        let modelName = client.config.model
        // 检查模型自己看框选的手写图片（先转写成文字再检查，认错的字多，对的也会被判错）；
        // 只有检查模型看不了图时，才先交给识图模型（Haiku）逐行转写。
        // 提问不转写：问的可能是图形、示意图，文字表达不了
        let reader = question == nil && !client.config.canSeeImages ? handwritingReader() : nil

        // 端侧模型回答提问时直接写正文、不加标签：包成 <reply> 再读，公式里的小于号才不会被当成没写完的标签
        let plain = onDevice && question != nil
        func read(_ full: String) -> Tutor.BoardReply {
            Tutor.parseBoardReply(plain ? "<reply>" + OnDevice.escaped(full) + "</reply>" : full)
        }

        boardTasks[boardID] = Task { [weak self] in
            var full = ""
            var lastFlush = Date.distantPast
            do {
                if let reader {
                    self?.mutateBoardNote(boardID, note.id) { $0.text = L("正在读手写…") }
                    let lines = await AppStore.transcribe(image, with: reader)
                    try Task.checkCancellation()
                    self?.mutateBoardNote(boardID, note.id) { $0.text = "" }
                    if let lines {
                        let text = Tutor.handwritingTranscript(lines, title: Tutor.pick("我框选的手写", "The handwriting I selected"))
                            + "\n\n" + Tutor.boardTranscriptNote + "\n\n" + instruction
                        messages = [LLMMessage(role: .user, parts: [.text(text)])]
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
                // 没写出内容就撤掉这张便签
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
}

// MARK: - 提示词

extension Tutor {
    static func boardSystem() -> String {
        pick("""
        你是一位耐心、严谨的学习辅导老师。学生在一块白板上手写题目和自己的解答，会框选其中一部分（图片）发给你，请你检查或回答问题。你的回复会写在白板上的一张便签里，所以要简短、直接。

        \(formatRule)
        """, """
        You are a patient, careful tutor. The student writes questions and their own working by hand on a whiteboard, and sends you a part of it they selected (an image) to check or ask about. Your reply goes on a sticky note on the whiteboard, so keep it short and to the point.

        \(formatRule)
        """)
    }

    static func boardCheckInstruction(lineCount: Int) -> String {
        let lines = lineCount > 0
        return pick("""
        图片是我在白板上框选的手写内容，可能有题目，也可能有我的解答。\(lines ? "图片左边的灰色数字是行号，只给你定位用，我在白板上看不到，回答里不要说“第几行”。" : "")
        请像老师坐在旁边一样帮我检查：
        - 先认清题目和我写的每一步。看不清的地方直接说哪里看不清（引用附近写的内容），不要猜。
        - 第一行只输出 <verdict>correct</verdict>、<verdict>wrong</verdict> 或 <verdict>unsure</verdict>（只给程序用，我看不到）：结果和必要的过程都对判 correct；有错判 wrong；只有题目还没开始做、没写完、或者看不清没法判断，判 unsure。
        - 然后在 <reply>…</reply> 里写给我的反馈，要短、要直接，2–4 句话加必要的算式：有错时第一句直接指出最先出错的那一步、错在哪（引用我写的式子），不要先表扬、不要复述做对的步骤；然后另起一行，以“\(nextStepLabel)”开头，写出这一步改正后的式子，改正以后不是一眼就能看出怎么接着算的，把紧接着的那一步算式也写出来（单独成行写成 $$...$$）。没写完时，一句话确认已经写的没问题，再以“\(nextStepLabel)”开头写出下一步的算式。只有题目时，说从哪里入手并写出第一步。“下一步”只写到紧接着的那一步，不要一路算到最终答案。
        - 不要因为字迹判错：潦草的地方结合上下文按最说得通的读法来读，同一个字既能读成对的也能读成错的，就按对的读。不要说教。
        \(lines ? "- 判 wrong 时，在 </reply> 后面为每一处需要改的地方单独写一行 <comment line=\"行号\">一句话说清这一行错在哪</comment>，行号是图片左边的数字，按从上到下的顺序写，最多 4 处；怎么改写在 <reply> 的“下一步”里，这里不用重复。判 correct 时不写 comment。这些地方会在白板上用红色波浪线标出，按 comment 的先后标上 ①②③④；<reply> 里提到它们时直接用 ①②③④ 指代，或者引用我写的式子，不要说“第几行”，comment 里也一样。\n" : "")标签外面不要写其他内容。
        """, """
        The image is handwriting I selected on my whiteboard. It may contain a question, my working, or both.\(lines ? " The gray numbers on the left of the image are line numbers, only for you to locate things; I can't see them on my whiteboard, so don't mention them." : "")
        Please check it like a teacher sitting next to me:
        - First read the question and each step I wrote. If something is unreadable, say which part you can't read (quote what's nearby); don't guess.
        - On the first line, output only <verdict>correct</verdict>, <verdict>wrong</verdict> or <verdict>unsure</verdict> (for the app; I won't see it): correct when the result and the necessary working are right; wrong when something is wrong; unsure when there is only a question with no working yet, the working is unfinished, or it can't be read.
        - Then write your feedback to me inside <reply>…</reply>, short and direct, 2–4 sentences plus the necessary expressions. If something is wrong, the first sentence names the first step that goes wrong and what is wrong with it (quote what I wrote), with no praise first and no recap of the correct steps; then, on a new line starting with "\(nextStepLabel)", write the corrected version of that step, and if it is not obvious how to continue from there, also the expression for the step right after it (on its own line as $$...$$). If the working is unfinished, confirm in one sentence that what's there is fine, then write the expression for the next step after "\(nextStepLabel)". If there is only a question, say where to start and write the first step. The "next step" goes only as far as the very next step; don't carry on to the final answer.
        - Never judge wrong because of penmanship: read messy writing the way that makes sense in context, and if a character could be read either as right or as wrong, read it as right. Don't lecture.
        \(lines ? "- When the verdict is wrong, after </reply> write one separate line for each place that needs fixing: <comment line=\"line number\">one sentence on what is wrong in this line</comment>, using the numbers on the left of the image, in order from top to bottom, at most 4; how to fix it goes in the next-step part of <reply>, so don't repeat it here. No comment when the verdict is correct. These places get a red wavy underline on the whiteboard, labeled ①②③④ in the order of the comments; in <reply>, refer to them as ①②③④ or quote what I wrote, never as \"line 3\", and the same in the comments.\n" : "")Write nothing outside the tags.
        """)
    }

    static func boardAskInstruction(_ question: String, lineCount: Int) -> String {
        let lines = lineCount > 0
        let (question, detailed) = AskPreset.resolve(question, in: .board)
        return pick("""
        图片是我在白板上框选的手写内容。\(lines ? "图片左边的灰色数字是行号，只给你定位用，我在白板上看不到，回答里不要说“第几行”。" : "")

        【我的问题】\(question)

        在 <reply>…</reply> 里回答，像老师写在便签上的话：紧扣我框住的内容，\(detailed ? detailedAnswerRule : "几句话说清楚，必要时写出关键推导。")\(lines ? "要指出某一行时，可以在 </reply> 后面单独写 <comment line=\"行号\">一句话</comment>，最多 3 处，<reply> 里按先后用 ①②③ 指代它们。" : "")标签外面不要写其他内容。
        """, """
        The image is handwriting I selected on my whiteboard.\(lines ? " The gray numbers on the left of the image are line numbers, only for you to locate things; I can't see them, so don't mention them." : "")

        [My question] \(question)

        Answer inside <reply>…</reply>, like a teacher's words on a sticky note: stick to what I selected. \(detailed ? detailedAnswerRule : "A few sentences, with the key derivation if needed.")\(lines ? " To point at a particular line, after </reply> you may write <comment line=\"line number\">one sentence</comment> on its own line, at most 3, and refer to them in <reply> as ①②③ in that order." : "") Write nothing outside the tags.
        """)
    }

    struct BoardReply: Equatable {
        /// correct / wrong / unsure；还没判出来是 nil
        var verdict: String?
        var text: String
        var comments: [InkMark]
    }

    /// 解析白板便签的回复；流式输出时也能调用：text 是到目前为止写好的反馈，没写完的标签不显示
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
