import Foundation

/// 界面语言：默认跟系统走——系统语言是中文时显示中文（繁体系统显示繁体，用香港用词），韩语时显示韩语，其他语言显示英文；
/// 也可以在 App 里单独选（设置、第一次打开的说明页上的 “Choose your language”），选了马上换。
///
/// 马上换是这样做的：界面文字都按 code 这个语言去对应的 .lproj 里查（L()、String(localized:)），
/// SwiftUI 自己的 Text 按环境里的 locale 查；换语言时整个界面重建一遍（见 StepwiseApp、AppStore.setUILanguage）。
/// 同时把选的语言写进 App 自己的 AppleLanguages，下次启动时系统提供的文字（系统菜单、权限说明）也跟着换
enum UILanguage {
    /// 现在界面用的语言，就是 .lproj 的名字：zh-Hans / zh-Hant / en / ko
    private(set) static var code = resolveCode()
    /// 启动时用的语言：系统提供的文字这次启动里一直是它
    static let launchCode = Bundle.main.preferredLocalizations.first ?? "en"
    /// 现在这种语言的文字表
    private(set) static var bundle = resolveBundle(code)

    /// 界面不是中文（英文、韩语）：国际服务商排前面，英文数字直接用 Times New Roman
    static var isEnglish: Bool { !code.hasPrefix("zh") }
    /// 界面是繁体中文（香港、台湾、澳门）
    static var isTraditional: Bool { code == "zh-Hant" }
    /// 界面是韩语
    static var isKorean: Bool { code == "ko" }

    /// 日期、数字的写法跟界面语言走；没换过语言时就用系统的（带着地区）
    static var locale: Locale { code == launchCode ? .current : Locale(identifier: code) }

    /// 设置里选的界面语言。选了就写进 App 自己的 AppleLanguages，选“跟随系统”就删掉
    enum Choice: String, CaseIterable, Identifiable {
        case system = "", simplified = "zh-Hans", traditional = "zh-Hant", english = "en", korean = "ko"

        var id: String { rawValue }

        /// 每种语言用它自己的文字写，看不懂当前界面的人也能找到
        var title: String {
            switch self {
            case .system: return String(localized: "跟随系统")
            case .simplified: return "简体中文"
            case .traditional: return "繁體中文"
            case .english: return "English"
            case .korean: return "한국어"
            }
        }
    }

    private static let overrideKey = "AppleLanguages"

    /// 现在选的是哪个（只看 App 自己存的，不看系统的语言列表）
    static var choice: Choice {
        get {
            let domain = Bundle.main.bundleIdentifier.flatMap { UserDefaults.standard.persistentDomain(forName: $0) }
            let first = (domain?[overrideKey] as? [String])?.first ?? ""
            return Choice.allCases.first { $0 != .system && first.hasPrefix($0.rawValue) } ?? .system
        }
        set {
            if newValue == .system {
                UserDefaults.standard.removeObject(forKey: overrideKey)
            } else {
                UserDefaults.standard.set([newValue.rawValue], forKey: overrideKey)
            }
            code = resolveCode()
            bundle = resolveBundle(code)
        }
    }

    /// 按语言列表（App 自己选的排在系统的前面）在 App 带的几种语言里挑一个
    private static func resolveCode() -> String {
        let wanted = UserDefaults.standard.stringArray(forKey: overrideKey) ?? Locale.preferredLanguages
        let have = Bundle.main.localizations.filter { $0 != "Base" }
        return Bundle.preferredLocalizations(from: have, forPreferences: wanted).first ?? "en"
    }

    private static func resolveBundle(_ code: String) -> Bundle {
        Bundle.main.path(forResource: code, ofType: "lproj").flatMap(Bundle.init(path:)) ?? .main
    }
}

/// AI 回答（批改、提示、笔记、周报）和发给 AI 的提示词用的语言
enum AILanguage: String, CaseIterable, Identifiable {
    /// 跟随界面语言（繁体界面默认用粤语，韩语界面用韩语）
    case auto, chinese, cantonese, english, korean

    var id: String { rawValue }

    static let storageKey = "aiLanguage"

    static var current: AILanguage {
        AILanguage(rawValue: UserDefaults.standard.string(forKey: storageKey) ?? "") ?? .auto
    }

    /// 用英文那套提示词：英文回答，还有韩语回答（韩语用英文提示词，另外在系统提示词最后加上韩语要求）
    static var isEnglish: Bool {
        switch current {
        case .auto: return UILanguage.isEnglish
        case .chinese, .cantonese: return false
        case .english, .korean: return true
        }
    }

    /// 用韩语回答
    static var isKorean: Bool {
        switch current {
        case .auto: return UILanguage.isKorean
        case .korean: return true
        case .chinese, .cantonese, .english: return false
        }
    }

    /// 用粤语回答（给香港 DSE 学生）：用的还是中文那套提示词，另外在系统提示词最后加上粤语要求
    static var isCantonese: Bool {
        switch current {
        case .auto: return UILanguage.isTraditional
        case .cantonese: return true
        case .chinese, .english, .korean: return false
        }
    }

