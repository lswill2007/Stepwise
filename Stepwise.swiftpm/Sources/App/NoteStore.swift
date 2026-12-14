import Foundation

/// 正在进行的笔记 AI 任务：生成整篇笔记，或者回答选中文字的提问
struct NoteJob: Equatable {
    var label: String
    /// 提问时：显示在哪一块后面
    var afterBlock: UUID?
    /// 圈出来问时：正在写哪一条页边批注
    var commentID: UUID?
    var startedAt = Date()
    /// 生成笔记时的进度（问答、出题时为 nil）
    var progress: GenerationProgress?
}

/// 生成笔记时一部分的请求：在后台收着，笔记页每 0.2 秒把收到的放进笔记
@MainActor
final class StreamBuffer {
    var text = ""
    var finished = false
    var error: Error?
    var task: Task<Void, Never>?
}

/// 笔记一块里插进了内容，y 以下的笔迹要往下挪 dy（笔记页上的画布收到后处理，标记 handled）
final class InkShiftRequest {
    let blockID: UUID
    let below: CGFloat
    let by: CGFloat
    var handled = false

    init(blockID: UUID, below: CGFloat, by: CGFloat) {
        self.blockID = blockID
        self.below = below
        self.by = by
    }
}

extension Notification.Name {
    static let noteInkShift = Notification.Name("noteInkShift")
}

extension AppStore {
    /// 左侧题集列表里的题集（不含笔记的练习题集）
    var questionSets: [QuestionSet] { sets.filter { $0.noteID == nil } }

    func note(_ id: UUID?) -> NoteDoc? {
        notes.first { $0.id == id }
    }

    func mutateNote(_ id: UUID, _ change: (inout NoteDoc) -> Void) {
        guard let i = notes.firstIndex(where: { $0.id == id }) else { return }
        change(&notes[i])
    }

    func selectNote(_ id: UUID?) {
        // 自己翻到别的笔记：临时荧光笔不用再留着
        if activeNoteGuide?.noteID != id { activeNoteGuide = nil }
        selectedNoteID = id
        if id != nil {
            selectedSetID = nil
            selectedQuestionID = nil
        }
    }

    /// 新建一篇空笔记（连同存放练习题的题集）
    @discardableResult
    func createNote(title: String, sourceName: String = "", prompt: String = "") -> UUID {
        let exerciseSet = QuestionSet(title: String(localized: "笔记练习：\(title)"), questions: [])
        var doc = NoteDoc(title: title, sourceName: sourceName, prompt: prompt, exerciseSetID: exerciseSet.id)
        doc.blocks = []
        doc.paperWidth = NoteDoc.currentPaperWidth
        doc.bodyFont = NoteDoc.currentBodyFont
        var linked = exerciseSet
        linked.noteID = doc.id
        sets.append(linked)
        notes.insert(doc, at: 0)
        selectNote(doc.id)
        return doc.id
    }

    func setPageInkAnchors(_ id: UUID, _ anchors: [String: [Double]]) {
        mutateNote(id) { $0.pageInkAnchors = anchors }
    }

    func renameNote(_ id: UUID, to title: String) {
        mutateNote(id) { $0.title = title }
    }

    func deleteNote(_ id: UUID) {
        stopNoteJob(id)
        if let doc = note(id) {
            deleteSet(doc.exerciseSetID)
            // 每一块上的涂鸦，和整页空白处的涂鸦
            DrawingStore.delete(doc.blocks.map(\.id) + [id])
            // 导入的 PDF：每一页上的笔迹和原文件
            if let pdf = doc.pdf {
                DrawingStore.delete(pdf.pages.map(\.id))
                PDFStore.delete(pdf.file)
            }
        }
        notes.removeAll { $0.id == id }
        ReadingPosition.forget([id])
        if selectedNoteID == id { selectedNoteID = nil }
    }

    // MARK: 块

