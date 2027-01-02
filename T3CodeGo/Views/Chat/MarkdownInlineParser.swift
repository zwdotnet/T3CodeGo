import AgentAppCore
import Foundation
import T3ClientCore

extension MarkdownParser {
    private static let cjkBoldRegex = try? NSRegularExpression(pattern: #"\*\*([^\*\n]+?)\*\*"#)
    private static let brRegex = try? NSRegularExpression(pattern: #"(?i)<br\s*/?>"#)
    private static let mdLinkRegex = try? NSRegularExpression(pattern: #"(?<!!)\[([^\]\n]+)\]\(((?:[^()\n]|\([^()\n]*\))+)\)"#)
    /// Matches `https://...`, `http://...`, `MEDIA:/...`, and `@file:...` (including balanced parentheses
    /// like `(6)`, balanced brackets like `[终稿]`, and quoted `@file:"/path with spaces/a (1).pptx"`).
    private static let bareURLRegex = try? NSRegularExpression(
        pattern: #"(?:(?i:@file):"[^"\n]+"|(?:https?://|(?i:t3-thread)://|(?i:MEDIA):/|(?i:@file):)(?:[^\s<>'"，。！？；：、()\[\]]+|\([^\s<>'"，。！？；：、()]*\)|\[[^\s<>'"，。！？；：、\[\]]*\])+)"#
    )
    // MARK: - Inline Normalization & Parsing

    /// 文件链接在 App 内携带路径，用户点击时按当前会话签票。绝不交给手机的文件系统。
    static func linkTarget(_ raw: String, context: LinkContext) -> URL? {
        var target = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if target.last == "\"", let title = target.range(of: " \"", options: .backwards) {
            target = String(target[..<title.lowerBound])
        }
        if target.first == "<" && target.last == ">" { target = String(target.dropFirst().dropLast()) }
        let lower = target.lowercased()
        let desktopPath = target.dropFirst().hasPrefix(":/") || target.dropFirst().hasPrefix(":\\") ||
            ["media:", "file://", "@file:", "@image:", "sandbox:"].contains(where: lower.hasPrefix)
        guard context.sessionId != nil, !target.hasPrefix("//"), !target.hasPrefix("#"), !target.isEmpty else {
            return LinkResolver.resolve(target, context: context)
        }
        if !desktopPath, let resolved = LinkResolver.resolve(target, context: context) { return resolved }
        guard desktopPath || target.contains("/") || target.contains("\\") || target.contains(".") else { return nil }
        var components = URLComponents()
        components.scheme = "t3file"
        components.host = "thread"
        components.queryItems = [URLQueryItem(name: "path", value: target)]
        return components.url
    }

    static func threadFilePath(_ url: URL) -> String? {
        guard url.scheme == "t3file", url.host == "thread",
              let target = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "path" })?.value,
              case .file(let path) = try? ChatImageSource(target) else { return nil }
        return path
    }

    static func replaceLineBreaks(_ input: String) -> String {
        guard input.contains("<"), let regex = brRegex else { return input }
        let range = NSRange(input.startIndex..., in: input)
        return regex.stringByReplacingMatches(in: input, range: range, withTemplate: "\n")
    }

    static func parseInlineAttributed(_ cleaned: String, linkContext: LinkContext) -> AttributedString? {
        let normalizedLinks = normalizeMarkdownLinks(cleaned, linkContext: linkContext)
        let prepared = prepareInlineMarkdown(normalizedLinks)
        guard var attr = try? AttributedString(
            markdown: prepared,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace
            )
        ) else {
            return nil
        }
        // Rewrite any surviving `MEDIA:` / relative / unencoded link into a real HTTP(S) URL
        let existingLinks = attr.runs.compactMap { run -> (Range<AttributedString.Index>, URL)? in
            guard let url = run.link else { return nil }
            return (run.range, url)
        }
        for (range, url) in existingLinks {
            if let resolved = linkTarget(url.absoluteString, context: linkContext) {
                attr[range].link = resolved
            }
        }
        applyFallbackCJKInlineEmphasis(&attr)
        applyBareURLDetection(&attr, linkContext: linkContext)
        return attr
    }

    /// Rewrites `[label](MEDIA:/...)`, relative `/api/...`, bare `192.168.x.x:...`, and CJK/space URLs
    /// before CommonMark parsing so every intranet & gateway download link opens reliably on tap.
    static func normalizeMarkdownLinks(_ input: String, linkContext: LinkContext) -> String {
        guard input.contains("]("), let regex = mdLinkRegex else { return input }
        let ns = input as NSString
        let matches = regex.matches(in: input, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return input }
        let mutable = NSMutableString(string: input)
        for match in matches.reversed() {
            guard match.numberOfRanges == 3 else { continue }
            let urlRange = match.range(at: 2)
            let rawTarget = ns.substring(with: urlRange)
            if let resolved = linkTarget(rawTarget, context: linkContext) {
                let replacement = resolved.absoluteString.replacingOccurrences(of: "(", with: "%28")
                    .replacingOccurrences(of: ")", with: "%29")
                if replacement != rawTarget {
                    mutable.replaceCharacters(in: urlRange, with: replacement)
                }
            }
        }
        return mutable as String
    }

