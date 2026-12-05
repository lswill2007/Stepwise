import Foundation
import PDFKit
import CoreGraphics
#if os(iOS)
import UIKit
import PencilKit
#endif

// MARK: - 直接导入 PDF 当笔记

/// 读好的 PDF：原文件和每一页的大小（在后台读，见 PDFNoteFile.read）
struct PDFNoteFile: Sendable {
    var name: String
    var data: Data
    var pages: [NotePDF.Page]

    /// 一页摆正以后的宽、高（裁剪框，转了 90°、270° 的页宽高对调）
    static func size(of page: PDFPage) -> CGSize {
        let box = page.bounds(for: .cropBox)
        let turned = (page.rotation / 90) % 2 != 0
        return turned ? CGSize(width: box.height, height: box.width) : box.size
    }

    /// 读文件选择器给的 PDF。在后台调用：iCloud 里的文件可能要先下载，页数多时数每一页的大小也要一会儿
    static func read(_ url: URL) throws -> PDFNoteFile {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        return try read(data: data, name: url.lastPathComponent)
    }

    static func read(data: Data, name: String) throws -> PDFNoteFile {
        guard let doc = PDFDocument(data: data) else { throw LLMError(message: L("无法打开这个 PDF")) }
        guard !doc.isLocked else { throw LLMError(message: L("这个 PDF 加了密码，请先去掉密码再导入。")) }
        var pages: [NotePDF.Page] = []
        for i in 0..<doc.pageCount {
            guard let page = doc.page(at: i) else { continue }
            let size = size(of: page)
            guard size.width > 1, size.height > 1 else { continue }
            pages.append(NotePDF.Page(width: size.width, height: size.height))
        }
        // 有的页读不出来（坏文件）：页和页的 id 对不上，不导入
        guard !pages.isEmpty, pages.count == doc.pageCount else { throw LLMError(message: L("无法打开这个 PDF")) }
        return PDFNoteFile(name: name, data: data, pages: pages)
    }

    /// 只留下这几页（从 0 数起）另存一份。在后台调用
    func keeping(_ indices: [Int]) throws -> PDFNoteFile {
        guard let doc = PDFDocument(data: data) else { throw LLMError(message: L("无法打开这个 PDF")) }
        let keep = Set(indices)
        // 从后往前去掉：前面的页号不变
        for i in stride(from: doc.pageCount - 1, through: 0, by: -1) where !keep.contains(i) {
            doc.removePage(at: i)
        }
        guard doc.pageCount > 0, let trimmed = doc.dataRepresentation() else { throw LLMError(message: L("无法打开这个 PDF")) }
        return try Self.read(data: trimmed, name: name)
    }
}

extension AppStore {
    /// 把一份 PDF 原样导入成一篇笔记：每页上可以手写，没有 AI 的功能。返回新笔记的 id
    @discardableResult
    func importPDFNote(_ file: PDFNoteFile, folderID: UUID?, title: String = "") throws -> UUID {
        let stored = PDFStore.newName()
        try PDFStore.save(file.data, name: stored)
        // 没填名称就用文件名
        var title = title
        if title.isEmpty { title = (file.name as NSString).deletingPathExtension }
        let docID = createNote(title: title.isEmpty ? file.name : title, sourceName: file.name)
        mutateNote(docID) {
            $0.pdf = NotePDF(file: stored, pages: file.pages)
            $0.folderID = folderID
        }
        return docID
    }
}

// MARK: - 把页面画成图

/// 一篇 PDF 笔记的原文件：按需要把某一页画成图（笔记页上显示、资料库里的缩略图）。
/// PDFKit 的文档不能几个线程同时用，读文件和画页都排在自己的一条队列上
final class PDFPageSource: @unchecked Sendable {
    private let file: String
    private let queue = DispatchQueue(label: "com.lswill2007.stepwise.pdfpages", qos: .userInitiated)
    private var document: PDFDocument?
    private var loaded = false

    init(file: String) { self.file = file }

    /// 在队列上调用
    private func open() -> PDFDocument? {
        if !loaded {
            loaded = true
            document = PDFStore.load(file).flatMap { PDFDocument(data: $0) }
        }
        return document
    }

    /// 原文件还在不在、打不打得开
    func isReadable() async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.open() != nil) }
        }
    }

    /// 放大以后一小块一小块画页面用的文档（Core Graphics 的，可以几个线程同时画）
    func tileDocument() async -> CGPDFDocument? {
        await withCheckedContinuation { continuation in
            queue.async {
                let document = PDFStore.load(self.file).flatMap { CGDataProvider(data: $0 as CFData) }.flatMap { CGPDFDocument($0) }
                continuation.resume(returning: document)
            }
        }
    }

    /// 把第 index 页画成宽 pixelWidth 像素的图（白底）
    func image(page index: Int, pixelWidth: Int) async -> CGImage? {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: self.open().flatMap { Self.render($0, page: index, pixelWidth: pixelWidth) })
            }
        }
    }

    static func render(_ document: PDFDocument, page index: Int, pixelWidth: Int) -> CGImage? {
        guard let page = document.page(at: index) else { return nil }
        let size = PDFNoteFile.size(of: page)
        guard size.width > 1, size.height > 1, pixelWidth > 0 else { return nil }
        let width = pixelWidth
        let height = max(1, Int((CGFloat(width) * size.height / size.width).rounded()))
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.interpolationQuality = .high
        // 位图的原点在左下角，和 PDF 一样：只要缩放。页面的旋转、裁剪框的位置由 PDFKit 处理
        ctx.scaleBy(x: CGFloat(width) / size.width, y: CGFloat(height) / size.height)
        page.draw(with: .cropBox, to: ctx)
        return ctx.makeImage()
    }
}

