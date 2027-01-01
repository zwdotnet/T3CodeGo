import AgentAppCore
import SwiftUI
import T3ClientCore
import UIKit

@MainActor
struct ReviewDetailView: View {
    @ObservedObject var workspace: WorkspaceStore
    @ObservedObject var review: ReviewStore
    let client: ReviewSession
    let detail: ReviewStore.Detail
    let theme: AppTheme
    @Environment(\.dismiss) private var dismiss
    @State private var working: ReviewPatch?
    @State private var file: ReviewFile?
    @State private var preview: LocalPreview?
    @State private var loading = false
    @State private var issue: String?
    @State private var showingFile = false

    private var title: String {
        if showingFile { return "当前文件" }
        switch detail {
        case .file: return "文件预览"
        case .patch, .working: return "文件差异"
        case .confirmation(let plan):
            switch plan.action {
            case .create: return "创建工作树"
            case .checkout: return "切换分支"
            case .bind: return "确认会话绑定"
            }
        }
    }

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch detail {
                    case .patch(let item):
                        if let root = item.repositoryPath {
                            patch(item, in: review.locations.first { $0.repositoryPath == root })
                        } else { patch(item, in: client.primary) }
                    case .working(let repo, let change):
                        if showingFile { fileContent(change.path, in: repo.location) }
                        else if let item = working?.files.first {
                            patch(item, in: repo.location)
                        } else if !loading {
                            fileLink
                        }
                    case .file(let folder, let path): fileContent(path, in: folder)
                    case .confirmation(let plan): confirmation(plan)
                    }
                    if loading { ProgressView("正在读取…") }
                    if let issue { Text(issue).font(.footnote).foregroundColor(theme.dangerRed) }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(18)
            }
            .background(theme.groupedBackground)
            .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(showingFile ? "返回差异" : "关闭") {
                        if showingFile { showingFile = false; issue = nil; file = nil }
                        else { dismiss() }
                    }.disabled(review.writing).accessibilityIdentifier("review.closeDetail")
                }
            }
        }
        .navigationViewStyle(.stack)
        .interactiveDismissDisabled(review.writing)
        .sheet(item: $preview) { DownloadedFileSheet(file: $0) }
        .task {
            guard case .working(let repo, let change) = detail else { return }
            loading = true
            defer { loading = false }
            do { working = try await client.workingDiff(change, in: repo) }
            catch { if !Task.isCancelled { issue = error.localizedDescription } }
        }
    }

    @ViewBuilder private func patch(_ item: ReviewPatch.File, in location: ReviewLocation?) -> some View {
        if showingFile, let location { fileContent(item.path, in: location) }
        else {
            VStack(alignment: .leading, spacing: 6) {
                if let name = item.repository { Text(verbatim: name).font(.footnote).foregroundColor(.secondary) }
                if let previous = item.previousPath, previous != item.path {
                    Text(verbatim: previous + " →").font(.footnote).foregroundColor(.secondary)
                }
                Text(verbatim: item.path).font(.headline).textSelection(.enabled)
                ChangeCounts(added: item.insertions, deleted: item.deletions, theme: theme)
            }
            if item.clipped || working?.truncated == true || (working == nil && review.patch?.truncated == true) {
                Label("补丁已截断，当前仅展示部分内容。", systemImage: "exclamationmark.triangle")
                    .foregroundColor(theme.warningAmber).font(.footnote)
            }
            DiffBlockView(diffText: item.text, theme: theme, fontSize: max(11.5, theme.scaled(13)))
                .background(theme.codeBlockBackground)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            if item.removed { Label("文件已删除", systemImage: "trash").foregroundColor(.secondary) }
            else if item.canOpen, location != nil { fileLink }
        }
    }

    private var fileLink: some View {
        Button { issue = nil; showingFile = true } label: {
            Label("查看当前文件", systemImage: "doc.text")
        }.accessibilityIdentifier("review.currentFile")
    }

    @ViewBuilder private func fileContent(_ path: String, in folder: ReviewLocation) -> some View {
        Text(verbatim: path).font(.headline).textSelection(.enabled)
            .task(id: path) {
                loading = true
                defer { loading = false }
                do {
                    let value = try await client.file(path, in: folder)
                    try Task.checkCancellation()
                    file = value
                } catch { if !Task.isCancelled { issue = error.localizedDescription } }
            }
        if let file {
            let excerpt = String(file.contents.prefix(24_000))
            Text(ByteCountFormatter.string(fromByteCount: Int64(file.byteLength), countStyle: .file))
                .font(.footnote).foregroundColor(.secondary)
            if file.truncated || excerpt.utf8.count < file.contents.utf8.count {
                Label(file.truncated ? "电脑已截断大文件，仅显示开头部分。" : "长文件仅预览开头部分。",
                      systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundColor(theme.warningAmber).accessibilityIdentifier("review.truncated")
            }
            if file.readOnly == true { Text("链接指向目录外的只读文件").font(.footnote) }
            if excerpt.isEmpty { Text("空文件").foregroundColor(.secondary) }
            else {
                sourceText(excerpt, language: (path as NSString).pathExtension)
            }
        }
        if !loading, workspace.access?.canReadFiles == true {
            Button { download(path, in: folder) } label: {
                Label("打开原文件或存储", systemImage: "square.and.arrow.down")
            }.accessibilityIdentifier("review.original")
        }
    }

    private func sourceText(_ code: String, language: String) -> some View {
        let size = max(12, theme.scaled(13.5))
        let font = UIFont.monospacedSystemFont(ofSize: size, weight: .regular)
        let text = CodeSyntaxHighlighter.highlightNSAttributed(code: code, language: language, font: font,
                                                               lineSpacing: 4, isDark: theme.isDark, isStreaming: false)
        let key = "review|\(client.target.scope.connectionId)|\(theme.isDark)|\(size)|\(language)|\(code.hashValue)"
        return ScrollView(.horizontal, showsIndicators: false) {
            SelectableRichTextView(attributedText: text, cacheKey: key, maxWidth: 65_536, minWidth: 120,
                                   shrinkToFitWidth: true, tintColor: UIColor(theme.accent), onOpenURL: nil)
                .padding(14)
        }
        .fixedSize(horizontal: false, vertical: true)
        .background(theme.codeBlockBackground)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func download(_ path: String, in folder: ReviewLocation) {
        guard !loading else { return }
        loading = true
        issue = nil
        Task {
            defer { loading = false }
            do {
                let source = try await client.downloadSource(path, in: folder)
                guard workspace.reviewTarget == client.target else { throw T3Error.reviewChanged }
                let url = try await workspace.download(source, in: client.target.scope)
                defer { try? FileManager.default.removeItem(at: url) }
                guard workspace.reviewTarget == client.target else { throw T3Error.reviewChanged }
                preview = try LocalPreview(file: url, name: source.name)
            } catch { issue = error.localizedDescription }
        }
    }

    private func field(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).font(.caption).foregroundColor(theme.textSecondary)
            Text(verbatim: value).font(.subheadline).textSelection(.enabled)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func confirmation(_ plan: ReviewPlan) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            field("电脑", (workspace.active?.label ?? "") + " · " + client.target.scope.environmentId)
            field("会话", (workspace.thread?.title ?? "") + " · " + client.target.scope.threadId.rawValue)
            Divider()
            field("仓库", plan.repository.location.cwd)
            field("当前分支", plan.repository.status.refName ?? "分离的 HEAD")
            switch plan.action {
            case .create(let base, _):
                field("来源分支", base.name)
                field("新分支", plan.branch)
                field("目标目录", "由电脑分配到 T3 工作树目录，创建后显示完整路径")
                ForEach(plan.companions, id: \.location.id) { repo in
                    field("随项目创建的仓库 · " + (repo.status.refName ?? ""), repo.location.cwd)
                }
            case .checkout(let ref):
                if ref.isRemote == true { field("远端分支", ref.name) }
                field("切换到", plan.branch)
            case .bind:
                field("目标分支", plan.branch)
                field("目标目录", plan.path ?? "")
                if plan.existingThreads > 0 { Text("该目录还关联 \(plan.existingThreads) 个会话。").font(.footnote) }
            }
        }
        .padding(16).background(theme.surface).clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        if case .create = plan.action {
            Text("仅从已提交版本创建。当前会话与未提交修改保留在原目录。")
                .font(.footnote).foregroundColor(theme.textSecondary)
        } else if case .bind = plan.action {
            Text("仅更新本会话的工作目录和分支。原目录的文件留在原处。")
                .font(.footnote).foregroundColor(theme.textSecondary)
        } else if !plan.repository.location.primary {
            Text("仅切换所选仓库的分支。会话继续使用项目目录。")
                .font(.footnote).foregroundColor(theme.textSecondary)
        }
        Button { review.confirm(plan, workspace: workspace) } label: {
            Text(review.writing ? "正在核对并提交…" : (title.hasPrefix("确认") ? title : "确认" + title))
                .frame(maxWidth: .infinity, minHeight: 32)
        }
        .buttonStyle(.borderedProminent)
        .disabled(review.writing || workspace.access?.canWriteGit != true || workspace.reviewTarget != client.target)
        .accessibilityIdentifier("review.confirm")
    }
}