    /// Auto-linkifies bare `http://`, `https://`, `MEDIA:/...`, and `@file:...` strings outside code spans.
    static func applyBareURLDetection(_ attr: inout AttributedString, linkContext: LinkContext) {
        let plain = String(attr.characters)
        guard plain.contains("://")
            || plain.localizedCaseInsensitiveContains("media:/")
            || plain.localizedCaseInsensitiveContains("@file:"),
              let regex = bareURLRegex else { return }
        let ns = plain as NSString
        let matches = regex.matches(in: plain, range: NSRange(location: 0, length: ns.length))
        for match in matches {
            guard let strRange = Range(match.range, in: plain) else { continue }
            let rawCandidate = String(plain[strRange])
            guard let resolved = linkTarget(rawCandidate, context: linkContext) else { continue }
            var trimmedLen = rawCandidate.count
            while trimmedLen > 0 {
                let sub = String(rawCandidate.prefix(trimmedLen))
                if LinkResolver.resolve(sub, context: linkContext)?.absoluteString == resolved.absoluteString {
                    let prev = trimmedLen - 1
                    if prev > 0, let prevResolved = LinkResolver.resolve(String(rawCandidate.prefix(prev)), context: linkContext),
                       prevResolved.absoluteString == resolved.absoluteString {
                        trimmedLen = prev
                        continue
                    }
                    break
                }
                break
            }
            let startOff = plain.distance(from: plain.startIndex, to: strRange.lowerBound)
            let endOff = startOff + trimmedLen
            let attrStart = attr.index(attr.startIndex, offsetByCharacters: startOff)
            let attrEnd = attr.index(attr.startIndex, offsetByCharacters: endOff)
            let alreadyCodeOrLink = attr[attrStart..<attrEnd].runs.contains {
                $0.inlinePresentationIntent?.contains(.code) == true || $0.link != nil
            }
            if !alreadyCodeOrLink {
                attr[attrStart..<attrEnd].link = resolved
            }
        }
    }

    /// Wraps single-backtick inline code spans with Narrow No-Break Space (`U+202F`) for clean pill breathing room,
    /// while properly skipping backslash-escaped backticks (`\``) and multi-backtick spans (`` ``...`` ``).
    static func prepareInlineMarkdown(_ input: String) -> String {
        guard input.contains("`") else { return input }
        let chars = Array(input)
        let n = chars.count
        var result = ""
        result.reserveCapacity(n + 16)
        var i = 0

        while i < n {
            if chars[i] == "\\" && i + 1 < n {
                result.append(chars[i])
                result.append(chars[i + 1])
                i += 2
                continue
            }

            if chars[i] == "`" {
                let tickStart = i
                while i < n && chars[i] == "`" { i += 1 }
                let tickCount = i - tickStart

                var scan = i
                var matchStart: Int? = nil
                while scan < n {
                    if chars[scan] == "`" {
                        let runStart = scan
                        while scan < n && chars[scan] == "`" { scan += 1 }
                        if scan - runStart == tickCount {
                            matchStart = runStart
                            break
                        }
                    } else {
                        scan += 1
                    }
                }

                if let closeStart = matchStart, closeStart > i {
                    let inner = chars[i..<closeStart]
                    let hasNewline = inner.contains("\n")
                    if tickCount == 1 && !hasNewline {
                        result.append("`\u{202F}")
                        result.append(contentsOf: inner)
                        result.append("\u{202F}`")
                    } else {
                        result.append(contentsOf: chars[tickStart..<(closeStart + tickCount)])
                    }
                    i = closeStart + tickCount
                    continue
                } else {
                    result.append(contentsOf: chars[tickStart..<i])
                    continue
                }
            }

            result.append(chars[i])
            i += 1
        }
        return result
    }

    static func applyFallbackCJKInlineEmphasis(_ attr: inout AttributedString) {
        let plain = String(attr.characters)
        guard plain.contains("**"), let regex = cjkBoldRegex else { return }
        let ns = plain as NSString
        let matches = regex.matches(in: plain, range: NSRange(location: 0, length: ns.length))
        for match in matches.reversed() {
            guard match.numberOfRanges == 2,
                  let fullRange = Range(match.range, in: plain),
                  let innerRange = Range(match.range(at: 1), in: plain) else {
                continue
            }
            let fullStartOff = plain.distance(from: plain.startIndex, to: fullRange.lowerBound)
            let fullEndOff = plain.distance(from: plain.startIndex, to: fullRange.upperBound)
            let innerStartOff = plain.distance(from: plain.startIndex, to: innerRange.lowerBound)
            let innerEndOff = plain.distance(from: plain.startIndex, to: innerRange.upperBound)
            let attrFullStart = attr.index(attr.startIndex, offsetByCharacters: fullStartOff)
            let attrFullEnd = attr.index(attr.startIndex, offsetByCharacters: fullEndOff)
            let attrInnerStart = attr.index(attr.startIndex, offsetByCharacters: innerStartOff)
            let attrInnerEnd = attr.index(attr.startIndex, offsetByCharacters: innerEndOff)
            let delimiters = [attrFullStart..<attrInnerStart, attrInnerEnd..<attrFullEnd]
            if delimiters.contains(where: { attr[$0].inlinePresentationIntent?.contains(.code) == true }) { continue }
            var inner = AttributedString(attr[attrInnerStart..<attrInnerEnd])
            for run in inner.runs {
                var intent = run.inlinePresentationIntent ?? []
                intent.insert(.stronglyEmphasized)
                inner[run.range].inlinePresentationIntent = intent
            }
            attr.replaceSubrange(attrFullStart..<attrFullEnd, with: inner)
        }
    }
}
