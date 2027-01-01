import Foundation

public struct ReviewTurn: Identifiable, Hashable, Sendable {
    public let id: RunID
    public let number: Int
    public let endedAt: String?
    public let available: Bool
}

extension ReviewProjection.Answer {
    func turns(for target: ReviewTarget) throws -> [ReviewTurn] {
        guard thread.id == target.scope.threadId, thread.projectId == target.projectID,
              thread.worktreePath == target.worktreePath, thread.branch == target.branch,
              runs.allSatisfy({ $0.threadId == thread.id }),
              checkpoints.allSatisfy({ $0.threadId == thread.id }) else { throw T3Error.reviewChanged }
        let settled = runs.filter { ["completed", "interrupted", "cancelled", "failed"].contains($0.status) }
        var byRun: [RunID: ThreadRun] = [:]
        for run in settled { byRun[run.id] = run }
        var turns: [Int: ReviewTurn] = [:]
        var seen = Set<RunID>()
        for checkpoint in checkpoints {
            guard let number = checkpoint.appRunOrdinal, number > 0,
                  let id = checkpoint.runId, let run = byRun[id] else { continue }
            guard turns[number] == nil, seen.insert(id).inserted else { throw T3Error.invalidResponse }
            // 非 Git 根目录的 missing 检查点仍可能带有受跟踪仓库的补丁。
            let available = checkpoint.status == "ready" || checkpoint.status == "missing"
            turns[number] = ReviewTurn(id: id, number: number, endedAt: run.completedAt, available: available)
        }
        return turns.values.sorted { $0.number > $1.number }
    }
}

public struct ReviewDirectory: ReviewAnswer {
    public struct Entry: Decodable, Identifiable, Sendable {
        public enum Kind: String, Decodable, Sendable { case file, directory }
        public let path: String
        public let kind: Kind
        public let ignored: Bool?
        public var id: String { path }
        public var name: String { String(path.split(separator: "/").last ?? "") }
    }
    public let entries: [Entry]
    public let truncated: Bool
}

public struct ReviewFile: ReviewAnswer {
    public let relativePath: String
    public let contents: String
    public let byteLength: Int
    public let truncated: Bool
    public let readOnly: Bool?
}

public struct ReviewLocation: Hashable, Identifiable, Sendable {
    public let name: String
    public let cwd: String
    public let repositoryPath: String
    public let primary: Bool
    public var id: String { cwd }

    // 电脑路径可能属于 Windows，不能用手机上的 URL 标准化远端盘符、大小写或目录。
    static func same(_ left: String?, _ right: String?) -> Bool {
        guard let left, let right else { return left == right }
        func normalized(_ path: String) -> String {
            if path.dropFirst().hasPrefix(":") || path.hasPrefix("\\\\") {
                return path.replacingOccurrences(of: "\\", with: "/").lowercased()
            }
            return path
        }
        return normalized(left).utf8.elementsEqual(normalized(right).utf8)
    }

    static func relative(_ path: String) -> Bool {
        guard !path.isEmpty, !path.contains("\0"), !path.contains("\\"),
              !path.dropFirst().hasPrefix(":") else { return false }
        return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && $0 != "." && $0 != ".."
        }
    }
}

public struct ReviewPatch: Sendable {
    public struct File: Sendable, Identifiable {
        public let id: Int
        public let repository: String?
        public let repositoryPath: String?
        public let path: String
        public let previousPath: String?
        public let insertions: Int
        public let deletions: Int
        public let text: String
        public let removed: Bool
        public let clipped: Bool
        public var canOpen: Bool { !removed && ReviewLocation.relative(path) }
    }
    public private(set) var files: [File] = []
    public private(set) var truncated = false
    public var insertions: Int { files.reduce(0) { $0 + $1.insertions } }
    public var deletions: Int { files.reduce(0) { $0 + $1.deletions } }

    init(checkpoint: CheckpointPatch, target: ReviewTarget, turn: ReviewTurn, full: Bool) throws {
        guard checkpoint.threadId == target.scope.threadId, checkpoint.toTurnCount == turn.number,
              checkpoint.fromTurnCount == (full ? 0 : turn.number - 1) else { throw T3Error.reviewChanged }
        append(checkpoint.diff)
        for repository in checkpoint.repositories ?? [] {
            append(repository.diff, repository: repository.name, root: repository.repositoryPath)
        }
    }

