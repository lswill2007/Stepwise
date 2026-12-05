import SwiftUI
import PDFKit

/// 选好、读好、等着在导入页面上确认的一份 PDF
struct PDFImportDraft: Identifiable {
    let id = UUID()
    var file: PDFNoteFile
    /// 默认放到哪个文件夹（nil 为最外层）
    var folderID: UUID?
}

/// 页码范围的写法：“1-5, 8, 10-12”
enum PageRange {
    /// 读成从 0 数起的页号。看不懂、超出页数时返回 nil；空的返回空集
    static func parse(_ text: String, count: Int) -> Set<Int>? {
        var plain = text.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? text
        for dash in ["–", "—", "~", "〜", "到", "至"] { plain = plain.replacingOccurrences(of: dash, with: "-") }
        let parts = plain.split(whereSeparator: { ",;、， \n\t".contains($0) })
        var result = Set<Int>()
        for part in parts {
            let ends = part.split(separator: "-", omittingEmptySubsequences: false)
            guard ends.count <= 2, let first = ends.first.flatMap({ Int($0) }) else { return nil }
            var last = first
            if ends.count == 2 {
                guard let value = Int(ends[1]) else { return nil }
                last = value
            }
            let low = min(first, last), high = max(first, last)
            guard low >= 1, high <= count else { return nil }
            result.formUnion((low - 1)...(high - 1))
        }
        return result
    }

    /// 从 0 数起的页号写成最短的范围
    static func format(_ pages: Set<Int>) -> String {
        var pieces: [String] = []
        var run: (first: Int, last: Int)?
        func close() {
            if let run { pieces.append(run.first == run.last ? "\(run.first + 1)" : "\(run.first + 1)-\(run.last + 1)") }
        }
        for page in pages.sorted() {
            if let current = run, page == current.last + 1 {
                run = (current.first, page)
            } else {
                close()
                run = (page, page)
            }
        }
        close()
        return pieces.joined(separator: ", ")
    }
}

/// 导入页面上的缩略图：PDFKit 的文档不能几个线程同时用，都排在一条队列上画
final class PDFThumbnails: @unchecked Sendable {
    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
        func set() { lock.lock(); value = true; lock.unlock() }
    }

    private final class Entry {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }

    private let data: Data
    private let queue = DispatchQueue(label: "com.lswill2007.stepwise.pdfthumbs", qos: .userInitiated)
    private var document: PDFDocument?
    private let cache = NSCache<NSNumber, Entry>()

    init(data: Data) {
        self.data = data
        cache.countLimit = 400
    }

    func cached(_ index: Int) -> CGImage? { cache.object(forKey: NSNumber(value: index))?.image }

    /// 第 index 页的小图。格子滚出屏幕（任务取消）时还没轮到的就不画了
    func image(page index: Int) async -> CGImage? {
        if let image = cached(index) { return image }
        let cancelled = Flag()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<CGImage?, Never>) in
                queue.async {
                    guard !cancelled.isSet else { return continuation.resume(returning: nil) }
                    if self.document == nil { self.document = PDFDocument(data: self.data) }
                    let image = self.document.flatMap { PDFPageSource.render($0, page: index, pixelWidth: 320) }
                    if let image { self.cache.setObject(Entry(image), forKey: NSNumber(value: index)) }
                    continuation.resume(returning: image)
                }
            }
        } onCancel: {
            cancelled.set()
        }
    }
}

