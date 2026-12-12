import Foundation

/// 给 Apple 端侧模型用的提示词。端侧模型一次只能读 4096 个 token（输入、输出加在一起，部分设备 8K），
/// 云端那一套提示词（系统提示词加检查要求就有几千字）放不下，所以这里每个都重写成很短的一版：
/// 一次只让它做一件事、输出是固定的样子，模板本身中文不超过 350 字、英文不超过 700 个字符。
/// 回答语言不在这里写（OnDevice.compose 会在最前面加一句）；韩语用英文提示词
enum TutorOnDevice {
    private static func pick(_ zh: String, _ en: String) -> String { Tutor.pick(zh, en) }

    /// 上下文是 8K 的设备，题目、答案可以多带一些
    private static var roomy: Bool { OnDevice.contextSize >= 8000 }

    /// 公式写法（三行）
    static var latexRule: String {
        pick("""
        公式用 LaTeX：行内写成 $...$，单独成行写成 $$...$$。
        不要用代码块，不要写 HTML 标签。
        直接说重点，不打招呼，不说教。
        """, """
        Write math in LaTeX: inline as $...$, on its own line as $$...$$.
        No code blocks and no HTML tags.
        Get straight to the point: no greeting, no lecturing.
        """)
    }

    // MARK: 做题页

    /// 做题页的系统提示词：角色（苹果建议写明是辅导老师，安全检查误拦得少）、题目、参考答案、公式写法。
    /// figureHidden：题目带图，但这次模型看不到（看不了图，或者唯一能带的一张图给了手写）
    static func system(for q: Question, figureHidden: Bool) -> String {
        var s = pick("你是一位耐心的数学和理科辅导老师，正在辅导一位学生做下面这道题。",
                     "You are a patient math and science tutor helping a student with the question below.")
        s += "\n" + latexRule
        let topics = Tutor.unlearnedTopics
        if !topics.isEmpty {
            s += "\n" + pick("学生还没学过：\(Tutor.clip(topics.joined(separator: "、"), 100))。不要用这些知识点。",
                             "The student has not learned: \(Tutor.clip(topics.joined(separator: ", "), 160)). Do not use these topics.")
        }
        if let stem = q.stem, !stem.isEmpty {
            s += "\n\n" + pick("【共用题干】", "[Shared stem] ") + Tutor.clip(stem, roomy ? 1200 : 400)
            s += "\n" + pick("【本题】（只辅导这一问）", "[This question] (tutor this part only) ") + Tutor.clip(q.content, roomy ? 1500 : 500)
        } else {
            s += "\n\n" + pick("【题目】", "[Question] ") + Tutor.clip(q.content, roomy ? 2400 : 800)
        }
        let given = (q.supplements ?? []).filter { !$0.isEmpty }
        if !given.isEmpty {
            s += "\n" + pick("【学生补充的已知条件】", "[Given, added by the student] ") + Tutor.clip(given.joined(separator: pick("；", "; ")), 200)
        }
        if figureHidden {
            s += "\n" + pick("（这道题带有图，你看不到。要用到图的地方按题目文字和学生写的来判断，拿不准就直说。）",
                             "(This question has a figure that you cannot see. Where the figure matters, go by the text and the student's work, and say so when you are not sure.)")
        }
        let reference = [q.referenceAnswer, q.aiAnswer].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
        if let reference {
            s += "\n\n" + pick("【参考答案】（只给你核对用；结果相同、写法不同也算对；学生没做完时不要说出最终答案）\n",
                               "[Reference answer] (for you to check against; an equivalent result written differently is still right; do not reveal the final answer while the student is still working)\n")
                + Tutor.clip(reference, roomy ? 1500 : 450)
        }
        return s
    }

