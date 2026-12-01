import Foundation

// MARK: - 拼音打字
//
// 输入面板“拼音”一栏用的：打不带声调的拼音（ü 打 v），给出候选的字、词和整句。
// 词库在 Resources/Pinyin/pinyin-dict.txt（七万条，Tools/build_pinyin_dict.py 生成），全在本机查，不联网。
// - 整串拼音正好是一个词：这个词排最前（weishenme → 为什么）
// - 没有正好的词：按常用程度拼出一整句放最前（zheyibuweishenme → 这一步为什么），后面是前半截的词和字，
//   选了一个，剩下的拼音接着选
// - 拼音没打完也给候选（weishenm → 为什么）

final class PinyinDictionary {
    static let shared = PinyinDictionary()

    struct Candidate: Equatable {
        let text: String
        /// 选它用掉开头几个字母
        let consumed: Int
    }

    private struct Table {
        /// 排好序的拼音
        var keys: [String] = []
        /// keys[i] 的词是 words[starts[i]..<starts[i + 1]]，常用的在前
        var starts: [Int] = [0]
        var words: [String] = []
        /// 词频的对数，已经减去全部词频之和的对数（就是这个词出现概率的对数）
        var scores: [Float] = []
        var index: [String: Int] = [:]
    }

    private var table = Table()
    private(set) var isLoaded = false
    private var loading = false
    private var waiting: [() -> Void] = []

    /// 一次最多打这么多个字母
    static let maxLetters = 48

    /// 装词库（在后台读，零点几秒）。装好后在主线程回调
    func load(_ completion: (() -> Void)? = nil) {
        if isLoaded { completion?(); return }
        if let completion { waiting.append(completion) }
        guard !loading else { return }
        loading = true
        DispatchQueue.global(qos: .userInitiated).async {
            let table = Self.url().flatMap { try? String(contentsOf: $0, encoding: .utf8) }.map(Self.parse) ?? Table()
            DispatchQueue.main.async {
                self.table = table
                self.isLoaded = true
                self.loading = false
                let waiting = self.waiting
                self.waiting = []
                waiting.forEach { $0() }
            }
        }
    }

    /// 直接用一段词库文字（测试用）
    func load(text: String) {
        table = Self.parse(text)
        isLoaded = true
    }

    private static func url() -> URL? {
        // 资源一般直接在 App 里；有的打包方式放在 App 里的一个 .bundle 里，也找一下
        let nested = (Bundle.main.urls(forResourcesWithExtension: "bundle", subdirectory: nil) ?? []).compactMap(Bundle.init(url:))
        for bundle in [Bundle.main] + nested {
            if let url = bundle.url(forResource: "pinyin-dict", withExtension: "txt")
                ?? bundle.url(forResource: "pinyin-dict", withExtension: "txt", subdirectory: "Pinyin") { return url }
        }
        return nil
    }

