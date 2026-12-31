import Foundation

enum MarkdownBlock: Identifiable, Hashable {
    case heading(id: Int, level: Int, text: String)
    case paragraph(id: Int, text: String)
    case bulletItem(id: Int, indent: Int, text: String)
    case taskItem(id: Int, indent: Int, checked: Bool, text: String)
    case numberedItem(id: Int, indent: Int, index: String, text: String)
    case blockquote(id: Int, text: String)
    case codeBlock(id: Int, language: String, code: String)
    case image(id: Int, alt: String, url: String)
    case fileAttachment(id: Int, rawRef: String, filePath: String)
    case table(id: Int, headers: [String], rows: [[String]])
    case divider(id: Int)

    var id: Int {
        switch self {
        case .heading(let id, _, _),
             .paragraph(let id, _),
             .bulletItem(let id, _, _),
             .taskItem(let id, _, _, _),
             .numberedItem(let id, _, _, _),
             .blockquote(let id, _),
             .codeBlock(let id, _, _),
             .image(let id, _, _),
             .fileAttachment(let id, _, _),
             .table(let id, _, _),
             .divider(let id):
            return id
        }
    }

    var isList: Bool {
        switch self {
        case .bulletItem, .taskItem, .numberedItem: return true
        default: return false
        }
    }
}

struct FullscreenTablePayload: Identifiable, Equatable {
    let id = UUID()
    let headers: [String]
    let rows: [[String]]
}

enum MarkdownParser {
    // 跳过行内代码示例与转义的图片语法。
    private static let mdImageRegex = try? NSRegularExpression(pattern: #"(\x60+).*?\1|(?<!\\)!\[([^\]\n]*)\]\(((?:[^()\n]|\([^()\n]*\))+)\)"#)
    private static let imageFileExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "bmp", "heic", "heif", "tif", "tiff"
    ]