    init(working: WorkingPatch.Answer, cwd: String, path: String) throws {
        guard ReviewLocation.same(working.cwd, cwd) else { throw T3Error.reviewChanged }
        truncated = working.incomplete == true
        for source in working.sources where source.kind == "working-tree" {
            truncated = truncated || source.truncated
            append(source.diff)
        }
        guard !files.isEmpty, files.allSatisfy({ $0.path == path || $0.previousPath == path }) else {
            throw T3Error.reviewChanged
        }
    }

    private mutating func append(_ diff: String, repository: String? = nil, root: String? = nil) {
        guard !diff.isEmpty else { return }
        let normalized = diff.replacingOccurrences(of: "\r\n", with: "\n")
        var remaining = normalized[...]
        if remaining.hasSuffix("\n\n[truncated]") {
            remaining = remaining.dropLast("\n\n[truncated]".count)
            truncated = true
        }
        // 只切分文件边界。大补丁统计完整已返回区间，限制每个文件送入 SwiftUI 的行数与字节。
        while !remaining.isEmpty {
            let end = remaining.range(of: "\ndiff --git ")?.lowerBound ?? remaining.endIndex
            let patch = remaining[..<end]
            let file = File(id: files.count, repository: repository, root: root, patch: patch)
            truncated = truncated || file.clipped
            files.append(file)
            if end == remaining.endIndex { break }
            remaining = remaining[remaining.index(after: end)...]
        }
    }
}

private extension ReviewPatch.File {
    init(id: Int, repository: String?, root: String?, patch: Substring) {
        self.id = id
        self.repository = repository
        repositoryPath = root
        var old: String?
        var new: String?
        var added = 0
        var deleted = 0
        var inHunk = false
        var deletion = false
        var preview = ""
        var lineCount = 0
        var limited = false
        for line in patch.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            lineCount += 1
            if !limited, lineCount <= 800, preview.utf8.count + line.utf8.count <= 98_304, line.utf8.count <= 8192 {
                if lineCount > 1 { preview.append("\n") }
                preview.append(contentsOf: line)
            } else { limited = true }
            if line.hasPrefix("@@") { inHunk = true; continue }
            if inHunk {
                if line.first == "+" { added += 1 }
                if line.first == "-" { deleted += 1 }
            } else if line.hasPrefix("diff --git ") {
                let paths = line.dropFirst(11)
                if let separator = paths.range(of: " b/") ?? paths.range(of: " \"b/") {
                    old = Self.path(paths[..<separator.lowerBound])
                    new = Self.path(paths[paths.index(after: separator.lowerBound)...])
                }
            } else if line.hasPrefix("rename from ") { old = Self.unquote(line.dropFirst(12)) }
            else if line.hasPrefix("rename to ") { new = Self.unquote(line.dropFirst(10)) }
            else if line.hasPrefix("--- ") { old = Self.path(line.dropFirst(4)) }
            else if line.hasPrefix("+++ ") {
                new = Self.path(line.dropFirst(4))
                deletion = new == nil
            } else if line.hasPrefix("deleted file mode ") { deletion = true }
        }
        path = new ?? old ?? ""
        previousPath = old == new ? nil : old
        insertions = added
        deletions = deleted
        text = preview
        clipped = limited
        removed = deletion
    }

    static func path(_ raw: Substring) -> String? {
        let value = unquote(raw.prefix { $0 != "\t" })
        if value == "/dev/null" { return nil }
        return value.hasPrefix("a/") || value.hasPrefix("b/") ? String(value.dropFirst(2)) : value
    }

    // Git core.quotePath 用八进制转义 UTF-8 字节，先还原字节再解码中文。
    static func unquote(_ raw: Substring) -> String {
        guard raw.count >= 2, raw.first == "\"", raw.last == "\"" else { return String(raw) }
        var bytes = raw.dropFirst().dropLast().utf8[...]
        var output: [UInt8] = []
        while let byte = bytes.popFirst() {
            guard byte == 92, let next = bytes.popFirst() else { output.append(byte); continue }
            if (48...51).contains(next), let a = bytes.first, (48...55).contains(a),
               let b = bytes.dropFirst().first, (48...55).contains(b) {
                output.append((next - 48) * 64 + (a - 48) * 8 + (b - 48))
                bytes = bytes.dropFirst(2)
            } else {
                let escapes: [UInt8: UInt8] = [97: 7, 98: 8, 116: 9, 110: 10, 118: 11, 102: 12, 114: 13]
                output.append(escapes[next] ?? next)
            }
        }
        return String(decoding: output, as: UTF8.self)
    }
}
