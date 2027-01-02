import Foundation

struct RPCControl: Encodable {
    let _tag: String
    let requestId: String?

    init(_ tag: String, _ id: String? = nil) {
        _tag = tag
        requestId = id
    }
}

enum RPCStream: Hashable, Sendable {
    case shell, thread, terminalList, terminalOutput, previewEvents
    case command(CommandID)
}

enum RPCReply: Sendable {
    case sequence(UInt64)
    case catalog(ModelCatalog)
    case ticket(AttachmentTicket)
    case launched(LaunchReceipt)
    case auxiliary(any AuxiliaryAnswer)
}

/// 一个路由表只属于一条 socket。注销的请求连 values 都不再解码。
struct RPCSubscriptions: Sendable {
    private var counter: UInt64 = 0
    private var active: [RPCStream: String] = [:]
    private var methods: [CommandID: String] = [:]
    private var auxiliary: [CommandID: any AuxiliaryRequest.Type] = [:]

    subscript(_ stream: RPCStream) -> String? { active[stream] }

    fileprivate func stream(for id: String) -> RPCStream? {
        active.first { $0.value == id }?.key
    }

    mutating func retire(_ command: CommandID) {
        active[.command(command)] = nil
        methods[command] = nil
        auxiliary[command] = nil
    }

    fileprivate func method(_ id: CommandID) -> String? { methods[id] }
    fileprivate func request(_ id: CommandID) -> (any AuxiliaryRequest.Type)? { auxiliary[id] }

    mutating func start<T: RPCPayload>(_ stream: RPCStream, _ payload: T) throws -> Data {
        guard active[stream] == nil else { throw T3Error.liveProtocol }
        counter += 1
        let request = RPCRequest(id: counter, payload: payload)
        let encoded = try JSONEncoder().encode(request)
        active[stream] = request.id
        if case .command(let id) = stream {
            methods[id] = T.method
            auxiliary[id] = T.self as? any AuxiliaryRequest.Type
        }
        return encoded
    }

    mutating func cancel(_ stream: RPCStream) throws -> Data? {
        guard let id = active.removeValue(forKey: stream) else { return nil }
        if case .command(let command) = stream { retire(command) }
        return try JSONEncoder().encode(RPCControl("Interrupt", id))
    }

    func decode(_ data: Data) throws -> RPCFrame {
        let decoder = JSONDecoder()
        decoder.userInfo[RPCFrame.routingKey] = self
        do { return try decoder.decode(RPCFrame.self, from: data) }
        catch { throw T3Error.liveProtocol }
    }
}

enum RPCFrame: Decodable, Sendable {
    case shell(String, [ShellChange])
    case thread(String, [ThreadChange])
    case terminals(String, [TerminalMetadata])
    case output(String, [TerminalEvent])
    case previews(String, [PreviewEvent])
    case exit(RPCStream, T3Error?)
    case receipt(CommandID, Result<UInt64, T3Error>)
    case reply(CommandID, RPCReply)
    case ping, pong, retired

    fileprivate static let routingKey = CodingUserInfoKey(rawValue: "dev.t3codego.rpc.subscriptions")!
    private enum Keys: CodingKey { case _tag, requestId, values, exit, value, sequence }
    private struct Exit: Decodable {
        struct Cause: Decodable {
            struct Problem: Decodable {
                let _tag: String?
                let reason: String?
                let requiredScope: String?
                let requiredPermission: String?
            }
            let error: Problem?
        }
        let _tag: String
        let cause: [Cause]?

        func denial(legacy: T3Error) -> T3Error? {
            var denial: T3Error?
            for entry in cause ?? [] {
                guard let problem = entry.error else { continue }
                if problem._tag == "EnvironmentAuthorizationError" {
                    // 新服务端会同时发出细分权限和供老客户端使用的父级 scope。
                    switch problem.requiredPermission ?? problem.requiredScope {
                    case "orchestration:read": return .readDenied
                    case "orchestration:operate": denial = .operateDenied
                    case "filesystem:read": denial = .fileReadDenied
                    case "source-control:write": denial = .gitDenied
                    case "terminal:read": denial = .terminalReadDenied
                    case "terminal:operate": denial = .terminalOperateDenied
                    case "preview:operate": denial = .previewDenied
                    default: break
                    }
                } else if problem.reason == "scope_not_granted" {
                    denial = legacy
                }
            }
            return denial
        }