    /// 粤语的要求：讲解用粤语口语，答案和笔记用 DSE 的繁体书面语，抄录原文保持原样
    static let cantoneseRule = """


    【回答語言（優先於前面「使用中文」的要求）】
    學生喺香港讀書、準備 DSE。請全部用繁體字同香港常用詞，學科術語用香港中學同 DSE 課程嘅中文叫法。
    - 批改、提示、講解、追問、對話、學習報告：用自然嘅香港粵語口語，好似補習老師同學生傾偈咁（例如「呢度」「係」「唔使」「咁樣」「即係」），句子要短、易明。
    - 完整答案、示範解題步驟、新出嘅題目、筆記入面嘅定義、定理同結論：用 DSE 試卷要求嘅規範書面語（繁體），等學生可以直接照住寫入試卷。呢啲部分一個粵語口語字都唔可以有：唔好用「喺、嘅、我哋、佢、係、唔、咗、嚟、睇、俾、畀、啲、咁、呢」，要寫「在、的、我們、它、是、不、了、來、看、給、些、這樣、這」。如果想用口語解釋，放喺書面語部分之前或者之後，單獨成段。
    - 學生要求睇完整答案時，要將每一小題完整解答、寫出最終答案，唔好只俾提示，亦唔好叫學生自己先試。
    - 抄錄題目原文（拆分題目、引用原題）時保持原文，唔好翻譯，亦唔好轉換字體。
    - 程式要求嘅標籤（例如 <verdict>、<question>、<note>）照原樣輸出，唔好翻譯；數學式照用 LaTeX。
    """

    /// 韩语的要求：对学生说话用敬语口语，解答和笔记用教科书的写法，术语跟韩国课程，抄录原文保持原样
    static let koreanRule = """


    [응답 언어 — 앞에서 영어로 쓰라고 한 지시보다 우선합니다]
    학생은 한국어로 공부합니다. 학생이 읽는 모든 내용은 자연스러운 한국어로 쓰세요.
    - 채점, 힌트, 설명, 후속 질문에 대한 답, 대화, 학습 리포트: 과외 선생님이 옆에서 설명하듯 친절한 해요체(~해요, ~예요)로 짧고 알기 쉽게 씁니다.
    - 전체 풀이, 풀이 과정 시범, 새로 내는 문제, 노트의 정의·정리·결론: 교과서와 시험지에서 쓰는 간결한 문어체(~이다, ~한다 / 문제는 ~하시오, ~구하시오)로 써서 학생이 답안지에 그대로 옮겨 쓸 수 있게 합니다.
    - 수학·과학 등 교과 용어는 한국 중·고등학교 교육과정과 수능에서 쓰는 용어를 사용합니다(예: 도함수, 정적분, 이차방정식, 등차수열, 몰 농도). 영어 용어를 그대로 음차하지 마세요.
    - 문제 원문을 옮겨 적을 때(문제 나누기, 원문 인용)는 원문 그대로 두고, 번역하지 마세요. 원문이 영어나 중국어여도 설명은 한국어로 합니다.
    - 프로그램이 요구하는 태그(<verdict>, <question>, <note> 등)와 태그 안의 정해진 값(correct, wrong 등)은 그대로 출력하고 번역하지 마세요. 수식은 그대로 LaTeX로 씁니다.
    """

    /// 发给 AI 的系统提示词：选了粤语、韩语时在最后加上对应的语言要求
    static func decorate(system: String) -> String {
        guard !system.isEmpty else { return system }
        if isCantonese { return system + cantoneseRule }
        if isKorean { return system + koreanRule }
        return system
    }

    var title: String {
        switch self {
        case .auto: return String(localized: "跟随界面语言")
        case .chinese: return String(localized: "简体中文")
        case .cantonese: return String(localized: "粤语（DSE）")
        case .english: return "English"
        case .korean: return "한국어"
        }
    }
}

extension Tutor {
    /// 按 AI 回答语言选中文或英文的提示词（韩语用英文的）
    static func pick(_ zh: String, _ en: String) -> String { AILanguage.isEnglish ? en : zh }
}

/// 界面文字：按界面语言查翻译（key 就是代码里的中文原文，en.lproj 里是英文）。
/// 用在不是直接写在 Text / Button 里的文字上（存在变量里的、错误提示、拼起来的字符串）
func L(_ key: String) -> String {
    UILanguage.bundle.localizedString(forKey: key, value: nil, table: nil)
}

extension String {
    /// 代码里的 String(localized: "…")（带 \(…) 的句子）也按界面语言查：
    /// 系统自带的那个按启动时的语言查，App 里换了语言它不跟着换。只写一个参数时用的是这一个
    init(localized value: String.LocalizationValue) {
        self.init(localized: value, table: nil, bundle: UILanguage.bundle, locale: UILanguage.locale)
    }
}
