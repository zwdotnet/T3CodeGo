import AgentAppCore
import SwiftUI
import UIKit

// MARK: - Unified Collapsible Process Group (DSH Style: Single Summary Bar + Bounded Scroll Container)

struct ProcessEntry: Identifiable {
    let id: String
    let icon: String
    let label: String
    let detail: String
    let status: ToolCallStatus
    let durationSeconds: Double?
    let fullReasoning: String?
    let tool: ToolCallItem?
}

func formatElapsedMinutesSeconds(_ seconds: TimeInterval) -> String {
    let total = max(0, Int(seconds))
    return "\(total / 60)分\(total % 60)秒"
}

/// Live 1-second ticking label scoped as a leaf view so parent Markdown never redraws per tick.
struct RunningStatusLabelView: View {
    let startedAt: Date
    var status = "正在思考"
    var fontSize: CGFloat = 13.5
    let color: Color

    var body: some View {
        TimelineView(.periodic(from: startedAt, by: 1.0)) { context in
            let elapsed = max(0, context.date.timeIntervalSince(startedAt))
            Text("\(status)，已用时\(formatElapsedMinutesSeconds(elapsed))…")
                .font(.system(size: fontSize))
                .foregroundColor(color)
                .lineLimit(1)
                .monospacedDigit()
        }
    }
}

struct ProcessGroupView: View {
    let reasoning: String
    let toolCalls: [ToolCallItem]
    let isStreaming: Bool
    var startedAt: Date? = nil
    var durationSeconds: Double? = nil
    var runningStatus = "正在思考"
    var interrupted = false
    var identifier: String = "process_group_toggle"
    let isExpanded: Bool
    let theme: AppTheme
    let onToggleExpand: () -> Void
    var onInspectEntry: ((ProcessEntry) -> Void)? = nil

    @State private var inspectedEntry: ProcessEntry?

    private var entries: [ProcessEntry] {
        var list: [ProcessEntry] = []
        let trimmedReasoning = reasoning.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedReasoning.isEmpty {
            let oneLine = trimmedReasoning.replacingOccurrences(of: "\n", with: " ")
            list.append(ProcessEntry(
                id: "__reasoning__",
                icon: "atom",
                label: "思考",
                detail: String(oneLine.prefix(90)),
                status: (isStreaming && toolCalls.isEmpty) ? .running : .completed,
                durationSeconds: nil,
                fullReasoning: trimmedReasoning,
                tool: nil
            ))
        }
        for tool in toolCalls {
            list.append(ProcessEntry(
                id: tool.id,
                icon: tool.categoryIcon,
                label: tool.categoryLabel,
                detail: tool.compactDetail,
                status: tool.status,
                durationSeconds: tool.durationSeconds,
                fullReasoning: nil,
                tool: tool
            ))
        }
        return list
    }

    private var totalDurationSeconds: Double {
        toolCalls.compactMap { $0.durationSeconds }.reduce(0, +)
    }

    private var completedSummaryText: String {
        let count = entries.count
        if interrupted { return "已中断，共\(count)步" }
        if toolCalls.contains(where: { $0.status == .failed }) { return "执行失败，共\(count)步" }
        let effectiveDuration: Double? = {
            if let d = durationSeconds, d >= 0.5 { return d }
            if totalDurationSeconds >= 0.5 { return totalDurationSeconds }
            return nil
        }()
        if let dur = effectiveDuration {
            let totalSec = Int(dur.rounded())
            let mins = totalSec / 60
            let secs = totalSec % 60
            let durStr = mins > 0 ? "\(mins)分\(secs)秒" : "\(secs)秒"
            return "已完成，共\(count)步，用时\(durStr)"
        }
        return "已完成，共\(count)步"
    }

