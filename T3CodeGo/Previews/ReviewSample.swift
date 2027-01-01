#if DEBUG && targetEnvironment(simulator)
import Foundation
@testable import T3ClientCore

/// 截图只走合成的只读响应。复用正式的检查点选择、路径核对和提交前确认页。
struct ReviewSample: ReviewTransport {
    static let shell = #"""
    {"snapshotSequence":20,"projects":[{"id":"p","title":"图像工作室","workspaceRoot":"/workspace/Studio"}],
     "threads":[{"id":"t","projectId":"p","title":"山景插画","status":"idle","branch":"main",
       "updatedAt":"2026-08-01T07:30:00Z","modelSelection":{"instanceId":"local","model":"studio-code"}}],
     "archivedThreads":[]}
    """#

    static func session(_ target: ReviewTarget) -> ReviewSession {
        ReviewSession(target: target, epoch: UUID(), transport: ReviewSample())
    }

    func reviewShell(target: ReviewTarget, epoch: UUID, writing: Bool) async throws -> ShellSnapshot {
        throw T3Error.gitDenied
    }

    func reviewRPC<R: ReviewRequest>(_ request: R, target: ReviewTarget, epoch: UUID) async throws -> R.Answer {
        let value: [String: Any]
        let root = target.cwd
        let other = "/worktrees/Studio/export"
        let file = "界面/预览.swift"
        let patch = """
        diff --git a/界面/预览.swift b/界面/预览.swift
        --- a/界面/预览.swift
        +++ b/界面/预览.swift
        @@ -1,3 +1,5 @@
         struct Preview {
        -    let width = 320
        +    let width = 480
        +    let height = 240
        +    let scale = 2
         }
        """
        let instructions = """
        diff --git a/说明.md b/说明.md
        --- a/说明.md
        +++ b/说明.md
        @@ -1 +1,2 @@
         # 导出预览
        +使用两倍分辨率保存图片。
        """
        switch request {
        case is ReviewProjection:
            value = ["thread": ["id": "t", "projectId": "p", "title": "山景插画", "branch": "main"],
                     "runs": [["id": "preview-1", "threadId": "t", "ordinal": 1, "status": "completed"],
                              ["id": "preview-2", "threadId": "t", "ordinal": 2, "status": "completed"]],
                     "checkpoints": [["threadId": "t", "runId": "preview-1", "appRunOrdinal": 1, "status": "ready"],
                                     ["threadId": "t", "runId": "preview-2", "appRunOrdinal": 2, "status": "ready"]]]
        case let turn as TurnPatch:
            value = ["threadId": "t", "fromTurnCount": turn.fromTurnCount, "toTurnCount": turn.toTurnCount,
                     "diff": turn.toTurnCount == 2 ? patch : instructions]
        case is ThreadPatch:
            value = ["threadId": "t", "fromTurnCount": 0, "toTurnCount": 2, "diff": patch + "\n" + instructions]
        case is ReviewFolders:
            value = ["folders": [["name": "导出工具", "path": root + "/Tools", "state": "git"]]]
        case let list as ListReviewFiles:
            let rows = list.directoryPath == nil ? [["kind": "directory", "path": "界面"], ["kind": "file", "path": "说明.md"],
                                                    ["kind": "file", "path": "渲染日志.txt"]] : [["kind": "file", "path": file]]
            value = ["entries": rows, "truncated": false]
        case let read as ReadReviewFile:
            let large = read.relativePath == "渲染日志.txt"
            let content = large ? "[预览] 开始计算画布尺寸\n[画布] 480 × 240 pt\n[导出] 缩放比例 2\n[导出] 已保存预览图" :
                (read.relativePath == file ? "struct Preview {\n    let width = 480\n    let height = 240\n    let scale = 2\n}" : "# 导出预览\n使用两倍分辨率保存图片。")
            value = ["relativePath": read.relativePath, "contents": content, "truncated": large,
                     "byteLength": large ? 6_000_000 : content.utf8.count]
        case let status as RefreshGit:
            let dirty = status.cwd == root
            let changes: [[String: Any]] = dirty ? [["path": file, "insertions": 3, "deletions": 1]] : []
            let tree: [String: Any] = ["files": changes, "rootPath": status.cwd, "insertions": dirty ? 3 : 0, "deletions": dirty ? 1 : 0]
            value = ["isRepo": true, "hasWorkingTreeChanges": dirty, "refName": status.cwd == other ? "feature/export" : "main",
                     "workingTree": tree, "headSha": "913a38218bd", "refsDigest": "preview", "aheadCount": 1,
                     "behindCount": 0, "hasUpstream": true]
        case let list as ListGitRefs:
            let refs: [[String: Any]] = [
                ["name": "main", "current": true, "isDefault": true, "worktreePath": list.cwd],
                ["name": "feature/export", "current": false, "isDefault": false, "worktreePath": other],
                ["name": "release", "current": false, "isDefault": false]
            ]
            value = ["isRepo": true, "isAtRepositoryRoot": true, "refs": refs, "totalCount": refs.count]
        case let preview as WorkingPatch:
            value = ["cwd": preview.cwd, "sources": [["kind": "working-tree", "diff": patch, "truncated": false]]]
        case is WorktreeThreads: value = ["threadIds": []]
        default: throw T3Error.gitDenied
        }
        return try JSONDecoder().decode(R.Answer.self, from: JSONSerialization.data(withJSONObject: value))
    }
}
#endif
