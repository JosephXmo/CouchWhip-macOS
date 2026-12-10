# RemoCon 工程设计

RemoCon 的目标是让电视无线遥控器成为 Mac 上的按住说话输入设备，同时让用户决定各按键的行为。目标使用场景是用户按住语音键，Mac 上选定的听写或 STT 应用开始收音，松键后仍能读完最后一帧。语音识别由接收应用负责。现阶段以可重复的 Dummy Remote 建立这条链路，具体蓝牙型号、系统虚拟设备和映射编辑界面各有独立的验收条件。[开发与验证](development.md)

第三方开发入口：[型号驱动扩展开发指南](model-driver-development.md) · [动作适配器开发指南](action-adapters.md)

## 四项职责与 Xcode target

| 职责 | 当前承载位置 | 后续工作 |
| --- | --- | --- |
| 遥控器与协议 | 型号实现使用非 UI Generic Extension。共享类型、会话和协议在动态 Framework `Core` 中 | 接入物理型号时，确认配对、GATT 服务或 HID report、按键来源和麦克风编解码，再声明实测的能力 |
| 系统输出 | `KeyboardOutput`、`VoiceAudioOutput` 是键盘和音频的交付接口。诊断可记录键状态和写入 WAV | 虚拟麦克风应作为 Core Audio 输入设备可选，并能交付末帧 |
| 用户会话常驻服务 | Xcode target `ServiceAgent` 生成 `LSBackgroundOnly` 的 `ServiceAgent.app`。launchd 管生命周期，Agent 主持型号扩展、处理会话并通过 XPC 接受控制 | 加入设备选择、断开重连和持久化映射后，关闭配置面板仍应保持输入 |
| 配置与自动化 | `RemoCon-macOS.app` 负责启停后台服务、运行诊断，并通过 Apple Events 提供注册状态 | 在按键行为和设备能力稳定后设计映射编辑界面 |

Framework 给 App、Agent 和扩展提供可导入的 Swift 模块。型号实现需要独立启动、发现和隔离，因而单独构建成 `.appex`。Action Extension 面向用户从其他应用对内容执行操作，当前型号发现采用 RemoCon 自定义扩展点。DriverKit 是涉及系统设备和相应 entitlement 时需要单独评估的路径。Dummy Remote 及本阶段的输出验证使用普通开发签名。物理蓝牙链路由 macOS 管理，未来的型号代码需要处理系统暴露的连接、订阅与协议能力。

## 进程边界

```mermaid
flowchart TB
    UI["① RemoCon-macOS<br/>配置面板 · 用户进程"]
    Agent["② ServiceAgent<br/>LaunchAgent · 用户进程"]
    Capture["③ ServiceDaemon<br/>LaunchDaemon · root 沙盒进程"]
    RC["④ RC003Remote<br/>型号扩展进程"]
    Dummy["⑤ DummyRemote<br/>测试扩展进程"]
    Remote(["RC003 实物遥控器"])
    Voice["RemoteSession / WaveRecordingOutput<br/>在 Agent 进程内运行"]
    WAV[("WAV 诊断文件")]
    UI <-->|"签名 XPC：启停独占、查询状态与按键"| Agent
    Remote -->|"BLE HID · 报告 ID 1"| Capture
    Agent <-->|"签名 XPC：接管、读取原始报告、释放"| Capture
    Agent <-->|"XPC：发 HID 报告，收逻辑按键边沿"| RC
    Agent <-->|"XPC：请求回放，收模拟按键和 PCM"| Dummy
    Agent -->|"Dummy 语音诊断"| Voice --> WAV
```