    var body: some View {
        let allEntries = entries
        if !allEntries.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                if isExpanded {
                    let rowHeight: CGFloat = 34
                    let containerHeight = min(CGFloat(allEntries.count) * rowHeight + 8, 250)
                    ScrollView(.vertical, showsIndicators: true) {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(allEntries) { entry in
                                processRow(entry)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .frame(height: containerHeight)
                }

                // Bottom summary / toggle bar (anchored in place by NativeChatListView when expanding upward)
                Button {
                    Haptic.light()
                    onToggleExpand()
                } label: {
                    HStack(spacing: 8) {
                        if isStreaming {
                            ProgressView()
                                .scaleEffect(0.62)
                                .frame(width: 14, height: 14)
                            RunningStatusLabelView(
                                startedAt: startedAt ?? Date(),
                                status: runningStatus,
                                fontSize: 13.5,
                                color: theme.textSecondary
                            )
                        } else {
                            Text(completedSummaryText)
                                .font(theme.font(13.5, scalable: false))
                                .monospacedDigit()
                                .foregroundColor(toolCalls.contains(where: { $0.status == .failed }) ? theme.dangerRed : theme.textSecondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(theme.textTertiary)
                    }
                    // 和步骤使用相同整数行高，展开时只在上方增加完整的步骤行。
                    .frame(height: 34)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(Text(isExpanded ? "已展开" : "已折叠"))
                .accessibilityIdentifier(identifier)

                Rectangle()
                    .fill(theme.divider)
                    .frame(height: 1)
            }
            .sheet(item: $inspectedEntry) { entry in
                ProcessStepDetailSheet(entry: entry, theme: theme)
            }
        }
    }

    private func processRow(_ entry: ProcessEntry) -> some View {
        Button {
            Haptic.selection()
            if let onInspectEntry = onInspectEntry {
                onInspectEntry(entry)
            } else {
                inspectedEntry = entry
            }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: entry.icon)
                    .font(.system(size: 12))
                    .foregroundColor(theme.textSecondary)
                    .frame(width: 16, alignment: .center)

                Circle()
                    .fill(dotColor(for: entry.status))
                    .frame(width: 4.5, height: 4.5)

                Text(entry.label)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(theme.textSecondary)
                    .fixedSize()

                if !entry.detail.isEmpty {
                    Text("·")
                        .font(.system(size: 13))
                        .foregroundColor(theme.textTertiary)
                    Text(entry.detail)
                        .font(.system(size: 13))
                        .foregroundColor(entry.status == .failed ? theme.dangerRed : theme.textTertiary)
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                if entry.status == .running {
                    ProgressView()
                        .scaleEffect(0.55)
                        .frame(width: 12, height: 12)
                } else {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(theme.textTertiary.opacity(0.65))
                }
            }
            .frame(height: 34)
            .padding(.horizontal, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("chat.step." + entry.id)
    }

    private func dotColor(for status: ToolCallStatus) -> Color {
        switch status {
        case .running: return theme.accent
        case .completed: return theme.textTertiary.opacity(0.75)
        case .failed: return theme.dangerRed
        }
    }
}

struct ProcessStepDetailSheet: View {
    let entry: ProcessEntry
    let theme: AppTheme
    @Environment(\.presentationMode) private var presentationMode
    @State private var copied: Bool = false

    var body: some View {
        NavigationView {
            ZStack {
                theme.background.ignoresSafeArea()
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 14) {
                        if let reasoning = entry.fullReasoning {
                            detailBlock(title: "思考内容", content: reasoning)
                        } else if let tool = entry.tool {
                            HStack(spacing: 8) {
                                Text(tool.name)
                                    .font(.system(size: 14, weight: .semibold, design: .monospaced))
                                    .foregroundColor(theme.textPrimary)
                                if let dur = tool.durationSeconds {
                                    Text(String(format: "%.2fs", dur))
                                        .font(.system(size: 12, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundColor(theme.textSecondary)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background(Capsule().fill(theme.surfaceElevated))
                                }
                                Spacer()
                            }

                            if !tool.rawArgs.isEmpty {
                                detailBlock(title: "调用参数", content: tool.rawArgs, mono: true)
                            }
                            if let summary = tool.summary, !summary.isEmpty {
                                detailBlock(title: "摘要", content: summary)
                            }
                            let effectiveDiff: String? = {
                                if let d = tool.inlineDiff, !d.isEmpty { return d }
                                if let out = tool.resultText, ToolPayloadFormatter.looksLikeUnifiedDiff(out) { return out }
                                return nil
                            }()
                            if let out = tool.resultText, !out.isEmpty, out != effectiveDiff {
                                detailBlock(title: "执行输出", content: String(out.prefix(12000)), mono: true)
                            }
                            if let diff = effectiveDiff, !diff.isEmpty {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("变更 Diff")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundColor(theme.textSecondary)
                                    DiffBlockView(
                                        diffText: String(diff.prefix(12000)),
                                        theme: theme,
                                        fontSize: 12.5
                                    )
                                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(theme.codeBlockBackground))
                                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(theme.border, lineWidth: 0.7))
                                }
                            }
                            if tool.rawArgs.isEmpty && (tool.resultText ?? "").isEmpty && (tool.summary ?? "").isEmpty && effectiveDiff == nil {
                                Text("暂无更多详情")
                                    .font(.system(size: 13.5))
                                    .foregroundColor(theme.textTertiary)
                                    .padding(.top, 12)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                }
            }
            .navigationTitle(entry.label)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button(copied ? "已复制" : "复制") {
                        UIPasteboard.general.string = copyableText
                        copied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { presentationMode.wrappedValue.dismiss() }
                        .accessibilityIdentifier("chat.step.close")
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private var copyableText: String {
        if let r = entry.fullReasoning { return r }
        guard let t = entry.tool else { return entry.detail }
        return [t.name, t.rawArgs, t.summary ?? "", t.resultText ?? "", t.inlineDiff ?? ""]
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }

    private func detailBlock(title: String, content: String, mono: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(theme.textSecondary)
            Group {
                if mono {
                    ScrollView(.horizontal, showsIndicators: false) {
                        Text(verbatim: content).font(.system(size: 12.5, design: .monospaced))
                    }
                } else {
                    Text(verbatim: content)
                        .font(.system(size: 14))
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("chat.step.text")
                }
            }
            .foregroundColor(theme.textPrimary)
            .lineSpacing(3.5)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(theme.codeBlockBackground))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(theme.border, lineWidth: 0.7))
        }
    }
}
