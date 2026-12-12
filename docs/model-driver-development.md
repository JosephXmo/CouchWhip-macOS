# CW 型号驱动扩展开发指南

型号驱动把一台遥控器的原始输入翻译成 CW 事件。例如，同一个物理按键在 RC003 上以 HID usage `0x3E` 出现，驱动把它翻译成 `.button(.voice, pressed: true)`。同一个驱动可用于用户为该按钮选择的不同映射。本文提供一个可回放的单键扩展，并说明怎样给真实型号接入音频。[动作适配器开发指南](action-adapters.md)

## 1. 先确定设备能提供什么

1. 从实物取得 IOHID 的 `VendorID`、`ProductID` 和完整的 `Transport` 字符串，保存报告描述符。为一次按下、持续按住、松开、两个键同时按住和重连各采一组带报告 ID 的样本。蓝牙设备的广播名可能相同，型号清单按设备属性匹配。
2. 查清每个报告 ID 对应的位布局、长度、字节序，以及传入的数据是否带前导报告 ID。按键快照要与上次有效快照做差分。遇到协议定义的错误状态，保留旧快照，避免把一次解析失败变成全键释放。
3. 有麦克风的型号还要记录流开始、停止、原始通知、分片边界和采样格式。至少保留两次独立录音。RC003 的第二段首包比 Mac 收到语音键按下早 29.2 ms，按 HID 时间截取音频会丢掉开头。[已有 HID 样本](../Fixtures/RC003/) · [真实语音时间轴](../Fixtures/RC003/2026-12-07-atvv/timeline.jsonl)

```mermaid
sequenceDiagram
    participant H as ServiceDaemon／IOHID
    participant A as ServiceAgent
    participant D as 本设备的型号扩展
    H-->>A: 设备属性、reportID、原始字节
    A->>D: 建立 XPC，describe()
    D-->>A: 协议版本、型号、逻辑按钮、能力
    A->>D: decode(reportID, bytes)
    D-->>A: 零或多个按钮边沿
    A->>D: decodeGATT(characteristic, bytes, afterGap)
    D-->>A: 零或多块 PCM
    A->>A: 按设备会话维护按钮、映射和音频路由
```

## 2. 建立扩展 target