源码按 `Service/ServiceAgent`、`Service/ServiceDaemon` 和 `Core` 组织。Xcode target 分别为 `ServiceAgent`、`ServiceDaemon` 和 `Core`。用户作业标签为 `xyz.arianet.RemoCon.service`；宿主和扩展使用 `.Service` 签名标识。两个后台 App 通过 `LSBackgroundOnly` 运行，各自的 XPC 入口使用 `dispatchMain()`。系统 LaunchDaemon 的 `BundleProgram` 指向 `Contents/Helpers/ServiceDaemon.app/Contents/MacOS/ServiceDaemon`，图标资源位于 ServiceDaemon 的 `Assets.xcassets/AppIcon.appiconset`。升级已有安装时，在旧面板释放设备并注销旧作业与 helper，再从新版本注册。

① 至 ⑤ 各有自己的 Mach-O 可执行文件（`MH_EXECUTE`）。主 App 通过 `SMAppService` 注册用户 Agent 和系统采集 helper；launchd 管理二者的生命周期。Agent 使用 ExtensionFoundation 按需启动两类型号扩展。配置面板可以退出，RC003 的独占和解码仍由 Agent 管理。

| 构建产物 | 可执行文件或加载方式 |
| --- | --- |
| ① 配置 App | `Contents/MacOS/RemoCon-macOS` |
| ② 用户 Agent（Xcode target `ServiceAgent`） | `Contents/Helpers/ServiceAgent.app/Contents/MacOS/ServiceAgent` |
| ③ 系统采集 helper | `Contents/Helpers/ServiceDaemon.app/Contents/MacOS/ServiceDaemon` |
| ④、⑤ 型号扩展 | 以独立的 `.appex` 交付。二进制分别为 `RC003Remote.appex/Contents/MacOS/RC003Remote` 和 `DummyRemote.appex/Contents/MacOS/DummyRemote` |
| `Core.framework` | 动态库 `Versions/A/Core`（`MH_DYLIB`），由配置 App、Agent 和两个扩展加载 |
| `RemoConAudio.driver` | 主 App 的 `Contents/PlugIns` 携带 HAL 插件，二进制为 `Contents/MacOS/RemoConAudio`，由音频插件宿主加载。Agent 实时送音，共享输入设备与独立录音程序的验证见虚拟麦克风文档 |

实机 RC003 的 HID 按键通过型号扩展交给面板与动作映射，ATVV 通知经扩展解码后进入 Agent 的音频路由。开发工具 `rc003-capture` 可单独编译，在手动管道中向 Agent 的 `--decode-rc003` 入口提供 JSONL。[RC003](rc003.md) · [HAL 插件](virtual-microphone.md)

配置 App 的 `Contents/Library/LaunchAgents/xyz.arianet.RemoCon.service.plist` 声明用户作业，`BundleProgram` 指向 `Contents/Helpers/ServiceAgent.app/Contents/MacOS/ServiceAgent`。Agent 在用户的 Mach 服务上监听。面板和 Agent 分别校验对端的 bundle identifier 与签名团队。XPC 负责跨进程通信，`RunAtLoad` 和 `KeepAlive` 由 launchd 执行。AppleScript 的 `check agent status` 查询 `SMAppService.status`，连接到活进程则要使用 Agent 的 `status` RPC。[作业定义](../Service/ServiceAgent/xyz.arianet.RemoCon.service.plist) · [Agent 接口](../Core/AgentProtocol.swift) · [脚本字典](../RemoCon-macOS/RemoCon.sdef)

