import Foundation
import CoreGraphics

/// Apple 端侧模型（FoundationModels）：在本机运行，不用 Key、不联网、不花钱。
///
/// 这个文件分三层，为的是在哪种环境下都编得过：
/// 1. OnDevice / OnDeviceStatus：App 其他地方只用这一层，任何系统、任何 SDK 都能编译
/// 2. `#if canImport(FoundationModels)` + `@available(iOS 26.0, macOS 26.0, *)`：只用 iOS 26.0 就有的接口
/// 3. `#if canImport(FoundationModels, _version: 2)`：iOS 27 的 SDK 才有的（看图、真实的上下文长度和 token 数、新的错误类型）。
///    Swift Playgrounds 带的是 iOS 26 的 SDK，没有这些名字，只写 #available 编不过，所以要再包一层

/// 端侧模型现在能不能用
enum OnDeviceStatus: String, Equatable {
    case available
    /// 系统低于 iPadOS 26，或者编译用的 SDK 里没有 FoundationModels
    case osTooOld
    case deviceNotEligible
    case appleIntelligenceOff
    /// 模型还没下载好
    case modelNotReady
    case unknown

    /// 给人看的一句话
    var message: String {
        switch self {
        case .available: return L("可以使用：在本机运行，不联网。")
        case .osTooOld: return L("需要 iPadOS 26 或更高版本，才能使用 Apple 端侧模型。")
        case .deviceNotEligible: return L("这台设备不支持 Apple Intelligence，用不了端侧模型。")
        case .appleIntelligenceOff: return L("还没有打开 Apple Intelligence。请到系统“设置 → Apple Intelligence 与 Siri”里打开。")
        case .modelNotReady: return L("端侧模型还没准备好（系统正在下载）。请保持联网和充电，过一会儿再试。")
        case .unknown: return L("端侧模型暂时用不了，请稍后再试。")
        }
    }
}

/// 要端侧模型按固定结构回答（云端模型不理会这个选项）：模型按结构生成，再由代码拼成 App 原来的标签格式
enum StructuredReply: Equatable {
    /// 做题页的检查。rows：手写图片左边印的行号范围，只有这个范围里的行才能标错；nil 表示没有行号（打字作答），不标
    case check(rows: ClosedRange<Int>?)
    /// 白板上的检查。lineCount：框住的部分一共几行，0 表示没有行号
    case board(lineCount: Int)
}

/// 整理好、可以直接交给端侧模型的一次请求
struct OnDeviceRequest {
    /// 语言要求 + 系统提示词
    var instructions: String
    var prompt: String
    /// 只带一张图（JPEG）；模型看不了图时是 nil
    var image: Data?
    /// 输入大约多少 token（系统能数时是数出来的，否则是估的）
    var inputTokens: Int
}

/// 一次请求实际用了多少 token（只有 iOS 27 报）；没报就是 nil，由调用的地方估
final class OnDeviceUsage: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: (input: Int, output: Int)?

    var reported: (input: Int, output: Int)? { lock.withLock { counts } }

    func add(input: Int, output: Int) {
        lock.withLock { counts = ((counts?.input ?? 0) + input, (counts?.output ?? 0) + output) }
    }
}

/// App 其他地方用的入口
enum OnDevice {
    // MARK: 能不能用

    /// 测试开关（和 App 里其他测试开关一样写在 UserDefaults 里）：
    /// onDeviceTestStatus = available | osTooOld | deviceNotEligible | aiOff | modelNotReady，假装是这个状态；
    /// onDeviceTestVision = true / false，假装能 / 不能看图。只影响界面和走哪条路，真去生成时用不了还是会报错
    static let testStatusKey = "onDeviceTestStatus"
    static let testVisionKey = "onDeviceTestVision"

