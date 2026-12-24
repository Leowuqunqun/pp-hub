import Foundation

/// 文本后处理：规则清洗（必做，零延迟） + 模型润色（可选，失败即降级）
enum Polisher {

    // MARK: - 规则清洗

    /// 修掉 ASR 的机械毛病：中文标点前的空格、中日韩字之间的空格、行首口头语、缺句末标点
    static func quickClean(_ input: String, replacements: [String: String] = [:], keepEndPeriod: Bool = false) -> String {
        var s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return s }

        for (from, to) in replacements where !from.isEmpty {
            s = s.replacingOccurrences(of: from, with: to)
        }

        // 中文标点前后的多余空格：，" 。" 之类
        let cjkPunct = "，。、；：？！“”‘’（）《》【】…—～"
        for p in cjkPunct {
            s = s.replacingOccurrences(of: " \(p)", with: String(p))
            s = s.replacingOccurrences(of: "\(p) ", with: String(p))
        }

        // 中日韩字符之间被插入的空格
        let cjkRange = "\u{4E00}-\u{9FFF}\u{3400}-\u{4DBF}\u{3000}-\u{303F}\u{FF00}-\u{FFEF}"
        if let re = try? NSRegularExpression(pattern: "([\(cjkRange)])\\s+([\(cjkRange)])") {
            var prev = ""
            var guardCount = 0
            while prev != s && guardCount < 8 {
                prev = s
                s = re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "$1$2")
                guardCount += 1
            }
        }

        // 只有口语填充词时才删（避免误伤「那个文件」这类真实语义）
        for filler in ["嗯，", "嗯。", "呃，", "呃。", "啊，", "唔，"] {
            if s.hasPrefix(filler) { s.removeFirst(filler.count) }
        }

        // 识别器会给纯数字/英文也补中文句号（"123。"），去掉它——那不是句子
        let hasCJKNow = containsHan(s)
        if !hasCJKNow {
            while let last = s.last, "。，、；：".contains(last) { s.removeLast() }
        }

        if !keepEndPeriod { s = stripTrailingPeriod(s) }

        // 不再自己补句末标点：端侧识别器对短句不补、长句才补，我们补就是越权（实测：
        // "把这个发给他" → 无句号；"…再考虑一下性能问题" → 自带句号）
        return s
    }

    /// 去掉结尾的中文句号（owner 口径：听写结果不要句号；问号/感叹号有语义，保留）
    static func stripTrailingPeriod(_ input: String) -> String {
        var s = input
        while let last = s.last, last == "。" { s.removeLast() }
        return s
    }

    /// 是否含汉字。不能用 `\p{Han}`：ICU 的 Han 含 Script_Extensions，
    /// 会把「。」「、」这类中文标点也算成汉字（实测 "123。" → true，导致去标点失效）
    static func containsHan(_ s: String) -> Bool {
        s.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value)      // CJK 统一表意文字
            || (0x3400...0x4DBF).contains(scalar.value)   // 扩展 A
            || (0xF900...0xFAFF).contains(scalar.value)   // 兼容表意文字
        }
    }

    /// 静音/纯标点时视为「没听到有效内容」
    static func isEffectivelyEmpty(_ s: String) -> Bool {
        let junk = CharacterSet(charactersIn: "，。、；：？！“”‘’（）《》【】…—～.,;:?!\"'()[]\n\t ").union(.whitespacesAndNewlines)
        return s.trimmingCharacters(in: junk).isEmpty
    }

    // MARK: - 模型润色

    private static let systemPrompt = """
    你是语音听写的纠错器。用户输入是语音识别的原始文本，可能含口误、重复、同音错字、缺标点或错标点。
    规则：
    1. 只输出润色后的最终文本本身。不要解释、不要引号、不要 markdown、不要前缀。
    2. 严格保留原意与信息量，不增删事实，不做扩写或总结。
    3. 必须结合上下文修正明显的同音错别字（例如「语翼」应为「语义」、「耽」应为「但」、「找找一找」应为「找一找」、「A人」应为「AI」），只要它让句子不通顺或意思明显不对；拿不准的不要改。
    4. 去掉口头语（嗯、呃、那个、就是说）与无意义重复。
    5. 修正标点与断句；保持原语言（中文 / 英文 / 中英混说时各自保持）。
    6. 数字必须原样保留；专有名词、代码与技术术语优先采用下方上下文词表里的写法；英文术语明显是识别错字时按常见写法或词表修正（如 asent→agent、gethub→GitHub），不要改写句子的意思。
    7. 若原文已经通顺、没有明显错字，原样返回。
    8. 原文结尾没有标点时不要自行补句号；只有原文是完整的长句子才允许保留句号。
    9. 可参考输入上下文里的当前应用、光标前后文本与历史常用写法判断同音词、专名和句子衔接；只输出本次要插入的文本，不要复述前文或重复后文，不要补写原话没有的事实、数字或承诺。
    """

    /// 常用英文/专名兜底词表：即使 owner 自定义了上下文词，也允许把这几类明显识别错字改对。
    private static let builtinGlossary: [String] = [
        "pp-hub", "pphub", "DSH", "DeepSeek", "tokenhub", "Agent", "GitHub",
        "AI", "skill", "Excel", "Spring Boot", "Claude Code", "OK"
    ]

    /// 上下文词 + 固定替换表 + 内置专名，去重后保持原写法（提示词里给模型看）。
    static func glossary(for cfg: Config) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        let all = cfg.contextualStrings
            + cfg.replacements.keys.sorted()
            + cfg.replacements.values.sorted()
            + builtinGlossary
        for raw in all {
            let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { continue }
            if seen.insert(t.lowercased()).inserted { out.append(t) }
        }
        return out
    }

    /// 把词表拆成小写 ASCII 字母/数字 token，供验收判断「新出现的英文词是不是认识的」。
    static func asciiTokens(_ s: String) -> [String] {
        var out: [String] = []
        var cur = ""
        for ch in s {
            if ch.isASCII && (ch.isLetter || ch.isNumber) {
                cur.append(contentsOf: ch.lowercased())
            } else if !cur.isEmpty {
                out.append(cur)
                cur = ""
            }
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    static func glossaryTokens(for cfg: Config) -> Set<String> {
        Set(glossary(for: cfg).flatMap { asciiTokens($0) })
    }

    /// 模型对短句擅自补句号时，把句号去回去（原文本来没有）
    private static func stripUnwantedPeriod(original: String, polished: String) -> String {
        let endPunct: Set<Character> = ["。", "，", "、", "；", "：", "！", "？"]
        guard let lastOriginal = original.last, !endPunct.contains(lastOriginal),
              let lastPolished = polished.last, lastPolished == "。" ,
              original.count <= 15 else { return polished }
        var t = polished
        while t.last == "。" { t.removeLast() }
        return t
    }

    /// 返回：润色结果；失败或超时则返回规则清洗后的原文
    static func polish(_ raw: String, cfg: Config, key: String?,
                       keepEndPeriod: Bool = false, source: String = "dictation",
                       context: VoiceContext.Snapshot? = nil) async -> (text: String, polished: Bool) {
        let cleaned = quickClean(raw, replacements: cfg.replacements, keepEndPeriod: keepEndPeriod)
        guard cfg.polish, cleaned.count > 1, let key, !key.isEmpty else { return (cleaned, false) }

        let urlStr = cfg.polishBaseURL.hasSuffix("/") ? "\(cfg.polishBaseURL)chat/completions" : "\(cfg.polishBaseURL)/chat/completions"
        guard let url = URL(string: urlStr) else { return (cleaned, false) }
        let terms = glossary(for: cfg)
        var parts: [String] = []
        if !terms.isEmpty {
            parts.append("上下文词表（遇到发音相近的词优先采用这些写法）：\n\(terms.joined(separator: "、"))")
        }
        if let context {
            let block = VoiceContext.promptBlock(context).trimmingCharacters(in: .whitespacesAndNewlines)
            if !block.isEmpty { parts.append(block) }
        }
        parts.append("原始文本：\n\(cleaned)")
        let userContent = parts.joined(separator: "\n\n")

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = cfg.polishTimeout
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")

        // 思考型模型会把 max_tokens 全花在 reasoning_content 上、正文为空：
        // 默认关掉思考（reasoning_effort=none），并留够正文额度
        var body: [String: Any] = [
            "model": cfg.polishModel,
            "temperature": 0.1,
            "max_tokens": max(512, min(4096, cleaned.count * 2 + 256)),
            "stream": false,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userContent]
            ]
        ]
        let effort = cfg.polishReasoningEffort.trimmingCharacters(in: .whitespacesAndNewlines)
        if !effort.isEmpty { body["reasoning_effort"] = effort }
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return (cleaned, false) }
        req.httpBody = data

        let t0 = Date()
        do {
            let (respData, resp) = try await URLSession.shared.data(for: req)
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
                Log.write("polish: HTTP \(code)，降级为规则清洗")
                record(source: source, cleaned: cleaned, candidate: "", accepted: false, reason: "HTTP \(code)", ms: ms)
                return (cleaned, false)
            }
            guard let obj = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
                  let choices = obj["choices"] as? [[String: Any]],
                  let msg = choices.first?["message"] as? [String: Any],
                  let content = msg["content"] as? String else {
                Log.write("polish: 响应结构异常，降级")
                record(source: source, cleaned: cleaned, candidate: "", accepted: false, reason: "响应结构异常", ms: ms)
                return (cleaned, false)
            }
            let finish = choices.first?["finish_reason"] as? String ?? "-"
            let reasoning = (msg["reasoning_content"] as? String)?.count ?? 0
            if content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Log.write("polish: 响应无正文（finish=\(finish)，思考 \(reasoning) 字），保留原文")
                record(source: source, cleaned: cleaned, candidate: "", accepted: false, reason: "空正文 finish=\(finish)", ms: ms)
                return (cleaned, false)
            }
            var out = content.trimmingCharacters(in: .whitespacesAndNewlines)
            // 兜底：模型偶尔自带引号/前缀
            if out.count > 2, let first = out.first, let last = out.last,
               (first == "\"" && last == "\"") || (first == "“" && last == "”") || (first == "「" && last == "」") {
                out = String(out.dropFirst().dropLast())
            }
            if out.isEmpty { return (cleaned, false) }
            out = stripUnwantedPeriod(original: cleaned, polished: out)
            if !keepEndPeriod { out = stripTrailingPeriod(out) }   // 模型补的句号同样去掉
            if let reason = guardReason(original: cleaned, candidate: out, glossary: glossaryTokens(for: cfg)) {
                Log.write("polish: 拒绝改动（\(reason)），保留原文")
                record(source: source, cleaned: cleaned, candidate: out, accepted: false, reason: reason, ms: ms)
                return (cleaned, false)
            }
            Log.write("polish: 完成 \(ms)ms \(cleaned.count)→\(out.count) 字")
            record(source: source, cleaned: cleaned, candidate: out, accepted: true, reason: "", ms: ms)
            return (out, true)
        } catch {
            Log.write("polish: 请求失败 \(error.localizedDescription)，降级为规则清洗")
            record(source: source, cleaned: cleaned, candidate: "", accepted: false, reason: error.localizedDescription, ms: Int(Date().timeIntervalSince(t0) * 1000))
            return (cleaned, false)
        }
    }

    // MARK: - 保守验收

    /// 返回 nil 表示接受；否则返回拒绝原因。宁可保留原文，也不让模型改掉原意。
    static func guardReason(original: String, candidate: String) -> String? {
        let builtin = Set(builtinGlossary.flatMap { asciiTokens($0) })
        return guardReason(original: original, candidate: candidate, glossary: builtin)
    }

    static func guardReason(original: String, candidate: String, glossary: Set<String>) -> String? {
        let a = original.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        if b.isEmpty { return "空结果" }
        if b.count > max(120, a.count * 3 / 2 + 4) { return "篇幅膨胀 \(a.count)→\(b.count)" }
        if a.count >= 8 && b.count < a.count / 2 { return "篇幅过短 \(a.count)→\(b.count)" }
        // 否定词不能被增删：这是最常见的「意思翻转」（例如把「我想让你休息」改成「我不想让你休息」）
        let negA = negationCount(a)
        let negB = negationCount(b)
        if negA != negB { return "否定词数量变化 \(negA)→\(negB)" }
        // 数字必须完全一致；英文字母允许按上下文词表做小范围纠错（忽略大小写与间隔符）
        let digitsA = a.filter { $0.isASCII && $0.isNumber }
        let digitsB = b.filter { $0.isASCII && $0.isNumber }
        if digitsA != digitsB { return "数字被改动" }
        let keyA = asciiKey(a)
        let keyB = asciiKey(b)
        if keyA != keyB {
            let rawTokens = asciiTokens(a)
            let candTokens = asciiTokens(b)
            if candTokens.count < rawTokens.count { return "英文/数字被改动" }
            let rawSet = Set(rawTokens)
            for tok in candTokens where !rawSet.contains(tok) {
                if !glossary.contains(tok) { return "英文/数字被改动" }
            }
            let d = levenshtein(Array(keyA), Array(keyB))
            // 纯中文原文被改写成含英文词（如「皮皮哈吧」→「pp-hub」）时，新词已在词表里就看全句编辑距离兜底；
            // 原文本来就有英文时，按文本长度给整个英文 key 一个上限（长句可同时纠多个词，短句仍收紧）。
            let limit = keyA.isEmpty ? keyB.count : max(3, keyA.count * 3 / 4)
            if d > limit { return "英文改动过大（编辑距离 \(d)）" }
        }
        // 改动幅度设上限：防止模型顺手改写句子（删口头语/改错字远小于这个距离）
        if a.count >= 6 {
            let maxDist = max(2, a.count * 2 / 5)
            let d = levenshtein(Array(a), Array(b))
            if d > maxDist { return "改动过大（编辑距离 \(d) > \(maxDist)）" }
        }
        let meta = ["好的", "以下是", "润色后", "修正后", "原文：", "原文:"]
        if meta.contains(where: { b.hasPrefix($0) }) || b.contains("```") { return "带解释或代码块" }
        if !a.contains("\n") && b.contains("\n") { return "多出换行" }
        return nil
    }

    private static func asciiKey(_ s: String) -> String {
        var out = ""
        for ch in s where ch.isASCII && (ch.isLetter || ch.isNumber) {
            out.append(contentsOf: ch.lowercased())
        }
        return out
    }

    /// 只数真正表示否定的字符；先剔除「识别/区别/特别」这类含否定字但不表否定的常用词。
    private static let nonNegationWords = [
        "识别", "区别", "特别", "分别", "告别", "类别", "级别", "别人", "个别",
        "性别", "鉴别", "辨别", "非常", "未来"
    ]

    private static func negationCount(_ s: String) -> Int {
        var t = s
        for w in nonNegationWords { t = t.replacingOccurrences(of: w, with: "") }
        let neg: Set<Character> = ["不", "没", "别", "未", "无", "非", "勿", "莫"]
        return t.filter { neg.contains($0) }.count
    }

    private static func levenshtein(_ a: [Character], _ b: [Character]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        var cur = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            cur[0] = i
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost)
            }
            swap(&prev, &cur)
        }
        return prev[b.count]
    }

    private static let recordLock = NSLock()

    /// 每次改动（含被拒的候选）都留一份本地账，可对比、可回退；只写本机数据目录
    private static func record(source: String, cleaned: String, candidate: String, accepted: Bool, reason: String, ms: Int) {
        recordLock.lock()
        defer { recordLock.unlock() }
        let obj: [String: Any] = [
            "ts": ISO8601DateFormatter().string(from: Date()),
            "source": source, "ms": ms,
            "raw": cleaned, "candidate": candidate,
            "accepted": accepted, "reason": reason
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let line = String(data: data, encoding: .utf8) else { return }
        let url = Config.dir.appendingPathComponent("polish-log.jsonl")
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        guard let h = try? FileHandle(forWritingTo: url) else { return }
        defer { try? h.close() }
        try? h.seekToEnd()
        try? h.write(contentsOf: Data((line + "\n").utf8))
    }

    // MARK: - 会议纪要

    private static let summarySystemPrompt = """
    你是会议纪要助手。下面是会议语音转写（可能含少量识别错误），请提炼要点，用中文输出。
    规则：
    1. 只输出要点本身，每条一行，以 "- " 开头；总共 3 到 8 条。
    2. 只使用原文里的信息，不编造、不补充原文没有的事实；保留关键数字、人名、结论、待办。
    3. 不逐句复述，不写开场白/结尾/解释/标题。
    4. 如果内容太少或不构成会议，就输出一条忠于原文的要点。
    """

    private static let chunkSystemPrompt = """
    你是会议纪要助手。请把下面这段会议转写提炼为 3 到 6 条中文要点，每条一行、以 "- " 开头。
    只使用原文信息，不编造，不补充原文没有的事实；保留关键数字、人名、决定与待办；不要解释或标题。
    """

    /// 会议要点：短转写一次调用；长转写分块提炼后再合并。失败返回 nil（调用方保留原转写）
    static func summarize(transcript: String, cfg: Config, key: String?) async -> String? {
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let key, !key.isEmpty else { return nil }
        let t0 = Date()
        if text.count <= 3500 {
            guard let out = await chat(system: summarySystemPrompt, user: text, cfg: cfg, key: key, maxTokens: 700) else {
                Log.write("summary: 生成失败（保留原转写）")
                return nil
            }
            let clean = cleanSummary(out)
            guard !clean.isEmpty else { Log.write("summary: 结果为空（保留原转写）"); return nil }
            Log.write("summary: 完成 \(Int(Date().timeIntervalSince(t0) * 1000))ms 输入 \(text.count) 字 → 要点 \(clean.count) 字")
            return clean
        }
        var chunks: [String] = []
        var cur = ""
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let l = String(line)
            if cur.count + l.count + 1 > 3000, !cur.isEmpty {
                chunks.append(cur); cur = ""
            }
            cur += (cur.isEmpty ? "" : "\n") + l
        }
        if !cur.isEmpty { chunks.append(cur) }
        var notes: [String] = []
        for chunk in chunks {
            if let out = await chat(system: chunkSystemPrompt, user: chunk, cfg: cfg, key: key, maxTokens: 500) {
                let c = cleanSummary(out)
                if !c.isEmpty { notes.append(c) }
            }
        }
        guard !notes.isEmpty else { Log.write("summary: 分块提炼全失败（保留原转写）"); return nil }
        let mergedInput = notes.joined(separator: "\n")
        if let final = await chat(system: summarySystemPrompt, user: mergedInput, cfg: cfg, key: key, maxTokens: 700) {
            let clean = cleanSummary(final)
            if !clean.isEmpty {
                Log.write("summary: 完成 \(Int(Date().timeIntervalSince(t0) * 1000))ms 输入 \(text.count) 字（\(chunks.count) 块）→ 要点 \(clean.count) 字")
                return clean
            }
        }
        let fallback = cleanSummary(mergedInput)
        Log.write("summary: 合并失败，使用分块要点（保留原转写）")
        return fallback.isEmpty ? nil : fallback
    }

    private static func cleanSummary(_ raw: String) -> String {
        var s = raw.replacingOccurrences(of: "```", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        var lines = s.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        lines = lines.filter { !$0.hasPrefix("#") && !$0.hasPrefix("会议纪要") && !$0.hasPrefix("要点：") }
        lines = lines.map { line -> String in
            let l = line.replacingOccurrences(of: "•", with: "-").replacingOccurrences(of: "* ", with: "- ")
            if l.hasPrefix("- ") { return l }
            if l.hasPrefix("①") || l.hasPrefix("②") { return "- " + l }
            return l.count <= 80 ? "- " + l : l
        }
        s = lines.joined(separator: "\n")
        return s
    }

    private static func chat(system: String, user: String, cfg: Config, key: String, maxTokens: Int) async -> String? {
        let urlStr = cfg.polishBaseURL.hasSuffix("/") ? "\(cfg.polishBaseURL)chat/completions" : "\(cfg.polishBaseURL)/chat/completions"
        guard let url = URL(string: urlStr) else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = max(cfg.polishTimeout, 15)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        var body: [String: Any] = [
            "model": cfg.polishModel,
            "temperature": 0.2,
            "max_tokens": maxTokens,
            "stream": false,
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": user]
            ]
        ]
        let effort = cfg.polishReasoningEffort.trimmingCharacters(in: .whitespacesAndNewlines)
        if !effort.isEmpty { body["reasoning_effort"] = effort }
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        req.httpBody = data
        do {
            let (respData, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                Log.write("summary: HTTP \((resp as? HTTPURLResponse)?.statusCode ?? -1)")
                return nil
            }
            guard let obj = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
                  let choices = obj["choices"] as? [[String: Any]],
                  let msg = choices.first?["message"] as? [String: Any],
                  let content = msg["content"] as? String else {
                Log.write("summary: 响应结构异常")
                return nil
            }
            let out = content.trimmingCharacters(in: .whitespacesAndNewlines)
            if out.isEmpty {
                Log.write("summary: 响应无正文（finish=\(choices.first?["finish_reason"] as? String ?? "-")）")
                return nil
            }
            return out
        } catch {
            Log.write("summary: 请求失败 \(error.localizedDescription)")
            return nil
        }
    }
}
