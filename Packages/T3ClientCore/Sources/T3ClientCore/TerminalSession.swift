import Foundation

struct TerminalList: RPCPayload {
    static let method = "subscribeTerminalMetadata"
}

struct ObserveTerminal: RPCPayload {
    static let method = "terminal.observe"
    let threadId: ThreadID
    let terminalId: String
    let maxHistoryBytes = 96 * 1024
}

struct AttachTerminal: RPCPayload {
    static let method = "terminal.attach"
    let threadId: ThreadID
    let terminalId: String
    let cols: Int
    let rows: Int
    let restartIfNotRunning = false
    let maxHistoryBytes = 96 * 1024
}

struct OpenTerminal: AuxiliaryRequest {
    static let method = "terminal.open"
    static let permission = RPCPermission.terminal
    static let rejection = T3Error.terminalChanged
    typealias Answer = TerminalSnapshot
    let threadId: ThreadID
    let terminalId: String
    let cwd: String
    let worktreePath: String?
    let cols: Int
    let rows: Int
}

struct EmptyResult: AuxiliaryAnswer {}

struct WriteTerminal: AuxiliaryRequest {
    static let method = "terminal.write"
    static let permission = RPCPermission.terminal
    static let rejection = T3Error.terminalChanged
    typealias Answer = EmptyResult
    let threadId: ThreadID
    let terminalId: String
    let expectedPid: Int
    let data: String

    init(thread: ThreadID, id: String, pid: Int, input: String) throws {
        guard pid > 0 else { throw T3Error.terminalChanged }
        guard !input.isEmpty, input.utf16.count <= 65_536 else { throw T3Error.terminalInput }
        threadId = thread
        terminalId = id
        expectedPid = pid
        data = input
    }
}

struct ResizeTerminal: AuxiliaryRequest {
    static let method = "terminal.resize"
    static let permission = RPCPermission.terminal
    static let rejection = T3Error.terminalChanged
    typealias Answer = EmptyResult
    let threadId: ThreadID
    let terminalId: String
    let cols: Int
    let rows: Int
}

public struct TerminalItem: Decodable, Identifiable, Sendable {
    public enum Status: String, Decodable, Sendable { case starting, running, exited, error }
    public let threadId: ThreadID
    public let terminalId: String
    public var id: String { terminalId }
    public let label: String
    public let cwd: String
    public let status: Status
    public let pid: Int?
    public let worktreePath: String?
    public var title: String { label.isEmpty ? terminalId : label }

    func sameProcess(as other: TerminalItem) -> Bool {
        guard let pid, pid > 0 else { return false }
        return threadId == other.threadId && id == other.id && status == .running && other.status == .running &&
            pid == other.pid && ReviewLocation.same(cwd, other.cwd) && ReviewLocation.same(worktreePath, other.worktreePath)
    }
}

struct TerminalMetadata: Decodable, Sendable {
    let type: String
    let terminals: [TerminalItem]?
    let terminal: TerminalItem?
    let threadId: ThreadID?
    let terminalId: String?

    func apply(to list: inout [TerminalItem], thread: ThreadID) throws {
        switch type {
        case "snapshot":
            guard let terminals else { throw T3Error.invalidResponse }
            list = terminals.filter { $0.threadId == thread }
            guard Set(list.map(\.id)).count == list.count else { throw T3Error.invalidResponse }
        case "upsert":
            guard let terminal else { throw T3Error.invalidResponse }
            guard terminal.threadId == thread else { return }
            if let index = list.firstIndex(where: { $0.id == terminal.id }) { list[index] = terminal }
            else { list.append(terminal) }
        case "remove":
            if threadId == thread { list.removeAll { $0.id == terminalId } }
        default: throw T3Error.invalidResponse
        }
    }
}

struct TerminalSnapshot: AuxiliaryAnswer {
    let threadId: ThreadID
    let terminalId: String
    let cwd: String
    let worktreePath: String?
    let status: TerminalItem.Status
    let pid: Int?
    let supportsConditionalWrites: Bool?
    let history: String
    let exitCode: Int?
    let cols: Int?
    let rows: Int?
    let sequence: UInt64?
    let incremental: Bool?
}

struct TerminalEvent: Decodable, Sendable {
    let type: String
    let snapshot: TerminalSnapshot?
    let threadId: ThreadID?
    let terminalId: String?
    let sequence: UInt64?
    let data: String?
    let exitCode: Int?
    let cols: Int?
    let rows: Int?
    let pendingControlSequence: String?
}