    /// after 为 nil 时加在最后
    func insertBlock(_ block: NoteBlock, in docID: UUID, after: UUID?) {
        mutateNote(docID) { doc in
            if let after, let i = doc.blocks.firstIndex(where: { $0.id == after }) {
                doc.blocks.insert(block, at: i + 1)
            } else {
                doc.blocks.append(block)
            }
        }
    }

    /// 手写块换纸；新加的手写块用上次选的纸
    func setBlockPaper(_ docID: UUID, _ blockID: UUID, _ style: PaperStyle) {
        UserDefaults.standard.set(style.rawValue, forKey: "noteCanvasPaper")
        mutateNote(docID) { doc in
            guard let i = doc.blocks.firstIndex(where: { $0.id == blockID }) else { return }
            doc.blocks[i].paper = style
        }
    }

    /// 练习题折起来 / 展开
    func setBlockCollapsed(_ docID: UUID, _ blockID: UUID, _ collapsed: Bool) {
        mutateNote(docID) { doc in
            guard let i = doc.blocks.firstIndex(where: { $0.id == blockID }) else { return }
            doc.blocks[i].collapsed = collapsed ? true : nil
        }
    }

    func updateBlockText(_ docID: UUID, _ blockID: UUID, _ text: String) {
        mutateNote(docID) { doc in
            guard let i = doc.blocks.firstIndex(where: { $0.id == blockID }), doc.blocks[i].text != text else { return }
            doc.blocks[i].text = text
        }
    }

    func moveBlock(_ docID: UUID, _ blockID: UUID, by offset: Int) {
        mutateNote(docID) { doc in
            guard let i = doc.blocks.firstIndex(where: { $0.id == blockID }) else { return }
            let j = i + offset
            guard doc.blocks.indices.contains(j) else { return }
            doc.blocks.swapAt(i, j)
        }
        renumberExercises(docID)
    }

    /// 删除一块；练习题连同它的作答记录、手写和由它出的变式题一起删
    func deleteBlock(_ docID: UUID, _ blockID: UUID) {
        guard let doc = note(docID), let block = doc.blocks.first(where: { $0.id == blockID }) else { return }
        if block.kind == .exercise, let qID = block.questionID {
            for q in exerciseQuestions(docID, qID) {
                cancelReply(q.id)
                ImageStore.delete(q.imageIDs + q.messages.flatMap(\.imageIDs) + (q.previousAttempts ?? []).flatMap { $0.flatMap(\.imageIDs) })
                DrawingStore.delete([q.id])
                if let si = sets.firstIndex(where: { $0.id == doc.exerciseSetID }) {
                    sets[si].questions.removeAll { $0.id == q.id }
                }
            }
        }
        // 圈在这一块上的批注一起删：留着的话看不见、删不掉，还一直占着页边
        let commentIDs = Set((doc.comments ?? []).filter { $0.blockID == blockID }.map(\.id))
        if let commentID = noteJobs[docID]?.commentID, commentIDs.contains(commentID) { stopNoteJob(docID) }
        DrawingStore.delete([blockID])
        mutateNote(docID) {
            $0.blocks.removeAll { $0.id == blockID }
            if !commentIDs.isEmpty { $0.comments?.removeAll { commentIDs.contains($0.id) } }
        }
        renumberExercises(docID)
    }

    /// 练习题按在笔记里的先后编号（第 1、2、3 题），题集里的顺序也跟着排；做完后出的变式题（“2-新1”）跟着原题改号
    /// 旧笔记按 460 的窄纸排版。上面还没有涂鸦和圈出来问的，打开时换成新的纸宽和排版（公式、表格少换行）；
    /// 已经写画过的保持原来的排版，笔迹才能和文字对得上
    func upgradePaperIfClean(_ docID: UUID) {
        guard let doc = note(docID), doc.paperWidth == nil else { return }
        guard (doc.comments ?? []).isEmpty, !doc.blocks.contains(where: { DrawingStore.exists($0.id) }) else { return }
        mutateNote(docID) { $0.paperWidth = NoteDoc.currentPaperWidth }
    }

