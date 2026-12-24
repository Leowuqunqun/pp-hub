import Cocoa
import ApplicationServices

/// 听写联想上下文：只在本机采集，截断后作为润色提示交给现有模型。
/// 只取当前聚焦输入框光标前后各一小段文字 + 本机历史中高频的英文写法；内容不写日志。
enum VoiceContext {

    struct Snapshot: Sendable {
        let app: String
        let role: String
        let before: String
        let after: String
        let historyTerms: [String]
    }

    static let maxBefore = 80
    static let maxAfter = 40

    /// 采集当前应用、聚焦控件、光标前后文本与本机历史常用词；安全输入框直接跳过文本。
    static func capture() -> Snapshot? {
        let app = NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
        var role = ""
        var before = ""
        var after = ""
        if let el = Injector.focusedElement(), !Injector.isSecureField(el) {
            role = axString(el, kAXRoleAttribute) ?? ""
            if let text = axString(el, kAXValueAttribute),
               let range = Injector.caretLocation(el),
               range.location != NSNotFound {
                let ns = text as NSString
                let loc = max(0, min(range.location, ns.length))
                let beforeStart = max(0, loc - maxBefore)
                let beforeRaw = ns.substring(with: NSRange(location: beforeStart, length: loc - beforeStart))
                let afterLen = min(maxAfter, ns.length - loc)
                let afterRaw = ns.substring(with: NSRange(location: loc, length: afterLen))
                before = compact(beforeRaw, limit: maxBefore, suffix: true)
                after = compact(afterRaw, limit: maxAfter, suffix: false)
            }
        }
        let terms = historyTerms()
        if app.isEmpty && before.isEmpty && after.isEmpty && terms.isEmpty { return nil }
        return Snapshot(app: app, role: role, before: before, after: after, historyTerms: terms)
    }

    /// 给模型看的上下文块；为空表示没有可用上下文。
    static func promptBlock(_ snap: Snapshot) -> String {
        var lines: [String] = []
        if !snap.app.isEmpty { lines.append("当前应用：\(snap.app)") }
        if !snap.before.isEmpty { lines.append("光标前文（只用于消歧和衔接，不要复述）：\(snap.before)") }
        if !snap.after.isEmpty { lines.append("光标后文（只用于判断衔接，不要重复输出）：\(snap.after)") }
        if !snap.historyTerms.isEmpty {
            lines.append("本机历史常用写法（优先采用）：\(snap.historyTerms.joined(separator: "、"))")
        }
        guard !lines.isEmpty else { return "" }
        return "输入上下文：\n" + lines.joined(separator: "\n") + "\n\n"
    }

    /// 从本机 polish-log 的已接受候选里取高频英文写法；不发送整句历史。
    static func historyTerms(limit: Int = 12) -> [String] {
        let url = Config.dir.appendingPathComponent("polish-log.jsonl")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        var counts: [String: Int] = [:]
        var display: [String: String] = [:]
        for line in text.split(separator: "\n").suffix(200) {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (obj["accepted"] as? Bool) == true,
                  let cand = obj["candidate"] as? String else { continue }
            for tok in asciiWords(cand) {
                let k = tok.lowercased()
                guard k.count >= 2, k.count <= 24 else { continue }
                counts[k, default: 0] += 1
                display[k] = tok
            }
        }
        let stop: Set<String> = [
            "the", "and", "for", "that", "with", "this", "you", "are", "but", "not",
            "have", "from", "was", "will", "can", "all", "out", "one", "its", "ok", "yes"
        ]
        let sorted = counts
            .filter { $0.value >= 2 && !stop.contains($0.key) }
            .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
        return sorted.prefix(limit).map { display[$0.key] ?? $0.key }
    }

    private static func axString(_ el: AXUIElement, _ attr: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &value) == .success,
              let value else { return nil }
        return value as? String
    }

    private static func compact(_ s: String, limit: Int, suffix: Bool) -> String {
        let collapsed = s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard collapsed.count > limit else { return collapsed }
        return suffix ? String(collapsed.suffix(limit)) : String(collapsed.prefix(limit))
    }

    private static func asciiWords(_ s: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: "[A-Za-z][A-Za-z0-9-]{1,23}") else { return [] }
        let ns = s as NSString
        return re.matches(in: s, range: NSRange(location: 0, length: ns.length))
            .map { ns.substring(with: $0.range).trimmingCharacters(in: CharacterSet(charactersIn: "-")) }
            .filter { !$0.isEmpty }
    }
}