/// 导入 PDF 做笔记之前的页面：改名称、选放在哪里、选要哪几页（默认全部）
struct PDFImportView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    let file: PDFNoteFile
    private let thumbnails: PDFThumbnails
    @State private var title: String
    @State private var folderID: UUID?
    /// 选中的页（从 0 数起）
    @State private var selected: Set<Int>
    @State private var rangeText: String
    @State private var saving = false
    @State private var failure: String?

    init(draft: PDFImportDraft) {
        file = draft.file
        thumbnails = PDFThumbnails(data: draft.file.data)
        let name = (draft.file.name as NSString).deletingPathExtension
        let all = Set(0..<draft.file.pages.count)
        _title = State(initialValue: name.isEmpty ? draft.file.name : name)
        _folderID = State(initialValue: draft.folderID)
        _selected = State(initialValue: all)
        _rangeText = State(initialValue: PageRange.format(all))
    }

    private var count: Int { file.pages.count }
    private var rangeValid: Bool { PageRange.parse(rangeText, count: count) != nil }
    private var canImport: Bool { !saving && rangeValid && !selected.isEmpty }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    section(L("名称")) {
                        TextField(L("笔记名称"), text: $title)
                            .padding(.horizontal, 14)
                            .frame(minHeight: 46)
                    }
                    section(L("位置")) {
                        HStack {
                            Text("放到文件夹")
                            Spacer()
                            Picker("放到文件夹", selection: $folderID) {
                                Text("最外层").tag(UUID?.none)
                                ForEach(store.folderTree(), id: \.folder.id) { item in
                                    Text(String(repeating: "    ", count: item.depth) + item.folder.name).tag(Optional(item.folder.id))
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                        }
                        .padding(.leading, 14)
                        .padding(.trailing, 4)
                        .frame(minHeight: 46)
                    }
                    pages
                }
                .padding(20)
            }
            .background(Self.pageBackground)
            .navigationTitle(L("导入 PDF"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L("取消")) { dismiss() }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if saving {
                        ProgressView()
                    } else {
                        Button(L("导入")) { start() }.disabled(!canImport)
                    }
                }
            }
            .alert("出错了", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                Button("好") { failure = nil }
            } message: {
                Text(failure ?? "")
            }
        }
        // 点到外面、往下拖都不关：只有按“取消”才退出
        .interactiveDismissDisabled()
    }

    // MARK: 页面

    private var pages: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("页面").font(.footnote).foregroundStyle(.secondary)
                Spacer()
                Text("已选 \(selected.count) / \(count) 页")
                    .font(.footnote).foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .padding(.horizontal, 14)

            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Text("页码范围")
                    TextField(L("例如 1-5, 8"), text: $rangeText)
                        .multilineTextAlignment(.trailing)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .keyboardType(.numbersAndPunctuation)
                        .textInputAutocapitalization(.never)
                        #endif
                        .onChange(of: rangeText) {
                            if let pages = PageRange.parse(rangeText, count: count), pages != selected { selected = pages }
                        }
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 46)
                Divider().padding(.leading, 14)
                HStack(spacing: 0) {
                    Button(L("全选")) { select(Set(0..<count)) }
                        .disabled(selected.count == count)
                        .frame(maxWidth: .infinity)
                    Divider()
                    Button(L("全不选")) { select([]) }
                        .disabled(selected.isEmpty)
                        .frame(maxWidth: .infinity)
                }
                .frame(height: 44)
            }
            .background(Self.cardBackground, in: RoundedRectangle(cornerRadius: 12))

            Group {
                if !rangeValid {
                    Text("页码范围要写成“1-5, 8”这样，最大到第 \(count) 页。")
                        .foregroundStyle(.red)
                } else if selected.isEmpty {
                    Text("至少选一页。").foregroundStyle(.red)
                } else {
                    Text("点下面的页面可以选上或去掉。没选的页不会导入。")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.footnote)
            .padding(.horizontal, 14)

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 104, maximum: 150), spacing: 14)], spacing: 16) {
                ForEach(Array(file.pages.enumerated()), id: \.element.id) { index, page in
                    PDFImportPageCell(index: index, page: page, on: selected.contains(index), thumbnails: thumbnails) {
                        var next = selected
                        if next.contains(index) { next.remove(index) } else { next.insert(index) }
                        select(next)
                    }
                }
            }
            .padding(.top, 8)
        }
    }

    /// 点格子、点全选改的：页码范围跟着改写
    private func select(_ pages: Set<Int>) {
        selected = pages
        rangeText = PageRange.format(pages)
    }

    private func section(_ header: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(header).font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 14)
            content()
                .background(Self.cardBackground, in: RoundedRectangle(cornerRadius: 12))
        }
    }

    #if os(iOS)
    private static let pageBackground = Color(uiColor: .systemGroupedBackground)
    private static let cardBackground = Color(uiColor: .secondarySystemGroupedBackground)
    #else
    private static let pageBackground = Color.gray.opacity(0.12)
    private static let cardBackground = Color.white
    #endif

    // MARK: 导入

    private func start() {
        guard canImport else { return }
        saving = true
        let file = file
        let keep = selected.sorted()
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let folder = store.folder(folderID)?.id
        Task {
            do {
                // 只要一部分页：在后台另存一份只有这几页的 PDF
                let chosen = keep.count == file.pages.count
                    ? file
                    : try await Task.detached(priority: .userInitiated) { try file.keeping(keep) }.value
                try store.importPDFNote(chosen, folderID: folder, title: name)
                if let folder { store.setCollapsed(folder, false) }
                dismiss()
            } catch {
                failure = error.localizedDescription
                saving = false
            }
        }
    }
}

/// 一页的缩略图：点一下选上或去掉
private struct PDFImportPageCell: View {
    let index: Int
    let page: NotePDF.Page
    let on: Bool
    let thumbnails: PDFThumbnails
    let toggle: () -> Void
    @State private var image: CGImage?

    var body: some View {
        Button(action: toggle) {
            VStack(spacing: 6) {
                ZStack {
                    Color.white
                    if let image {
                        Image(decorative: image, scale: 1).resizable()
                    }
                }
                .aspectRatio(CGFloat(page.width / max(page.height, 1)), contentMode: .fit)
                .opacity(on ? 1 : 0.35)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay {
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(on ? Color.accentColor : Color.gray.opacity(0.35), lineWidth: on ? 2 : 1)
                }
                .overlay(alignment: .topTrailing) {
                    Image(systemName: on ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 20))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(on ? Color.white : Color.gray, on ? Color.accentColor : Color.clear)
                        .background(Circle().fill(Color.white).padding(2))
                        .padding(5)
                }
                Text("\(index + 1)")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(on ? .primary : .secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("第 \(index + 1) 页"))
        .accessibilityAddTraits(on ? [.isSelected] : [])
        .task {
            if image == nil { image = await thumbnails.image(page: index) }
        }
    }
}