    /// 检查（按固定结构回答，见 OnDeviceCheckReply）。handwriting：这次带了手写图片而且模型看得到；typed：打字写的作答
    /// unseenHandwriting：我还写了手写，但模型看不了图——告诉它，免得把打字的那一段当成全部作答
    static func check(typed: String, handwriting: Bool, empty: Bool, unseenHandwriting: Bool = false) -> String {
        if empty {
            return pick("""
            我还没动笔，不知道怎么开始。
            - reason：一两句话说从哪里入手（用哪个条件、哪个方法）。
            - nextStep：写出第一步的式子，只写一步。
            - mistakes 留空，verdict 填 unfinished。
            不要给出最终答案。
            """, """
            I have not written anything yet and do not know how to start.
            - reason: one or two sentences on where to begin (which condition, which method).
            - nextStep: the expression for the first step, one step only.
            - Leave mistakes empty and set verdict to unfinished.
            Do not give the final answer.
            """)
        }
        var s = pick("【我的作答】", "[My answer] ")
        if !typed.isEmpty { s += "\n" + typed + "\n" }
        if unseenHandwriting {
            s += pick("我还有一部分是手写的，你看不到；只按上面打字的部分判断，拿不准时 verdict 填 unfinished。\n",
                      "Part of my work is handwritten and you cannot see it; judge only the typed part above, and set verdict to unfinished when unsure.\n")
        }
        if handwriting {
            s += pick("\(typed.isEmpty ? "" : "手写部分")见图片。每行左边的灰色数字是行号，只给你定位用，我看不到，回答里不要说“第几行”。\n",
                      "\(typed.isEmpty ? "See" : "The handwritten part is in") the image. The grey number at the left of each row is its row number, only for you to locate things; I cannot see them, so never say \"row 3\" in your reply.\n")
        }
        return s + pick("""
        请检查：
        - reason：一两句话。有错就直接指出最先出错的那一步、错在哪（引用我写的式子），不要先表扬；没有错就确认写对了。
        - mistakes：\(handwriting ? "有错时列出出错的行（行号加几个字的短评），最多 3 处；没有错留空。" : "留空。")
        - nextStep：有错时写这一步改正后的式子；没做完时写紧接着的下一步（只写一步，不要算到最终答案）；全对且做完留空。
        - verdict：全对且做完填 correct，有错填 wrong，目前都对但没做完填 unfinished。
        \(handwriting ? "不要因为字迹潦草判错：按上下文最说得通的读法来读。" : "")
        """, """
        Please check it:
        - reason: one or two sentences. If there is a mistake, name the first step that goes wrong and what is wrong with it (quote what I wrote), with no praise first; otherwise confirm it is right.
        - mistakes: \(handwriting ? "if wrong, the rows with a mistake (row number plus a few words), at most 3; otherwise empty." : "leave empty.")
        - nextStep: if wrong, the corrected version of that step; if unfinished, the very next step (one step only, do not carry on to the final answer); empty if complete and right.
        - verdict: correct if complete and right, wrong if there is a mistake, unfinished if right so far but not finished.
        \(handwriting ? "Never judge wrong because of messy handwriting: read it the way that makes sense in context." : "")
        """).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 之前的作答记录：只留最近两条，每条 120 字
    static func progressSummary(_ messages: [ChatMessage]) -> String? {
        var lines: [String] = []
        for m in messages {
            switch m.kind {
            case .verdictCorrect:
                lines.append(pick("- 判为正确。", "- Marked correct."))
            case .verdictWrong:
                lines.append(pick(m.isOnTrack ? "- 写的都对，还没做完。反馈：" : "- 判为错误。反馈：",
                                  m.isOnTrack ? "- Right so far, not finished. Feedback: " : "- Marked wrong. Feedback: ") + oneLine(m.text, 120))
            case .solution:
                lines.append(pick("- 学生已经看过完整答案。", "- The student has seen the full solution."))
            default:
                break
            }
        }
        guard !lines.isEmpty else { return nil }
        return pick("【之前的作答记录】\n", "[Earlier attempts]\n") + lines.suffix(2).joined(separator: "\n")
    }

    /// 检查时附在作答记录后面
    static var regradeNote: String {
        pick("以上只是背景，请只按下面这次的作答重新检查。", "The record above is background only; check only the answer below.")
    }

    /// 有疑问：针对之前的一条回复提问
    static func doubt(about m: ChatMessage, question: String, done: Bool) -> String {
        let (question, detailed) = AskPreset.resolve(question, in: .reply)
        return quoted(m) + "\n" + pick("""
        【我的疑问】\(question)
        针对我的疑问回答：先直接回应我问的那一处（是我理解错了，还是你之前没讲清楚；之前讲错了就承认并改正），再把它讲明白，需要式子就写出来。\(done || m.kind == .solution ? "" : "这道题我还没做完，不要给出最终答案。")\(detailed ? Tutor.detailedAnswerRule : "几句话以内。")
        """, """
        [My question about it] \(question)
        Answer my question: first respond directly to the point I asked about (did I misunderstand, or was your reply unclear; if your reply was wrong, say so and correct it), then make it clear, with expressions where needed.\(done || m.kind == .solution ? "" : " I have not finished this question, so do not give the final answer.") \(detailed ? Tutor.detailedAnswerRule : "A few sentences at most.")
        """)
    }

    /// 没学过：换成学过的方法重讲
    static func unlearned(about m: ChatMessage, topic: String, done: Bool) -> String {
        let full = m.kind == .solution || done
        return quoted(m) + "\n" + pick("""
        这条回复里用到了我还没学过的知识点\(topic.isEmpty ? "（我说不出名字，请你判断是哪一个）" : "：\(topic)")。
        请不用它，改用更基础的方法把这条回复的内容重新讲一遍，第一句话说明换成了什么方法。\(full ? "" : "这道题我还没做完，不要给出最终答案。")\(topic.isEmpty ? "\n最后单独一行写 <topic>这个知识点的简短名字</topic>。" : "")
        """, """
        This reply uses something I have not learned yet\(topic.isEmpty ? " (I cannot name it; please work out which)" : ": \(topic)").
        Please explain the same thing again without it, using a more basic method, and say in the first sentence which method you switched to.\(full ? "" : " I have not finished this question, so do not give the final answer.")\(topic.isEmpty ? "\nOn a separate last line write <topic>a short name for that topic</topic>." : "")
        """)
    }

    /// 圈出来问：手写图片里用蓝框圈住了一步
    static func step(_ text: String, done: Bool) -> String {
        let (question, detailed) = AskPreset.resolve(text, in: .step)
        return pick("""
        图片是我的手写，蓝框圈住的是我想问的那一步。左边的灰色数字是行号，只给你定位用，回答里不要说“第几行”。
        【我的问题】\(question)
        只针对圈出的这一步回答。\(done ? "" : "这道题我还没做完，可以指出问题、提示方向，不要给出最终答案。")\(detailed ? Tutor.detailedAnswerRule : "几句话以内。")
        """, """
        The image is my handwriting; the blue box marks the step I am asking about. The grey numbers on the left are row numbers, only for you to locate things; never say "row 3" in your reply.
        [My question] \(question)
        Answer about the boxed step only.\(done ? "" : " I have not finished this question: you may point out a problem or a direction, but do not give the final answer.") \(detailed ? Tutor.detailedAnswerRule : "A few sentences at most.")
        """)
    }

    /// 完整答案
    static var solution: String {
        pick("我决定看完整答案了：请把这道题完整解出来，一步一步写出过程（每一步的式子单独成行）和最终答案，最后用一句话点出关键。不要只给提示。",
             "I have decided to see the full solution: solve this question completely, step by step (each step's expression on its own line), give the final answer, and end with one sentence on the key idea. Do not just give hints.")
    }

    // MARK: 白板

    static var boardSystem: String {
        pick("你是一位耐心的数学和理科辅导老师。学生在白板上手写题目和自己的解答，圈出其中一部分（图片）发给你检查或提问。你的回复显示在白板旁边的对话栏里，要简短、直接。",
             "You are a patient math and science tutor. The student writes questions and their own working by hand on a whiteboard and sends you the part they circled (an image) to check or ask about. Your reply appears in a chat panel next to the whiteboard, so keep it short and direct.")
            + "\n" + latexRule
    }

    /// 白板检查（按固定结构回答，见 OnDeviceBoardReply）。hasImage 为 false：只圈到了贴在纸上的题目，还没写
    static func boardCheck(lineCount: Int, hasImage: Bool = true) -> String {
        let lines = lineCount > 0
        let what = hasImage
            ? pick("图片是我在白板上圈出的手写，可能有题目，也可能有我的解答。\(lines ? "左边的灰色数字是行号，只给你定位用，回答里不要说“第几行”。" : "")",
                   "The image is handwriting I circled on my whiteboard; it may contain a question, my working, or both.\(lines ? " The grey numbers on the left are row numbers, only for you to locate things; never say \"row 3\" in your reply." : "")")
            : pick("我圈出的是上面这道题，还没开始写。", "I circled the question above and haven't started writing yet.")
        return pick("""
        \(what)请检查：
        - reply：2–4 句话加必要的算式。有错就先指出最先出错的那一步、错在哪，再另起一行以“\(Tutor.nextStepLabel)”开头写出改正后的式子；没写完就确认已经写的没问题，再写出下一步；只有题目就说从哪里入手并写出第一步。不要算到最终答案。
        - comments：\(lines ? "有错时列出出错的行（行号加一句话），最多 4 处；没有错留空。" : "留空。")
        - verdict：都对填 correct，有错填 wrong，没写完、只有题目或看不清填 unsure。
        不要因为字迹潦草判错。
        """, """
        \(what) Please check it:
        - reply: 2-4 sentences plus the necessary expressions. If something is wrong, first name the first step that goes wrong and why, then on a new line starting with "\(Tutor.nextStepLabel)" write the corrected step; if unfinished, confirm what is there and write the next step; if there is only a question, say where to start and write the first step. Do not carry on to the final answer.
        - comments: \(lines ? "if wrong, the rows with a mistake (row number plus one sentence), at most 4; otherwise empty." : "leave empty.")
        - verdict: correct if all right, wrong if there is a mistake, unsure if unfinished, only a question, or unreadable.
        Never judge wrong because of messy handwriting.
        """)
    }

    /// 白板上圈出一处提问、在对话栏里接着问：直接写回答，不用标签（parseBoardReply 没有标签时整段都算回答）
    /// place：问题按哪一套常用问题解释（圈出来问是 .board，在对话栏里接着问是 .reply）
    static func boardAsk(_ question: String, hasImage: Bool = true, place: AskPreset.Place = .board) -> String {
        let (question, detailed) = AskPreset.resolve(question, in: place)
        return pick("""
        \(hasImage ? "图片是我在白板上圈出的手写。" : "")
        【我的问题】\(question)
        紧扣我圈出的内容回答，\(detailed ? Tutor.detailedAnswerRule : "几句话说清楚，必要时写出关键推导。")
        """, """
        \(hasImage ? "The image is handwriting I circled on my whiteboard." : "")
        [My question] \(question)
        Stick to what I circled. \(detailed ? Tutor.detailedAnswerRule : "A few sentences, with the key derivation if needed.")
        """)
    }

    // MARK: 笔记

    /// 笔记里提问的系统提示词：云端那一版把整篇笔记（8000 字）放在这里，端侧放不下，只在问题里带相关的那一块
    static func noteSystem(title: String) -> String {
        pick("你是一位耐心的学习辅导老师。学生正在用笔记《\(Tutor.clip(title, 60))》预习或复习，会选中或圈出其中一段向你提问。回答要紧扣那一段，简洁清楚。",
             "You are a patient tutor. The student is studying from the notes \"\(Tutor.clip(title, 80))\" and asks you about a passage they selected or circled. Stick to that passage and be brief and clear.")
            + "\n" + latexRule
    }

    /// 用笔圈住笔记里的一段提问
    static func noteCircle(block: String, question: String, hasImage: Bool) -> String {
        let (asked, detailed) = AskPreset.resolve(question, in: .note)
        return pick("""
        \(hasImage ? "【我圈出的部分】见图片。\n" : "")【这段所在的笔记原文】
        \(Tutor.clip(block, 1200))
        【我的问题】\(asked)
        像老师写在页边的批注一样回答，\(detailed ? Tutor.detailedAnswerRule : "几句话说清楚，必要时写出关键推导。")
        """, """
        \(hasImage ? "[What I circled] See the image.\n" : "")[The note text around it]
        \(Tutor.clip(block, 1200))
        [My question] \(asked)
        Answer like a teacher's note in the margin. \(detailed ? Tutor.detailedAnswerRule : "A few sentences, with the key derivation if needed.")
        """)
    }

    /// 选中笔记里的一段提问（解释一下、举个例子）
    static func noteAsk(selection: String, block: String, question: String) -> String {
        pick("""
        【我选中的内容】
        \(Tutor.clip(selection, 500))
        【它所在的笔记原文】
        \(Tutor.clip(block, 1200))
        \(question)
        """, """
        [What I selected]
        \(Tutor.clip(selection, 500))
        [The note text it comes from]
        \(Tutor.clip(block, 1200))
        \(question)
        """)
    }

    /// “详细记录 xxx”：把一个知识点写成一块笔记
    static func noteDetail(topic: String, block: String) -> String {
        pick("""
        【笔记里相关的部分】
        \(Tutor.clip(block, 1200))
        请把“\(topic)”详细写成一块笔记，接在这部分后面：用 ### 小标题开头，写清定义或结论、为什么成立、怎么用（配一个简短的例子）和易错点。不要重复上面已经写的，不要开场白。
        """, """
        [The related part of the notes]
        \(Tutor.clip(block, 1200))
        Please write a detailed note on "\(topic)" to add after this part: start with a ### subheading and cover the definition or result, why it holds, how to use it (with a short example) and common mistakes. Do not repeat what is written above, and no introduction.
        """)
    }

    // MARK: 工具

    /// 引用之前的一条回复（带上标出的错处），600 字以内
    private static func quoted(_ m: ChatMessage) -> String {
        var text = m.text
        if let marks = m.marks, !marks.isEmpty {
            text += "\n" + marks.enumerated().map { "\(Tutor.circled($0.offset + 1)) \($0.element.note)" }.joined(separator: "\n")
        }
        return pick("【你之前的回复】\n", "[Your earlier reply]\n") + Tutor.clip(text, roomy ? 1500 : 600)
    }

    private static func oneLine(_ s: String, _ limit: Int) -> String {
        Tutor.clip(s.replacingOccurrences(of: "\n", with: " "), limit)
    }
}
