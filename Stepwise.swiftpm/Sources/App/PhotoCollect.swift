import SwiftUI

// MARK: - 收藏里的“拍照收集错题”
//
// 纸上的错题拍下来（或从相册选），和“导入题目”走同一套识别（AppStore.split），识别出的题直接进收藏。
// 这些题要有个题集放：都放进固定的一个题集“拍照收集的错题”，以后再拍的接在后面。

/// 照片从哪里来
enum PhotoCollectSource: String, Identifiable {
    case scan, album
    var id: String { rawValue }
}

/// 识别进度。单独一个对象：只有显示进度的那一小块跟着刷新（放进 AppStore 的 @Published 里的话，每报一次整个 App 都重算）
@MainActor
final class PhotoCollectProgress: ObservableObject {
    @Published var value = GenerationProgress()
}

extension AppStore {
    /// “拍照收集的错题”这个题集的固定 id。按 id 认，不按标题：标题跟着建它时的界面语言，用户也可以改名。
    /// 题集本身和别的题集一样存、一样备份；删掉以后下次拍照再建一个
    static let photoCollectSetID = UUID(uuidString: "00000000-0000-0000-0000-00000000E002")!

    /// 只用于测试：启动参数 -photoCollectTestItems 3，拿到照片后不发给模型，等一会儿当作识别出了 3 道题，
    /// 后面建题集、接在后面、加收藏、选中走的是同一段代码。不花 token。只替换“调模型”这一步：
    /// 没有可用模型、没同意说明、端侧模型这些检查照常做
    static var photoCollectTestItems: Int { UserDefaults.standard.integer(forKey: "photoCollectTestItems") }
    /// 只用于测试：再加 -photoCollectTestSkipChecks YES 才跳过上面那些检查。给没有 Key 的模拟器看布局、走流程用，
    /// 只在假题开关开着时有效（单独开没用，免得真的把照片发出去）
    static var photoCollectTestSkipsChecks: Bool {
        photoCollectTestItems > 0 && UserDefaults.standard.bool(forKey: "photoCollectTestSkipChecks")
    }

    /// 现在能不能识别照片；不能就把原因说出来（弹说明或提示），返回 false。拍照前、重试前都先问一遍，不让人白拍一张。
    /// consentFor：没同意数据发送说明时，同意后接着打开哪一个（重试时不用接，传 nil）
    private func photoCollectReady(consentFor source: PhotoCollectSource?) -> Bool {
        if Self.photoCollectTestSkipsChecks { return true }
        // 一个能用的模型都没有：和演示模式里别的 AI 功能一样说明一句、可以直接去设置，不弹“出错了”
        if noModelUsable {
            demoNotice = L("拍照收集错题要用 AI 识别照片里的题目，现在没有可用的模型。请先在设置里选一个模型。")
            return false
        }
        // 没同意数据发送说明：先弹说明，同意后接着打开（见 resumePhotoCollectAfterConsent）
        guard aiConsent == true else {
            photoCollectAfterConsent = source
            showConsent = true
            return false
        }
        // 端侧模型做不了拆题、还没选服务商：和“导入题目”说同一句
        do {
            let client = try makeClient(for: .split)
            // makeClient 不看 Key。照片实际交给识图模型（split 里的 imageClient），没有才用“当前使用”的：
            // 两个都没有 Key 的话要到发请求才报错，这里先说（和 LLMClient 发请求时是同一句）
            if visionProvider == nil, client.apiKey.isEmpty {
                throw LLMError(message: String(localized: "还没有填写 \(client.config.name) 的 API Key，请到设置里填写。"))
            }
        } catch {
            if !(error is ConsentRequired) { errorMessage = error.localizedDescription }
            return false
        }
        return true
    }

    /// 点了“拍照”/“从相册选择”
    func requestPhotoCollect(_ source: PhotoCollectSource) {
        guard photoCollectStartedAt == nil, photoCollectReady(consentFor: source) else { return }
        photoCollectSource = source
    }

    /// 数据发送说明关掉以后：刚才是为了拍照收集弹的、也同意了，就接着做。
    /// proceed 为 false：同意后要先带去设置（或者打开示例题），这次不接着打开相机，等一下再点
    func resumePhotoCollectAfterConsent(proceed: Bool = true) {
        guard let source = photoCollectAfterConsent else { return }
        photoCollectAfterConsent = nil
        if proceed, aiConsent == true { requestPhotoCollect(source) }
    }