        var assetError: T3Error? {
            for entry in cause ?? [] {
                switch entry.error?._tag {
                case "AssetWorkspaceAssetNotFoundError", "AssetWorkspaceAssetInspectionError",
                     "AssetWorkspaceContextNotFoundError", "AssetWorkspaceResolutionError", "AssetWorkspacePathValidationError":
                    return .fileUnavailable
                case "AssetPreviewTypeValidationError": return .filePreviewUnsupported
                case "AssetAttachmentNotFoundError": return .attachmentExpired
                default: continue
                }
            }
            return nil
        }
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Keys.self)
        let tag = try fields.decode(String.self, forKey: ._tag)
        switch tag {
        case "Pong": self = .pong
        case "Ping": self = .ping
        case "Chunk", "Exit":
            let id: String
            if let string = try? fields.decode(String.self, forKey: .requestId) { id = string }
            else { id = String(try fields.decode(UInt64.self, forKey: .requestId)) }
            guard let requests = decoder.userInfo[Self.routingKey] as? RPCSubscriptions else { throw T3Error.liveProtocol }
            guard let stream = requests.stream(for: id) else { self = .retired; return }
            if tag == "Exit" {
                let exit = try fields.decode(Exit.self, forKey: .exit)
                if case .command(let command) = stream {
                    switch exit._tag {
                    case "Success":
                        let body = try fields.nestedContainer(keyedBy: Keys.self, forKey: .exit)
                        do {
                            if let request = requests.request(command) {
                                if request.returnsVoid {
                                    self = .reply(command, .auxiliary(EmptyResult()))
                                } else {
                                    self = .reply(command, .auxiliary(try request.decodeAnswer(body.superDecoder(forKey: .value))))
                                }
                                return
                            }
                            switch requests.method(command) {
                            case ReadModelCatalog.method:
                                self = .reply(command, .catalog(try body.decode(ModelCatalog.self, forKey: .value)))
                            case AttachmentUpload.method, ReadAttachment.method:
                                self = .reply(command, .ticket(try body.decode(AttachmentTicket.self, forKey: .value)))
                            case ThreadLaunch.method:
                                self = .reply(command, .launched(try body.decode(LaunchReceipt.self, forKey: .value)))
                            default:
                                let value = try body.nestedContainer(keyedBy: Keys.self, forKey: .value)
                                self = .receipt(command, .success(try value.decode(UInt64.self, forKey: .sequence)))
                            }
                        } catch {
                            // 辅助请求失败不能中断已订阅的聊天流。
                            self = .receipt(command, .failure(.invalidResponse))
                        }
                    case "Failure":
                        let asset = requests.method(command) == ReadAttachment.method
                        let request = requests.request(command)
                        let legacy = request?.permission.denied ?? (asset ? .fileReadDenied : .operateDenied)
                        let denial = exit.denial(legacy: legacy)
                        // 新建可能在提交首条消息后才读取投影失败。普通 Failure 无法证明未提交。
                        let fallback: T3Error = requests.method(command) == ThreadLaunch.method ? .launchUnconfirmed : .commandRejected
                        let failure = denial ?? (asset ? exit.assetError : nil) ?? request?.rejection ?? fallback
                        self = .receipt(command, .failure(failure))
                    default: throw T3Error.liveProtocol
                    }
                    return
                }
                switch exit._tag {
                case "Success": self = .exit(stream, nil)
                case "Failure":
                    let isTerminal = stream == .terminalList || stream == .terminalOutput
                    self = .exit(stream, exit.denial(legacy: isTerminal ? .terminalReadDenied : .readDenied) ??
                        (isTerminal ? .terminalChanged : .liveProtocol))
                default: throw T3Error.liveProtocol
                }
            } else if stream == .shell {
                self = .shell(id, try fields.decode([ShellChange].self, forKey: .values))
            } else if stream == .thread {
                self = .thread(id, try fields.decode([ThreadChange].self, forKey: .values))
            } else if stream == .previewEvents {
                do { self = .previews(id, try fields.decode([PreviewEvent].self, forKey: .values)) }
                catch { self = .exit(stream, .invalidResponse) }
            } else if stream == .terminalList || stream == .terminalOutput {
                do {
                    if stream == .terminalList { self = .terminals(id, try fields.decode([TerminalMetadata].self, forKey: .values)) }
                    else { self = .output(id, try fields.decode([TerminalEvent].self, forKey: .values)) }
                } catch { self = .exit(stream, .invalidResponse) }
            } else { throw T3Error.liveProtocol }
        default: throw T3Error.liveProtocol
        }
    }
}