public struct TerminalScreen: Sendable {
    public let subscription: UUID
    public let items: [TerminalItem]
    public let selected: String?
    public let interactive: Bool
    public let process: UUID?
    public let status: TerminalItem.Status?
    public let exitCode: Int?
    public let grid: TerminalGrid?
    public let text: TerminalText
    public let issue: T3Error?
}

// 仅由 LiveWorkspace 隔离。合并的是渲染快照，所有原始输出均按接收顺序消费。
final class TerminalWatch {
    typealias Updates = AsyncThrowingStream<TerminalScreen, Error>
    let id = UUID()
    let target: ReviewTarget
    let sink: Updates.Continuation
    var items: [TerminalItem] = []
    var preferred: String?
    var selected: String?
    var interactive = false
    var issue: T3Error?
    var creating = false
    var writing = false
    var render: Task<Void, Never>?
    private var buffer = TerminalBuffer()
    private var status: TerminalItem.Status?
    private var exitCode: Int?
    private var sequence: UInt64?
    private var expectedProcess: TerminalItem?
    private(set) var process: UUID?
    private(set) var pid: Int?

    init(target: ReviewTarget, preferred: String?, sink: Updates.Continuation) {
        self.target = target
        self.preferred = preferred
        self.sink = sink
    }

    func select(_ terminalID: String?, interacting: Bool) {
        selected = terminalID
        interactive = interacting
        expectedProcess = interacting ? items.first { $0.id == terminalID } : nil
        buffer = TerminalBuffer()
        status = nil
        process = nil
        pid = nil
        sequence = nil
        exitCode = nil
        issue = nil
    }

    var selectionValid: Bool {
        guard let selected, let item = items.first(where: { $0.id == selected }) else { return false }
        return !interactive || expectedProcess?.sameProcess(as: item) == true
    }

    func apply(_ event: TerminalEvent) throws {
        let thread = target.scope.threadId
        if event.type == "snapshot" || event.type == "restarted" || event.type == "started" {
            guard let snapshot = event.snapshot, snapshot.threadId == thread, snapshot.terminalId == selected,
                  snapshot.incremental != true, event.threadId == nil || event.threadId == thread,
                  event.terminalId == nil || event.terminalId == selected else { throw T3Error.threadMismatch }
            sequence = snapshot.sequence ?? event.sequence
            status = snapshot.status
            exitCode = snapshot.exitCode
            pid = snapshot.pid
            buffer = TerminalBuffer()
            resize(cols: snapshot.cols, rows: snapshot.rows)
            buffer.append(snapshot.history)
            process = nil
            if interactive {
                guard selectionValid, status == .running else { throw T3Error.terminalChanged }
                guard snapshot.supportsConditionalWrites == true else { throw T3Error.terminalUnsupported }
                guard let item = expectedProcess, item.pid == pid,
                      ReviewLocation.same(snapshot.cwd, item.cwd), ReviewLocation.same(snapshot.worktreePath, item.worktreePath),
                      event.type == "snapshot" else { throw T3Error.terminalChanged }
                process = UUID()
            }
            return
        }
        guard event.threadId == thread, event.terminalId == selected, status != nil else { throw T3Error.threadMismatch }
        if let next = event.sequence, let previous = sequence {
            if next <= previous { return }
            guard next - previous == 1 else { throw T3Error.terminalChanged }
        }
        sequence = event.sequence
        switch event.type {
        case "output":
            guard let data = event.data else { throw T3Error.invalidResponse }
            buffer.append(data)
        case "activity": resize(cols: event.cols, rows: event.rows)
        case "cleared":
            buffer = TerminalBuffer(grid: buffer.grid)
            if let prefix = event.pendingControlSequence { buffer.append(prefix) }
        case "exited", "closed", "error":
            process = nil
            interactive = false
            expectedProcess = nil
            status = event.type == "error" ? .error : .exited
            exitCode = event.exitCode
        default: throw T3Error.invalidResponse
        }
    }

    private func resize(cols: Int?, rows: Int?) {
        if let cols, let rows { buffer.grid = TerminalGrid(cols: cols, rows: rows) }
    }

    var screen: TerminalScreen {
        TerminalScreen(subscription: id, items: items, selected: selected, interactive: interactive,
                       process: process, status: status, exitCode: exitCode, grid: buffer.grid,
                       text: buffer.text, issue: issue)
    }

    func publish() {
        render?.cancel()
        render = nil
        sink.yield(screen)
    }
}