    /// 照片拿到了，开始识别。load：把照片读出来（相册选的要转码，放在这里面，这段时间界面上已经显示“正在识别”）
    func collectPhotos(_ load: @escaping () async -> [Data]) {
        guard photoCollectStartedAt == nil else { return }
        let run = UUID()
        photoCollectRun = run
        photoCollectFailed = nil
        photoCollectProgress.value = GenerationProgress()
        photoCollectStartedAt = Date()
        photoCollectTask = Task { [weak self] in
            let images = await load()
            guard let self else { return }
            do {
                guard !images.isEmpty else { throw LLMError(message: L("没有读取到图片")) }
                let questions = try await self.recognizeCollected(images, run: run)
                // 停止了：裁好的图不要了
                guard !Task.isCancelled, self.photoCollectRun == run else {
                    ImageStore.delete(questions.flatMap(\.imageIDs))
                    throw CancellationError()
                }
                self.addCollected(questions)
            } catch {
                if !(error is CancellationError) && !Task.isCancelled && self.photoCollectRun == run {
                    if !(error is ConsentRequired) {
                        // 没识别出题时不用“导入题目”那句（那句让人去调拆分要求，这里没有）
                        self.errorMessage = error is NoQuestionsFound
                            ? L("没有从照片里识别出题目。可以把题目拍清楚、拍完整一些，或者换一个能力更强的模型再试。")
                            : error.localizedDescription
                    }
                    // 没识别成功什么都不建（不留空题集）；照片留着，收藏列表顶上可以重试
                    if !images.isEmpty { self.photoCollectFailed = images }
                }
            }
            // 这期间已经停止、又开始了新的一次：新的那次的状态不动
            guard self.photoCollectRun == run else { return }
            self.photoCollectRun = nil
            self.photoCollectTask = nil
            self.photoCollectStartedAt = nil
        }
    }

    func stopPhotoCollect() {
        photoCollectTask?.cancel()
        photoCollectTask = nil
        photoCollectRun = nil
        photoCollectStartedAt = nil
    }

    /// 上次没识别成功的照片再试一次
    func retryPhotoCollect() {
        guard let images = photoCollectFailed, photoCollectStartedAt == nil else { return }
        // 这期间可能换了模型、撤回了同意：和第一次点一样先检查
        guard photoCollectReady(consentFor: nil) else { return }
        collectPhotos { images }
    }

    /// 调模型把照片拆成题（测试开关只替换这一步）
    private func recognizeCollected(_ images: [Data], run: UUID) async throws -> [Question] {
        let report: (GenerationProgress) -> Void = { [weak self] progress in
            guard let self, self.photoCollectRun == run else { return }
            self.photoCollectProgress.value = progress
        }
        let fake = Self.photoCollectTestItems
        if fake > 0 {
            let started = Date()
            for i in 1...fake {
                try await Task.sleep(nanoseconds: 700_000_000)
                report(GenerationProgress(fraction: Double(i) / Double(fake + 1), found: i, startedAt: started))
            }
            try await Task.sleep(nanoseconds: 500_000_000)
            return (1...fake).map { i in
                Question(label: "\(i)", content: "（测试）拍照收集的第 \(i) 道题：解方程 $\(i + 1)x + \(i) = \(3 * i + 2)$。",
                         referenceAnswer: "$x = 2$")
            }
        }
        let set = try await split(material: ImportedMaterial(name: L("拍照的题目"), images: images),
                                  requirement: "", title: "", progress: report)
        return set.questions
    }

    /// 识别出的题放进“拍照收集的错题”（没有就新建，有就接在后面），全部加入收藏
    func addCollected(_ found: [Question]) {
        guard !found.isEmpty else { return }
        let setID = Self.photoCollectSetID
        var questions = found
        // 题号：不同卷子上拍来的题原来的题号会撞（都有“第 1 题”），撞了以后出新题认原题（“3-新1”）、
        // 列表里“第几题”都分不清。所以不用原题号，在这个题集里接着往下排
        var used = Set((set(setID)?.questions ?? []).map { Tutor.labelKey($0.label) })
        var next = (used.compactMap { Int($0) }.max() ?? 0) + 1
        // 收藏按加入时间从新到旧排：同一批里第一道的时间最晚，排在最前面，后面的按原来的顺序跟着
        let now = Date()
        for i in questions.indices {
            while used.contains("\(next)") { next += 1 }
            questions[i].label = "\(next)"
            used.insert("\(next)")
            next += 1
            questions[i].starredAt = now.addingTimeInterval(Double(questions.count - i) * 0.001)
        }
        // 不走 addSet：它会切到新题集去，这里要留在收藏里
        if let i = sets.firstIndex(where: { $0.id == setID }) {
            sets[i].questions.append(contentsOf: questions)
        } else {
            sets.insert(QuestionSet(id: setID, title: L("拍照收集的错题"), questions: questions), at: 0)
        }
        // 还在收藏里就选中第一道新题（识别时去了别处就不拉回来）。等一轮再选：收藏页先把新题接到页面上，才翻得过去
        if let first = questions.first?.id {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isMistakeBook, self.question(setID, first) != nil else { return }
                self.selectedQuestionID = first
            }
        }
        presolve(setID, questions.map(\.id))
    }
}