先前在 macOS 27.2.1 上用命令行 Agent 观察配置 App 的扩展点，ExtensionKit 返回 `Code=16`，消息为 `Host is not entitled observe`。同一作业改为启动后台应用，由该应用定义扩展点并内嵌 provider 后，配置 App 退出时发现和冷启动均成功。该实验采用内嵌驱动的开发构建。当时 `DummyRemote.appex` 位于 **Agent 自己**的 `Contents/Extensions`，共享 Framework 位于外层 App 的 `Contents/Frameworks`。扩展点采用 `.application` 作用域，目前支持随宿主签名与分发的扩展。第三方独立安装、审批和版本兼容属于后续设计。[宿主定义](../Service/ServiceAgent/RemoteProviderPoint.swift) · [Apple ExtensionFoundation](https://developer.apple.com/documentation/extensionfoundation)

## 后台服务与型号扩展的职责（设计取舍）

对配置面板而言，后台服务由用户 Agent 统一对外。Agent 持有设备会话和输出策略，管理对系统采集 helper 的 XPC 连接。launchd 按各自身份启动两个进程。root helper 只为显式接管的设备执行需要特权的 HID I/O，并在连接中断时归还设备。将两者打包为同一可执行文件仍需两份作业、两个进程和一条权限边界；独立的小型 helper 能让系统角色只链接其实际使用的代码。

型号扩展在普通用户上下文中执行。RC003Remote 维护上一帧的按键集合，从 HID 快照产生按下和释放事件。对 ATVV 语音，它处理流状态、组装语音分片并输出 PCM。应用选择什么按键映射、何时启动听写、把 PCM 交给哪个输出，统一由 Agent 决定。ExtensionFoundation 负责扩展生命周期，嵌入关系本身不会传递 root 身份。当前扩展点只接受随宿主分发的 provider。

**原始报告跨进程保留边界。** LaunchDaemon 捕获原始输入，按 ID、长度和原始字节组批。Agent 按顺序交付，RC003Remote 解释键盘报告的槽位、变化和释放。设备准入、队列容量和会话所有权归 LaunchDaemon。现有 Dummy 是合成事件源，可继续验证会话和输出；物理报告解码由实机样本回放验证。[采集](../Service/ServiceDaemon/Capture/ServiceDaemon.swift) · [Agent](../Service/ServiceAgent/ExclusiveCapture.swift) · [型号解码](../RC003Remote/RC003Remote.swift)

**RC003 的实机语音来自 ATVV。** 两次按住说话均在 AB5E0003 收到音频，共 495 条通知。同期 HID 只交付 ID 1 按键边沿。扩展按协商的 120 字节分帧并解码为 16 kHz 单声道 Int16。两段音频经签名 XPC 回放逐样本通过验证。[语音时间轴与解码验收](sayall-audio.md)

## 型号扩展的选择和打包

主 App 的 Embed Agent 阶段引用 Products 下的 ServiceAgent.app 与 ServiceDaemon.app，Embed Frameworks 嵌入 Core.framework，Embed Audio Driver 将 RemoConAudio.driver 放入 Contents/PlugIns。两个型号扩展各自拥有独立 scheme，只依赖 Core。每个扩展在自己的 Contents/Frameworks 携带运行所需的 Core。第三方可使用带 Swift 模块接口的 Core.xcframework 在自己的 Xcode 工程中构建型号驱动。[构建与 SDK 导出](development.md#交付包与独立型号驱动)

每个扩展随包提供 `Provider.plist`。版本 1 支持 `hidDecoder`（按 transport、vendorID、productID 精确匹配）和 `voiceFixture`（有限语音测试源）。ServiceAgent 扫描自身包中的清单，选择唯一匹配，再通过原有 application 作用域的 ExtensionFoundation Monitor 获取可运行的身份。零匹配或多匹配会产生错误。获取真实独占设备时，ServiceDaemon 返回 IOHID 属性供匹配；旧 JSONL 回放缺少 transport 时按原采集器的 BLE 语义读取。设备准入仍由系统 helper 独立校验。

新增型号时，开发者交付自己的扩展 target、实现及清单。打包者将签名的 .appex 嵌入 ServiceAgent 自己的 Contents/Extensions，并检查宿主与嵌套签名。新增协议角色时还需扩展 Core 与宿主之间的契约。[清单格式](../Core/ProviderManifest.swift) · [选择逻辑](../Core/ProviderCatalog.swift)

## 从能力发现到语音交付

面板通过当前版本的 Agent 控制协议查询、开始和停止采集。HID 解码协议为第 1 版，语音 fixture 协议为第 2 版。启动 provider 后，Agent 先调用 `describe` 取得型号、按钮集合与能力。物理型号消费宿主推送的报告或通知。语音 fixture 由 Agent 在同一条连接上以 UUID 标识会话，一次发起一个 `readInput`。回复含 session、provider PID、事件数组和 `isFinal`。Agent 对照连接上实际的 PID 与会话标识再消费数据。语音诊断由已选的 fixture provider 校验回放内容，5 秒交换期限、64 批上限和单批 64 KiB 是这段有限回放的约束。持续遥控器输入需要独立的空闲和重连策略。[接口和事件](../Core/RemoteProvider.swift) · [Agent 读取循环](../Service/ServiceAgent/RemoteProviderHost.swift)

| 输入 | 单位与行为 |
| --- | --- |
| 按键 | 方向、选择、返回、主页、播放暂停、音量、静音和语音，共 12 个逻辑按钮。每个按钮有按下和释放边沿 |
| 麦克风 | 16 kHz、单声道、有符号 Int16 PCM。Dummy 在语音键按住期间提供十帧 10 ms 音频，每样本幅值为 ±4096，组成 400 Hz 方波 |
| 触摸板 | 按 contact 跟踪 began、moved、ended 或 cancelled。左上为原点，两轴归一化到 0 至 1 |
| IMU | 遥控器本地坐标系的加速度（m/s²）和角速度（rad/s）。物理型号需说明轴方向 |
| IR | 接收端交替的 mark/space 时长，以微秒计，从 mark 开始。发射指令需要独立能力 |

`RemoteSession` 将语音键按下、PCM、松键和中断串行交付。正常松键先完成音频输出，再释放映射键，避免听写应用提前结束。中断时取消音频并释放键。设备 ID 和会话 generation 共同标记输入，迟到的旧 PCM 应被丢弃。端到端诊断使用每次运行私有的输出，实测按下、写帧和释放。其他按键与传感器目前由 fixture 校验。用户映射和手势解释属于上层策略。[会话实现](../Core/Session.swift) · [回放源](../DummyRemote/DummyRemote.swift)

## 系统输出与参照项目

键盘或消费控制功能适合用 HID usage 表达。音频需要通过 Core Audio 向接收应用公布输入流。BlackHole 属于音频回环设备，写入播放端后，其他应用可从输入端收音。虚拟麦克风已采用独立的 Core Audio HAL 插件。签名和驱动回环由测试宿主验证，系统音频输入也已通过独立录音程序与实机听写验证。[虚拟麦克风与复测](virtual-microphone.md)

- macOS 参照快照将 ATVV 与 IMA ADPCM 解码放在协议代码中，另有 HID/BLE 输入路径、键盘事件注入和向虚拟设备输出音频的实现。可借鉴报文布局、解码边界和设备选择经验。上游说明其 macOS 软件代码使用 GPL-3.0-only，品牌图标另行授权，随附的 MiRemoteV 2ch 音频驱动派生自 BlackHole。RemoCon 将型号解码放在 provider 边界内，接收端只消费规范化输入。[ATVV 与解码](https://github.com/HD838A/remote-mic-app/blob/a876d3d4632696220a338948d6333cf65b5751ac/Sources/RemoteMic/ATVVProtocol.swift) · [音频输出](https://github.com/HD838A/remote-mic-app/blob/a876d3d4632696220a338948d6333cf65b5751ac/Sources/RemoteMic/AudioOutput.swift)
- Windows 参照快照将 ATVV、ADPCM、PCM 与会话放进 `sayall-core`。WinRT GATT、Raw Input、SendInput 和 WASAPI 归 Windows 层。其接入虚拟音频线缆的路径说明“解码成功”和“STT 应用收齐尾帧”需要分别验证。仓库用作实现参考，复用具体代码时按对应版本和文件核对许可证及归属。[Windows 技术说明](https://github.com/GetSayAll/remote-mic-app-windows/blob/49418e502fa5a902e29d906bcffc52abf9549377/TECHNICAL.md)