    /// 换成试卷字体之前的笔记：上面还没有涂鸦（文字上的、空白处的）和圈出来问的，打开时换成试卷字体；
    /// 已经写画过的保持原来的黑体，笔迹才能和文字对得上
    func upgradeFontIfClean(_ docID: UUID) {
        guard let doc = note(docID), doc.bodyFont == nil, doc.paperWidth != nil else { return }
        guard (doc.comments ?? []).isEmpty, !DrawingStore.exists(doc.id),
              !doc.blocks.contains(where: { $0.kind != .canvas && DrawingStore.exists($0.id) }) else { return }
        mutateNote(docID) { $0.bodyFont = NoteDoc.currentBodyFont }
    }

    func renumberExercises(_ docID: UUID) {
        guard let doc = note(docID), let si = sets.firstIndex(where: { $0.id == doc.exerciseSetID }) else { return }
        // 先按旧题号把每道题和它的变式题分好组，再改号
        let groups = doc.blocks.compactMap { $0.questionID }.map { exerciseQuestions(docID, $0) }
        let grouped = Set(groups.flatMap { $0.map(\.id) })
        var ordered: [Question] = []
        for (n, group) in groups.enumerated() {
            guard let first = group.first else { continue }
            let old = first.label
            for var q in group {
                q.label = q.id == first.id ? "\(n + 1)" : "\(n + 1)" + q.label.dropFirst(old.count)
                ordered.append(q)
            }
        }
        // 不在任何一块里的题（理论上没有）放在最后，不丢
        ordered += sets[si].questions.filter { !grouped.contains($0.id) }
        if ordered != sets[si].questions { sets[si].questions = ordered }
    }

    /// 一道练习题，以及做完后由它出的变式题（“3-新1”接在“3”后面）
    func exerciseQuestions(_ docID: UUID, _ qID: UUID) -> [Question] {
        guard let doc = note(docID), let set = set(doc.exerciseSetID),
              let i = set.questions.firstIndex(where: { $0.id == qID }) else { return [] }
        let label = set.questions[i].label
        var result = [set.questions[i]]
        var j = i + 1
        while j < set.questions.count && GeneratedLabel.isGenerated(set.questions[j].label, from: label) {
            result.append(set.questions[j])
            j += 1
        }
        return result
    }

    /// 在笔记里加一道练习题，返回新块的 id
    @discardableResult
    func addExercise(to docID: UUID, after: UUID?, content: String, answer: String?) -> UUID? {
        guard let doc = note(docID), let si = sets.firstIndex(where: { $0.id == doc.exerciseSetID }) else { return nil }
        // 先给一个不会重复的临时题号，插进笔记后按位置重新编号
        let q = Question(label: "\(sets[si].questions.count + 1000)", content: content, referenceAnswer: answer)
        sets[si].questions.append(q)
        let block = NoteBlock(kind: .exercise, questionID: q.id)
        insertBlock(block, in: docID, after: after)
        renumberExercises(docID)
        return block.id
    }

    func stopNoteJob(_ docID: UUID) {
        noteTasks[docID]?.cancel()
        noteTasks[docID] = nil
        noteJobs[docID] = nil
    }

    // MARK: 生成笔记

