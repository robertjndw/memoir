import Foundation

/// Reads a JSON object out of what a model wrote, including while it is still writing.
nonisolated enum PartialJSON {
    /// The first JSON object in `text`. When the text stops in the middle of it, the object
    /// as far as it goes: everything up to the last value that was written out.
    static func object(in text: String) -> [String: Any]? {
        guard let start = text.firstIndex(of: "{") else { return nil }
        let characters = Array(text[start...])
        var closers: [Character] = []
        var inString = false
        var escaped = false
        /// Every comma outside a string: a place the text can be cut and closed.
        var cuts: [(end: Int, closers: [Character])] = []

        for (offset, character) in characters.enumerated() {
            if inString {
                if escaped {
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    inString = false
                }
                continue
            }
            switch character {
            case "\"": inString = true
            case "{": closers.append("}")
            case "[": closers.append("]")
            case "}", "]":
                if closers.last == character { closers.removeLast() }
                // Whatever follows the object (a remark, a closing code fence) is not part of it.
                if closers.isEmpty { return parse(String(characters[...offset])) }
            case ",": cuts.append((offset, closers))
            default: break
            }
        }

        var head = String(characters)
        if inString {
            if escaped { head.removeLast() }
            if let unicode = head.range(of: #"\\u[0-9a-fA-F]{0,3}$"#, options: .regularExpression) {
                head.removeSubrange(unicode)
            }
            head.append("\"")
        }
        if let object = parse(head + String(closers.reversed())) { return object }
        // The text ends in something that cannot be closed as it is: a key without its value,
        // half a literal. Fall back to the last few complete values.
        for cut in cuts.suffix(3).reversed() {
            if let object = parse(String(characters[..<cut.end]) + String(cut.closers.reversed())) { return object }
        }
        return nil
    }

    private static func parse(_ text: String) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
    }
}

nonisolated extension MeetingSummary {
    /// A summary from the JSON a model without guided generation wrote. Lenient on purpose:
    /// missing keys, snake case and action items written as plain strings all still read.
    init?(json text: String) {
        guard let object = PartialJSON.object(in: ChatCompletions.visibleText(text)) else { return nil }
        func string(_ keys: String...) -> String {
            keys.lazy.compactMap { object[$0] as? String }.first ?? ""
        }
        func list(_ keys: String...) -> [Any] {
            keys.lazy.compactMap { object[$0] as? [Any] }.first ?? []
        }
        let items: [(task: String, owner: String?)] = list("actionItems", "action_items").compactMap { item in
            if let task = item as? String { return (task, nil) }
            guard let item = item as? [String: Any], let task = item["task"] as? String else { return nil }
            return (task, item["owner"] as? String)
        }
        self = .cleaned(
            title: string("title"),
            overview: string("overview"),
            keyPoints: list("keyPoints", "key_points").compactMap { $0 as? String },
            decisions: list("decisions").compactMap { $0 as? String },
            actionItems: items,
            document: object["document"] as? String
        )
    }

    var isBlank: Bool {
        title.isEmpty && overview.isEmpty && keyPoints.isEmpty && decisions.isEmpty && actionItems.isEmpty
            && (document ?? "").isEmpty
    }
}
