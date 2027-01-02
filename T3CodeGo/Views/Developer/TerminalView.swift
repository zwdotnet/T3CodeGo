import AgentAppCore
import SwiftUI
import T3ClientCore
import UIKit

struct ToolSelection: Equatable {
    let target: ReviewTarget?
    let access: SessionAccess?
    var retry: Int = 0
}

@MainActor
struct TerminalView: View {
    @ObservedObject var workspace: WorkspaceStore
    let theme: AppTheme
    @Environment(\.dismiss) private var dismiss
    @State private var screen: TerminalScreen?
    @State private var preferred: String?
    @State private var scope: DeliveryScope?
    @State private var retry = 0
    @State private var grid = TerminalGrid(cols: 80, rows: 24)
    @State private var input = ""
    @State private var error: T3Error?
    @State private var action: Task<Void, Never>?
    @State private var generation = UUID()
    @State private var creating = false

    private var selection: ToolSelection {
        ToolSelection(target: workspace.reviewTarget, access: workspace.access, retry: retry)
    }

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                if let screen {
                    controls(screen)
                    if screen.selected != nil {
                        console(screen)
                        if screen.process != nil { keyboard(screen) }
                    } else {
                        Spacer()
                        Label(screen.items.isEmpty ? "当前会话还没有终端" : "请选择终端", systemImage: "terminal")
                            .foregroundColor(.secondary)
                        Spacer()
                    }
                } else {
                    Spacer()
                    if error == nil { ProgressView("正在读取终端…") }
                    Spacer()
                }
                if let problem = error ?? screen?.issue {
                    Text(problem.localizedDescription).font(.footnote).foregroundColor(theme.dangerRed)
                        .padding().accessibilityIdentifier("terminal.issue")
                }
            }
            .background(theme.groupedBackground.ignoresSafeArea())
            .navigationTitle("终端").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }.accessibilityIdentifier("terminal.done")
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    if workspace.access?.canOperateTerminal == true {
                        Button { creating = true } label: { Image(systemName: "plus") }
                            .accessibilityLabel("新建终端").accessibilityIdentifier("terminal.new")
                            .disabled(action != nil || screen == nil)
                    }
                    Button { retry += 1 } label: { Image(systemName: "arrow.clockwise") }
                        .disabled(action != nil).accessibilityLabel("重新订阅").accessibilityIdentifier("terminal.refresh")
                }
            }
            .alert("在电脑上新建终端？", isPresented: $creating) {
                Button("取消", role: .cancel) {}
                Button("新建") {
                    if let screen { perform(screen) { try await $0.createTerminal(subscription: screen.subscription, grid: grid) } }
                }
            } message: { Text(workspace.reviewTarget?.cwd ?? "") }
        }
        .navigationViewStyle(.stack).tint(theme.accent).privacySensitive()
        .task(id: selection) { await subscribe(selection) }
        .task(id: screen?.subscription) {
            guard let current = screen, let target = selection.target else { return }
            #if DEBUG && targetEnvironment(simulator)
            if SimulatorCapture.requested == .tools { return }
            #endif
            do {
                let live = try workspace.toolConnection(target)
                while true {
                    try await Task.sleep(nanoseconds: 15_000_000_000)
                    try await live.verifyTools(target)
                }
            } catch let problem where !Task.isCancelled && screen?.subscription == current.subscription {
                error = problem as? T3Error ?? .network
                screen = nil
                input = ""
                await workspace.endTerminal(current.subscription, target: target)
            } catch {}
        }
        .task(id: grid) {
            #if DEBUG && targetEnvironment(simulator)
            if SimulatorCapture.requested == .tools { return }
            #endif
            do { try await Task.sleep(nanoseconds: 220_000_000) } catch { return }
            guard let screen, let process = screen.process, let target = selection.target else { return }
            do {
                try await workspace.toolConnection(target).resizeTerminal(grid, subscription: screen.subscription, process: process)
            } catch let problem as T3Error where !Task.isCancelled && self.screen?.process == process { error = problem }
            catch {}
        }
        .onDisappear { action?.cancel(); input = "" }
    }

    private func controls(_ screen: TerminalScreen) -> some View {
        let current = screen.items.first { $0.id == screen.selected }
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Menu {
                    ForEach(screen.items) { item in
                        Button { choose(item.id, screen: screen, interact: false) } label: {
                            Text(item.title)
                            Text(item.cwd)
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(current?.title ?? "选择终端").lineLimit(1)
                        Image(systemName: "chevron.down").font(.caption)
                    }
                }
                .disabled(screen.items.isEmpty || action != nil).accessibilityIdentifier("terminal.select")
                Spacer()
                if let current, workspace.access?.canOperateTerminal == true, current.status == .running {
                    Button(screen.interactive ? "切回只读" : "开启交互") {
                        choose(current.id, screen: screen, interact: !screen.interactive)
                    }
                    .disabled(action != nil || screen.status == nil).accessibilityIdentifier("terminal.mode")
                }
            }.font(.subheadline.weight(.semibold)).frame(minHeight: 36)
            if let current {
                Text(verbatim: current.cwd).lineLimit(1).truncationMode(.middle).font(.caption).foregroundColor(.secondary)
                HStack(spacing: 8) {
                    Text(status(screen)).accessibilityIdentifier("terminal.status")
                    if let size = screen.grid { Text("\(size.cols) × \(size.rows)") }
                    Text(screen.text.truncated ? "早期输出已截断" : "最近输出")
                    if screen.text.simplified { Text("简化显示") }
                }.font(.caption).foregroundColor(.secondary)
            }
        }.padding(.horizontal).padding(.vertical, 8)
    }

    private func status(_ screen: TerminalScreen) -> String {
        switch screen.status {
        case .exited: return "已退出" + (screen.exitCode.map { " · \($0)" } ?? "")
        case .error: return "启动失败，请检查电脑终端"
        case .running: return screen.process == nil ? "只读" : "交互中"
        case .starting: return "正在启动"
        case nil: return "正在订阅"
        }
    }

    private func console(_ screen: TerminalScreen) -> some View {
        GeometryReader { geometry in
            TerminalOutput(text: screen.text)
                .id(screen.selected)
                .onAppear { grid = TerminalOutput.grid(geometry.size) }
                .onChange(of: geometry.size) { grid = TerminalOutput.grid($0) }
        }
    }

    private func keyboard(_ screen: TerminalScreen) -> some View {
        VStack(spacing: 4) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(Self.keys.indices, id: \.self) { index in
                        Button(Self.keys[index].0) {
                            let key = Self.keys[index].1
                            if key == "\t" { submit(screen, suffix: key) } else { send(key, screen: screen) }
                        }
                            .buttonStyle(.bordered).font(.system(size: 14, weight: .medium, design: .monospaced))
                    }
                }.padding(.horizontal, 12)
            }
            HStack {
                TextField("输入命令", text: $input).textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never).disableAutocorrection(true).privacySensitive()
                    .onSubmit { submit(screen) }.accessibilityIdentifier("terminal.input")
                Button("发送") { submit(screen, suffix: "") }.disabled(input.isEmpty).accessibilityIdentifier("terminal.send")
                Button("回车") { submit(screen) }.accessibilityIdentifier("terminal.submit")
            }.padding(.horizontal, 12)
        }.padding(.vertical, 8)
    }

    private static let keys = [("Ctrl-C", "\u{3}"), ("Tab", "\t"), ("Esc", "\u{1b}"), ("↑", "\u{1b}[A"),
                               ("↓", "\u{1b}[B"), ("←", "\u{1b}[D"), ("→", "\u{1b}[C"), ("退格", "\u{7f}")]

    private func choose(_ id: String, screen: TerminalScreen, interact: Bool) {
        input = ""
        #if DEBUG && targetEnvironment(simulator)
        if SimulatorCapture.requested == .tools, let target = selection.target {
            self.screen = DeveloperSample.terminal(target, grid: grid, interact: interact)
            return
        }
        #endif
        guard let item = screen.items.first(where: { $0.id == id }) else { error = .terminalChanged; return }
        perform(screen) {
            try await $0.selectTerminal(id, subscription: screen.subscription, grid: interact ? grid : nil, expected: item)
        }
    }

    private func submit(_ screen: TerminalScreen, suffix: String = "\r") {
        guard action == nil else { return }
        let value = input + suffix
        guard value.utf16.count <= 65_536 else { error = .terminalInput; return }
        input = ""
        send(value, screen: screen)
    }

    private func send(_ data: String, screen: TerminalScreen) {
        guard action == nil, let process = screen.process else { return }
        perform(screen) { try await $0.writeTerminal(data, subscription: screen.subscription, process: process) }
    }

    private func perform(_ screen: TerminalScreen, operation: @escaping (LiveWorkspace) async throws -> Void) {
        #if DEBUG && targetEnvironment(simulator)
        if SimulatorCapture.requested == .tools { return }
        #endif
        guard action == nil, let target = selection.target, target.scope == scope,
              self.screen?.subscription == screen.subscription else { return }
        error = nil
        let token = generation
        action = Task {
            defer { if generation == token { action = nil } }
            do { try await operation(workspace.toolConnection(target)) }
            catch let problem where generation == token && !Task.isCancelled { error = problem as? T3Error ?? .terminalUnconfirmed }
            catch {}
        }
    }

    private func subscribe(_ context: ToolSelection) async {
        generation = UUID()
        action?.cancel()
        action = nil
        screen = nil
        input = ""
        error = nil
        creating = false
        guard let target = context.target else { error = workspace.issue ?? .network; return }
        if let scope, scope != target.scope { error = .threadMismatch; return }
        scope = target.scope
        guard context.access?.canReadTerminal == true else { error = .terminalReadDenied; return }
        #if DEBUG && targetEnvironment(simulator)
        if SimulatorCapture.requested == .tools {
            screen = DeveloperSample.terminal(target, grid: grid)
            return
        }
        #endif
        do {
            let live = try workspace.toolConnection(target)
            let updates = try await live.terminals(target, preferred: preferred)
            for try await value in updates {
                guard !Task.isCancelled, context == selection else { return }
                if screen?.process != value.process { input = "" }
                screen = value
                preferred = value.selected ?? preferred
            }
        } catch let failure where !Task.isCancelled && context == selection {
            screen = nil
            error = failure as? T3Error ?? .network
        } catch {}
    }
}