    static var status: OnDeviceStatus {
        switch UserDefaults.standard.string(forKey: testStatusKey) {
        case "available": return .available
        case "osTooOld": return .osTooOld
        case "deviceNotEligible": return .deviceNotEligible
        case "aiOff": return .appleIntelligenceOff
        case "modelNotReady": return .modelNotReady
        default: break
        }
        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, *) { return OnDeviceLLM.status }
        #endif
        return .osTooOld
    }

    /// 能不能看图：要模型能用、iOS 27 以上、系统报了看图的能力（不能用的设备上系统也可能报“能看图”，所以三个都要）
    static var canSeeImages: Bool {
        guard status == .available else { return false }
        // 用 bool(forKey:)：启动参数 -onDeviceTestVision NO 传进来的是字符串，as? Bool 读不到
        if UserDefaults.standard.object(forKey: testVisionKey) != nil { return UserDefaults.standard.bool(forKey: testVisionKey) }
        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, *) { return OnDeviceLLM.canSeeImages }
        #endif
        return false
    }

    /// 模型支不支持现在选的回答语言（粤语按繁体中文书面语问）
    static var supportsAnswerLanguage: Bool {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, *) {
            return OnDeviceLLM.supports(Locale(identifier: AILanguage.onDeviceAnswer.locale))
        }
        #endif
        return false
    }

    // MARK: 上下文长度

    /// 一次请求输入、输出加起来最多多少 token。iOS 26 固定 4096；iOS 27 按设备是 4K 或 8K；查不到（模型不能用时是 0）按 4096
    static var contextSize: Int {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, *) {
            let size = OnDeviceLLM.contextSize
            if size > 0 { return size }
        }
        #endif
        return 4096
    }

    /// 输入最多能用多少 token：总长度减去留给回答的，再减去结构说明、图片要占的
    static func inputBudget(structured: Bool, image: Bool) -> Int {
        let size = contextSize
        // 图片占多少 token 苹果没有公布，先留 500
        return max(400, size - min(1200, size / 3) - (structured ? 200 : 0) - (image ? 500 : 0))
    }

    /// 估一段文字多少 token：中日韩文字大约一个字一个 token，拉丁字母、数字、符号大约 3.5 个字符一个
    static func estimateTokens(_ text: String) -> Int {
        var wide = 0, narrow = 0
        for scalar in text.unicodeScalars {
            if scalar.value < 0x2E80 { narrow += 1 } else { wide += 1 }
        }
        return wide + Int((Double(narrow) / 3.5).rounded(.up))
    }

    /// 系统数出来的 token 数（iOS 26.4 以上、模型能用时）；数不了返回 nil
    static func countTokens(_ text: String) async -> Int? {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, *) { return await OnDeviceLLM.tokenCount(text) }
        #endif
        return nil
    }

    // MARK: 把对话整理成一次请求

    /// 把系统提示词和对话压成“说明 + 一段话 + 最多一张图”，并保证放得进上下文：
    /// 先估算，系统能数 token 时再数一遍，超了就按比例再压一次
    static func request(system: String, messages: [LLMMessage], structured: StructuredReply?, seesImages: Bool) async throws -> OnDeviceRequest {
        let hasImage = seesImages && messages.contains { $0.parts.contains { if case .image = $0 { return true } else { return false } } }
        let budget = inputBudget(structured: structured != nil, image: hasImage)
        var request = try compose(system: system, messages: messages, seesImages: seesImages, budget: budget)
        guard let real = await measured(request) else { return request }
        if real > budget {
            let tighter = max(200, Int(Double(budget) * Double(request.inputTokens) / Double(real) * 0.95))
            request = try compose(system: system, messages: messages, seesImages: seesImages, budget: tighter)
            let again = await measured(request) ?? request.inputTokens
            guard again <= budget else { throw tooLong }
            request.inputTokens = again
        } else {
            request.inputTokens = real
        }
        return request
    }

    private static func measured(_ request: OnDeviceRequest) async -> Int? {
        guard let a = await countTokens(request.instructions), let b = await countTokens(request.prompt) else { return nil }
        return a + b
    }

    static var tooLong: LLMError { LLMError(message: L("内容太长，端侧模型一次读不完。可以缩短内容，或者换成云端模型。")) }

    /// 按估算的 token 数整理：之前的对话写成带称呼的文字，只留最后一张图；
    /// 放不下时先从最早的对话丢起，再把长的文字从中间截掉，还放不下就报“内容太长”
    static func compose(system: String, messages: [LLMMessage], seesImages: Bool, budget: Int) throws -> OnDeviceRequest {
        func text(_ m: LLMMessage) -> String {
            m.parts.compactMap { if case .text(let t) = $0 { return t } else { return nil } }.joined(separator: "\n\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func lastImage(_ list: [LLMMessage]) -> Data? {
            for m in list.reversed() {
                for part in m.parts.reversed() { if case .image(let d) = part { return d } }
            }
            return nil
        }
        // 图只带一张：这一轮里最后的那张，这一轮没有才用之前对话里最后的
        let image = seesImages ? (lastImage(Array(messages.suffix(1))) ?? lastImage(messages)) : nil
        var system = system.trimmingCharacters(in: .whitespacesAndNewlines)
        var last = messages.last.map(text) ?? ""
        var history = messages.dropLast().map { (role: $0.role, text: text($0)) }.filter { !$0.text.isEmpty }

        // 题目原文是繁体字时用繁体回答，和云端的做法一样。做题页的题目就在系统提示词里；白板上的题目在这一轮的话里，
        // 白板在系统提示词里加了那句繁体要求，看到它也算（只看题目字面的话，白板的繁体题会先被要求“用简体回答”，和那句打架）。
        // 不看学生自己写的字：学生用繁体打字，不该把简体题的回答也换成繁体，云端也只看题目
        let language = AILanguage.onDeviceLine(traditional: Tutor.isTraditional(system) || system.contains(Tutor.traditionalRuleLine))
        func instructions() -> String { system.isEmpty ? language : language + "\n\n" + system }
        func prompt() -> String {
            guard !history.isEmpty else { return last }
            let lines = history.map { ($0.role == .user ? Tutor.pick("学生：", "Student: ") : Tutor.pick("老师：", "Tutor: ")) + $0.text }
            return Tutor.pick("【之前的对话】", "[Earlier conversation]") + "\n" + lines.joined(separator: "\n")
                + "\n\n" + Tutor.pick("【现在】", "[Now]") + "\n" + last
        }
        func total() -> Int { estimateTokens(instructions()) + estimateTokens(prompt()) }

        while total() > budget, !history.isEmpty { history.removeFirst() }
        if total() > budget {
            // 还超：系统提示词和这一轮的话里，长的那个先截，各自至少留一小段
            var systemTokens = estimateTokens(system), lastTokens = estimateTokens(last)
            var cut = total() - budget + 8
            func take(_ tokens: inout Int, floor: Int) {
                let n = max(0, min(cut, tokens - min(tokens, floor)))
                tokens -= n
                cut -= n
            }
            if systemTokens >= lastTokens {
                take(&systemTokens, floor: 250); take(&lastTokens, floor: 150)
            } else {
                take(&lastTokens, floor: 150); take(&systemTokens, floor: 250)
            }
            guard cut <= 0 else { throw tooLong }
            system = clipMiddle(system, toTokens: systemTokens)
            last = clipMiddle(last, toTokens: lastTokens)
        }
        let tokens = total()
        guard tokens <= budget else { throw tooLong }
        return OnDeviceRequest(instructions: instructions(), prompt: prompt(), image: image, inputTokens: tokens)
    }

    /// 从中间截掉，留开头和结尾（题目的条件多在开头，问的是什么多在结尾）
    static func clipMiddle(_ s: String, toTokens limit: Int) -> String {
        guard estimateTokens(s) > limit else { return s }
        let mark = "\n……\n"
        var keep = Int(Double(s.count) * Double(max(1, limit - 2)) / Double(max(1, estimateTokens(s))))
        while keep > 20 {
            let head = keep * 3 / 5
            let clipped = String(s.prefix(head)) + mark + String(s.suffix(keep - head))
            if estimateTokens(clipped) <= limit { return clipped }
            keep = keep * 9 / 10
        }
        return String(s.prefix(max(0, keep)))
    }

    // MARK: 生成

    /// 提前把模型载入内存（写字时调用，之后点“检查”更快）。不联网
    /// 是在写字时从主线程调用的，而问系统能不能用、建会话、预热加起来要几十毫秒，所以放到后台做，不卡笔迹
    static func prewarm() {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, *) {
            Task.detached(priority: .utility) {
                if status == .available { OnDeviceLLM.prewarm() }
            }
        }
        #endif
    }

    /// 生成回答，一段一段地给出新增的文字。每次请求用一个新的会话；停止接收就停止生成。
    /// - system：完整的说明（语言要求 + 系统提示词，见 request(...)）
    /// - image：JPEG，最多一张，长边缩到 1024；模型看不了图时不要传
    /// - structured：按固定结构生成后拼成 App 的标签格式（<verdict>…），整段一次给出
    /// - usage：iOS 27 上把实际用的 token 数记在这里
    /// 出错时抛 LLMError，message 是给人看的一句话
    static func stream(system: String, prompt: String, image: Data? = nil, structured: StructuredReply? = nil,
                       usage: OnDeviceUsage? = nil) -> AsyncThrowingStream<String, Error> {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, *) {
            return OnDeviceLLM.stream(system: system, prompt: prompt, image: image, structured: structured, usage: usage)
        }
        #endif
        return AsyncThrowingStream { $0.finish(throwing: LLMError(message: OnDeviceStatus.osTooOld.message)) }
    }

    // MARK: 结构化结果 → App 的标签格式

    /// 做题页检查的结果拼成云端模型输出的那种格式，parseVerdict / extractMarks 原样能读：
    /// <verdict>X</verdict>、反馈、“下一步：”，判错时再加 <mark line="N">短评</mark>（只留行号在 rows 里的，最多 3 个）
    /// mistakes 的 row 是模型写的行号原样（"3"、分栏写的行是 "3b"），这里再认
    static func checkText(verdict: String, reason: String, nextStep: String, mistakes: [(row: String, note: String)],
                          rows: ClosedRange<Int>?) -> String {
        let v = verdict.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let verdict = ["correct", "wrong", "unfinished"].contains(v) ? v : "unfinished"
        var text = "<verdict>\(verdict)</verdict>\n" + withoutTags(reason).trimmingCharacters(in: .whitespacesAndNewlines)
        var next = withoutTags(nextStep).trimmingCharacters(in: .whitespacesAndNewlines)
        // 模型自己又写了一遍“下一步：”就去掉。写法很多（**下一步**：、下一步:、Next Step:、**다음 단계**: …），按样子去，不列举
        // 只有标签本身加粗时才去掉冒号后面的 **，不然会把后面加粗内容开头的 ** 也去掉（“Next step: **两边减 3**”）
        let label = #"^\s*(?:\*\*\s*(?:下一步|next\s*step|다음\s*단계)\s*(?:\*\*\s*[:：]|[:：]\s*\*\*)|(?:下一步|next\s*step|다음\s*단계)\s*[:：])"#
        if let r = next.range(of: label, options: [.regularExpression, .caseInsensitive]) {
            next = String(next[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if verdict != "correct", !next.isEmpty { text += "\n\n" + Tutor.nextStepLabel + " " + next }
        if verdict == "wrong", let rows {
            let marks = mistakes.compactMap { m in rowLabel(m.row).map { (line: $0.line, part: $0.part, note: m.note) } }
            for m in marks.filter({ rows.contains($0.line) }).prefix(3) {
                let note = shortNote(withoutTags(m.note))
                // 带上块的字母（3b），extractMarks 才知道只划这一行右边那块，不会把左边写对的也划上
                if !note.isEmpty { text += "\n<mark line=\"\(m.line)\(m.part ?? "")\">\(note)</mark>" }
            }
        }
        return text
    }

    /// 模型写的行号：“3”“3b”“第 3 行”都认，返回 (行号, 块的字母)。字母后面紧跟着字母的不算（“3 and” 不会读成 3a）
    static func rowLabel(_ s: String) -> (line: Int, part: String?)? {
        guard let r = s.range(of: #"[0-9]+[a-z]?(?![a-z])"#, options: [.regularExpression, .caseInsensitive]) else { return nil }
        let token = s[r].lowercased()
        let digits = token.prefix { $0.isASCII && $0.isNumber }
        guard let line = Int(digits), line > 0 else { return nil }
        let letter = String(token.dropFirst(digits.count))
        return (line, letter.isEmpty ? nil : letter)
    }

    /// 白板检查的结果拼成 parseBoardReply 能读的格式
    static func boardText(verdict: String, reply: String, comments: [(line: Int, note: String)], lineCount: Int) -> String {
        let v = verdict.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var text = "<verdict>\(["correct", "wrong", "unsure"].contains(v) ? v : "unsure")</verdict>"
        text += "<reply>" + escaped(reply.trimmingCharacters(in: .whitespacesAndNewlines)) + "</reply>"
        for c in comments.filter({ $0.line >= 1 && $0.line <= lineCount }).prefix(4) {
            let note = shortNote(c.note)
            if !note.isEmpty { text += "\n<comment line=\"\(c.line)\">\(escaped(note))</comment>" }
        }
        return text
    }

    /// 模型在自己写的话里又写了 <verdict>、<mark> 这些标签：去掉，不然会被当成判定、标记读出来
    private static func withoutTags(_ s: String) -> String {
        s.contains("<") ? s.replacingOccurrences(of: "</?(verdict|mark)\\b[^>]*>", with: "", options: .regularExpression) : s
    }

    /// 把 < > & 写成 &lt; &gt; &amp;。parseBoardReply 会还原；不这样写，回答里公式的小于号（$x<3$）会被它当成没写完的标签，
    /// 后面的字全被去掉
    static func escaped(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func shortNote(_ note: String) -> String {
        let one = note.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return one.count > 80 ? Tutor.clip(one, 80) : one
    }

    /// 结构化生成不行（被安全检查拦下、拒答、结果读不出来）时退回普通文字生成：加在问题后面的格式要求
    static func fallbackFormat(_ structured: StructuredReply) -> String {
        switch structured {
        case .check(let rows):
            let marks = rows == nil ? "" : Tutor.pick(
                "判 wrong 时可以在最后加 <mark line=\"行号\">几个字的短评</mark>，最多 3 个。",
                " If wrong, you may end with up to 3 <mark line=\"row number\">a few words</mark>.")
            return Tutor.pick("""
                【回答格式】（以这里为准：不要按上面 reason、mistakes、nextStep、verdict 的字段名写；这几个标签必须照写，不算 HTML 标签）
                第一行只写 <verdict>correct</verdict>、<verdict>wrong</verdict> 或 <verdict>unfinished</verdict>（全对且做完 / 有错 / 目前都对但没做完）；\
                然后用一两句话说明；没做完或有错时另起一行，以“\(Tutor.nextStepLabel)”开头写出下一步或改正后的算式。\(marks)
                """, """
                [Answer format] (this overrides the field names reason, mistakes, nextStep and verdict above; these tags are required and do not count as HTML tags)
                The first line is only <verdict>correct</verdict>, <verdict>wrong</verdict> or <verdict>unfinished</verdict> \
                (complete and right / has a mistake / right so far but not finished); then one or two sentences of feedback; if wrong or unfinished, \
                a new line starting with "\(Tutor.nextStepLabel)" giving the corrected or next step.\(marks)
                """)
        case .board(let lineCount):
            let comments = lineCount <= 0 ? "" : Tutor.pick(
                "要指某一行时，在 </reply> 后面加 <comment line=\"行号\">一句话</comment>，最多 4 个。",
                " To point at a line, add up to 4 <comment line=\"row number\">one sentence</comment> after </reply>.")
            return Tutor.pick("""
                【回答格式】（以这里为准：不要按上面 reply、comments、verdict 的字段名写；这几个标签必须照写，不算 HTML 标签）
                先写 <verdict>correct</verdict>、<verdict>wrong</verdict> 或 <verdict>unsure</verdict>，然后把反馈写在 <reply>…</reply> 里。\(comments)
                """, """
                [Answer format] (this overrides the field names reply, comments and verdict above; these tags are required and do not count as HTML tags)
                First <verdict>correct</verdict>, <verdict>wrong</verdict> or <verdict>unsure</verdict>, \
                then your feedback inside <reply>…</reply>.\(comments)
                """)
        }
    }

    /// 流式生成每次给的是到目前为止的全文：算出新增的部分。按 Unicode 标量比，不按 Character 比：
    /// 上一次正好停在“✔”、这一次补上变体符号成了“✔️”时，按 Character 比两段开头就不一样，会把“✔”再发一遍（或丢掉“\r\n”里的字）
    static func delta(from sent: String, to full: String) -> String {
        let old = Array(sent.unicodeScalars), new = Array(full.unicodeScalars)
        var i = 0
        while i < old.count, i < new.count, old[i] == new[i] { i += 1 }
        var rest = String.UnicodeScalarView()
        rest.append(contentsOf: new[i...])
        return String(rest)
    }

    /// 退回普通文字生成时，模型有时不写标签，照着提示词里的字段名写成“verdict：correct”“reason：……”：
    /// 把判定那一行换成 <verdict> 标签、去掉字段名，不然判定读不出来，全对的也会按“错了”记
    static func tagFieldStyle(_ text: String, structured: StructuredReply) -> String {
        guard !text.contains("<verdict") else { return text }
        // 字段名加粗（**verdict**：、**verdict：**）时连 ** 一起去；没加粗时冒号后面的 ** 是内容的，留着
        let names = #"(?:verdict|reason|reply|next\s*step|mistakes|comments)"#
        let field = #"^\s*(?:[-*•]\s+)?(?:\*\*\s*"# + names + #"\s*(?:\*\*\s*[:：]|[:：]\s*\*\*)|"# + names + #"\s*[:：])\s*"#
        var verdict: String?
        var kept: [String] = []
        for line in text.components(separatedBy: "\n") {
            guard let r = line.range(of: field, options: [.regularExpression, .caseInsensitive]) else { kept.append(line); continue }
            let name = line[r].lowercased().filter { $0.isLetter }
            let value = String(line[r.upperBound...]).trimmingCharacters(in: .whitespaces)
            switch name {
            case "verdict":
                verdict = value.lowercased().components(separatedBy: CharacterSet.letters.inverted).first { !$0.isEmpty }
            case "nextstep":
                if !value.isEmpty { kept.append(Tutor.nextStepLabel + " " + value) }
            case "mistakes", "comments":
                // 只写了“无 / none / []”的去掉；写了内容的留着（行号短评读不准，当普通文字显示）
                let placeholder = #"^[（(]?\s*(无|没有|暂无|空|留空|none|n/?a|empty|\[\s*\]|-)\s*[)）]?\s*[.。]?$"#
                if !value.isEmpty, value.range(of: placeholder, options: [.regularExpression, .caseInsensitive]) == nil {
                    kept.append(value)
                }
            default:
                kept.append(value)
            }
        }
        let allowed: [String]
        switch structured {
        case .check: allowed = ["correct", "wrong", "unfinished"]
        case .board: allowed = ["correct", "wrong", "unsure"]
        }
        guard let v = verdict, allowed.contains(v) else { return text }
        let body = kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return "<verdict>\(v)</verdict>\n" + body
    }

    /// 退回普通文字生成时，模型自己写的标记里行号不在范围内的去掉
    static func dropOutOfRange(_ text: String, structured: StructuredReply) -> String {
        let tag: String, valid: (Int) -> Bool
        switch structured {
        case .check(let rows): tag = "mark"; valid = { rows?.contains($0) ?? false }
        case .board(let lineCount): tag = "comment"; valid = { $0 >= 1 && $0 <= lineCount }
        }
        guard let regex = try? NSRegularExpression(pattern: "<\(tag)\\s+line\\s*=\\s*[\"'“”]?\\s*(\\d+)[^>]*>[\\s\\S]*?</\(tag)>") else { return text }
        var result = text
        let ns = text as NSString
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
            guard let line = Int(ns.substring(with: match.range(at: 1))), !valid(line), let range = Range(match.range, in: result) else { continue }
            result.removeSubrange(range)
        }
        return result
    }
}

extension AILanguage {
    /// 端侧模型用哪种语言回答：(地区代码, 语言的英文名)。模型不支持粤语，选了粤语时用繁体中文书面语
    /// traditional：内容本身是繁体字写的（设置是中文时跟着用繁体）
    static func onDeviceAnswer(traditional: Bool = false) -> (locale: String, name: String) {
        if isKorean { return ("ko_KR", "Korean") }
        if isCantonese { return ("zh_HK", "Traditional Chinese (standard written Chinese with Hong Kong terms)") }
        if isEnglish { return ("en_US", "English") }
        if traditional { return ("zh_TW", "Traditional Chinese") }
        return ("zh_CN", "Simplified Chinese")
    }
    static var onDeviceAnswer: (locale: String, name: String) { onDeviceAnswer() }

    /// 端侧模型的语言要求，放在说明的最前面。云端用的粤语、韩语要求（decorate）有好几百字，端侧模型的上下文放不下，
    /// 改用苹果建议的两句固定写法：“The person's locale is …”（美式英语时不用写）和 “You MUST respond in …”
    static var onDeviceLine: String { onDeviceLine(traditional: false) }
    static func onDeviceLine(traditional: Bool) -> String {
        let answer = onDeviceAnswer(traditional: traditional)
        return (answer.locale == "en_US" ? "" : "The person's locale is \(answer.locale). ") + "You MUST respond in \(answer.name)."
    }
}

#if canImport(FoundationModels)
import FoundationModels

// MARK: - 结构化生成用的类型
// @Generable 只在这一小块里用：Swift Playgrounds 里要是没有这个宏的插件，换成手写的 GenerationSchema 只用改这里和 structuredText。
// 属性按写的顺序生成：先写理由、再下结论，判得更准，所以 verdict 放最后。说明用英文写（要用模型支持的语言），尽量短（也占上下文）

@available(iOS 26.0, macOS 26.0, *)
@Generable
struct OnDeviceLineNote {
    @Guide(description: "Row number, as printed in grey at the left of that row")
    var line: Int
    @Guide(description: "A few words on what is wrong in that row")
    var note: String
}

/// 做题页标错用：行号写成字符串，分栏写的行（图片左边印的是 3a、3b）才能指到右边那一块。白板没有分栏，还用 OnDeviceLineNote
@available(iOS 26.0, macOS 26.0, *)
@Generable
struct OnDeviceRowNote {
    // 用 pattern 限定成“数字 + 可选的一个字母”：只写描述的话，小模型可能写“第二行”或抄一个式子进来，标记就丢了或标错行
    @Guide(description: "Row label as printed in grey at the left of that row, e.g. 3, or 3b for a block of a row written in two blocks",
           .pattern(#/[1-9][0-9]{0,2}[a-z]?/#))
    var row: String
    @Guide(description: "A few words on what is wrong in that row")
    var note: String
}

@available(iOS 26.0, macOS 26.0, *)
@Generable(description: "A tutor's check of a student's solution")
struct OnDeviceCheckReply {
    @Guide(description: "One or two sentences to the student. If there is a mistake, name the first wrong step and what is wrong with it; otherwise confirm what is right.")
    var reason: String
    @Guide(description: "Rows that contain a mistake. Empty if nothing is wrong or rows are not numbered.", .maximumCount(3))
    var mistakes: [OnDeviceRowNote]
    @Guide(description: "The corrected step, or the next step to write, with its expression as $$...$$. Empty if the solution is complete and correct.")
    var nextStep: String
    @Guide(description: "correct: complete and right. wrong: has a mistake. unfinished: right so far but not finished.", .anyOf(["correct", "wrong", "unfinished"]))
    var verdict: String
}

@available(iOS 26.0, macOS 26.0, *)
@Generable(description: "A tutor's check of the working a student selected on a whiteboard")
struct OnDeviceBoardReply {
    @Guide(description: "Short, direct feedback to the student: 2-4 sentences plus the necessary expressions as $...$ or $$...$$.")
    var reply: String
    @Guide(description: "Comments on particular rows. Empty if rows are not numbered.", .maximumCount(4))
    var comments: [OnDeviceLineNote]
    @Guide(description: "correct, wrong, or unsure when it cannot be judged", .anyOf(["correct", "wrong", "unsure"]))
    var verdict: String
}

// MARK: - 真正调用 FoundationModels 的地方

@available(iOS 26.0, macOS 26.0, *)
enum OnDeviceLLM {
    static var status: OnDeviceStatus {
        switch SystemLanguageModel.default.availability {
        case .available: return .available
        case .unavailable(.deviceNotEligible): return .deviceNotEligible
        case .unavailable(.appleIntelligenceNotEnabled): return .appleIntelligenceOff
        case .unavailable(.modelNotReady): return .modelNotReady
        @unknown default: return .unknown
        }
    }

    static var canSeeImages: Bool {
        #if canImport(FoundationModels, _version: 2)
        if #available(iOS 27.0, macOS 27.0, *) { return SystemLanguageModel.default.capabilities.contains(.vision) }
        #endif
        return false
    }

    /// 0 表示查不到。contextSize 这个名字是 26.4 的 SDK 才有的，而 iOS 26 上它固定返回 4096，所以只在新 SDK 下问系统
    static var contextSize: Int {
        #if canImport(FoundationModels, _version: 2)
        return SystemLanguageModel.default.contextSize
        #else
        return 4096
        #endif
    }

    static func tokenCount(_ text: String) async -> Int? {
        #if canImport(FoundationModels, _version: 2)
        if #available(iOS 26.4, macOS 26.4, *) { return try? await SystemLanguageModel.default.tokenCount(for: text) }
        #endif
        return nil
    }

    static func supports(_ locale: Locale) -> Bool { SystemLanguageModel.default.supportsLocale(locale) }

    private static let warmLock = NSLock()
    private static var lastWarm = Date.distantPast
    /// 预热用的会话要留着，放掉了系统可能跟着把模型卸掉
    private static var warmSession: LanguageModelSession?

    static func prewarm() {
        let session: LanguageModelSession? = warmLock.withLock {
            guard Date().timeIntervalSince(lastWarm) > 40 else { return nil }
            lastWarm = Date()
            warmSession = LanguageModelSession()
            return warmSession
        }
        session?.prewarm()
    }

    static func stream(system: String, prompt: String, image: Data?, structured: StructuredReply?,
                       usage: OnDeviceUsage?) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    // 图在这里才解开：附件不能跨任务传。长边缩到 1024（图越大占的上下文越多、越慢）
                    let picture = image.flatMap { downscaled($0, maxPixel: 1024) }
                    var plainPrompt = prompt
                    var model = SystemLanguageModel.default
                    if let structured {
                        do {
                            let text = try await structuredText(system: system, prompt: prompt, image: picture, structured: structured, usage: usage)
                            try Task.checkCancellation()
                            continuation.yield(text)
                            continuation.finish()
                            return
                        } catch {
                            if error is CancellationError || Task.isCancelled { throw error }
                            // 安全检查误拦、拒答、结果读不出来：退回普通文字生成再试一次。
                            // 放宽的安全检查只对普通文字生成有效，结构化生成用不了
                            switch failure(error) {
                            case .guardrail, .refusal, .decoding: break
                            default: throw error
                            }
                        }
                        plainPrompt = prompt + "\n\n" + OnDevice.fallbackFormat(structured)
                        model = SystemLanguageModel(guardrails: .permissiveContentTransformations)
                    }
                    let session = LanguageModelSession(model: model, instructions: system)
                    // 用量要在结束这条流之前记好：流一结束，接收的那边马上就读用量，晚一步它读到的就是空的。
                    // 所以正常写完时在 finish 之前记；出错、被停止时由 defer 记（那时 finish 在外层的 catch 里，比 defer 晚）
                    var noted = false
                    defer { if !noted { note(session, in: usage) } }
                    // 每次给的是到目前为止的全文，这里换成新增的部分
                    var sent = ""
                    var cutShort = false
                    do {
                        for try await snapshot in session.streamResponse(to: makePrompt(plainPrompt, image: picture), options: GenerationOptions()) {
                            try Task.checkCancellation()
                            let full: String = snapshot.content
                            // 退回来的这一次等写完再整段给：要先去掉行号不对的标记
                            if structured == nil {
                                // 正常是在后面接着写；万一前面的被改写了，从不一样的地方接着给
                                let delta = OnDevice.delta(from: sent, to: full)
                                if !delta.isEmpty { continuation.yield(delta) }
                            }
                            sent = full
                        }
                    } catch {
                        // 回答写得太长、写到一半把上下文占满了：已经写出来的照样能用，在后面说明只写到这里，
                        // 不报“内容太长”（那句话说的是输入太长，会让人以为是题目的问题）。一个字都没写出来才算读不完
                        guard !Task.isCancelled, case .contextTooLong = failure(error),
                              !sent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw error }
                        cutShort = true
                    }
                    noted = true
                    note(session, in: usage)
                    if let structured {
                        if !sent.isEmpty {
                            continuation.yield(OnDevice.dropOutOfRange(OnDevice.tagFieldStyle(sent, structured: structured), structured: structured))
                        }
                    } else if cutShort {
                        continuation.yield("\n\n" + L("（回答太长，端侧模型只能写到这里。）"))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: friendly(error))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// 按结构生成（不是一点一点给：结论在最后才生成，而 App 的格式里它在最前面），再拼成标签格式
    private static func structuredText(system: String, prompt: String, image: CGImage?, structured: StructuredReply,
                                       usage: OnDeviceUsage?) async throws -> String {
        let session = LanguageModelSession(instructions: system)
        defer { note(session, in: usage) }
        var options = GenerationOptions()
        // 判对错要稳，少一点随机
        options.temperature = 0.2
        switch structured {
        case .check(let rows):
            let r = try await session.respond(to: makePrompt(prompt, image: image), generating: OnDeviceCheckReply.self, options: options).content
            return OnDevice.checkText(verdict: r.verdict, reason: r.reason, nextStep: r.nextStep,
                                      mistakes: r.mistakes.map { ($0.row, $0.note) }, rows: rows)
        case .board(let lineCount):
            let r = try await session.respond(to: makePrompt(prompt, image: image), generating: OnDeviceBoardReply.self, options: options).content
            return OnDevice.boardText(verdict: r.verdict, reply: r.reply, comments: r.comments.map { ($0.line, $0.note) }, lineCount: lineCount)
        }
    }

    private static func makePrompt(_ text: String, image: CGImage?) -> Prompt {
        #if canImport(FoundationModels, _version: 2)
        if #available(iOS 27.0, macOS 27.0, *), let image {
            return Prompt {
                text
                Attachment(image)
            }
        }
        #endif
        return Prompt(text)
    }

    private static func downscaled(_ data: Data, maxPixel: Int) -> CGImage? {
        guard let image = ImageUtil.cgImage(from: data) else { return nil }
        guard max(image.width, image.height) > maxPixel else { return image }
        return ImageUtil.jpeg(image, maxPixel: maxPixel).flatMap(ImageUtil.cgImage(from:)) ?? image
    }

    /// 这次会话实际用了多少 token（iOS 27 才报）
    private static func note(_ session: LanguageModelSession, in usage: OnDeviceUsage?) {
        #if canImport(FoundationModels, _version: 2)
        if #available(iOS 27.0, macOS 27.0, *), let usage {
            let used = session.usage
            if used.input.totalTokenCount > 0 || used.output.totalTokenCount > 0 {
                usage.add(input: used.input.totalTokenCount, output: used.output.totalTokenCount)
            }
        }
        #endif
    }

    // MARK: 出错

    enum Failure {
        case contextTooLong, guardrail, refusal, decoding, unsupportedLanguage, unavailable, busy
        case other(String)
    }

    /// 两套错误都要认：iOS 26 抛 GenerationError，iOS 27 换成了 LanguageModelError 等几个新类型
    static func failure(_ error: Error) -> Failure {
        #if canImport(FoundationModels, _version: 2)
        if #available(iOS 27.0, macOS 27.0, *) {
            if let e = error as? LanguageModelError {
                switch e {
                case .contextSizeExceeded: return .contextTooLong
                case .guardrailViolation: return .guardrail
                case .refusal: return .refusal
                case .unsupportedLanguageOrLocale: return .unsupportedLanguage
                case .rateLimited, .timeout: return .busy
                case .unsupportedGenerationGuide: return .decoding
                case .unsupportedCapability, .unsupportedTranscriptContent: return .other(describe(e))
                @unknown default: return .other(describe(e))
                }
            }
            if let e = error as? LanguageModelSession.Error {
                if case .concurrentRequests = e { return .busy }
                return .other(describe(e))
            }
            if error is SystemLanguageModel.Error { return .unavailable }
            if error is GeneratedContent.ParsingError { return .decoding }
        }
        #endif
        if let e = error as? LanguageModelSession.GenerationError {
            switch e {
            case .exceededContextWindowSize: return .contextTooLong
            case .guardrailViolation: return .guardrail
            case .refusal: return .refusal
            case .unsupportedLanguageOrLocale: return .unsupportedLanguage
            case .rateLimited, .concurrentRequests: return .busy
            case .assetsUnavailable: return .unavailable
            case .unsupportedGuide, .decodingFailure: return .decoding
            @unknown default: return .other(describe(e))
            }
        }
        return .other(describe(error))
    }

    private static func describe(_ error: Error) -> String {
        let text = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        return text.count > 200 ? String(text.prefix(200)) + "…" : text
    }

    /// 换成给人看的一句话；停止（取消）和已经写好的提示原样返回
    static func friendly(_ error: Error) -> Error {
        if error is CancellationError || error is LLMError { return error }
        switch failure(error) {
        case .contextTooLong: return OnDevice.tooLong
        case .guardrail: return LLMError(message: L("端侧模型的安全检查拦下了这次请求。可以换个说法，或者换成云端模型。"))
        case .refusal: return LLMError(message: L("端侧模型拒绝回答这个请求。可以换个说法，或者换成云端模型。"))
        case .decoding: return LLMError(message: L("端侧模型这次没有按要求的格式回答，请再试一次。"))
        case .unsupportedLanguage: return LLMError(message: L("端侧模型不支持现在的回答语言。可以在设置里换一种 AI 回答语言，或者换成云端模型。"))
        case .unavailable:
            // 用到一半模型被系统卸掉、关掉了 Apple Intelligence：按现在的状态说
            let now = OnDevice.status
            return LLMError(message: (now == .available ? OnDeviceStatus.unknown : now).message)
        case .busy: return LLMError(message: L("端侧模型正忙，请稍后再试。"))
        case .other(let detail): return LLMError(message: String(format: L("端侧模型出错了：%@"), detail))
        }
    }
}
#endif
