import Foundation
import os

/// 数据根目录：题库、笔记、文件夹、图片、手写笔迹都存在这里。
/// 默认是 App 沙盒里的 Documents；也可以在设置里选一个“文件”App 里的文件夹（iCloud 云盘或“我的 iPad”），
/// 这样更新或重新安装 App 之后，重新选同一个文件夹就能读到原来的数据。
enum DataLocation {
    /// 根目录下 Stepwise 自己的文件和文件夹（其他名字的文件一概不碰）
    static let libraryFile = "library.json"
    static let foldersFile = "folders.json"
    static let notesFile = "notes.json"
    /// AI 白板（笔迹在 drawings 里，按白板 id 存）
    static let boardsFile = "boards.json"
    static let imagesFolder = "images"
    static let drawingsFolder = "drawings"
    /// 直接导入当笔记的 PDF 原文件
    static let pdfsFolder = "pdfs"
    /// API Key、服务商和选的模型（只在用户选的文件夹里有，见 SettingsFile）
    static let settingsFile = "settings.json"
    static let jsonFiles = [foldersFile, notesFile, boardsFile, libraryFile]
    static let ownNames: Set<String> = [libraryFile, foldersFile, notesFile, boardsFile, settingsFile, imagesFolder, drawingsFolder, pdfsFolder]

    /// 选定的文件夹存成 bookmark 放在 UserDefaults；重装 App 后会清空，需要重新选
    static let bookmarkKey = "dataFolderBookmark"
    /// 数据放在选定文件夹下的哪个子文件夹（选的是“我的 iPad”这类上一级时，数据在里面的 Stepwise Files）；没有时数据就在选定的文件夹里
    static let subfolderKey = "dataFolderSubfolder"
    /// 第一次打开时问过“储存在哪里”了（选了或者暂时不选），不再自动弹出
    static let promptedKey = "dataFolderPrompted"

    /// 默认的储存文件夹：“我的 iPad › Stepwise Files”。选了上一级文件夹时在里面找这个名字的文件夹，没有就新建
    static let defaultFolderName = "Stepwise Files"

