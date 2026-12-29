# T3CodeGo 工程约定

使用简体中文沟通和维护文档。开发范围、协议和验收分别以 [开发计划](docs/开发计划.md)、[技术方案](docs/技术方案.md)、[验收清单](docs/验收清单.md) 为准。动手前核对当前里程碑与证据，更新实际进度时保留原计划和已有结果。候选提交、实测结果与待验条件见 [M0 验收记录](docs/M0验收记录.md) 和 [M1 验收记录](docs/M1验收记录.md)。

## 独立工程

- 从仓库根目录运行 XcodeGen。工程描述以 `project.yml` 为准。App、单测、UI 测试共享 `T3CodeGo` scheme，iPhone 与 iPad 最低系统均为 15.0。版本和构建号从 Bundle 经 `AppVersion` 读取。
- 产品代码仅用 Swift、SwiftUI、UIKit、系统框架和仓库内 Swift 包。工程与 CI 只能使用仓库内的相对源码路径。禁止引入 JS、WASM、ONNX 运行时、重型依赖、外部登录容器或定制服务端。
- HermesIOS 是只读来源。固定底座及聊天文件的提交、树 ID、许可与移植差异见 [源码来源](docs/源码来源.md)。升级时对照原基线、新基线和本地差异，整次验证并保留可回退的提交。
- `AgentAppCore` 仅承载通用能力。未注册后端必须显式失败，文件下载构造器默认留空。`T3ClientCore` 负责官方 T3 编排 v2、版本契约、鉴权和同步。宿主负责启动、持久化适配、主线程状态与 UI。不要把协议字典交给视图。

## 身份、安全与一致性

- App 必须先配置全部七个 `AgentAppIdentity` 字段，再使用日志、Keychain、SQLite、崩溃诊断和通知。Bundle ID 与 Keychain service 为 `dev.t3codego.app`。任何演示内容仅限隔离的界面预览和测试。
- 会话和设备密钥只进 Keychain。按稳定 connectionId、来源、基础路径、environmentId 和授权身份绑定，切换或重配时推进代次并拒绝过期回调。Keychain 写入失败保留上一份有效记录。鉴权限制在同 scheme、主机及有效端口，拒绝配对和授权跨源重定向，外部请求不带凭据。
- 日志、截图、测试样例和 Git 中不得出现真实配对链接、授权头、Cookie、密钥、票据或用户正文。对接真实环境前核对版本和权限。HTTP 编排使用 `x-t3-orchestration-protocol: 2`。
- shell 和线程的快照与事件序号独立维护。只对相同连接和线程应用更新。历史页游标与实时序号分离，缓存切片与阅读状态同事务写入。草稿转发件箱必须先提交事务，再清除相应版本草稿。重试沿用原命令和消息 ID，凭服务端匹配的消息确认送达。

## 原生交互

- 新系统 API 需提供可运行的 iOS 15 路径。`AttributedString` 的 SwiftUI 前景色使用 `.swiftUI.foregroundColor`。避免新系统专有的导航、绑定和计时 API。
- 根部使用单层窗口抽屉，侧栏固定，横屏 iPad 双栏禁用拖动，模态弹层让出手势。保持独立按钮的无障碍标识。避免在动画里切换整栏的命中和无障碍状态。
- 保留 `UICollectionView` 复用与锚点布局。禁止在 cell 布局回调中触发循环重排。正文完成后支持原生直接划词，流式文本约 33 ms 合并。上滑阅读期间保持锚点，过程向上展开，输入高度限制在 36–132 pt。普通与 220 条对话的四个定位指标按验收清单记录实际 delta 和 bodyDelta。

## 验证和交付

- Windows 仅执行与本次变更直接相关的跨平台验证。已有结果按候选保留。Xcode、Apple SDK、模拟器和真机相关验证在对应环境进行。联调使用隔离测试主机，日常实例的匿名预检只请求环境和会话信息。
- 变更后先跑涉及的用例和反例。包测试可运行 `swift test --package-path Packages/T3ClientCore -Xswiftc -warnings-as-errors`。macOS 在干净检出上生成工程并运行 CI 的设备构建和两种模拟器测试。Debug、Release、包、单测和 UI 测试均要求零 Swift 警告。
- 记录候选、工具版本、运行环境、观察和证据路径。分别记录已实现、已测试、已构建及真机已验证。验收结论用 PASS、FAIL、BLOCKED 或 UNOBSERVED。静态分析、Swift 包运行、模拟器、设备 IPA 和真机各自留证。
- 无签名 IPA 只作为构建产物。远程建仓、推送、发布和正式标签由用户另行安排。正式版本须有同一候选的真机确认。
