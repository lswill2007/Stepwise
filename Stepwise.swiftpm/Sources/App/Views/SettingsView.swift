import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var path: [String] = []
    @State private var showConsent = false
    @State private var showImporter = false
    /// 设置页只放一个文件选择器：同一个页面上有两个 .fileImporter 时，较早的 iOS 只认一个，另一个按钮点了没反应
    @State private var importerKind: ImporterKind = .backup
    /// 选好的储存文件夹，交给“文件储存位置”那一节处理
    @State private var folderPick: FolderPick?

    enum ImporterKind { case backup, folder }
    @State private var importMessage: String?
    @AppStorage("clockEnabled") private var clockEnabled = false
    @AppStorage("clockScale") private var clockScale: Double = 1
    @AppStorage(NextStepNudge.storageKey) private var nudgeMinutes = NextStepNudge.defaultMinutes
    @AppStorage(AILanguage.storageKey) private var aiLanguage: String = AILanguage.auto.rawValue
    @State private var pane: Pane? = .study
    /// “推荐模型组合”里选的服务商；nil 时用当前使用的服务商
    @State private var comboProviderID: String?
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        NavigationSplitView {
            List(Pane.allCases, selection: $pane) { p in
                Label(p.title, systemImage: p.icon).tag(p)
            }
            .navigationTitle("设置")
            .navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 280)
            .toolbar(removing: .sidebarToggle)
            .toolbar {
                // 窄窗口时分栏收成一列，先看到的是这个分类列表，也要能关掉
                if sizeClass == .compact {
                    ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
                }
            }
        } detail: {
            NavigationStack(path: $path) {
                Form { paneContent(pane ?? .study) }
                    .navigationTitle((pane ?? .study).title)
                    .navigationDestination(for: String.self) { id in
                        ProviderEditView(providerID: id)
                    }
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
                    }
            }
        }
        .navigationSplitViewStyle(.balanced)
        // 换分类时回到这一类的第一页
        .onChange(of: pane) { path = [] }
        .onAppear {
            // 打开设置时再查一次端侧模型能不能用（设置从好几个地方都能打开，所以写在这里）
            store.refreshOnDeviceStatus()
            // 还没填任何 Key、现在用的也用不了（比如刚同意数据说明后被带过来）时直接打开 AI 模型
            if !store.providers.contains(where: \.hasKey) && store.activeProvider?.isUsable != true { pane = .ai }
        }
        .modifier(LargeSheetSizing())
        .sheet(isPresented: $showConsent) { ConsentView() }
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: importerKind == .folder ? [.folder] : [.json]) { result in
            if importerKind == .folder {
                folderPick = FolderPick(result: result)
                return
            }
            do {
                let backup = try LibraryBackup.read(from: result.get())
                let r = store.importBackup(backup, select: false)
                var message = String(localized: "已导入 \(r.sets) 个题集，共 \(r.questions) 道题")
                message += r.notes > 0 ? String(localized: "，以及 \(r.notes) 篇笔记，都放在左侧列表的最上面。") : L("，放在左侧题集列表的最上面。")
                if r.boards > 0 { message += String(localized: "另外导入了 \(r.boards) 块白板。") }
                if r.copies > 0 { message += String(localized: "其中 \(r.copies) 个题集本机已经有了，作为副本导入（名称后面带“导入”）。") }
                importMessage = message
            } catch {
                importMessage = error.localizedDescription
            }
        }
        .alert("导入", isPresented: Binding(get: { importMessage != nil }, set: { if !$0 { importMessage = nil } })) {
            Button("好") { importMessage = nil }
        } message: {
            Text(importMessage ?? "")
        }
    }

    /// 设置左侧的分类
    enum Pane: String, CaseIterable, Identifiable {
        case study, ai, practice, notes, storage, privacy
        var id: String { rawValue }
        var title: String {
            switch self {
            case .study: L("学习与时钟")
            case .ai: L("AI 模型")
            case .practice: L("做题")
            case .notes: L("笔记")
            case .storage: L("储存与备份")
            case .privacy: L("数据与隐私")
            }
        }
        var icon: String {
            switch self {
            case .study: "chart.bar"
            case .ai: "cpu"
            case .practice: "pencil.and.list.clipboard"
            case .notes: "note.text"
            case .storage: "externaldrive"
            case .privacy: "hand.raised"
            }
        }
    }

    @ViewBuilder
    private func paneContent(_ pane: Pane) -> some View {
        switch pane {
        case .study:
            // 界面语言放在设置一打开就看到的地方，下面固定用英文写一行 “Choose your language”：看不懂当前界面的人也能找到
            Section {
                Picker(selection: Binding(get: { UILanguage.choice }, set: { store.setUILanguage($0) })) {
                    ForEach(UILanguage.Choice.allCases) { Text(verbatim: $0.title).tag($0) }
                } label: {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("界面语言")
                            Text(verbatim: "Choose your language")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: "globe")
                    }
                }
            } footer: {
                Text("按钮、菜单、设置这些界面文字用的语言。默认跟随 iPad 的系统语言，也可以在这里单独选：选了马上换，并用新的语言重新显示一遍开始的说明。个别由系统显示的文字要重新打开 App 才会换。")
            }
            Section {
                StudySummaryRow()
                NavigationLink {
                    StudyLogView()
                } label: {
                    Label("学习日志和周报", systemImage: "chart.bar")
                }
            } footer: {
                Text("一分钟内有操作（写字、翻页、点按）的时间算作学习，停下来不动的时间不算。记在本机；选了文件储存位置时也存一份在那个文件夹里。")
            }

            Section {
                Toggle(isOn: $clockEnabled) {
                    Label("时钟", systemImage: "clock")
                }
                if clockEnabled {
                    LabeledContent("大小") {
                        Slider(value: $clockScale, in: 0.6...3)
                            .frame(maxWidth: 220)
                    }
                    Button("放回顶栏") {
                        UserDefaults.standard.set(0.85, forKey: "clockX")
                        UserDefaults.standard.set(0.06, forKey: "clockY")
                    }
                }
            } footer: {
                Text("时钟默认在顶栏右边，不挡页面；点一下可以移到别的角。在别的角时浮在页面上（液态玻璃，颜色跟随系统深浅色），拖到哪个角就贴在哪个角，双指缩放；拖回右上角又收进顶栏。")
            }
        case .ai:
            Section {
                if let p = store.activeProvider {
                    LabeledContent("服务商", value: p.name)
                    if p.isOnDevice {
                        // 端侧模型没有 Key、只有一个模型：这里说它现在能不能用
                        let status = store.onDeviceStatus
                        Label(status.message, systemImage: status == .available ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(status == .available ? Color.green : Color.orange)
                    } else {
                        LabeledContent(L("模型"), value: p.model.isEmpty ? L("未选择") : p.model)
                    }
                    if !p.isOnDevice && !p.hasKey {
                        Label("还没有填写这个服务商的 API Key", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                }
            } header: {
                Text("当前使用")
            } footer: {
                Text("点下面任意服务商，填写 API Key 并选择模型，再点“设为当前使用”。做题时也可以在右上角随时切换模型。")
            }
            comboSection
            Section("模型服务商") {
                ForEach(ProviderCatalog.displayOrder(store.providers)) { p in
                    NavigationLink(value: p.id) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(p.name)
                                Text(p.note).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            if p.id == store.activeProviderID {
                                Text("使用中").font(.caption).foregroundStyle(.tint)
                            }
                            if p.hasKey {
                                Image(systemName: "key.fill").foregroundStyle(.green)
                            } else if p.isOnDevice {
                                // 没有 Key 可填：能用时标绿色的“本机”，用不了时是灰的
                                let usable = store.onDeviceStatus == .available
                                Text("本机").font(.caption2.weight(.medium))
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .foregroundStyle(usable ? Color.green : Color.secondary)
                                    .background((usable ? Color.green : Color.secondary).opacity(0.15), in: Capsule())
                            }
                        }
                    }
                }
                Button {
                    let custom = ProviderCatalog.newCustom()
                    store.updateProvider(custom)
                    path.append(custom.id)
                } label: {
                    Label("添加自定义服务商（OpenAI 兼容）", systemImage: "plus")
                }
            }
            Section {
                NavigationLink {
                    UsageView()
                } label: {
                    UsageSummaryRow()
                }
            } header: {
                Text("用量和费用")
            }
            Section {
                Picker(selection: $aiLanguage) {
                    ForEach(AILanguage.allCases) { Text($0.title).tag($0.rawValue) }
                } label: {
                    Label("AI 回答语言", systemImage: "character.bubble")
                }
            } footer: {
                Text("检查、提示、讲解、笔记和周报用的语言。默认跟随界面语言（繁体界面默认用粤语，韩语界面用韩语）；用英文学 AP、IB 等课程时可以单独选 English，想让 AI 用韩语回答可以选“한국어”，准备香港 DSE 可以选粤语：讲解用粤语口语，答案用 DSE 的繁体书面语。")
            }
            // 演示：自带的三道示例题（Demo.swift），随时可以再加一份新的
            Section {
                Button {
                    store.addDemoSet()
                    dismiss()
                } label: {
                    Label(store.set(Demo.setID) == nil ? L("添加示例题") : L("重新添加示例题"), systemImage: "play.rectangle")
                }
            } header: {
                Text("演示")
            } footer: {
                Text("三道已经写好手写作答的示例题。没有可用的模型时，点“检查”会播放预先录好的批改，不联网，也不需要 API Key；有可用的模型时，它们和别的题一样由模型检查。重新添加会恢复原来的手写，并清掉之前的检查记录。")
            }
        case .practice:
            gradingSection
            followUpSection
            answerSection
            unlearnedSection
        case .notes:
            noteSection
        case .storage:
            StorageLocationSection(pick: $folderPick) {
                importerKind = .folder
                showImporter = true
            }
            pdfSection
            backupSection
        case .privacy:
            Section {
                LabeledContent("发送题目给 AI 服务商") {
                    Text(store.aiConsent == true ? L("已同意") : L("未同意"))
                        .foregroundStyle(store.aiConsent == true ? Color.green : Color.orange)
                }
                Button("查看数据发送说明", systemImage: "hand.raised") { showConsent = true }
                Link(destination: AppInfo.privacyPolicyURL) {
                    Label("隐私政策", systemImage: "doc.text")
                }
                Link(destination: AppInfo.supportURL) {
                    Label("帮助与反馈", systemImage: "questionmark.circle")
                }
                Label("用 Apple 端侧模型时，题目、作答和对话都在这台 iPad 上处理，不会发送出去。", systemImage: "ipad")
                    .font(.callout).foregroundStyle(.secondary)
            } header: {
                Text("数据与隐私")
            } footer: {
                Text("API Key 保存在本机钥匙串中，选了文件储存位置时也会存一份在那个文件夹里；只会发送给对应服务商的接口地址。Stepwise 不收集任何数据。")
            }
        }
    }

    /// 某个服务商的常用模型（批改模型选择页里也能加星）
    private func favoritesBinding(for providerID: String) -> Binding<[String]> {
        Binding(
            get: { store.providers.first { $0.id == providerID }?.favoriteModels ?? [] },
            set: { newValue in
                guard var p = store.providers.first(where: { $0.id == providerID }) else { return }
                p.favoriteModels = newValue
                store.updateProvider(p)
            })
    }

    // MARK: - 模型组合

    private var comboSection: some View {
        let options = store.comboProviders
        let provider = options.first { $0.id == comboProviderID } ?? store.comboProvider
        let tiers = provider.flatMap { ModelTiers.forProvider($0.id) }
        let current = store.currentCombo
        return Section {
            if options.count > 1 {
                Picker("服务商", selection: Binding(
                    get: { provider?.id ?? "" },
                    set: { comboProviderID = $0 })) {
                    ForEach(options) { Text($0.name).tag($0.id) }
                }
            }
            ForEach(ModelCombo.all) { combo in
                Button {
                    store.applyCombo(combo, providerID: provider?.id)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(combo.title).foregroundStyle(tiers == nil ? Color.secondary : Color.primary)
                            if let tiers {
                                Text(combo.summary(tiers)).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if current == combo && store.activeProviderID == provider?.id {
                            Image(systemName: "checkmark").foregroundStyle(.tint)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(tiers == nil)
            }
        } header: {
            Text("推荐模型组合")
        } footer: {
            if let provider {
                Text(String(localized: "点一下就设好当前模型、检查与提示、出新题和整理笔记四个模型，并打开“预先求解答案”，使用 \(provider.name)。照片和手写一律先用低档模型识别成文字，再交给中档（中级）或高档（高级）模型判断。之后仍可以在“做题”“笔记”里单独改。"))
            } else {
                Text("先填写 Anthropic、OpenAI、Gemini、xAI、通义千问、豆包或 AIHubMix、OpenRouter、302.AI 的 API Key，就可以一键选用。Kimi、DeepSeek、智谱、硅基流动等服务商的模型实测检查数学题会判错或太慢，暂时没有推荐组合。")
            }
        }
    }

    // MARK: - 还没学过的知识点

    @State private var newTopic = ""

    private var unlearnedSection: some View {
        Section {
            ForEach(store.unlearnedTopics, id: \.self) { topic in
                Text(topic)
            }
            .onDelete { store.unlearnedTopics.remove(atOffsets: $0) }
            HStack {
                TextField(L("添加知识点，例如：洛必达法则"), text: $newTopic)
                    .onSubmit(addTopic)
                Button("添加", action: addTopic)
                    .disabled(newTopic.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        } header: {
            Text("还没学过的知识点")
        } footer: {
            Text("AI 检查和给答案时不用这些知识点，改用你学过的方法。在 AI 回复下面点“没学过”会自动加到这里；学过以后向左滑删掉。")
        }
    }

    private func addTopic() {
        store.addUnlearnedTopic(newTopic)
        newTopic = ""
    }

    // MARK: - 批改速度

    private var gradingSection: some View {
        Section {
            Toggle(isOn: $store.quickGrading) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("快速检查")
                    Text("检查答案和给提示时让模型少思考").font(.caption).foregroundStyle(.secondary)
                }
            }

            modelOverride(L("检查与提示模型"), providerID: $store.gradingProviderID, model: $store.gradingModel,
                          resolved: store.gradingProvider, allowOnDevice: true)

            Toggle(isOn: $store.presolveAnswers) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("预先求解答案")
                    Text("没有参考答案的题，在你做题时由 AI 在后台先解出来，检查时只需对答案，更快也更准。每题多用一次 API，使用出新题模型（没设置时用当前模型）").font(.caption).foregroundStyle(.secondary)
                }
            }

            Toggle("显示用时", isOn: $store.showTiming)

            Picker(selection: $nudgeMinutes) {
                ForEach(NextStepNudge.choices, id: \.self) { m in
                    Text(m == 0 ? L("不提醒") : String(localized: "\(m) 分钟")).tag(m)
                }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("停笔多久后提醒")
                    Text("做题时这么久没写字，就在按钮下面提醒可以点“检查”看下一步怎么写").font(.caption).foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("检查速度")
        } footer: {
            Text("可以单独选一个模型专门检查答案和给提示。检查要准，请选逻辑推理强的模型，例如 Claude Sonnet 5.5、Claude Opus 5.5；Haiku、Flash、mini 这类轻量模型虽然快，数学题（尤其微积分）容易改错，不建议用来检查。看完整答案和继续对话仍使用当前模型。模型不支持快速检查时会自动按正常方式请求。")
        }
    }

    /// 单独给某项用途选模型：先选服务商，再选模型；不选则跟随当前模型
    private func modelOverride(_ title: String, providerID: Binding<String?>, model: Binding<String>,
                               resolved: ProviderConfig?, recommend: ModelBrowser.Recommend = .checking,
                               allowOnDevice: Bool = false) -> some View {
        ModelOverrideRows(title: title, providerID: providerID, model: model, resolved: resolved, recommend: recommend,
                          allowOnDevice: allowOnDevice)
    }

    // MARK: - 备份与迁移

    private var backupSection: some View {
        Section {
            NavigationLink {
                ExportView()
            } label: {
                Label("导出题目和做题记录", systemImage: "square.and.arrow.up")
            }
            Button {
                importerKind = .backup
                showImporter = true
            } label: {
                Label("导入题目和做题记录", systemImage: "square.and.arrow.down")
            }
        } header: {
            Text("备份与迁移")
        } footer: {
            Text("导出的文件包含题目、参考答案、作答和对话记录、笔记、图片和手写笔迹，可以存到“文件”或隔空投送到另一台 iPad，再在那里导入。不包含 API Key 和设置。导入只会新增题集，不会覆盖本机已有的内容。")
        }
    }

    private var pdfSection: some View {
        Section {
            NavigationLink {
                PDFExportView(notes: store.selectedNoteID.map { [$0] } ?? [],
                              sets: store.selectedSetID.flatMap { id in store.questionSets.contains { $0.id == id } ? [id] : nil } ?? [])
            } label: {
                Label("导出 PDF", systemImage: "doc.richtext")
            }
        } header: {
            Text("PDF")
        } footer: {
            Text("把笔记和题集排成一份 PDF，可以打印、发给同学或老师。也可以在左栏笔记或题集的“…”菜单里导出。")
        }
    }

    // MARK: - 作答

    @ViewBuilder
    private var answerSection: some View {
        if HandwritingModel.isAvailable {
            Section {
                Toggle(isOn: $store.keyboardAnswer) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("键盘作答")
                        Text("打开后每道题的手写区下面会多一个打字框").font(.caption).foregroundStyle(.secondary)
                    }
                }
                #if os(iOS)
                KeyboardCheckRow()
                #endif
            } header: {
                Text("作答")
            } footer: {
                Text("默认用 Apple Pencil 手写作答；手写区下面的“键盘”随时可以打字。系统键盘出不来时（有的 iPad 系统版本在 Swift Playgrounds 里运行时会这样），点输入框会出现 App 自带的输入面板：手写自动变成文字（中文、英文、数字），也可以点按键；用中文时还可以打拼音。")
            }
        }
    }

    // MARK: - 做完一道题之后

    private var followUpSection: some View {
        Section {
            NavigationLink {
                FollowUpSettingsView()
            } label: {
                LabeledContent(L("快捷操作"), value: String(localized: "\(store.followUps.count) 个"))
            }
            modelOverride(L("出新题模型"), providerID: $store.questionProviderID, model: $store.questionModel,
                          resolved: store.questionProvider)
        } header: {
            Text("做完一道题之后")
        } footer: {
            Text("做对或看完答案后，题目下方会显示这些快捷操作，可以增删、改文字、调整顺序。出新题建议选推理能力强的模型（名字里常带 pro、opus、reasoner、thinking）。新题会记住原题的作答记录，检查时会特别留意你在原题上犯过的错。")
        }
    }

    // MARK: - 笔记

    private var noteSection: some View {
        Section {
            modelOverride(L("整理笔记模型"), providerID: $store.noteProviderID, model: $store.noteModel,
                          resolved: store.noteProvider, recommend: .longContext)
        } header: {
            Text("笔记")
        } footer: {
            Text("导入资料生成笔记时用的模型。资料长、公式多时，建议选上下文长、归纳能力强、能看图的模型，例如 Gemini 2.5 Pro / 3 Pro、Claude Sonnet 4.5、GPT-5、GPT-4.1、通义 Qwen-VL-Max；只有文字的资料也可以用 Kimi K2、DeepSeek。选模型时，推荐的模型排在最上面。笔记里的提问用当前模型，出练习题用出新题模型。")
        }
    }
}