在 Xcode 中建立 **macOS Generic Extension**，选择无界面 ExtensionKit target。可对照工程里的 `RC003Remote`。例如将产品命名为 `GuideRemote.appex`，并选择唯一的扩展 bundle identifier。第三方项目可链接同版本的 `Core.xcframework`。在 CW 工程内可直接依赖 `Core` target 并链接 `Core.framework`。[参考 target](../CouchWhip.xcodeproj/project.xcproj) · [Core SDK 导出步骤](development.md#交付包与独立型号驱动)

| 配置位置 | 值或操作 |
| --- | --- |
| 产品类型 | `extensionkit-extension`，Swift 入口遵循 `AppExtension` |
| 部署目标 | 与交付的 CW / Core 相容。本工程为 macOS 27.2 |
| 扩展点 | `host: "xyz.arianet.CouchWhip.Service", name: "remote-provider"`。第三方 target 使用自己的产品 ID。绑定中的 host 取自 CW 的 ServiceAgent |
| Build Settings | `EX_ENABLE_EXTENSION_POINT_GENERATION = YES`、`GENERATE_INFOPLIST_FILE = YES`、`APPLICATION_EXTENSION_API_ONLY = YES`，启用 App Sandbox 和 Hardened Runtime |
| Frameworks | 将 Core 设为 **Embed & Sign**，扩展的 Runpath Search Paths 包含 `@executable_path/../Frameworks` |
| Copy Bundle Resources | 加入下节的 `Provider.plist`。它最终应位于扩展的 `Contents/Resources/` |
| 签名 | 开发验收用 Apple Development 签名。检查扩展和它内嵌的 Core.framework 的签名 |

型号驱动可以作为签名的 `.appex` 单独构建。通过 **File → Import Model Driver…** 选择该文件，主面板会检查扩展的标识、型号清单、目标 ExtensionKit 扩展点、代码签名和 App Sandbox 权限，并显示只读校验结果。也可以在 Finder 中选择 **打开方式 → 其他…** 并手动选 CouchWhip。实际运行要求 macOS 注册并启用扩展。

如果扩展已装入签名 App，将该 App 放入 Applications，然后在 CouchWhip 里选择 **File → Import Model Driver…** 并选中它。CouchWhip 校验 App 和扩展的签名及扩展清单，将副本保存到共享容器供型号匹配使用。macOS 从已注册的原始 App 启动扩展，ServiceAgent 会检查运行进程是否与导入包的签名代码一致。保留原始 App。系统要求批准时，在 **系统设置 → 通用 → 登录项与扩展** 启用驱动，设备列表随后更新。[扩展点定义](../Service/ServiceAgent/RemoteProviderPoint.swift) · [驱动导入](../Core/ModelDriverStore.swift)

## 3. 写型号清单

下面的示例是一台用于回放测试的合成设备，VID 为 65535，PID 为 1，transport 为 `Virtual`。它的 ID 3 报告以单个字节表示选择键的状态，0 表示松开，1 表示按住。

```xml
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
    <key>version</key><integer>1</integer>
    <key>role</key><string>hidDecoder</string>
    <key>device</key>
    <dict>
        <key>vendorID</key><integer>65535</integer>
        <key>productID</key><integer>1</integer>
        <key>transport</key><string>Virtual</string>
    </dict>
</dict>
</plist>
```

VID 和 PID 都是无符号 16 位整数。宿主先检查清单版本，再按 `role` 和整个 `device` 值做相等比较，同一组属性必须唯一命中。两只同型号设备可以命中同一个驱动，驱动为每个新连接创建独立解码器。型号匹配使用的 VID/PID/transport 描述硬件类型。IOHID 的 PhysicalDeviceUniqueID 或当前 registry ID 标识实物实例，新的接管会话另分配 generation。驱动复用同一种解码规则，各连接独立保存按键与音频状态。`legacyReplayArgument` 可省略，新驱动直接使用 `--decode-hid` 进行回放。RC003 的实测匹配项为十进制 `10007` / `12984` 和 `Bluetooth Low Energy`。[清单结构](../Core/ProviderManifest.swift) · [RC003 清单](../RC003Remote/Provider.plist)

**增加实机型号需要同时验证清单与传输。** 清单的 VID、PID 和 transport 应与设备的 HID 注册表属性完全一致。以真实设备接管确认 helper 可以取得 HID 报告，并核对格式和按键事件。以独立的 GATT 接口传送语音的型号还需要 Agent 支持该设备的服务协议。下节的合成 fixture 可以先在没有实物和系统独占权限的条件下验证解码。[设备采集实现](../Service/ServiceDaemon/Capture/ServiceDaemon.swift)

## 4. 实现一个可以运行的按键驱动

将下面的内容放在 target 的 `GuideRemote.swift` 中。每条 XPC 连接有自己的 `GuideDecoder`。新一帧与旧状态相同时返回空数组。在输入正常结束时补发尚未释放的按钮。

```swift
import Core
import ExtensionFoundation
import Foundation

@main
struct GuideRemote: AppExtension {
    @AppExtensionPoint.Bind
    var extensionPoint: AppExtensionPoint {
        AppExtensionPoint.Identifier(host: "xyz.arianet.CouchWhip.Service",
                                     name: "remote-provider")
    }

    var configuration: some AppExtensionConfiguration {
        ConnectionHandler { (connection: NSXPCConnection) in
            connection.exportedInterface = NSXPCInterface(with: HIDRemoteDecoderProtocol.self)
            connection.exportedObject = GuideDecoder()
            connection.resume()
            return true
        }
    }
}

private final class GuideDecoder: NSObject, HIDRemoteDecoderProtocol {
    private var pressed = false

    func describe(reply: @escaping (Int, Data) -> Void) {
        let descriptor = ProviderDescriptor(model: "GuideRemote", buttons: [.select],
                                            capabilities: [.buttons])
        reply(1, (try? JSONEncoder().encode(descriptor)) ?? Data())
    }

    func decode(reportID: Int, bytes: Data, reply: @escaping (Data?, String?) -> Void) {
        guard reportID == 3 else { send([], reply); return }
        guard bytes.count == 1, let value = bytes.first, value <= 1 else {
            reply(nil, "Expected a single 0 or 1 in report 3.")
            return
        }
        change(value == 1, reply)
    }

    func endInput(reply: @escaping (Data?, String?) -> Void) {
        change(false, reply)
    }

    private func change(_ next: Bool, _ reply: (Data?, String?) -> Void) {
        guard pressed != next else { send([], reply); return }
        pressed = next
        send([.button(.select, pressed: next)], reply)
    }

    private func send(_ events: [RemoteInput], _ reply: (Data?, String?) -> Void) {
        do { reply(try JSONEncoder().encode(events), nil) }
        catch { reply(nil, error.localizedDescription) }
    }
}
```

### XPC 数据契约

| 方法 | 宿主交付 | 驱动回复 |
| --- | --- | --- |
| `describe(reply:)` | 新连接开始 | 版本 `1` 和 JSON 编码的 `ProviderDescriptor`。宿主要求 HID 驱动声明 `.buttons`。仅在可以输出相应事件时再声明 `.microphone` 等能力 |
| `decode(reportID:bytes:reply:)` | 一条 HID 报告的 ID 与 IOHID 原始字节。每条报告的长度可以不同 | JSON 编码的 `[RemoteInput]`，或 `nil` 和错误信息。一次快照可产生多个边沿。状态未变化、可忽略的报告 ID 都回复编码后的 `[]` |
| `decodeGATT(characteristic:bytes:afterGap:reply:)` | 可选方法。特征 UUID、该次通知字节，以及是否发生已知传输中断 | 同样编码的事件数组。输入不足以构成一帧时，保留本连接的残片并回复 `[]` |
| `endInput(reply:)` | 回放结束或宿主显式终止当前输入 | 释放当前仍按住的键，清空半帧和会话状态。宿主也会在进程或连接失效时结束设备会话 |

每次调用都应恰好回复一次，空事件也要回复。宿主为 `describe` 和每个解码调用分别设置 5 秒期限。Core 的 `Codable` 枚举、按钮名称和 PCM 数值表示是双方共同的编码约定，直接使用对应版本的 Core 即可。运行时批量 HID 包的拆分由宿主完成，每个扩展调用只包含一条报告。[协议签名](../Core/HIDRemoteDecoderProtocol.swift) · [事件模型](../Core/RemoteProvider.swift) · [HID 批次格式](../Service/ServiceDaemon/IPC/HIDReportBatch.swift)

## 5. 构建签名集成测试包并进行第一次回放

1. 在临时集成测试工程中，给 `ServiceAgent` 增加对新扩展 target 的依赖。外部工程交付预构建产物时，在集成测试工程引用交付的 `.appex`。
2. 在集成测试工程的 **ServiceAgent target** 添加 Copy Files 阶段，目标路径为 `$(CONTENTS_FOLDER_PATH)/Extensions`。加入 `GuideRemote.appex` 并启用 Code Sign On Copy。主 App 原有阶段会将整个 ServiceAgent.app 嵌入 `Contents/Helpers`。
3. 用当前项目的 Xcode 与签名身份构建。下面的检查以示例扩展已加入宿主为前提，在 CW 仓库根目录执行。

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
cw_build=$(mktemp -d)
xcodebuild -project CouchWhip.xcodeproj -scheme CouchWhip \
  -configuration Release -destination 'generic/platform=macOS' \
  -derivedDataPath "$cw_build" build

cw_app="$cw_build/Build/Products/Release/CouchWhip.app"
host="$cw_app/Contents/Helpers/ServiceAgent.app"
driver="$host/Contents/Extensions/GuideRemote.appex"
agent="$host/Contents/MacOS/ServiceAgent"
plutil -lint "$driver/Contents/Resources/Provider.plist"
plutil -extract EXAppExtensionAttributes.EXExtensionPointIdentifier raw \
  "$driver/Contents/Info.plist"
test -f "$host/Contents/Extensions/ServiceAgent.appexpt"
test -e "$driver/Contents/Frameworks/Core.framework/Core"
codesign --verify --deep --strict "$cw_app"
```

扩展点检查应输出 `xyz.arianet.CouchWhip.Service.remote-provider`。用以下六行 JSONL 驱动真实宿主和扩展。第 4 行是无关的报告。第 6 行在选择键仍按下时结束输入。

```sh
"$agent" --decode-hid <<'JSONL'
{"event":"ready","vid":65535,"pid":1,"transport":"Virtual"}
{"event":"report","id":3,"hex":"01"}
{"event":"report","id":3,"hex":"01"}
{"event":"report","id":9,"hex":"ff"}
{"event":"report","id":3,"hex":"01"}
{"event":"end"}
JSONL
```

标准输出应恰好是下列两行，退出码为 0。

```text
select down
select up
```

再把第 5 行改为 `{"event":"report","id":3,"hex":"00"}`，输出仍应相同，这次释放来自普通报告。把第 2 行的 hex 改为 `02`，应返回非零并报告格式错误。把头部 PID 改为未被其他清单声明的值，应在选择驱动时报告匹配失败。这四个用例分别覆盖结束清场、物理松开、损坏报告和错误型号。

2026-12-11 使用本页 Swift、清单和 JSONL 在独立目录构建了 Apple Development 签名的 GuideRemote 与 CW 宿主。上述四个用例经 ExtensionKit 和 XPC 实际运行，前两项各输出一对边沿，后两项分别得到预期的格式错误和型号选择错误。测试使用合成设备身份。

宿主选择驱动后，先注册自己的 bundle，使用 ExtensionFoundation Monitor 找到匹配的扩展身份，再申请扩展进程并创建 XPC 连接。监控器尚未发现身份时，宿主尝试将选中的嵌入产物交给 PlugInKit 建立索引。签名和系统启用状态仍会影响结果。[实际发现和启动逻辑](../Service/ServiceAgent/RemoteProviderHost.swift)

## 6. 给真实型号接入音频

驱动声明 `.microphone` 并实现可选的 `decodeGATT`。在 RC003 路径中，Agent 管理 CoreBluetooth 连接、通知订阅和能力查询，型号扩展解释通知中的协议字段。采用其他服务或其他启停协议的设备，还需要相应的 Agent 传输支持。当前清单没有声明任意 GATT UUID 或写命令的字段。[传输实现](../Service/ServiceAgent/ATVVInput.swift) · [RC003 解码器](../RC003Remote/ATVVVoiceDecoder.swift)

**同型号外设如何关联。** 每个 HID 会话先尝试匹配 PhysicalDeviceUniqueID 与已连接 ATVV 外设的 CoreBluetooth UUID。需要回退时，helper 提供在已连接 HID 清单中唯一的非空序列号，Agent 读取各 ATVV 候选的标准 Device Information 服务（180A）的 Serial Number String（2A25）。候选清单保持一致、每个候选都可读取、且恰好一项相符时才建立音频连接。仅有相同的设备名时保持等待。首次核实后的 peer UUID 固定于本次 HID 租约，每个 peer 同时只能由一条租约持有。

慢消费者可能让 512 项的事件队列填满。Agent 先保留队列里连续的数据，然后交付一次 reset，再重新连接、订阅和查询能力。已在一只 PonyBoy 上验证真实能力握手、仅按序列号关联和本地注入溢出后的重新握手。同名候选、重复/不可读序列号、候选变动及租约竞争另有确定性测试。[身份匹配回归](../Tools/test-atvv-identity.swift)

| RC003 输入 | 驱动处理 |
| --- | --- |
| 0004 控制通知的 `0B` 能力回复 | 校验协议和格式，从已验证的字段取得压缩帧长度。本机实测长度为 120 字节 |
| 0004 的 `04` 流开始 | 重置 predictor、step index 和残片，按协商格式进入本次语音会话 |
| 0003 音频通知 | 按帧长累积。每个完整帧用高半字节在先的 IMA ADPCM 解码，跨帧保持 predictor 和 index。返回按时间顺序的 `.microphone(samples: [Int16])` |
| 0004 的 `00`、当前实现遇到的 `0A` 同步包、传输缺口 | 丢弃残片并停止使用旧解码状态。对已知缺包，宿主可以用 `characteristic: "", bytes: Data(), afterGap: true` 表达重置。收到有效的新开始后继续 |
| 新设备会话或输入终止 | 初始化/清除全部设备状态。设备掉线可直接导致 XPC 连接失效，资源应随连接对象释放 |

PCM 合约是 **16,000 Hz、单声道、有符号 Int16**。一个样本表示一个采样时刻，编码成 JSON 交付时为 Swift 数值数组。Agent 回放命令导出的是小端裸 PCM。每个驱动连接只交付本设备的样本。Agent 用设备会话关联样本。CW - Mixed Voice 汇集所有连接的来源，CW - Selected Voice 取主窗口所选主要控制设备的流。切换主要设备由 Agent 改变路由。HAL 负责发布音频设备及音量。每台遥控器应各自维护按住集合、半帧、codec 状态和流起止。设备 A 的断连只结束 A 的状态。[Agent 路由](../Service/ServiceAgent/VoiceRouting.swift) · [虚拟麦克风](virtual-microphone.md) · [语音实测](sayall-audio.md)

用样本回归时，先让参照解码器或独立录音确认内容，记录样本总数，再经过真实 XPC 逐样本比较。已有 RC003 样本为 60,240 与 58,560 个样本，包含两次不同起始时序。脚本还会改变分片方式、制造半帧、显式报告缺包和断连。协议缺少已验证序号时，静默丢失一个完整通知通常无法仅从余下载荷定位。按上一节的方式将 `RC003Remote.appex` 嵌入签名集成测试包后，运行以下命令。

```sh
python3 Tools/test-rc003.py "$cw_app"
python3 Tools/test-rc003-voice.py "$cw_app"
"$agent" --decode-gatt-pcm < Fixtures/RC003/2026-12-07-atvv/timeline.jsonl > "$cw_build/voice.s16le"
wc -c "$cw_build/voice.s16le"
```

最后一项应为 237,600 字节。若要新增触控、IMU 或 IR，Core 已定义 `.touch`、`.motion`、`.infrared` 类型。上层消费者也需要实现对应的行为。真实按键与当前的语音输出路径分别消费 `.button` 与 `.microphone`。

## 7. 使用 voiceFixture 做有限诊断

`voiceFixture` 用于像 DummyRemote 这样的主动回放源。清单取 `version = 1`、`role = voiceFixture`，省略 `device`。导出 `RemoteProviderProtocol`，在 `describe` 中返回 `ProviderContract.version`（当前为 2）和能力描述。Agent 按顺序调用 `readInput(session:reply:)`，扩展返回 JSON 编码的 `RemoteInputBatch`，其中包含相同的 session、扩展的实际 PID、事件数组与 `isFinal`。最后用 `validateReplay` 比对宿主实际收到的事件。[DummyRemote 示例](../DummyRemote/DummyRemote.swift) · [fixture 接口](../Core/RemoteProvider.swift)

测试宿主必须实际嵌入该 fixture。把 `DummyRemote.appex` 嵌入 ServiceAgent 后，可运行 `"$agent" --test-dummy-remote --wav > "$cw_build/dummy.wav"`。此有限诊断整次读取受 5 秒期限、最多 64 批及每批 65,536 字节的约束。HID 驱动的 `describe` 使用第 1 版协议，两个版本独立演进。

## 8. 故障定位

| 现象 | 先检查 |
| --- | --- |
| 构建成功，宿主报 `No bundled hidDecoder matches` | 检查 Agent 自身包内的扩展目录、资源文件名、plist 整数类型、清单版本、transport 的大小写和空格。旧 fixture 省略 transport 时会按 `Bluetooth Low Energy` 匹配 |
| `Multiple providers match` | 检查宿主是否同时嵌入了两个声明相同三元组的驱动。为测试设备使用独立身份 |
| `unavailable (disabled…, awaiting approval…)` | 核对生成的扩展点 ID 和宿主、扩展与 Core 的签名。用 `pluginkit -m -A -D -v -i <扩展的 bundle ID>` 查看注册路径及重复开发构建 |
| 扩展刚启动就退出，或 XPC 失效 | 检查 `Contents/Frameworks/Core.framework`、runpath、目标架构和系统日志。驱动应在 `ConnectionHandler` 中设好 `exportedInterface`、对象并调用 `resume()` |
| `Incompatible HID decoder` / `Provider timed out` | 检查 `describe` 版本、`.buttons`、编码后的描述符，以及每个分支是否恰好调用 reply 一次 |
| 回放通过，实机没有数据 | 分别检查 helper 的真实准入条件、输入监控、HID 接管、GATT 外设关联、订阅确认与能力协商。用已知数据确认传输到达扩展，再排查解码 |
| 两次录音互相污染，或多台设备出现相同的按键状态 | 检查静态可变状态与共享单例。为每个连接创建解码器。覆盖单台掉线、按住时退出、同型号并发和前一段存在半帧等用例 |

交付时一起提供签名的 `.appex`、实测的系统/固件版本、清单匹配项、覆盖按下与释放的最小 fixture、期望输出，以及有音频时的已知格式和参考样本。打包者可先在隔离构建中验收，再用真实设备核对绑定与断连清理。