    /// 导入资料后开始生成笔记：先建好空笔记并打开，AI 写完一块就加一块
    func startNoteGeneration(material: ImportedMaterial, prompt: String, exercises: NoteExerciseLevel, title: String,
                             folderID: UUID? = nil) throws {
        let client = try makeClient(for: .note)
        let chunks = Importer.chunks(for: material)
        guard !chunks.isEmpty else { throw LLMError(message: L("没有可以整理的内容。")) }
        let givenTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let docID = createNote(title: givenTitle.isEmpty ? material.name : givenTitle,
                               sourceName: material.name, prompt: prompt)
        mutateNote(docID) { $0.folderID = folderID }
        noteJobs[docID] = NoteJob(label: L("正在生成笔记…"))

        // 生成笔记要一会儿：按写完的部分和正在写的部分估算进度
        let started = Date()
        var estimator = ChunkEstimator(chunks, ratio: 0.8, perImage: 900, minimum: 1500)
        noteJobs[docID]?.progress = GenerationProgress(parts: chunks.count, startedAt: started)

        // 第几部分的请求：在后台收，写的时候按顺序放进笔记
        var buffers: [Int: StreamBuffer] = [:]
        func startBuffer(_ index: Int) {
            guard index < chunks.count, buffers[index] == nil else { return }
            let chunk = chunks[index]
            var parts: [LLMContent] = chunk.images.map(LLMContent.image)
            var text = chunks.count > 1
                ? Tutor.pick("以下是学习资料的第 \(index + 1)/\(chunks.count) 部分。",
                             "Below is part \(index + 1) of \(chunks.count) of the study material.")
                : Tutor.pick("以下是学习资料的内容。", "Below is the content of the study material.")
            text += chunk.text.isEmpty ? Tutor.pick("内容见上面的图片。", "The content is in the images above.") : "\n\n" + chunk.text
            parts.append(.text(text))
            let system = Tutor.noteSystem(prompt: prompt, exercises: exercises, hasImages: !chunk.images.isEmpty,
                                          multiPart: chunks.count > 1, first: index == 0)
            let buffer = StreamBuffer()
            buffers[index] = buffer
            buffer.task = Task { @MainActor in
                do {
                    for try await piece in client.stream(system: system, messages: [LLMMessage(role: .user, parts: parts)]) {
                        buffer.text += piece
                    }
                } catch {
                    buffer.error = error
                }
                buffer.finished = true
            }
        }

        noteTasks[docID] = Task { [weak self] in
            var failedParts: [Int] = []
            var firstError: Error?
            var blocksWritten = 0
            for (index, _) in chunks.enumerated() {
                guard let self, !Task.isCancelled else { break }
                startBuffer(index)
                // 下一部分同时开始写（最多两个请求），轮到它时已经写了一大半
                startBuffer(index + 1)
                guard let buffer = buffers[index] else { continue }
                self.noteJobs[docID]?.label = chunks.count > 1 ? String(localized: "正在生成 第 \(index + 1)/\(chunks.count) 部分…") : L("正在生成笔记…")
                self.live(docID).text = ""

                var added = 0
                // 把已经写完的块加进笔记，没写完的那块实时显示
                @MainActor func flush() {
                    let full = buffer.text
                    let parsed = Tutor.parseNote(full)
                    if index == 0, givenTitle.isEmpty, let t = parsed.title, !t.isEmpty,
                       self.note(docID)?.title == material.name {
                        self.renameNote(docID, to: t)
                    }
                    for item in parsed.items.dropFirst(added) {
                        switch item.kind {
                        case .note: self.insertBlock(NoteBlock(kind: .text, text: item.text), in: docID, after: nil)
                        case .exercise: self.addExercise(to: docID, after: nil, content: item.text, answer: item.answer)
                        }
                        blocksWritten += 1
                    }
                    added = max(added, parsed.items.count)
                    // 正在写的这一块单独刷新，不让整个 App 跟着重算（输出时上下翻页才流畅）
                    let partial = Tutor.unfinishedNote(full) ?? ""
                    if self.live(docID).text != partial { self.live(docID).text = partial }
                    // 进度：写完的部分加上这部分已经写了多少。只在看得出变化时才更新（百分比、块数），
                    // 每 0.2 秒都改一次会让整个 App 的页面一直重算
                    for (i, b) in buffers { estimator.update(i, written: b.text.count) }
                    let progress = GenerationProgress(
                        fraction: estimator.fraction, parts: chunks.count, doneParts: index,
                        found: blocksWritten, startedAt: started)
                    if let old = self.noteJobs[docID]?.progress,
                       old.found == progress.found, old.doneParts == progress.doneParts,
                       abs(old.fraction - progress.fraction) < 0.01 {
                    } else {
                        self.noteJobs[docID]?.progress = progress
                    }
                }
                // 每 0.2 秒把新收到的内容放进笔记，直到这部分写完
                while !buffer.finished && !Task.isCancelled {
                    flush()
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
                if Task.isCancelled { break }
                if let error = buffer.error {
                    if error is CancellationError { break }
                    // 某一部分失败不影响其他部分
                    failedParts.append(index + 1)
                    if firstError == nil { firstError = error }
                    estimator.finish(index)
                    continue
                }
                flush()
                // 完全没按格式输出：整段当成一块笔记
                if added == 0 {
                    let loose = Tutor.looseNote(buffer.text)
                    if !loose.isEmpty {
                        self.insertBlock(NoteBlock(kind: .text, text: loose), in: docID, after: nil)
                        blocksWritten += 1
                    }
                }
                estimator.finish(index)
            }
            // 停止或写完：后台还在写的部分一起停掉
            for buffer in buffers.values { buffer.task?.cancel() }
            guard let self else { return }
            let cancelled = Task.isCancelled
            self.endLive(docID)
            self.noteJobs[docID] = nil
            self.noteTasks[docID] = nil
            guard !cancelled else { return }
            if self.note(docID)?.blocks.isEmpty == true, let firstError {
                // 一块都没写出来：不留空笔记，直接报错
                self.deleteNote(docID)
                self.errorMessage = firstError.localizedDescription
            } else if !failedParts.isEmpty {
                self.errorMessage = String(localized: "共 \(chunks.count) 部分，其中第 \(failedParts.map(String.init).joined(separator: L("、"))) 部分没有生成成功，笔记可能不完整。")
            }
        }
    }

    // MARK: 用笔圈出来问

    func mutateComment(_ docID: UUID, _ commentID: UUID, _ change: (inout NoteComment) -> Void) {
        mutateNote(docID) { doc in
            guard let i = doc.comments?.firstIndex(where: { $0.id == commentID }) else { return }
            change(&doc.comments![i])
        }
    }

    func deleteComment(_ docID: UUID, _ commentID: UUID) {
        if noteJobs[docID]?.commentID == commentID { stopNoteJob(docID) }
        mutateNote(docID) { $0.comments?.removeAll { $0.id == commentID } }
    }

    /// 页边批注“记到笔记中”：不照抄回答，AI 结合原文写一段解释，插在被圈的那一块里提问的地方
    func saveCommentToNote(_ docID: UUID, _ commentID: UUID) {
        guard let doc = note(docID), let comment = doc.comments?.first(where: { $0.id == commentID }),
              !comment.answer.isEmpty, doc.blocks.contains(where: { $0.id == comment.blockID }) else { return }
        let started = integrateIntoNote(docID, blockID: comment.blockID, quote: nil,
                                        question: comment.question, answer: comment.answer) { [weak self] ok in
            // 没写成：批注恢复成“没记过”
            if !ok { self?.mutateComment(docID, commentID) { $0.savedToNote = false } }
        }
        if started { mutateComment(docID, commentID) { $0.savedToNote = true; $0.minimized = true } }
    }

    /// 选中提问得到的“回答”块整理进笔记：AI 结合原文写一段解释，插回提问的那一块里选中的地方，再去掉这块回答
    func integrateAnswer(_ docID: UUID, _ answerID: UUID) {
        guard let doc = note(docID), let index = doc.blocks.firstIndex(where: { $0.id == answerID }) else { return }
        let answer = doc.blocks[index]
        guard answer.kind == .answer, !answer.text.isEmpty else { return }
        // 回答前面最近的一块正文就是提问的那一节
        guard let section = doc.blocks[..<index].last(where: { $0.kind == .text }) else {
            errorMessage = L("前面没有可以补充的笔记。")
            return
        }
        integrateIntoNote(docID, blockID: section.id, quote: answer.quote,
                          question: answer.question ?? "", answer: answer.text) { [weak self] ok in
            if ok { self?.deleteBlock(docID, answerID) }
        }
    }

    /// 让 AI 把一次问答写成一段解释，插进某一块原文里提问的地方（原文不动）。
    /// 返回是否开始了；done 在结束时调用，参数是有没有写进去
    @discardableResult
    private func integrateIntoNote(_ docID: UUID, blockID: UUID, quote: String?,
                                   question: String, answer: String, done: @escaping (Bool) -> Void) -> Bool {
        guard let doc = note(docID), let block = doc.blocks.first(where: { $0.id == blockID }) else { return false }
        guard noteTasks[docID] == nil else {
            errorMessage = L("上一个任务还没完成，稍等一下再记到笔记里。")
            return false
        }
        let client: LLMClient
        do { client = try makeClient(for: .note) } catch {
            if !(error is ConsentRequired) { errorMessage = error.localizedDescription }
            return false
        }
        let system = Tutor.noteIntegrateSystem(doc: doc)
        let messages = [LLMMessage(role: .user, parts: [.text(Tutor.noteIntegrateInstruction(
            section: block.text, quote: quote, question: question, answer: answer))])]
        noteJobs[docID] = NoteJob(label: L("正在补进笔记…"), afterBlock: blockID)
        noteTasks[docID] = Task { [weak self] in
            var full = ""
            var lastFlush = Date.distantPast
            var ok = false
            do {
                for try await piece in client.stream(system: system, messages: messages) {
                    full += piece
                    // 写的时候先在这一块下面淡淡地显示，写完再插进原文
                    if Date().timeIntervalSince(lastFlush) > 0.15 {
                        self?.live(docID).text = Tutor.parseIntegrate(full).insert
                        lastFlush = Date()
                    }
                }
                try Task.checkCancellation()
                let parsed = Tutor.parseIntegrate(full)
                if !parsed.insert.isEmpty, let self {
                    self.live(docID).text = parsed.insert
                    ok = await self.insertIntoBlock(docID, blockID, parsed.insert, afterLine: parsed.line, quote: quote)
                }
                if !ok && !Task.isCancelled { self?.errorMessage = L("没能补进笔记，请再试一次。") }
            } catch {
                if !(error is CancellationError) { self?.errorMessage = error.localizedDescription }
            }
            self?.endLive(docID)
            self?.noteJobs[docID] = nil
            self?.noteTasks[docID] = nil
            done(ok)
        }
        return true
    }

    /// 把一段解释插进一块原文的第 line 行后面。这一块上有笔迹或圈出来问时，
    /// 先按纸宽排版量出插入点的位置和多出来的高度，把插入点下面的笔迹、圈一起往下挪，免得和文字错位
    private func insertIntoBlock(_ docID: UUID, _ blockID: UUID, _ insert: String, afterLine line: Int?, quote: String?) async -> Bool {
        guard let doc = note(docID), let block = doc.blocks.first(where: { $0.id == blockID }) else { return false }
        let result = Tutor.insertNote(insert, into: block.text, afterLine: line, quote: quote)
        let marks = DrawingStore.exists(blockID) || (doc.comments ?? []).contains { $0.blockID == blockID }
        guard marks && !result.atEnd else {
            updateBlockText(docID, blockID, result.text)
            return true
        }
        let tone = doc.textTone
        let heights = await NoteLayoutProbe.heights(of: [result.prefix, block.text, result.text],
                                                    width: doc.paper, tone: tone)
        guard !Task.isCancelled else { return false }
        // 量的时候这一块被改过了，或者量不出来：单独成一块接在这一块后面，笔迹不会错位
        guard let heights, note(docID)?.blocks.first(where: { $0.id == blockID })?.text == block.text else {
            insertBlock(NoteBlock(kind: .text, text: insert), in: docID, after: blockID)
            return true
        }
        updateBlockText(docID, blockID, result.text)
        shiftMarks(docID, blockID, below: heights[0], by: heights[2] - heights[1])
        return true
    }

    /// 一块原文中间插进了内容：这一块里 y 以下的笔迹和圈出来问的位置往下挪 dy
    private func shiftMarks(_ docID: UUID, _ blockID: UUID, below y: CGFloat, by dy: CGFloat) {
        guard abs(dy) > 0.5 else { return }
        mutateNote(docID) { doc in
            guard let comments = doc.comments else { return }
            for i in comments.indices where comments[i].blockID == blockID
                && comments[i].region.y + comments[i].region.height / 2 > y {
                doc.comments![i].region.y += dy
            }
        }
        // 笔记页开着时，由页面上的画布挪（屏幕上的笔迹和存下的一起改）；没开就直接改存下的笔迹
        let request = InkShiftRequest(blockID: blockID, below: y, by: dy)
        NotificationCenter.default.post(name: .noteInkShift, object: request)
        if !request.handled { DrawingStore.shiftStrokes(blockID, below: y, by: dy) }
    }

    /// 用笔圈住笔记里的一段提问。回答写成页边的一条小字批注
    func askCircled(_ docID: UUID, blockID: UUID, region: InkRegion, question: String, image: Data?) {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, noteTasks[docID] == nil, let doc = note(docID),
              let block = doc.blocks.first(where: { $0.id == blockID }) else { return }
        let client: LLMClient
        do { client = try makeClient(for: .chat) } catch {
            if !(error is ConsentRequired) { errorMessage = error.localizedDescription }
            return
        }
        // 端侧模型：看不了图时，圈的是手写块（没有文字可以代替）就直接说明；圈的是文字就按那一块的文字回答，不带截图
        let onDevice = client.config.isOnDevice
        let image = onDevice && !client.config.canSeeImages ? nil : image
        if onDevice, !client.config.canSeeImages, block.kind == .canvas {
            // 手写块没法打字代替，不能用“可以打字作答”那句
            errorMessage = Self.cannotSeeInk.localizedDescription
            return
        }
        let comment = NoteComment(blockID: blockID, region: region, question: question)
        mutateNote(docID) { $0.comments = ($0.comments ?? []) + [comment] }
        // 手写块没有文字：用它上面那一块笔记当上下文
        var context = block.text
        if block.kind == .canvas, let i = doc.blocks.firstIndex(where: { $0.id == blockID }) {
            context = doc.blocks[..<i].last(where: { $0.kind == .text })?.text ?? ""
        }
        let parts: [LLMContent] = (image.map { [LLMContent.image($0)] } ?? [])
            + [.text(onDevice ? TutorOnDevice.noteCircle(block: context, question: question, hasImage: image != nil)
                     : Tutor.noteCircleInstruction(block: context, question: question, hasImage: image != nil))]
        // 端侧模型放不下整篇笔记（云端的系统提示词里带着全文）：只带圈住的那一块
        let system = onDevice ? TutorOnDevice.noteSystem(title: doc.title) : Tutor.noteAskSystem(doc: doc)
        noteJobs[docID] = NoteJob(label: L("正在回答…"), commentID: comment.id)
        noteTasks[docID] = Task { [weak self] in
            var full = ""
            var lastFlush = Date.distantPast
            do {
                for try await piece in client.stream(system: system, messages: [LLMMessage(role: .user, parts: parts)]) {
                    full += piece
                    if Date().timeIntervalSince(lastFlush) > 0.15 {
                        self?.live(comment.id).text = full
                        lastFlush = Date()
                    }
                }
                try Task.checkCancellation()
                self?.mutateComment(docID, comment.id) { $0.answer = full.trimmingCharacters(in: .whitespacesAndNewlines) }
            } catch {
                if !(error is CancellationError) { self?.errorMessage = error.localizedDescription }
                // 没写出内容就撤掉这条批注
                if full.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self?.deleteComment(docID, comment.id)
                } else {
                    // 停下来了：已经写出来的留下（写的时候只显示，没有存进批注）
                    self?.mutateComment(docID, comment.id) { $0.answer = full.trimmingCharacters(in: .whitespacesAndNewlines) }
                }
            }
            self?.endLive(comment.id)
            self?.noteJobs[docID] = nil
            self?.noteTasks[docID] = nil
        }
    }

