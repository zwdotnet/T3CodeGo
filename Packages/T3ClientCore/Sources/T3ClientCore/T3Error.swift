import Foundation

/// 只向界面提供已知的诊断，不透传请求、响应正文或包含凭据的底层错误。
public enum T3Error: LocalizedError, Equatable, Sendable {
    case invalidLink, unsupportedVersion(Int?), environmentChanged, redirect
    case localNetworkDenied, network, transportSecurity, invalidResponse, server(Int)
    case pairingConsumed, pairingExpired, exchangeUncertain, unsupportedAuth
    case sessionExpired, sessionRevoked, sessionChanged, proofRejected, readDenied
    case keychain, storage, threadMismatch, threadUnavailable
    case historyBoundary, liveProtocol, ticketExpired
    case operateDenied, commandRejected, threadBusy, runChanged
    case queueChanged, requestChanged, interactionPending, interactionUnknown
    case attachmentUnsupported, attachmentLimit, attachmentExpired, modelUnavailable, launchUnconfirmed
    case fileReadDenied, fileUnavailable, filePreviewUnsupported
    case gitDenied, reviewChanged, dirtyCheckout, invalidBranch, branchOccupied, checkpointMissing
    case gitUnconfirmed, bindingUnconfirmed, worktreeUnconfirmed

    public var errorDescription: String? {
        switch self {
        case .invalidLink: return "链接无效。请使用电脑生成的完整配对链接。"
        case .unsupportedVersion(let version):
            if let version { return "电脑使用编排协议 v\(version)，需要 v2。" }
            return "电脑没有提供编排协议版本，请检查 T3 Code 版本。"
        case .environmentChanged: return "此地址对应的电脑环境已变更，请重新核对并配对。"
        case .redirect: return "电脑返回了重定向。请使用该环境的直连地址。"
        case .localNetworkDenied: return "请在系统设置中允许 T3CodeGo 访问本地网络。"
        case .network: return "无法连接电脑，请检查网络和 T3 Server 是否运行。"
        case .transportSecurity: return "系统未允许此连接，请检查主机地址和 HTTPS 证书。"
        case .invalidResponse: return "电脑返回的数据与当前协议不兼容。"
        case .server(let status): return "电脑暂时无法完成请求（HTTP \(status)）。"
        case .pairingConsumed: return "这次配对已提交，请使用新的配对链接。"
        case .pairingExpired: return "配对链接已过期、无效或已使用，请在电脑上生成新链接。"
        case .exchangeUncertain: return "未能确认兑换结果。请在电脑上核对已授权设备，再生成新链接。"
        case .unsupportedAuth: return "此电脑未提供可用的手机授权方式。"
        case .sessionExpired: return "会话已失效，请重新配对。"
        case .sessionRevoked: return "电脑已撤销此授权，请重新配对。"
        case .sessionChanged: return "授权身份不匹配，请重新配对。"
        case .proofRejected: return "设备证明验证失败，请核对手机时间和配对状态。"
        case .readDenied: return "此会话缺少项目读取权限，请在电脑上授权 orchestration:read。"
        case .keychain: return "无法读取或保存钥匙串中的会话，请解锁设备后重试。"
        case .storage: return "本机数据保存失败，请检查可用空间。"
        case .threadMismatch: return "返回的线程与当前选择不一致，请刷新项目。"
        case .threadUnavailable: return "线程已移除或无法访问，请刷新项目。"
        case .historyBoundary: return "历史分页边界已失效，请刷新线程后重新加载。"
        case .liveProtocol: return "实时数据格式与当前版本不兼容，请刷新或检查电脑版本。"
        case .ticketExpired: return "实时连接票据已过期，正在重新连接。"
        case .operateDenied: return "当前授权只允许读取，请在电脑上核对操作权限。"
        case .commandRejected: return "电脑未接受操作，请核对线程状态。"
        case .threadBusy: return "线程正在运行或等待处理。可先编辑草稿。"
        case .runChanged: return "目标运行已经结束或发生变化。"
        case .queueChanged: return "排队项已变化，请核对最新内容。"
        case .requestChanged: return "请求已更新或处理，请核对最新状态。"
        case .interactionPending: return "操作已提交，正在等待电脑确认。"
        case .interactionUnknown: return "尚未核实目标的最新状态，请稍后核对。"
        case .attachmentUnsupported: return "当前电脑不支持此附件，请检查格式或上传权限。"
        case .attachmentLimit: return "附件超过电脑允许的大小或数量，请移除或缩小后重试。"
        case .attachmentExpired: return "附件引用已失效，请移除后重新选择。"
        case .fileReadDenied: return "当前配对缺少电脑文件读取权限。请在电脑生成允许读取文件的新链接，然后重新配对。"
        case .fileUnavailable: return "电脑找不到这个文件或无法读取，请检查文件路径和访问权限。"
        case .filePreviewUnsupported: return "电脑无法直接预览这个格式，请下载后打开。"
        case .gitDenied: return "缺少 Git 写入权限。请在电脑允许源代码管理写入，重新配对时选择“操作与 Git”。"
        case .reviewChanged: return "仓库、分支或会话已经变化，请刷新后重新核对。"
        case .dirtyCheckout: return "工作区有未提交修改。请先在电脑处理，再刷新状态。"
        case .invalidBranch: return "请使用有效且未占用的新分支名。"
        case .branchOccupied: return "分支已在其他目录检出，请通过工作树切换。"
        case .checkpointMissing: return "本轮检查点不可用，请在电脑核实后刷新。"
        case .gitUnconfirmed: return "分支结果待核对。请刷新查看实际分支，必要时同步会话分支。"
        case .bindingUnconfirmed: return "会话绑定待核对。请刷新检查分支和目录，可从工作树列表重新选择。"
        case .worktreeUnconfirmed: return "创建结果待核对。请刷新工作树列表，若已有同名分支，请直接核对其目录。"
        case .modelUnavailable: return "当前提供方未提供此选项，请刷新模型列表。"
        case .launchUnconfirmed: return "尚未确认首条消息，请核对后再试。"
        }
    }
}