    static let defaultRoot = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]

    private struct State {
        var root: URL
        /// 储存文件夹（数据就在这里）；nil 表示用 App 内默认位置
        var custom: URL?
        /// 用户在文件选择器里选的那个文件夹（正在访问中）：custom 本身，或者 custom 的上一级
        var scope: URL?
        var bootstrapped = false
        /// 启动时没能打开之前选的文件夹（提示用户重新选择）
        var problem: String?
    }

    /// 保存题库的后台任务也会读根目录，所以加锁
    private static let state = OSAllocatedUnfairLock(initialState: State(root: defaultRoot))

    static var root: URL { state.withLock { $0.root } }
    static var customFolder: URL? { state.withLock { $0.custom } }
    static var isCustom: Bool { customFolder != nil }
    static var launchProblem: String? { state.withLock { $0.problem } }

    static func url(_ name: String) -> URL { root.appendingPathComponent(name) }
    static var imagesDirectory: URL { root.appendingPathComponent(imagesFolder, isDirectory: true) }
    static var drawingsDirectory: URL { root.appendingPathComponent(drawingsFolder, isDirectory: true) }
    static var pdfsDirectory: URL { root.appendingPathComponent(pdfsFolder, isDirectory: true) }

    // MARK: - 启动

    /// 启动时（读数据之前）调用一次：解析 bookmark，开始访问选定的文件夹
    static func bootstrap() {
        let done = state.withLock { s -> Bool in
            defer { s.bootstrapped = true }
            return s.bootstrapped
        }
        guard !done, let bookmark = UserDefaults.standard.data(forKey: bookmarkKey) else { return }
        do {
            var stale = false
            let scope = try URL(resolvingBookmarkData: bookmark, options: bookmarkResolveOptions,
                                relativeTo: nil, bookmarkDataIsStale: &stale)
            let accessing = scope.startAccessingSecurityScopedResource()
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: scope.path, isDirectory: &isDir), isDir.boolValue else {
                if accessing { scope.stopAccessingSecurityScopedResource() }
                throw LocationError(message: accessing ? L("文件夹不存在") : L("没有访问权限"))
            }
            // 文件夹被移动或改名后 bookmark 过期：用新位置重新存一份
            if stale, let fresh = try? scope.bookmarkData(options: bookmarkCreateOptions, includingResourceValuesForKeys: nil, relativeTo: nil) {
                UserDefaults.standard.set(fresh, forKey: bookmarkKey)
            }
            var folder = scope
            if let sub = UserDefaults.standard.string(forKey: subfolderKey), !sub.isEmpty {
                folder = scope.appendingPathComponent(sub, isDirectory: true)
                // Stepwise Files 被删掉或挪走了：照原样新建一个
                if !FileManager.default.fileExists(atPath: folder.path) {
                    do {
                        try createFolder(folder)
                    } catch {
                        if accessing { scope.stopAccessingSecurityScopedResource() }
                        throw error
                    }
                }
            }
            let root = folder
            state.withLock { $0.root = root; $0.custom = root; $0.scope = scope }
            startDownloading(root)
        } catch {
            // 打不开就先用 App 内的位置，bookmark 留着，下次启动再试（例如 iCloud 暂时不可用）
            state.withLock { $0.problem = String(localized: "找不到之前选的储存文件夹（\(error.localizedDescription)）。这次先用 App 内的位置，这里的数据和那个文件夹里的不是同一份。请到“设置 › 文件储存位置”重新选择那个文件夹。") }
        }
    }

    private static var bookmarkCreateOptions: URL.BookmarkCreationOptions {
        #if os(macOS)
        [.withSecurityScope]
        #else
        []
        #endif
    }

    private static var bookmarkResolveOptions: URL.BookmarkResolutionOptions {
        #if os(macOS)
        [.withSecurityScope]
        #else
        []
        #endif
    }

    // MARK: - 切换

    /// 选好的储存位置：scope 是在文件选择器里选的文件夹，数据存在 scope 下的 subfolder 里（subfolder 为 nil 时就存在 scope 里）
    struct Target {
        var scope: URL
        var subfolder: String?
        var folder: URL { subfolder.map { scope.appendingPathComponent($0, isDirectory: true) } ?? scope }
    }

    /// 选了一个文件夹后，数据放在哪里：
    /// 选的就是 Stepwise Files，或者里面已经有 Stepwise 数据（以前选的“Stepwise 数据”之类）→ 就用它；
    /// 否则（例如选的是“我的 iPad”）→ 用里面的 Stepwise Files，没有就新建一个。在后台调用
    static func resolve(_ picked: URL) throws -> Target {
        let accessing = picked.startAccessingSecurityScopedResource()
        defer { if accessing { picked.stopAccessingSecurityScopedResource() } }
        if picked.lastPathComponent.compare(defaultFolderName, options: .caseInsensitive) == .orderedSame {
            return Target(scope: picked)
        }
        if case .stepwise = inspect(picked) { return Target(scope: picked) }
        let target = Target(scope: picked, subfolder: defaultFolderName)
        if !FileManager.default.fileExists(atPath: target.folder.path) {
            try createFolder(target.folder)
        }
        return target
    }

    /// 新建文件夹（“我的 iPad”、iCloud 云盘里的要协调写入）
    private static func createFolder(_ url: URL) throws {
        var result: Result<Void, Error> = .success(())
        var coordError: NSError?
        NSFileCoordinator().coordinate(writingItemAt: url, options: [], error: &coordError) { actual in
            result = Result { try FileManager.default.createDirectory(at: actual, withIntermediateDirectories: true) }
        }
        if let coordError { throw LocationError(message: String(localized: "没能新建“\(url.lastPathComponent)”文件夹：\(coordError.localizedDescription)")) }
        do { try result.get() } catch {
            throw LocationError(message: String(localized: "没能新建“\(url.lastPathComponent)”文件夹：\(error.localizedDescription)"))
        }
    }

    /// 改用选定的文件夹（调用方已经处理好数据：复制过去，或者文件夹里本来就有）
    static func adopt(_ target: Target) throws {
        let scope = target.scope
        // 从文件选择器拿到的地址要先开始访问才能存 bookmark；之后一直访问到切走为止
        let accessing = scope.startAccessingSecurityScopedResource()
        do {
            let bookmark = try scope.bookmarkData(options: bookmarkCreateOptions, includingResourceValuesForKeys: nil, relativeTo: nil)
            UserDefaults.standard.set(bookmark, forKey: bookmarkKey)
            if let sub = target.subfolder {
                UserDefaults.standard.set(sub, forKey: subfolderKey)
            } else {
                UserDefaults.standard.removeObject(forKey: subfolderKey)
            }
            UserDefaults.standard.set(true, forKey: promptedKey)
        } catch {
            if accessing { scope.stopAccessingSecurityScopedResource() }
            throw LocationError(message: String(localized: "无法记住这个文件夹：\(error.localizedDescription)"))
        }
        let old = state.withLock { s -> URL? in
            let old = s.scope
            s.root = target.folder; s.custom = target.folder; s.scope = scope; s.problem = nil
            return old
        }
        if let old, accessing || old.standardizedFileURL != scope.standardizedFileURL { old.stopAccessingSecurityScopedResource() }
    }

    /// 改回 App 内默认位置
    static func resetToDefault() {
        UserDefaults.standard.removeObject(forKey: bookmarkKey)
        UserDefaults.standard.removeObject(forKey: subfolderKey)
        let old = state.withLock { s -> URL? in
            let old = s.scope
            s.root = defaultRoot; s.custom = nil; s.scope = nil; s.problem = nil
            return old
        }
        old?.stopAccessingSecurityScopedResource()
    }

    /// 还没选过储存文件夹，也没问过：第一次打开时请用户选“我的 iPad”，在那里找或新建 Stepwise Files
    static var shouldPromptForFolder: Bool {
        !isCustom && launchProblem == nil
            && UserDefaults.standard.data(forKey: bookmarkKey) == nil
            && !UserDefaults.standard.bool(forKey: promptedKey)
    }

    static func markPrompted() {
        UserDefaults.standard.set(true, forKey: promptedKey)
    }

    static func isSame(_ a: URL, _ b: URL) -> Bool {
        a.standardizedFileURL.resolvingSymlinksInPath().path == b.standardizedFileURL.resolvingSymlinksInPath().path
    }

    // MARK: - 显示

    /// 设置里显示的位置，例如“iCloud 云盘 › Stepwise 数据”
    static func describe(_ folder: URL?) -> String {
        guard let folder else { return L("App 内") }
        let path = folder.standardizedFileURL.path
        if let range = path.range(of: "/Mobile Documents/com~apple~CloudDocs") {
            let rest = path[range.upperBound...].split(separator: "/").joined(separator: " › ")
            return rest.isEmpty ? L("iCloud 云盘") : String(localized: "iCloud 云盘 › \(rest)")
        }
        if path.contains("/Mobile Documents/") {
            return String(localized: "iCloud 云盘 › \(folder.lastPathComponent)")
        }
        // “我的 iPad”下的文件夹在 File Provider Storage 里
        if let range = path.range(of: "/File Provider Storage") {
            let rest = path[range.upperBound...].split(separator: "/").joined(separator: " › ")
            return rest.isEmpty ? L("我的 iPad") : String(localized: "我的 iPad › \(rest)")
        }
        return FileManager.default.displayName(atPath: path)
    }

    // MARK: - 检查文件夹里有什么

    enum Contents {
        /// 空文件夹（或只有上次没复制完的 Stepwise 图片和笔迹）：可以把当前数据复制过去
        case empty
        /// 已经有 Stepwise 数据
        case stepwise(DataSummary)
        /// 有其他文件：为了不弄乱用户的文件，不在这里存
        case otherFiles([String])
    }

    struct DataSummary {
        var sets = 0
        var questions = 0
        var notes = 0
        var folders = 0
        /// 白板块数：只有白板的文件夹也不是空的，不能当成空文件夹覆盖掉
        var boards = 0
        /// 包括笔记的练习题集
        var allSets = 0
        /// 有 settings.json（API Key 和模型设置）
        var hasSettings = false
        /// 有文件在 iCloud 里还没下载、或者读不出来
        var unreadable = false

        /// 只有空的题库文件（例如换位置之前存下的空列表），当成空文件夹
        var isEmpty: Bool { allSets == 0 && notes == 0 && folders == 0 && boards == 0 && !hasSettings && !unreadable }

        var text: String {
            if unreadable && sets == 0 && notes == 0 { return L("Stepwise 数据（暂时读不出内容，可能还没从 iCloud 下载完）") }
            return String(localized: "\(sets) 个题集（\(questions) 道题）、\(notes) 篇笔记") + (hasSettings ? L("，以及 API Key、学习时间和各项设置") : "")
        }
    }

    /// 在后台调用：iCloud 文件可能要先下载
    static func inspect(_ folder: URL) -> Contents {
        let accessing = folder.startAccessingSecurityScopedResource()
        defer { if accessing { folder.stopAccessingSecurityScopedResource() } }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        // 没下载的 iCloud 文件显示成“.library.json.icloud”
        func realName(_ name: String) -> String {
            guard name.hasPrefix("."), name.hasSuffix(".icloud") else { return name }
            return String(name.dropFirst().dropLast(".icloud".count))
        }
        let visible = names.map(realName).filter { !$0.hasPrefix(".") }
        if visible.contains(where: { jsonFiles.contains($0) || $0 == settingsFile }) {
            let s = summary(of: folder)
            if !s.isEmpty { return .stepwise(s) }
        }
        // 题库读不出来时留下的备份（library-backup-…json）也算 Stepwise 自己的文件
        let others = visible.filter { !ownNames.contains($0) && !$0.hasPrefix("library-backup-") }
        return others.isEmpty ? .empty : .otherFiles(others)
    }

    /// 读出文件夹里有多少题集和笔记（给用户确认用）
    static func summary(of folder: URL) -> DataSummary {
        var s = DataSummary()
        startDownloading(folder)
        let library = folder.appendingPathComponent(libraryFile)
        if exists(library) {
            if let data = try? read(library), let sets = try? JSONDecoder().decode([QuestionSet].self, from: data) {
                let own = sets.filter { $0.noteID == nil }
                s.sets = own.count
                s.questions = own.reduce(0) { $0 + $1.questions.count }
                s.allSets = sets.count
            } else {
                s.unreadable = true
            }
        }
        s.hasSettings = exists(folder.appendingPathComponent(settingsFile))
        let folders = folder.appendingPathComponent(foldersFile)
        if exists(folders) {
            if let data = try? read(folders), let list = try? JSONDecoder().decode([Folder].self, from: data) {
                s.folders = list.count
            } else {
                s.unreadable = true
            }
        }
        let boards = folder.appendingPathComponent(boardsFile)
        if exists(boards) {
            if let data = try? read(boards), let list = try? JSONDecoder().decode([Whiteboard].self, from: data) {
                s.boards = list.count
            } else {
                s.unreadable = true
            }
        }
        let notes = folder.appendingPathComponent(notesFile)
        if exists(notes) {
            if let data = try? read(notes), let docs = try? JSONDecoder().decode([NoteDoc].self, from: data) {
                s.notes = docs.count
            } else {
                s.unreadable = true
            }
        }
        return s
    }

    /// 把 Stepwise 的数据从一个根目录复制到另一个（只复制，不删除原来的）。
    /// 先复制图片和笔迹，最后写题库：中途失败时目标文件夹里没有题库文件，不会被当成一份完整的数据。
    static func copyData(from source: URL, to target: URL) throws {
        let sourceAccess = source.startAccessingSecurityScopedResource()
        let targetAccess = target.startAccessingSecurityScopedResource()
        defer {
            if sourceAccess { source.stopAccessingSecurityScopedResource() }
            if targetAccess { target.stopAccessingSecurityScopedResource() }
        }
        let fm = FileManager.default
        for folder in [imagesFolder, drawingsFolder, pdfsFolder] {
            let from = source.appendingPathComponent(folder, isDirectory: true)
            let to = target.appendingPathComponent(folder, isDirectory: true)
            let files = (try? fm.contentsOfDirectory(atPath: from.path)) ?? []
            for name in files where !name.hasPrefix(".") {
                try write(try read(from.appendingPathComponent(name)), to: to.appendingPathComponent(name))
            }
        }
        for name in jsonFiles {
            let from = source.appendingPathComponent(name)
            guard exists(from) else { continue }
            let data = try read(from)
            let to = target.appendingPathComponent(name)
            try write(data, to: to)
            // 读回来核对一遍，确认写完整了
            guard (try? read(to)) == data else {
                throw LocationError(message: String(localized: "复制 \(name) 后核对不一致，请再试一次。"))
            }
        }
    }

    // MARK: - 读写

    /// 让 iCloud 先把文件夹里的文件下载到本机（不等待）
    static func startDownloading(_ folder: URL) {
        let fm = FileManager.default
        guard fm.isUbiquitousItem(at: folder) else { return }
        guard let items = fm.enumerator(at: folder, includingPropertiesForKeys: nil) else { return }
        for case let item as URL in items {
            try? fm.startDownloadingUbiquitousItem(at: item)
        }
    }

    /// App 内默认位置不需要协调；用户选的文件夹（可能在 iCloud 里、可能有别的 App 在读写）都用 NSFileCoordinator。
    private static func needsCoordination(_ url: URL) -> Bool {
        !url.standardizedFileURL.path.hasPrefix(defaultRoot.standardizedFileURL.path)
    }

    static func exists(_ url: URL) -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) { return true }
        // 还没下载的 iCloud 文件
        let placeholder = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).icloud")
        return fm.fileExists(atPath: placeholder.path)
    }

    /// 读文件；iCloud 里还没下载的文件会先下载（协调读取会等下载完成）
    static func read(_ url: URL) throws -> Data {
        guard needsCoordination(url) else { return try Data(contentsOf: url) }
        if FileManager.default.isUbiquitousItem(at: url) {
            try? FileManager.default.startDownloadingUbiquitousItem(at: url)
        }
        var result: Result<Data, Error> = .failure(LocationError(message: String(localized: "无法读取 \(url.lastPathComponent)")))
        var coordError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordError) { actual in
            result = Result { try Data(contentsOf: actual) }
        }
        if let coordError { throw coordError }
        return try result.get()
    }

    /// 原子写入（先写临时文件再替换），所在文件夹不存在时先建好
    static func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard needsCoordination(url) else { return try data.write(to: url, options: .atomic) }
        var result: Result<Void, Error> = .success(())
        var coordError: NSError?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &coordError) { actual in
            result = Result { try data.write(to: actual, options: .atomic) }
        }
        if let coordError { throw coordError }
        try result.get()
    }

    static func remove(_ url: URL) {
        guard needsCoordination(url) else { try? FileManager.default.removeItem(at: url); return }
        guard exists(url) else { return }
        var coordError: NSError?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forDeleting, error: &coordError) { actual in
            try? FileManager.default.removeItem(at: actual)
        }
    }
}

struct LocationError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// 存在储存文件夹里的设置（settings.json）：服务商（含选的模型、常用模型）、API Key、各用途的模型，以及学习时间和其他设置。
/// 重装 App 后钥匙串和设置可能都没了，选回同一个文件夹就能恢复。注意 API Key 在这个文件里没有加密。
struct SettingsFile: Codable {
    var version = 1
    var providers: [ProviderConfig]
    /// 服务商 id → API Key
    var apiKeys: [String: String]
    var activeProviderID: String
    var gradingProviderID: String?
    var gradingModel: String
    var questionProviderID: String?
    var questionModel: String
    var noteProviderID: String?
    var noteModel: String
    var quickGrading: Bool?
    /// 其他设置和学习时间：App 自己写进 UserDefaults 的值（二进制 plist），见 AppStore.preferenceSnapshot
    var preferences: Data?
}

extension Notification.Name {
    /// 从储存文件夹恢复了学习时间和设置：学习时间统计要和内存里的合并
    static let stepwisePreferencesRestored = Notification.Name("stepwisePreferencesRestored")
}
