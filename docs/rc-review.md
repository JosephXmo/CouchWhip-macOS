# CouchWhip RC 审查 · 2026-12-11

当前源码通过 Apple Development 签名的 Release 构建、嵌套签名检查和真实 ExtensionKit/XPC 回放。如果发布承诺包括“在 Terminal 自动开始及结束系统听写”，本轮仍不通过该项验收。此前真机验证了在 Terminal 手动打开听写后使用遥控器输入文字。[适配器验收边界](action-adapters.md)

## 发布判断

| 优先级 | 发现 | 发布影响与验收条件 |
| --- | --- | --- |
| P1 | 内置 Terminal 适配器在继承的 App Sandbox 中读取 Terminal 菜单时遇到 AX -25204，内核曾记录拒绝访问辅助功能服务。即使 ServiceAgent 已取得辅助功能授权，自动 begin/end 也未通过。 | 可交付范围为虚拟麦克风、手动听写和已验证的适配器动作。若将自动听写列为正式功能，需要在受支持的目标接口上完成两次按住、出字、松开结束的实机验收。 |
| P2 | RC003 解码器在收到尚未由本机实测确认格式的 ATVV 同步控制 0x0A 时清除状态，后续语音会丢到下一次 start。 | 两段已知固件录音未出现此消息。扩大固件兼容范围时应补一段含同步包的实物样本，并逐样本验证恢复点。 |

## RC003 独占失败的诊断

HID 打开、按清单匹配型号、观察 ExtensionKit 扩展点、启动扩展进程和协商 XPC 需要分别验收。旧 Debug 产物中找到过只有宿主扩展点定义、缺少 RC003Remote.appex 的包；一份 Release 产物同时包含两者。历史日志不足以把用户看到的 “Host is not entitled … observe” 绑定到其中某个运行实例。

清单缺项或损坏时，面板显示检查的目录和候选。建立 Monitor 被拒绝时，提示包含实际宿主路径、扩展点、驱动标识、包内扩展点声明状态及底层 NSError 域和代码。观察成功后的无可用身份、待批准或被禁用、身份冲突、启动及 XPC 错误各有独立上下文。独占轮询保留原始错误，超时时带回最后的具体状态。保留现有内嵌驱动装载边界。[诊断实现](../Service/ServiceAgent/ProviderDiagnostics.swift) · [故障定位](development.md#定位失败)

## 审查覆盖与修复

| 组件 | 本轮核查和处理 |
| --- | --- |
| SwiftUI 主面板、服务注册、AppleScript 状态命令 | 单主窗口承载设备注册和注销，安装任务由应用持有。检查 XPC 版本、诊断超时、异步状态刷新顺序及取消。普通发行包按实际清单决定是否展示 Dummy 测试按钮。 |
| Core、逻辑事件总线和 UI 副本 | 检查初始快照、单调序号、断线重订阅及慢订阅者。拒绝包含重复设备的快照时，状态副本保持可接收下一份有效快照。 |
| ServiceDaemon、设备租约、HID 与 BLE | 复核签名调用者、控制台用户、IOHID 实例身份、批次边界与重试。交付待取报告前复核控制台用户，取消后的回调不再投递；设备身份变化时终止旧租约。 |
| RC003Remote、DummyRemote、型号清单、ExtensionKit/XPC | 区分观察权限与缺包诊断，保留底层错误链。失败 GATT 回调清除流状态；旧载荷不能重新触发开始。 |
| 语音会话、Mixed/Selected 和 HAL C 驱动 | 修复松键失败后的重试。拆分连续短语音的 Selected 回执与排空，Mixed 可以继续处理下一段。HAL 拒绝无效及溢出的样本时间。 |
| 内部与外部适配器、UNIX socket、Python SDK | 固定每次手势的接收方与调用身份；撤销再配对使用新映射身份。背压下有界发送取消，EOF 负责最终清理。同一 Terminal 适配器的第二次听写请求可被明确拒绝，保留第一条会话。 |
| Xcode 工程、签名与嵌入、测试工具和开发指南 | 检查当前打包路径、App/helper/扩展之间的签名和注册、专用回放和 HAL 探针。将主窗口回归加入共享 scheme。 |

## 验证记录

- 全新 Debug 构建运行单元和单窗口 UI 回归。最终 XCTest 单元组 16 项中 5 项按既有显式硬件或系统作业条件跳过，另有 5 项 Swift Testing 和 1 项单窗口 UI 测试通过。主面板启动后发送 ⌘N、再次激活应用，仍只有一个主窗口。
- 最终 Release 的主 App 通过深层严格签名校验。真实 XPC 回放 13 组按键样本，并逐一比对两段共 118,800 个语音样本。覆盖分片、短尾帧、显式缺包、断连和带错误的回调。[HID 回放](../Tools/test-rc003.py) · [语音回放](../Tools/test-rc003-voice.py)
- 隔离 HAL 验证双路独立增益、并发读写、重启与非法采样时钟。本轮卸载系统驱动后未重跑系统级双录音；此前运行的六个双源录音场景见[音频设备验收](virtual-microphone.md)。
- 仓库外 Python 进程与真实 AdapterHost 完成配对、分阶段回执、两种 HID/ATVV 边沿时序、热映射、重连与撤销。背压用例验证 64 个取消按序到达；另外验证连续语音、Selected 慢回执和取消后的迟到回复。[适配器传输回归](../Tools/test-adapter-transport.swift) · [Selected 投递回归](../Tools/test-selected-delivery.swift)

本轮是当前工作区源码及开发签名产物的 RC 审查。公开分发的 Developer ID 签名、公证和干净用户首次安装属于单独的发行验收。

## 本机清理验收

2026-12-11 已卸载双麦克风 HAL 并重新加载 Core Audio，设备枚举中没有 CW 麦克风。34 个已识别的历史临时或构建根目录、8 个系统临时快照/构建目录和本轮 4 个审查目录均已清除。废纸篓中按 bundle ID 核实的旧 App 也已清除。

登录项、后台活动和扩展界面均无 CW 条目。launchd 查询确认 Agent 和 Daemon 作业均不存在，PlugInKit 查询三个型号/示例扩展标识均无匹配。Launch Services 中检查的项目路径为零；Script Editor 的 Library 与 Open Dictionary 列表也未发现 CW。

主 App、ServiceAgent 和采集 helper 的按 App 隐私权限已用 tccutil 成功重置。系统设置的输入监控、蓝牙、自动化和设备控制页面均未发现相关条目。归档中部分旧测试标识已无法由 Launch Services 解析，tccutil 对这些标识返回 -10814；此次未能直接读取受保护的 TCC 数据库以逐一证明其历史行已删除。macOS 的 BTM 诊断仍保留 disabled 的历史记录，系统界面和正在运行的登录作业均已复核。