/// 画好的页面图片：来回滚动、收起拉出左栏时不用重画
enum PDFPageImageCache {
    private final class Entry {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }

    private static let cache: NSCache<NSString, Entry> = {
        let cache = NSCache<NSString, Entry>()
        // 一页（2 倍屏、整页宽）十几 MB，留七八页
        cache.totalCostLimit = 120 << 20
        return cache
    }()

    static func key(file: String, page: Int, pixelWidth: Int) -> String { "\(file)-\(page)-\(pixelWidth)" }

    static func image(_ key: String) -> CGImage? { cache.object(forKey: key as NSString)?.image }

    static func store(_ image: CGImage, _ key: String) {
        cache.setObject(Entry(image), forKey: key as NSString, cost: image.bytesPerRow * image.height)
    }
}

// MARK: - 导出

#if os(iOS)
enum PDFNoteExport {
    /// 把 PDF 笔记排成 PDF：原文件的每一页原样画出来（文字还是文字，可以选中、搜索），上面盖上这一页的笔迹。
    /// 每页还是原来的大小。在后台调用
    static func render(_ notes: [NoteDoc], title: String) throws -> Data {
        // 刚写的几笔可能还排着队没写进文件
        DrawingStore.flush()
        let data = NSMutableData()
        let info: [String: Any] = [kCGPDFContextTitle as String: title, kCGPDFContextCreator as String: "Stepwise"]
        UIGraphicsBeginPDFContextToData(data, CGRect(x: 0, y: 0, width: 595.2, height: 841.8), info)
        var failure: Error?
        var drawn = 0
        for note in notes {
            guard let pdf = note.pdf else { continue }
            guard let source = PDFStore.load(pdf.file).flatMap({ PDFDocument(data: $0) }) else {
                failure = LLMError(message: String(localized: "找不到“\(note.title)”的 PDF 原文件，没能导出。"))
                break
            }
            for (index, info) in pdf.pages.enumerated() {
                guard let page = source.page(at: index) else { continue }
                let size = PDFNoteFile.size(of: page)
                guard size.width > 1, size.height > 1 else { continue }
                UIGraphicsBeginPDFPageWithInfo(CGRect(origin: .zero, size: size), nil)
                guard let ctx = UIGraphicsGetCurrentContext() else { continue }
                drawn += 1
                // UIKit 的页面原点在左上角，PDF 在左下角：翻过来再画
                ctx.saveGState()
                ctx.translateBy(x: 0, y: size.height)
                ctx.scaleBy(x: 1, y: -1)
                page.draw(with: .cropBox, to: ctx)
                ctx.restoreGState()
                drawInk(of: info, on: size)
            }
        }
        UIGraphicsEndPDFContext()
        if let failure { throw failure }
        guard drawn > 0, data.length > 0 else { throw LLMError(message: L("没能生成 PDF，请再试一次。")) }
        return data as Data
    }

    /// 这一页上的笔迹：按纸的坐标画成图，缩放到页面原来的大小盖上去（只画有笔迹的那一块）
    private static func drawInk(of page: NotePDF.Page, on size: CGSize) {
        guard let saved = DrawingStore.load(page.id), let drawing = try? PKDrawing(data: saved), !drawing.strokes.isEmpty else { return }
        let paper = CGRect(x: 0, y: 0, width: NotePDF.paperWidth, height: NotePDF.paperHeight(page))
        let area = drawing.bounds.insetBy(dx: -4, dy: -4).intersection(paper)
        guard area.width > 1, area.height > 1 else { return }
        var image: UIImage?
        // 固定浅色外观：深色模式下黑笔会被画成白的
        UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
            image = drawing.image(from: area, scale: 3)
        }
        let fit = size.width / paper.width
        image?.draw(in: CGRect(x: area.minX * fit, y: area.minY * fit, width: area.width * fit, height: area.height * fit))
    }

    /// 两份 PDF 接在一起（排版出来的笔记、题集在前，PDF 笔记在后）
    static func join(_ first: Data, _ second: Data, title: String) -> Data? {
        guard let a = PDFDocument(data: first), let b = PDFDocument(data: second) else { return nil }
        for i in 0..<b.pageCount {
            guard let page = b.page(at: i) else { continue }
            a.insert(page, at: a.pageCount)
        }
        a.documentAttributes = [PDFDocumentAttribute.titleAttribute: title, PDFDocumentAttribute.creatorAttribute: "Stepwise"]
        return a.dataRepresentation()
    }
}
#endif