    private static let stagedPrefixRegex = try? NSRegularExpression(pattern: #"^web-[0-9a-fA-F]{16}-"#)
    private static func rawBasename(fromFileRef rawRef: String) -> String {
        var s = rawRef.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = s.lowercased()
        if lower.hasPrefix("@file:") {
            s = String(s.dropFirst(6))
        } else if lower.hasPrefix("media:") {
            s = String(s.dropFirst(6))
        } else if lower.hasPrefix("@image:") {
            s = String(s.dropFirst(7))
        }
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.count >= 2 && ((s.hasPrefix("\"") && s.hasSuffix("\"")) || (s.hasPrefix("'") && s.hasSuffix("'"))) {
            s = String(s.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        s = (s.removingPercentEncoding ?? s).replacingOccurrences(of: "\\", with: "/")
        return (s as NSString).lastPathComponent
    }

    // T3 附件已带原文件名，Markdown 引用只需提取路径末段。
    static func displayFilenameForFileRef(_ rawRef: String) -> String {
        let base = rawBasename(fromFileRef: rawRef)
        guard !base.isEmpty else { return rawRef }
        if let regex = stagedPrefixRegex {
            let range = NSRange(location: 0, length: (base as NSString).length)
            let stripped = regex.stringByReplacingMatches(in: base, range: range, withTemplate: "")
            if !stripped.isEmpty {
                return stripped
            }
        }
        return base
    }

    // MARK: - Block Parser (With Inline/Standalone `![alt](MEDIA:/...)` Image Extraction)

    static func parse(_ source: String) -> [MarkdownBlock] {
        let normalized = source.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        var blocks: [MarkdownBlock] = []
        var i = 0
        var nextId = 0

        func makeId() -> Int {
            defer { nextId += 1 }
            return nextId
        }

        func leadingSpaces(_ s: String) -> Int {
            var count = 0
            for ch in s {
                if ch == " " { count += 1 }
                else if ch == "\t" { count += 2 }
                else { break }
            }
            return count
        }

        func isTaskStart(_ trimmed: String) -> (checked: Bool, body: String)? {
            let prefixes: [(String, Bool)] = [
                ("- [ ] ", false), ("* [ ] ", false),
                ("- [x] ", true), ("- [X] ", true),
                ("* [x] ", true), ("* [X] ", true)
            ]
            for (p, checked) in prefixes {
                if trimmed.hasPrefix(p) {
                    return (checked, String(trimmed.dropFirst(p.count)))
                }
            }
            return nil
        }

        func isNumberedStart(_ trimmed: String) -> (index: String, body: String)? {
            guard let dotIdx = trimmed.firstIndex(of: "."), dotIdx > trimmed.startIndex else { return nil }
            let prefix = trimmed[..<dotIdx]
            let rest = trimmed[trimmed.index(after: dotIdx)...]
            guard prefix.count <= 3, prefix.allSatisfy({ $0.isNumber }), rest.first == " " else { return nil }
            return ("\(prefix).", String(rest.dropFirst()))
        }

        func parseStandaloneMediaOrFileRef(_ trimmed: String) -> (rawRef: String, filePath: String, isImage: Bool)? {
            let lower = trimmed.lowercased()
            let rawAfterPrefix: String
            if lower.hasPrefix("@image:") {
                rawAfterPrefix = String(trimmed.dropFirst(7))
            } else if lower.hasPrefix("media:") {
                rawAfterPrefix = String(trimmed.dropFirst(6))
            } else if lower.hasPrefix("@file:") {
                rawAfterPrefix = String(trimmed.dropFirst(6))
            } else {
                return nil
            }
            var path = rawAfterPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
            if path.count >= 2 && ((path.hasPrefix("\"") && path.hasSuffix("\"")) || (path.hasPrefix("'") && path.hasSuffix("'"))) {
                path = String(path.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard !path.isEmpty else { return nil }
            // Standalone file paths never contain sentence-ending Chinese punctuation followed by more prose
            guard !path.contains("\n") else { return nil }
            let ext = (path as NSString).pathExtension.lowercased()
            return (trimmed, path, lower.hasPrefix("@image:") || imageFileExtensions.contains(ext))
        }

        func appendParagraphSplittingImages(_ text: String, firstBlock: (Int, String) -> MarkdownBlock = { .paragraph(id: $0, text: $1) }) {
            guard text.contains("!["), let regex = mdImageRegex else {
                blocks.append(firstBlock(makeId(), text))
                return
            }
            let ns = text as NSString
            let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            var cursor = 0
            for m in matches where m.range(at: 1).location == NSNotFound {
                if m.range.location > cursor {
                    let before = ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !before.isEmpty {
                        blocks.append(cursor == 0 ? firstBlock(makeId(), before) : .paragraph(id: makeId(), text: before))
                    }
                }
                let alt = ns.substring(with: m.range(at: 2))
                var url = ns.substring(with: m.range(at: 3)).trimmingCharacters(in: .whitespacesAndNewlines)
                if url.last == "\"", let title = url.range(of: " \"", options: .backwards) {
                    url = String(url[..<title.lowerBound])
                }
                if url.first == "<" && url.last == ">" { url = String(url.dropFirst().dropLast()) }
                blocks.append(.image(id: makeId(), alt: alt, url: url))
                cursor = m.range.location + m.range.length
            }
            if cursor == 0 {
                blocks.append(firstBlock(makeId(), text))
            } else if cursor < ns.length {
                let after = ns.substring(with: NSRange(location: cursor, length: ns.length - cursor))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !after.isEmpty {
                    blocks.append(.paragraph(id: makeId(), text: after))
                }
            }
        }

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                i += 1
                continue
            }

            // Fenced code block
            if trimmed.hasPrefix("```") {
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                i += 1
                var codeLines: [String] = []
                while i < lines.count && !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    codeLines.append(lines[i])
                    i += 1
                }
                if i < lines.count { i += 1 }
                blocks.append(.codeBlock(id: makeId(), language: lang, code: codeLines.joined(separator: "\n")))
                continue
            }

            // Horizontal rule
            if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                blocks.append(.divider(id: makeId()))
                i += 1
                continue
            }

            // Headings (H1–H4)
            if trimmed.hasPrefix("#") {
                let hashes = trimmed.prefix(while: { $0 == "#" })
                let level = min(4, hashes.count)
                let after = trimmed.dropFirst(hashes.count)
                if after.first == " " {
                    blocks.append(.heading(id: makeId(), level: level, text: String(after.dropFirst())))
                    i += 1
                    continue
                }
            }

            // Table (header + separator row)
            if trimmed.contains("|") && i + 1 < lines.count && isTableSeparator(lines[i + 1]) {
                let headers = splitTableRow(line)
                i += 2
                var rows: [[String]] = []
                while i < lines.count {
                    let rl = lines[i].trimmingCharacters(in: .whitespaces)
                    if rl.isEmpty || !rl.contains("|") { break }
                    rows.append(splitTableRow(rl))
                    i += 1
                }
                blocks.append(.table(id: makeId(), headers: headers, rows: rows))
                continue
            }

            // Blockquote
            if trimmed.hasPrefix("> ") || trimmed == ">" {
                var quoteLines: [String] = []
                while i < lines.count {
                    let ql = lines[i].trimmingCharacters(in: .whitespaces)
                    if ql.hasPrefix("> ") {
                        quoteLines.append(String(ql.dropFirst(2)))
                    } else if ql == ">" {
                        quoteLines.append("")
                    } else {
                        break
                    }
                    i += 1
                }
                blocks.append(.blockquote(id: makeId(), text: quoteLines.joined(separator: "\n")))
                continue
            }

            // Task list item (`- [ ]` / `- [x]`)
            if let task = isTaskStart(trimmed) {
                let indent = leadingSpaces(line) / 2
                appendParagraphSplittingImages(task.body) { .taskItem(id: $0, indent: indent, checked: task.checked, text: $1) }
                i += 1
                continue
            }

            // Bullet item (supports nested indentation)
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("• ") {
                let indent = leadingSpaces(line) / 2
                let body = String(trimmed.dropFirst(2))
                appendParagraphSplittingImages(body) { .bulletItem(id: $0, indent: indent, text: $1) }
                i += 1
                continue
            }

            // Numbered item
            if let num = isNumberedStart(trimmed) {
                let indent = leadingSpaces(line) / 2
                appendParagraphSplittingImages(num.body) { .numberedItem(id: $0, indent: indent, index: num.index, text: $1) }
                i += 1
                continue
            }

            // Standalone `MEDIA:/path/to/file.pptx` or `@file:/path/to/file.pdf` line -> direct clickable file card (or image)
            if let ref = parseStandaloneMediaOrFileRef(trimmed) {
                if ref.isImage {
                    let fname = (ref.filePath as NSString).lastPathComponent
                    blocks.append(.image(id: makeId(), alt: fname, url: ref.rawRef))
                } else {
                    blocks.append(.fileAttachment(id: makeId(), rawRef: ref.rawRef, filePath: ref.filePath))
                }
                i += 1
                continue
            }

            // Paragraph (collect consecutive plain lines, splitting out any `![alt](url)` image blocks)
            var paraLines: [String] = [line]
            i += 1
            while i < lines.count {
                let nextTrim = lines[i].trimmingCharacters(in: .whitespaces)
                if nextTrim.isEmpty || nextTrim.hasPrefix("```") || nextTrim.hasPrefix("#")
                    || isTaskStart(nextTrim) != nil
                    || nextTrim.hasPrefix("- ") || nextTrim.hasPrefix("* ") || nextTrim.hasPrefix("• ")
                    || nextTrim.hasPrefix("> ") || nextTrim == "---" || nextTrim == "***" || nextTrim == "___"
                    || isNumberedStart(nextTrim) != nil
                    || parseStandaloneMediaOrFileRef(nextTrim) != nil {
                    break
                }
                if nextTrim.contains("|") && i + 1 < lines.count && isTableSeparator(lines[i + 1]) {
                    break
                }
                paraLines.append(lines[i])
                i += 1
            }
            appendParagraphSplittingImages(paraLines.joined(separator: "\n"))
        }

        return blocks
    }

    private static func isTableSeparator(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard t.contains("-") && t.contains("|") else { return false }
        let allowed = CharacterSet(charactersIn: "|-: ")
        return t.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private static func splitTableRow(_ line: String) -> [String] {
        var t = line.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("|") { t.removeFirst() }
        if t.hasSuffix("|") { t.removeLast() }
        return t.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }
}