    // MARK: 选中文字提问

    /// 选中笔记里的一段提问。回答写成一块新笔记，插在选中的那一块后面；
    /// exerciseCount 大于 0 时是出练习题，依次插在那一块后面
    func askNote(_ docID: UUID, blockID: UUID, selection: String, title: String, prompt: String, exerciseCount: Int = 0) {
        let makesExercise = exerciseCount > 0
        guard noteTasks[docID] == nil, let doc = note(docID),
              let block = doc.blocks.first(where: { $0.id == blockID }) else { return }
        let client: LLMClient
        do { client = try makeClient(for: makesExercise ? .newQuestion : .chat) } catch {
            if !(error is ConsentRequired) { errorMessage = error.localizedDescription }
            return
        }
        var source = block.text
        if block.kind == .exercise, let qID = block.questionID, let q = question(doc.exerciseSetID, qID) {
            source = q.content
        }
        // 端侧模型放不下整篇笔记：只带选中的内容和它所在的那一块（出练习题用不了端侧模型，上面 makeClient 已经拦下）
        let onDevice = client.config.isOnDevice
        let system = onDevice ? TutorOnDevice.noteSystem(title: doc.title) : Tutor.noteAskSystem(doc: doc)
        let instruction = onDevice ? TutorOnDevice.noteAsk(selection: selection, block: source, question: prompt)
            : Tutor.noteAskInstruction(selection: selection, block: source, question: prompt, exerciseCount: exerciseCount)
        let messages = [LLMMessage(role: .user, parts: [.text(instruction)])]

        if makesExercise {
            noteJobs[docID] = NoteJob(label: exerciseCount > 1 ? String(localized: "正在出 \(exerciseCount) 道题…") : L("正在出题…"), afterBlock: blockID)
            noteTasks[docID] = Task { [weak self] in
                do {
                    let output = try await client.complete(system: system, messages: messages)
                    try Task.checkCancellation()
                    guard let self else { return }
                    let items = Tutor.parseNote(output).items.filter { $0.kind == .exercise }.prefix(exerciseCount)
                    if !items.isEmpty {
                        // 按顺序一道接一道插在这一块后面
                        var after = blockID
                        for item in items {
                            if let id = self.addExercise(to: docID, after: after, content: item.text, answer: item.answer) { after = id }
                        }
                    } else {
                        self.errorMessage = L("AI 没有按格式出题，请再试一次。")
                    }
                } catch {
                    if !(error is CancellationError) { self?.errorMessage = error.localizedDescription }
                }
                self?.noteJobs[docID] = nil
                self?.noteTasks[docID] = nil
            }
            return
        }

        let answer = NoteBlock(kind: .answer, quote: selection, question: title)
        insertBlock(answer, in: docID, after: blockID)
        noteJobs[docID] = NoteJob(label: L("正在回答…"), afterBlock: answer.id)
        noteTasks[docID] = Task { [weak self] in
            var full = ""
            var lastFlush = Date.distantPast
            do {
                for try await piece in client.stream(system: system, messages: messages) {
                    full += piece
                    if Date().timeIntervalSince(lastFlush) > 0.15 {
                        self?.live(answer.id).text = full
                        lastFlush = Date()
                    }
                }
                try Task.checkCancellation()
                self?.updateBlockText(docID, answer.id, full.trimmingCharacters(in: .whitespacesAndNewlines))
            } catch {
                if !(error is CancellationError) { self?.errorMessage = error.localizedDescription }
                // 没写出内容就撤掉这一块
                if full.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self?.deleteBlock(docID, answer.id)
                } else {
                    // 停下来了：已经写出来的留下（写的时候只显示，没有存进这一块）
                    self?.updateBlockText(docID, answer.id, full.trimmingCharacters(in: .whitespacesAndNewlines))
                }
            }
            self?.endLive(answer.id)
            self?.noteJobs[docID] = nil
            self?.noteTasks[docID] = nil
        }
    }
}