    private static func parse(_ text: String) -> Table {
        var table = Table()
        var counts: [Float] = []
        var total: Double = 0
        table.words.reserveCapacity(72000)
        counts.reserveCapacity(72000)
        var last: Substring = ""
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "\t")
            guard parts.count == 3, let count = Double(parts[2]) else { continue }
            if parts[0] != last {
                if !table.keys.isEmpty { table.starts.append(table.words.count) }
                last = parts[0]
                table.index[String(last)] = table.keys.count
                table.keys.append(String(last))
            }
            table.words.append(String(parts[1]))
            counts.append(Float(count))
            total += count
        }
        table.starts.append(table.words.count)
        let base = Float(log(max(total, 1)))
        table.scores = counts.map { Foundation.log(max($0, 1)) - base }
        return table
    }

    private func range(_ key: String) -> Range<Int>? {
        table.index[key].map { table.starts[$0]..<table.starts[$0 + 1] }
    }

    /// 打了 input（小写字母）时的候选，最可能的在前
    func candidates(for input: String, limit: Int = 80) -> [Candidate] {
        let letters = Array(input.utf8)
        let count = letters.count
        guard count > 0, isLoaded else { return [] }
        var result: [Candidate] = []
        var seen = Set<String>()
        func add(_ text: String, _ consumed: Int) {
            if result.count < limit, seen.insert(text).inserted { result.append(Candidate(text: text, consumed: consumed)) }
        }
        func piece(_ from: Int, _ to: Int) -> String { String(decoding: letters[from..<to], as: UTF8.self) }

        let exact = range(input)
        // 没有正好的词：拼一整句。最后几个字母还拼不成词时（拼音没打完），这半句放到没打完的词后面
        let whole = exact == nil ? sentence(letters) : nil
        if let whole, whole.consumed == count { add(whole.text, whole.consumed) }

        // 正好的词，和拼音还没打完的词（排后一些）
        var pool: [(word: Int, score: Float)] = []
        if let exact { pool += exact.map { ($0, table.scores[$0]) } }
        var longer: [(word: Int, score: Float)] = []
        var k = lowerBound(input)
        while k < table.keys.count, table.keys[k].hasPrefix(input) {
            if table.keys[k] != input {
                // 每个拼音只看最常用的几个
                for word in table.starts[k]..<min(table.starts[k] + 3, table.starts[k + 1]) {
                    longer.append((word, table.scores[word] - 3))
                }
            }
            k += 1
        }
        longer.sort { $0.score > $1.score }
        pool += longer.prefix(24)
        pool.sort { $0.score > $1.score }
        for item in pool { add(table.words[item.word], count) }
        if let whole { add(whole.text, whole.consumed) }

        // 前半截是词或字：选了以后剩下的接着选。长的在前
        for length in stride(from: count - 1, through: 1, by: -1) {
            // 剩下的要能接着拼（i、u、v 不会在一个音节的开头）
            guard !"iuv".utf8.contains(letters[length]), let words = range(piece(0, length)) else { continue }
            for word in words.prefix(12) { add(table.words[word], length) }
        }
        return result
    }

    /// 第一个不小于 key 的拼音的位置
    private func lowerBound(_ key: String) -> Int {
        var low = 0, high = table.keys.count
        while low < high {
            let middle = (low + high) / 2
            if table.keys[middle] < key { low = middle + 1 } else { high = middle }
        }
        return low
    }

    /// 把一长串拼音切成几个词，取最可能的切法（每个词取最常用的那个，概率乘起来最大）。
    /// 末尾有拼不成词的字母时只拼到前面能拼的地方。只拼得出一个词时不算（那已经在候选里了）
    private func sentence(_ letters: [UInt8]) -> Candidate? {
        let count = letters.count
        var best = [Float](repeating: -.infinity, count: count + 1)
        var from = [Int](repeating: -1, count: count + 1)
        var word = [Int](repeating: -1, count: count + 1)
        best[0] = 0
        for end in 1...count {
            for start in max(0, end - 30)..<end where best[start] > -.infinity {
                guard let words = range(String(decoding: letters[start..<end], as: UTF8.self)) else { continue }
                let score = best[start] + table.scores[words.lowerBound]
                if score > best[end] {
                    best[end] = score
                    from[end] = start
                    word[end] = words.lowerBound
                }
            }
        }
        guard var end = (1...count).last(where: { best[$0] > -.infinity }) else { return nil }
        let consumed = end
        var pieces: [String] = []
        while end > 0 {
            pieces.append(table.words[word[end]])
            end = from[end]
        }
        guard pieces.count > 1 else { return nil }
        return Candidate(text: pieces.reversed().joined(), consumed: consumed)
    }

    /// 繁体界面（或 AI 用粤语回答）：候选换成繁体字
    static func traditional(_ text: String) -> String {
        text.applyingTransform(StringTransform("Hans-Hant"), reverse: false) ?? text
    }
}