/// 选择要导出的题集，生成备份文件分享出去
struct ExportView: View {
    @EnvironmentObject var store: AppStore
    @State private var selected: Set<UUID> = []
    @State private var selectedNotes: Set<UUID> = []
    @State private var selectedBoards: Set<UUID> = []
    @State private var initialized = false

    var body: some View {
        let chosen = store.questionSets.filter { selected.contains($0.id) }
        let chosenNotes = store.notes.filter { selectedNotes.contains($0.id) }
        // 笔记里的练习题集跟着笔记一起导出
        let noteSets = chosenNotes.compactMap { store.set($0.exerciseSetID) }
        let allSelected = !store.questionSets.isEmpty && chosen.count == store.questionSets.count
        List {
            Section {
                if store.questionSets.isEmpty {
                    Text("还没有题集").foregroundStyle(.secondary)
                }
                ForEach(store.questionSets) { set in
                    Button {
                        if selected.contains(set.id) { selected.remove(set.id) } else { selected.insert(set.id) }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: selected.contains(set.id) ? "checkmark.circle.fill" : "circle")
                                .font(.title3)
                                .foregroundStyle(selected.contains(set.id) ? Color.accentColor : Color.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(set.title).foregroundStyle(.primary)
                                Text("\(set.questions.count) 道题 · 已完成 \(set.doneCount)")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            } header: {
                HStack {
                    Text("选择要导出的题集")
                    Spacer()
                    if !store.questionSets.isEmpty {
                        Button(allSelected ? L("全不选") : L("全选")) {
                            selected = allSelected ? [] : Set(store.questionSets.map(\.id))
                        }
                        .font(.callout)
                        .textCase(nil)
                    }
                }
            }

            if !store.notes.isEmpty {
                Section("选择要导出的笔记") {
                    ForEach(store.notes) { doc in
                        Button {
                            if selectedNotes.contains(doc.id) { selectedNotes.remove(doc.id) } else { selectedNotes.insert(doc.id) }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: selectedNotes.contains(doc.id) ? "checkmark.circle.fill" : "circle")
                                    .font(.title3)
                                    .foregroundStyle(selectedNotes.contains(doc.id) ? Color.accentColor : Color.secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(doc.title).foregroundStyle(.primary)
                                    Text(doc.pdf.map { String(localized: "PDF · \($0.pages.count) 页") }
                                         ?? String(localized: "\(doc.blocks.count) 块 · \(doc.blocks.filter { $0.kind == .exercise }.count) 道练习"))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }

            if !store.boards.isEmpty {
                Section("选择要导出的白板") {
                    ForEach(store.boards) { board in
                        Button {
                            if selectedBoards.contains(board.id) { selectedBoards.remove(board.id) } else { selectedBoards.insert(board.id) }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: selectedBoards.contains(board.id) ? "checkmark.circle.fill" : "circle")
                                    .font(.title3)
                                    .foregroundStyle(selectedBoards.contains(board.id) ? Color.accentColor : Color.secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(board.title).foregroundStyle(.primary)
                                    Text("\(board.notes.count) 条对话").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }

            Section {
                let chosenBoards = store.boards.filter { selectedBoards.contains($0.id) }
                let parts = [chosen.isEmpty ? nil : String(localized: "\(chosen.count) 个题集"),
                             chosenNotes.isEmpty ? nil : String(localized: "\(chosenNotes.count) 篇笔记"),
                             chosenBoards.isEmpty ? nil : String(localized: "\(chosenBoards.count) 块白板")].compactMap { $0 }
                // 全都选上时空的文件夹也带上
                let everything = chosen.count == store.questionSets.count && chosenNotes.count == store.notes.count
                    && chosenBoards.count == store.boards.count
                ShareLink(item: BackupFile(sets: chosen + noteSets, folders: store.folders, notes: chosenNotes, boards: chosenBoards,
                                           allFolders: everything),
                          preview: SharePreview("Stepwise 备份（\(parts.joined(separator: "、"))）")) {
                    Label(parts.isEmpty ? L("请先选择题集或笔记") : L("导出 ") + parts.joined(separator: L("、")),
                          systemImage: "square.and.arrow.up")
                }
                .disabled(parts.isEmpty)
            } footer: {
                Text("可以存到“文件”、隔空投送到另一台 iPad，或用其他 App 发送。在另一台设备上打开设置 → 导入题目和做题记录。")
            }
        }
        .navigationTitle("导出")
        .onAppear {
            // 默认全选
            if !initialized {
                selected = Set(store.questionSets.map(\.id))
                selectedNotes = Set(store.notes.map(\.id))
                selectedBoards = Set(store.boards.map(\.id))
                initialized = true
            }
        }
    }
}

/// 自定义做完一道题之后的快捷操作
struct FollowUpSettingsView: View {
    @EnvironmentObject var store: AppStore
    @State private var newAction: FollowUpAction?
    @State private var confirmRestore = false
    #if os(iOS)
    @State private var editMode: EditMode = .inactive
    #endif

    var body: some View {
        List {
            Section {
                ForEach($store.followUps) { $action in
                    NavigationLink {
                        FollowUpEditor(action: $action).navigationTitle("编辑操作")
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(action.title.isEmpty ? L("（未命名）") : action.title)
                                Text(action.prompt).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            if action.makesQuestion {
                                Text("出新题").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .onDelete { store.followUps.remove(atOffsets: $0) }
                .onMove { store.followUps.move(fromOffsets: $0, toOffset: $1) }

                Button {
                    newAction = FollowUpAction(title: "", prompt: "")
                } label: {
                    Label("添加操作", systemImage: "plus")
                }
            } footer: {
                Text("点一下按钮，就会把“发给 AI 的话”发出去。打开“出新题”的操作使用出新题模型，出的题自动加入题目列表。左滑删除，点右上角“编辑”调整顺序。")
            }

            Section {
                Button("恢复默认", role: .destructive) { confirmRestore = true }
            }
        }
        .navigationTitle("快捷操作")
        #if os(iOS)
        // 系统的 EditButton 显示英文，自己做一个
        .environment(\.editMode, $editMode)
        .toolbar {
            Button(editMode.isEditing ? L("完成") : L("编辑")) {
                withAnimation { editMode = editMode.isEditing ? .inactive : .active }
            }
        }
        #endif
        .confirmationDialog("恢复成默认的快捷操作？你添加和修改的内容会被清除。", isPresented: $confirmRestore, titleVisibility: .visible) {
            Button("恢复默认", role: .destructive) { store.followUps = FollowUpAction.defaults }
        }
        .sheet(item: $newAction) { _ in
            NavigationStack {
                FollowUpEditor(action: Binding(get: { newAction ?? FollowUpAction(title: "", prompt: "") },
                                               set: { newAction = $0 }))
                    .navigationTitle("添加操作")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("取消") { newAction = nil } }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("添加") {
                                if let action = newAction { store.followUps.append(action) }
                                newAction = nil
                            }
                            .disabled(newAction.map { $0.title.trimmingCharacters(in: .whitespaces).isEmpty
                                || $0.prompt.trimmingCharacters(in: .whitespaces).isEmpty } ?? true)
                        }
                    }
            }
        }
    }
}

struct FollowUpEditor: View {
    @Binding var action: FollowUpAction

    var body: some View {
        Form {
            Section("按钮文字") {
                TextField("例如：出一道类似的新题", text: $action.title)
            }
            Section {
                TextField("例如：请出一道考查相同知识点的类似新题。", text: $action.prompt, axis: .vertical)
                    .lineLimit(3...8)
            } header: {
                Text("发给 AI 的话")
            }
            Section {
                Toggle("出新题", isOn: $action.makesQuestion)
            } footer: {
                Text("打开后用出新题模型回答，出的题自动加入题目列表，并记住原题的作答记录。")
            }
        }
    }
}

struct ProviderEditView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    let providerID: String

    @State private var config: ProviderConfig?
    @State private var apiKey = ""
    @State private var fetching = false
    @State private var testing = false
    @State private var testResult: String?
    /// 刚打开时的 Key 和模型：这次改过才在离开时问要不要切换
    @State private var startKey = ""
    @State private var startModel = ""
    @State private var askSwitch = false

    /// 填好了 Key 和模型却没点“设为当前使用”：很多人以为填完就切换了，返回时问一下
    private var shouldAskToSwitch: Bool {
        guard let config, store.activeProviderID != providerID else { return false }
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = config.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, !model.isEmpty else { return false }
        let changed = key != startKey || model != startModel
        return changed || store.activeProvider?.isUsable != true
    }

    var body: some View {
        Form {
            if let binding = Binding($config) {
                content(binding)
            }
        }
        .navigationTitle(config?.name ?? "")
        .navigationBarBackButtonHidden(shouldAskToSwitch)
        .toolbar {
            if shouldAskToSwitch {
                ToolbarItem(placement: .leadingBackButton) {
                    Button { askSwitch = true } label: {
                        Image(systemName: "chevron.backward")
                    }
                    .accessibilityLabel(L("返回"))
                }
            }
        }
        .alert(String(localized: "要改用 \(config?.name ?? "") 吗？"), isPresented: $askSwitch) {
            Button(L("设为当前使用")) {
                persist()
                store.activeProviderID = providerID
                dismiss()
            }
            Button(L("不切换"), role: .cancel) { dismiss() }
        } message: {
            Text(String(localized: "只填好 Key 还不会切换。做题、导入题目现在用的还是 \(store.activeProvider?.name ?? "")，点“设为当前使用”才会改用 \(config?.name ?? "")。"))
        }
        .onAppear {
            // 从模型选择页返回时不能用旧数据覆盖刚改的内容
            if config == nil {
                config = store.providers.first { $0.id == providerID }
                apiKey = Keychain.get(providerID) ?? ""
                startKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
                startModel = config?.model.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            }
            if config?.isOnDevice == true { store.refreshOnDeviceStatus() }
        }
        .onChange(of: config) { persist() }
        .onDisappear(perform: persist)
    }

    @ViewBuilder
    private func content(_ c: Binding<ProviderConfig>) -> some View {
        if c.wrappedValue.isOnDevice {
            onDeviceContent(c.wrappedValue)
        } else {
            cloudContent(c)
        }
    }

    /// Apple 端侧模型：没有 Key、接口和模型列表可填，只说明现在能不能用、能做什么
    @ViewBuilder
    private func onDeviceContent(_ p: ProviderConfig) -> some View {
        let status = store.onDeviceStatus
        let usable = status == .available
        Section {
            Label(status.message, systemImage: usable ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(usable ? Color.green : Color.orange)
                // 模型还在下载：停在这一页时隔几秒再查一次，下好了这里自己变成“可以使用”
                .task(id: status) {
                    while status == .modelNotReady, !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 5_000_000_000)
                        store.refreshOnDeviceStatus()
                    }
                }
            if usable {
                let sees = p.canSeeImages
                Label(sees ? L("在这台 iPad 上能看手写和图片。") : L("在这台 iPad 上不能看手写和图片：只能检查打字的作答。"),
                      systemImage: sees ? "eye" : "eye.slash")
            }
            if AILanguage.isCantonese {
                Label("端侧模型不会粤语：AI 回答语言是粤语时，它用繁体书面语回答。", systemImage: "character.bubble")
            }
            if usable && !OnDevice.supportsAnswerLanguage {
                // 先说，不要等发了请求才报错
                Label(L("端侧模型不支持现在的回答语言。可以在设置里换一种 AI 回答语言，或者换成云端模型。"), systemImage: "character.bubble")
                    .foregroundStyle(.orange)
            }
            if store.activeProviderID == providerID, let grading = store.gradingProvider, !grading.isOnDevice {
                // “当前使用”是端侧模型，但检查与提示单独选了云端的（套用过模型组合就会这样）：检查时作答还是会发出去，要说清楚
                Label(String(format: L("检查与提示现在单独用 %@（云端），检查时作答仍会发送给它。想让检查也在本机进行，把检查与提示模型改成“跟随当前模型”。"), grading.name),
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                Button(L("改成跟随当前模型")) { store.gradingProviderID = nil }
            }
        } header: {
            Text("状态")
        } footer: {
            Text(p.note)
        }

        Section {
            Button {
                persist()
                store.activeProviderID = providerID
            } label: {
                Label(store.activeProviderID == providerID ? L("正在使用") : L("设为当前使用"), systemImage: "checkmark.circle")
            }
            .disabled(store.activeProviderID == providerID)

            Button {
                test()
            } label: {
                HStack {
                    Label("测试连接", systemImage: "bolt.horizontal")
                    if testing { Spacer(); ProgressView() }
                }
            }
            .disabled(testing)
            if let testResult {
                Text(testResult).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
        } footer: {
            Text("可以用来检查作答（同时给提示和下一步）、有疑问、圈出来问、继续对话、看完整答案、白板和周报。导入题目、生成笔记、出新题内容长、要求高，需要云端模型。端侧模型一次能读的内容有限，推理也不如云端的旗舰模型，难题可能判错。")
        }
    }

    @ViewBuilder
    private func cloudContent(_ c: Binding<ProviderConfig>) -> some View {
        Section {
            // 用普通输入框：SecureField 会让系统误以为是网站密码并弹出“保存密码”
            TextField("粘贴 API Key", text: $apiKey)
                .font(.body.monospaced())
                .autocorrectionDisabled()
                .privacySensitive()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .onChange(of: apiKey) {
                    Keychain.set(apiKey.trimmingCharacters(in: .whitespacesAndNewlines), for: providerID)
                    // 选了储存文件夹时，Key 也存一份到文件夹里
                    store.saveSettingsFile()
                }
        } header: {
            Text("API Key")
        } footer: {
            Text(c.wrappedValue.note)
        }

        Section("模型") {
            NavigationLink {
                ModelBrowser(title: c.wrappedValue.name, models: c.wrappedValue.allModels,
                             selection: c.model,
                             favorites: Binding(get: { c.wrappedValue.favoriteModels ?? [] },
                                                set: { c.wrappedValue.favoriteModels = $0 }),
                             onFetch: apiKey.isEmpty ? nil : { await fetchModelsAsync() })
            } label: {
                LabeledContent("模型") {
                    Text(c.wrappedValue.model.isEmpty ? L("选择模型") : c.wrappedValue.model)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            if let favorites = c.wrappedValue.favoriteModels, !favorites.isEmpty {
                Text(L("常用：") + favorites.joined(separator: L("、")))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Button {
                fetchModels()
            } label: {
                HStack {
                    Label("获取模型列表", systemImage: "arrow.down.circle")
                    if fetching { Spacer(); ProgressView() }
                }
            }
            .disabled(fetching || apiKey.isEmpty)
            if !c.wrappedValue.fetchedModels.isEmpty {
                let all = c.wrappedValue.fetchedModels
                let chat = all.filter { !ModelInfo.isNonChat($0) }.count
                Text(chat == all.count ? String(localized: "已获取 \(all.count) 个模型") : String(localized: "已获取 \(all.count) 个模型，其中 \(chat) 个可以用来做题"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }

        Section("接口") {
            if c.wrappedValue.isCustom {
                TextField("名称", text: c.name)
                Picker("接口格式", selection: c.apiProtocol) {
                    ForEach(APIProtocol.network) { Text($0.displayName).tag($0) }
                }
            } else {
                LabeledContent("接口格式", value: c.wrappedValue.apiProtocol.displayName)
            }
            TextField("接口地址", text: c.baseURL)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                #endif
        }

        Section {
            Button {
                persist()
                store.activeProviderID = providerID
            } label: {
                Label(store.activeProviderID == providerID ? L("正在使用") : L("设为当前使用"), systemImage: "checkmark.circle")
            }
            .disabled(store.activeProviderID == providerID)
            if store.activeProviderID != providerID {
                Text(String(localized: "填好 Key 不会自动切换：点“设为当前使用”后，做题、导入题目才会用 \(c.wrappedValue.name)。"))
                    .font(.caption).foregroundStyle(.secondary)
            }

            Button {
                test()
            } label: {
                HStack {
                    Label("测试连接", systemImage: "bolt.horizontal")
                    if testing { Spacer(); ProgressView() }
                }
            }
            .disabled(testing || apiKey.isEmpty || c.wrappedValue.model.isEmpty)
            if let testResult {
                Text(testResult).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }

        if c.wrappedValue.isCustom {
            Section {
                Button("删除这个服务商", role: .destructive) {
                    store.deleteProvider(providerID)
                    config = nil
                    dismiss()
                }
            }
        }
    }

    private func persist() {
        guard let config else { return }
        store.updateProvider(config)
    }

    private func fetchModels() {
        fetching = true
        Task {
            await fetchModelsAsync()
            fetching = false
        }
    }

    private func fetchModelsAsync() async {
        guard let config else { return }
        do {
            // 和存进钥匙串的一样去掉首尾空格，测试的结果和实际用的时候一致
            let models = try await LLMClient(config: config, apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines)).listModels()
            self.config?.fetchedModels = models
            // 还没选模型时，默认选第一个能对话的模型（聚合平台按字母排序，第一个可能是绘图模型）
            if self.config?.model.isEmpty == true,
               let first = models.first(where: { !ModelInfo.isNonChat($0) }) ?? models.first {
                self.config?.model = first
            }
            persist()
            testResult = models.isEmpty ? L("服务商没有返回模型列表，请手动填写模型名称。") : nil
        } catch {
            testResult = error.localizedDescription
        }
    }

    private func test() {
        guard let config else { return }
        persist()
        testing = true
        testResult = nil
        Task {
            defer { testing = false }
            // 端侧模型没有“连接”：先看现在能不能用，能用再让它真的回答一句
            var prefix = "✅ "
            if config.isOnDevice {
                store.refreshOnDeviceStatus()
                let status = OnDevice.status
                guard status == .available else {
                    testResult = "❌ " + status.message
                    return
                }
                prefix += status.message + "\n"
            }
            do {
                let reply = try await LLMClient(config: config, apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines)).complete(
                    system: Tutor.pick("你是一个助手。", "You are an assistant."),
                    messages: [LLMMessage(role: .user, parts: [.text(Tutor.pick("请只回复四个字：连接成功", "Reply with exactly two words: Connection successful"))])],
                    options: RequestOptions(responseTimeout: LLMClient.quickTimeout))
                testResult = prefix + reply.trimmingCharacters(in: .whitespacesAndNewlines)
            } catch {
                testResult = "❌ " + error.localizedDescription
            }
        }
    }
}

/// 单独给某项用途选模型的两行：先选服务商，再选模型；不选则跟随当前模型。设置页和生成笔记页共用
struct ModelOverrideRows: View {
    @EnvironmentObject var store: AppStore
    let title: String
    @Binding var providerID: String?
    @Binding var model: String
    let resolved: ProviderConfig?
    var recommend: ModelBrowser.Recommend = .checking
    /// 这项用途能不能选 Apple 端侧模型：只有“检查与提示”可以，出新题、整理笔记它做不了
    var allowOnDevice = false

    init(title: String, providerID: Binding<String?>, model: Binding<String>,
         resolved: ProviderConfig?, recommend: ModelBrowser.Recommend = .checking, allowOnDevice: Bool = false) {
        self.title = title
        self._providerID = providerID
        self._model = model
        self.resolved = resolved
        self.recommend = recommend
        self.allowOnDevice = allowOnDevice
    }

    var body: some View {
        Picker(title, selection: Binding(
            get: { providerID ?? "" },
            set: { id in
                providerID = id.isEmpty ? nil : id
                // 换服务商时默认选它当前的模型
                if let p = store.providers.first(where: { $0.id == id }) { model = p.model }
            })) {
            Text("跟随当前模型").tag("")
            // 已经选了端侧模型、后来它用不了了（比如关掉了 Apple Intelligence）：仍然列出来，不然这一行会显示成空白
            ForEach(ProviderCatalog.displayOrder(store.providers.filter {
                $0.isOnDevice ? allowOnDevice && ($0.isUsable || $0.id == providerID) : $0.hasKey
            })) { p in
                Text(p.name).tag(p.id)
            }
        }

        if let id = providerID, let p = store.providers.first(where: { $0.id == id }), p.isOnDevice {
            // 端侧模型只有一个，不用选模型；用不了时说明原因（这时检查会报这句原因，不会悄悄改用云端）
            if store.onDeviceStatus != .available {
                Label(store.onDeviceStatus.message, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            }
        } else if let id = providerID, let p = store.providers.first(where: { $0.id == id }) {
            NavigationLink {
                ModelBrowser(title: title, models: p.allModels, selection: $model, favorites: favorites(for: p.id),
                             recommend: recommend)
            } label: {
                LabeledContent(L("模型"), value: model.isEmpty ? L("未选择") : model)
            }
            if resolved == nil {
                Label("请选择一个模型，否则会继续使用当前模型", systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
    }

    private func favorites(for providerID: String) -> Binding<[String]> {
        Binding(
            get: { store.providers.first { $0.id == providerID }?.favoriteModels ?? [] },
            set: { newValue in
                guard var p = store.providers.first(where: { $0.id == providerID }) else { return }
                p.favoriteModels = newValue
                store.updateProvider(p)
            })
    }
}

// MARK: - 文件储存位置

/// 选一个“文件”App 里的文件夹，题目、笔记、图片和手写笔迹都存在那里；更新或重装 App 后重新选同一个文件夹就能读到
/// 从文件选择器选到的文件夹（每次选都是新的一项，同一个文件夹再选一次也会处理）
struct FolderPick: Equatable {
    let id = UUID()
    let result: Result<URL, Error>
    static func == (a: FolderPick, b: FolderPick) -> Bool { a.id == b.id }
}

struct StorageLocationSection: View {
    @EnvironmentObject var store: AppStore
    /// 设置页的文件选择器选好文件夹后放在这里
    @Binding var pick: FolderPick?
    /// 请设置页打开文件夹选择器
    let choose: () -> Void
    @State private var current = DataLocation.customFolder
    @State private var working = false
    @State private var dialog: Dialog?

    /// 确认框或提示：change 不为 nil 时有“确认”按钮
    struct Dialog: Identifiable {
        let id = UUID()
        var title: String
        var message: String
        var change: Change?
    }

    struct Change {
        /// nil 表示改回 App 内默认位置
        var folder: DataLocation.Target?
        var mode: AppStore.LocationChange
        var confirm: String
    }

    var body: some View {
        Section {
            LabeledContent("当前位置") {
                Text(DataLocation.describe(current))
                    .multilineTextAlignment(.trailing)
            }
            if let problem = DataLocation.launchProblem, current == nil {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
            if store.writesBlocked {
                Label("储存位置里的数据还没读出来，现在的改动不会保存。", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
            Button {
                choose()
            } label: {
                Label(current == nil ? L("选择文件夹…") : L("换一个文件夹…"), systemImage: "folder")
            }
            .disabled(working)
            if current != nil {
                Button {
                    prepareReset()
                } label: {
                    Label("改回 App 内默认位置", systemImage: "arrow.uturn.backward")
                }
                .disabled(working)
            }
            if working {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("正在处理…").foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("文件储存位置")
        } footer: {
            Text("默认存在“我的 iPad › Stepwise Files”：点“选择文件夹”，在左边点“我的 iPad”，再点“打开”。Stepwise 会在那里找 Stepwise Files 文件夹，没有就新建一个，然后自动读取里面的数据；里面还没有数据时，把现在的数据复制进去。也可以选 iCloud 云盘。更新或重新安装 App 后，重新选同一个位置就能读到原来的数据。原来位置的数据不会删除。API Key、服务商、选的模型和常用模型、学习时间和周报、其他设置也会存在这个文件夹里（settings.json，API Key 没有加密，请不要把文件夹分享给别人）。")
        }
        .onChange(of: pick) {
            guard let p = pick else { return }
            pick = nil
            picked(p.result)
        }
        .alert(dialog?.title ?? "", isPresented: Binding(get: { dialog != nil }, set: { if !$0 { dialog = nil } }), presenting: dialog) { d in
            if let change = d.change {
                Button(change.confirm) { apply(change) }
                Button("取消", role: .cancel) {}
            } else {
                Button("好") {}
            }
        } message: { d in
            Text(d.message)
        }
    }

    /// 现在这份数据有多少，例如“3 个题集、2 篇笔记”
    private var currentSummary: String {
        String(localized: "\(store.questionSets.count) 个题集、\(store.notes.count) 篇笔记")
    }

    /// 选好文件夹就自动读取：在里面找或新建 Stepwise Files，有数据就用那份，没有就把现在的数据复制进去
    private func picked(_ result: Result<URL, Error>) {
        let folder: URL
        switch result {
        case .success(let url): folder = url
        case .failure(let error):
            dialog = Dialog(title: L("没能打开文件夹"), message: error.localizedDescription)
            return
        }
        if store.hasBackgroundWork {
            dialog = Dialog(title: L("稍等一下"), message: L("AI 正在回复或生成笔记，等它完成后再换储存位置。"))
            return
        }
        working = true
        Task {
            do {
                let message = try await store.useFolder(folder)
                current = DataLocation.customFolder
                dialog = Dialog(title: L("储存位置已更改"), message: message)
            } catch {
                dialog = Dialog(title: L("没能更改储存位置"), message: error.localizedDescription + L("\n数据仍然存在原来的位置。"))
            }
            working = false
        }
    }

    private func prepareReset() {
        if store.hasBackgroundWork {
            dialog = Dialog(title: L("稍等一下"), message: L("AI 正在回复或生成笔记，等它完成后再换储存位置。"))
            return
        }
        let folderName = DataLocation.describe(current)
        working = true
        Task {
            let contents = await Task.detached(priority: .userInitiated) { DataLocation.inspect(DataLocation.defaultRoot) }.value
            working = false
            if case .stepwise(let summary) = contents {
                dialog = Dialog(title: L("App 内已经有一份数据"),
                                message: String(localized: "App 内有\(summary.text)，可能是选文件夹之前的旧数据。改回后显示的是那份数据，不会被覆盖。“\(folderName)”里现在的\(currentSummary)保留不动，之后再选这个文件夹就能看到。"),
                                change: Change(folder: nil, mode: .useExisting, confirm: L("改回并使用 App 内的数据")))
            } else {
                // App 内没有题库：把文件夹里的数据复制回来（App 内其他文件不会动）
                dialog = Dialog(title: L("把数据复制回 App 内？"),
                                message: String(localized: "现在的\(currentSummary)，连同图片和手写笔迹，会复制回 App 内，之后存在那里（删除 App 时会一起删掉）。“\(folderName)”里的那份保留不动。"),
                                change: Change(folder: nil, mode: .copyCurrent, confirm: L("复制并改回")))
            }
        }
    }

    private func apply(_ change: Change) {
        working = true
        Task {
            do {
                try await store.changeDataLocation(to: change.folder, mode: change.mode)
                current = DataLocation.customFolder
                let place = DataLocation.describe(current)
                dialog = Dialog(title: L("储存位置已更改"),
                                message: change.mode == .copyCurrent
                                    ? String(localized: "数据已复制，之后都存在“\(place)”。")
                                    : String(localized: "现在显示的是“\(place)”里的数据：\(currentSummary)。"))
            } catch {
                dialog = Dialog(title: L("没能更改储存位置"), message: error.localizedDescription + L("\n数据仍然存在原来的位置。"))
            }
            working = false
        }
    }
}

// MARK: - 用量和费用

/// 设置首页的一行：今天和本月用了多少 token、花了多少钱
private struct UsageSummaryRow: View {
    @EnvironmentObject var store: AppStore
    @ObservedObject private var log = UsageLog.shared

    var body: some View {
        let today = log.totals(since: Calendar.current.startOfDay(for: Date()))
        let month = log.totals(since: Calendar.current.dateInterval(of: .month, for: Date())?.start)
        VStack(alignment: .leading, spacing: 4) {
            Label("token 用量和费用", systemImage: "chart.pie")
            Text("今天 \(UsageView.summary(today))　本月 \(UsageView.summary(month))")
                .font(.caption).foregroundStyle(.secondary)
        }
        // 一个 Key 都没填（只用 Apple 端侧模型）时不去网上拿价格：本机的用量不花钱，App 也不用联网
        .task { if !log.days.isEmpty, store.providers.contains(where: \.hasKey) { OnlinePrices.shared.refreshIfNeeded() } }
    }
}

/// 用量明细：按时间段合计，每个模型一行；点模型可以填价格
struct UsageView: View {
    @EnvironmentObject var store: AppStore
    @ObservedObject private var log = UsageLog.shared
    @State private var period: Period = .month
    @State private var confirmClear = false
    @State private var editing: PriceTarget?

    enum Period: String, CaseIterable, Identifiable {
        case today = "今天", week = "近 7 天", month = "本月", all = "全部"
        var id: String { rawValue }
        var start: Date? {
            let cal = Calendar.current
            switch self {
            case .today: return cal.startOfDay(for: Date())
            case .week: return cal.date(byAdding: .day, value: -6, to: cal.startOfDay(for: Date()))
            case .month: return cal.dateInterval(of: .month, for: Date())?.start
            case .all: return nil
            }
        }
    }

    struct PriceTarget: Identifiable {
        let provider: String
        let model: String
        var id: String { provider + "|" + model }
    }

    /// “12.3K token · $0.042”
    static func summary(_ totals: [String: UsageTotals]) -> String {
        let tokens = totals.values.reduce(0) { $0 + $1.totalTokens }
        let cost = UsageLog.cost(of: totals)
        // 英文按数量用 token / tokens；一万以上写成 12.3K，总是复数
        var s = tokens < 10_000 ? String(localized: "\(tokens) token")
                                : String(localized: "\(UsageLog.formatTokens(tokens)) token")
        if tokens > 0 { s += " · " + UsageLog.format(cost.amounts) + (cost.missing ? "+" : "") }
        return s
    }

    private func providerName(_ id: String) -> String {
        ProviderCatalog.presets.first { $0.id == id }?.name ?? (id.hasPrefix("custom-") ? L("自定义服务商") : id)
    }

    var body: some View {
        let totals = log.totals(since: period.start)
        let cost = UsageLog.cost(of: totals)
        let rows = totals.sorted { $0.value.totalTokens > $1.value.totalTokens }
        Form {
            Section {
                Picker("时间", selection: $period) {
                    ForEach(Period.allCases) { Text(L($0.rawValue)).tag($0) }
                }
                .pickerStyle(.segmented)
                let all = totals.values.reduce(into: UsageTotals()) { $0.add($1) }
                LabeledContent("请求次数", value: "\(all.requests)")
                LabeledContent("输入 token", value: UsageLog.formatTokens(all.input + all.cacheRead + all.cacheWrite))
                LabeledContent("输出 token", value: UsageLog.formatTokens(all.output))
                LabeledContent("费用") {
                    Text(UsageLog.format(cost.amounts)).monospacedDigit()
                }
                if cost.missing {
                    Label("有的模型在价格表里查不到，费用里没算它们；点那个模型可以自己填价格", systemImage: "exclamationmark.circle")
                        .font(.caption).foregroundStyle(.orange)
                }
            }

            Section {
                if rows.isEmpty {
                    Text("这段时间还没有用量").foregroundStyle(.secondary)
                }
                ForEach(rows, id: \.key) { key, t in
                    let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
                    let provider = parts.first ?? ""
                    let model = parts.count > 1 ? parts[1] : ""
                    let rowCost = UsageLog.cost(of: [key: t])
                    let found = PriceBook.lookup(provider: provider, model: model)
                    Button {
                        editing = PriceTarget(provider: provider, model: model)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(ProviderCatalog.modelLabel(model)).font(.body.weight(.medium)).lineLimit(1)
                                Spacer()
                                Text(rowCost.missing && rowCost.amounts.values.allSatisfy { $0 == 0 }
                                     ? L("未填价格") : UsageLog.format(rowCost.amounts) + (rowCost.missing ? "+" : ""))
                                    .monospacedDigit()
                                    .foregroundStyle(rowCost.missing ? Color.orange : Color.primary)
                            }
                            Text("\(providerName(provider)) · \(t.requests) 次 · 输入 \(UsageLog.formatTokens(t.input + t.cacheRead + t.cacheWrite)) · 输出 \(UsageLog.formatTokens(t.output))")
                                .font(.caption).foregroundStyle(.secondary)
                            if provider == "openrouter" && found == nil && rowCost.amounts.values.contains(where: { $0 > 0 }) {
                                Text("OpenRouter 报回来的实际扣费")
                                    .font(.caption2).foregroundStyle(.tertiary)
                            } else if let found, found.source == .onDevice {
                                Text(found.source.label)
                                    .font(.caption2).foregroundStyle(.tertiary)
                            } else if let found {
                                let price = found.price
                                Text("\(price.symbol)\(Self.number(price.input)) / \(price.symbol)\(Self.number(price.output)) 每百万 token（输入 / 输出）· \(found.source.label)")
                                    .font(.caption2).foregroundStyle(.tertiary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    // 端侧模型不花钱，没有价格可填：这一行点不开
                    .allowsHitTesting(provider != ProviderCatalog.onDeviceID)
                }
            } header: {
                Text("按模型")
            } footer: {
                Text("token 数是服务商在每次回复后报回来的。费用都按模型厂商官网的价格算，不管经哪个服务商调用：Claude 的官网价格内置，其他模型查 models.dev 整理的各家官网价格表，每次打开 App 时更新。官网价格表里查不到的模型才用 Hugging Face 上各家的中间价或 AIHubMix 的价格，会在模型下面注明。点模型可以改成自己的价格，之前没算的也会补上。")
            }

            Section {
                Button {
                    OnlinePrices.shared.refreshIfNeeded(force: true)
                } label: {
                    HStack {
                        Label("更新价格表", systemImage: "arrow.clockwise")
                        Spacer()
                        if OnlinePrices.shared.isRefreshing {
                            ProgressView()
                        } else if let date = OnlinePrices.shared.fetchedAt {
                            Text(date, format: .dateTime.month().day().hour().minute())
                                .font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text("还没拿到").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .disabled(OnlinePrices.shared.isRefreshing)
            }

            Section {
                Button("清空用量记录", role: .destructive) { confirmClear = true }
            }
        }
        .navigationTitle("用量和费用")
        .task { if store.providers.contains(where: \.hasKey) { OnlinePrices.shared.refreshIfNeeded() } }
        .confirmationDialog("清空所有用量记录？", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("清空", role: .destructive) { log.clear() }
        } message: {
            Text("只删用量记录，填过的价格会保留。清空后不能恢复。")
        }
        .sheet(item: $editing) { target in
            PriceEditor(provider: target.provider, model: target.model)
        }
    }

    static func number(_ v: Double) -> String {
        v == v.rounded() ? String(format: "%.0f", v) : String(format: "%g", v)
    }
}

/// 填一个模型的价格（每百万 token）
private struct PriceEditor: View {
    let provider: String
    let model: String
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var log = UsageLog.shared
    @State private var input = ""
    @State private var output = ""
    @State private var cacheRead = ""
    @State private var currency = "USD"

    private var automatic: (price: ModelPrice, source: PriceSource)? { PriceBook.automatic(provider: provider, model: model) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("币种", selection: $currency) {
                        Text("美元 $").tag("USD")
                        Text("人民币 ¥").tag("CNY")
                    }
                    field(L("输入"), $input)
                    field(L("输出"), $output)
                    field(L("缓存命中（可不填）"), $cacheRead)
                } header: {
                    Text(model)
                } footer: {
                    if let automatic, PriceBook.custom(provider: provider, model: model) == nil {
                        Text("单位：每百万 token。现在用的是\(automatic.source.label)，可以按服务商后台或官网标的价格改。不填缓存价时按输入价的十分之一算。")
                    } else {
                        Text("单位：每百万 token。按服务商后台或官网标的价格填写。不填缓存价时按输入价的十分之一算。")
                    }
                }
                if let automatic, PriceBook.custom(provider: provider, model: model) != nil {
                    Section {
                        Button(automatic.source.isOfficial ? L("恢复成官网价格") : L("恢复成价格表的价格")) {
                            PriceBook.setCustom(nil, provider: provider, model: model)
                            log.objectWillChange.send()
                            dismiss()
                        }
                    }
                } else if PriceBook.custom(provider: provider, model: model) != nil {
                    Section {
                        Button("删除这个价格", role: .destructive) {
                            PriceBook.setCustom(nil, provider: provider, model: model)
                            log.objectWillChange.send()
                            dismiss()
                        }
                    }
                }
            }
            .navigationTitle("模型价格")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }.disabled(Double(input) == nil || Double(output) == nil)
                }
            }
            .onAppear(perform: fill)
        }
    }

    private func field(_ title: String, _ text: Binding<String>) -> some View {
        LabeledContent(title) {
            TextField("0", text: text)
                .multilineTextAlignment(.trailing)
                #if os(iOS)
                .keyboardType(.decimalPad)
                #endif
                .frame(maxWidth: 140)
        }
    }

    private func fill() {
        guard let p = PriceBook.price(provider: provider, model: model) else { return }
        input = UsageView.number(p.input)
        output = UsageView.number(p.output)
        cacheRead = p.cacheRead.map(UsageView.number) ?? ""
        currency = p.currency
    }

    private func save() {
        guard let i = Double(input), let o = Double(output) else { return }
        // 没改动价格表里的价格就不另存（价格表的价格还会跟着更新，也保留分档价格）
        if let auto = automatic?.price, UsageView.number(auto.input) == input, UsageView.number(auto.output) == output,
           (auto.cacheRead.map(UsageView.number) ?? "") == cacheRead, auto.currency == currency {
            PriceBook.setCustom(nil, provider: provider, model: model)
        } else {
            PriceBook.setCustom(ModelPrice(input: i, output: o, cacheRead: Double(cacheRead), currency: currency),
                                provider: provider, model: model)
        }
        // 让列表重新算费用
        log.objectWillChange.send()
        dismiss()
    }
}

/// 设置有左侧分类栏，用大一点的弹窗放得下两栏（iOS 18 起；iOS 17 用默认大小，窄时分栏自动收成一列）
private struct LargeSheetSizing: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 18.0, macOS 15.0, *) {
            content.presentationSizing(.page)
        } else {
            content
        }
    }
}

private extension ToolbarItemPlacement {
    /// 自己画的返回按钮放在左上角（Mac 上没有 topBarLeading）
    static var leadingBackButton: ToolbarItemPlacement {
        #if os(iOS)
        .topBarLeading
        #else
        .navigation
        #endif
    }
}
