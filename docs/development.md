# 开发与验证

从仓库根目录运行以下命令。本工程的部署目标是 macOS 27.2，已在 macOS 27.2.1 与 Xcode 27.2 上验证。签名集成测试会使用当前用户的开发证书与图形登录会话。若更换 Apple 开发团队，需要同步调整工程签名、App Group、Mach 服务名前缀，以及 App 与 Agent 的签名校验条件。[Xcode 工程](../RemoCon-macOS.xcodeproj/project.xcproj) · [签名及通信标识](../RemoConCore/AgentProtocol.swift)

## 构建与常规测试

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
remocon_build=$(mktemp -d)
xcodebuild -project RemoCon-macOS.xcodeproj -scheme RemoCon-macOS \
  -destination 'platform=macOS' -derivedDataPath "$remocon_build" test
```

常规测试覆盖音频结束与松键的顺序、中断后旧会话数据的处理，以及 Dummy 回放对错误按键和静音数据的拒绝。注册测试按需运行。要覆盖 App → 正式 LaunchAgent → 扩展，可在同一终端执行以下命令。该测试临时注册并在结束时注销服务。已有注册时会跳过，Xcode 测试日志会显示这一状态。[注册集成测试](../RemoCon-macOSTests/RegisteredProviderTests.swift)

```sh
TEST_RUNNER_REMOCON_TEST_REGISTERED_AGENT=1 \
  xcodebuild -project RemoCon-macOS.xcodeproj -scheme RemoCon-macOS \
  -destination 'platform=macOS' -derivedDataPath "$remocon_build" \
  -only-testing:RemoCon-macOSTests/RegisteredProviderTests test
```

面板中的 **Enable** 注册服务。**Run simulation** 在 Agent 内部向会话送入一对键边沿和 160 个静音样本。**Test Dummy Remote** 会发现并启动独立扩展，读取它的样本、运行语音会话并检查产生的 WAV。诊断使用内存中的 F13 键记录器，每次调用都有自己的会话、输出和临时文件。面板只显示结果。AppleScript 的只读入口可用 `tell application id "xyz.arianet.RemoCon-macOS" to check agent status` 调用，这条命令可能唤起配置 App。

## 关闭面板后导出一段音频

退出配置 App 和 Dummy Remote 调试实例，然后在同一终端运行。将最后一行的输出路径换成想保存录音的位置，已有同名文件会在验证成功后被替换。

```sh
xcodebuild -project RemoCon-macOS.xcodeproj -scheme RemoCon-macOS \
  -destination 'platform=macOS' -configuration Release \
  -derivedDataPath "$remocon_build" build
remocon_app="$remocon_build/Build/Products/Release/RemoCon-macOS.app"
codesign --verify --deep --strict "$remocon_app"
python3 Tools/test-headless-provider.py "$remocon_app" --wav "$remocon_build/dummy.wav"
```

脚本从实际产品的 LaunchAgent plist 解析可执行路径，在当前登录会话创建一次性 launchd 作业。它在启动前检查面板和扩展进程，在作业退出后再次检查面板，最后卸载临时作业。这个实验测量后台应用的冷启动及读数。注册测试另外覆盖正式 Mach 服务和调用方签名。[无界面测试工具](../Tools/test-headless-provider.py)

一次成功回放应报告不同的 Agent 和扩展 PID、12 对按钮、1,600 个 PCM 样本、3 个触摸事件、1 个 IMU 事件、1 个 IR 事件以及 1,600 帧 WAV。Agent 使用 AVFAudio 写入和重开 WAV。指定 `--wav` 后，脚本再用 Python 的 `wave` 解码，检查单声道、16 位、16 kHz、1,600 帧，并将全部 PCM 与预期的 400 Hz 方波比较。省略该选项时仍运行原来的文本诊断。音频只在指定路径保留，测试无需选择默认输入设备。

## 定位失败

| 现象 | 检查位置 |
| --- | --- |
| 注册等待用户批准 | 查看配置面板的状态与系统设置中的「登录项」。AppleScript 返回的是注册状态 |
| Agent 无法发现 Dummy | 查看错误中的 enabled、disabled、awaiting approval 计数。检查 Agent 包内的 `.appexpt` 和 `DummyRemote.appex`，以及扩展绑定的宿主标识 |
| 面板连接失败或协议不兼容 | 检查正在注册的构建、App/Agent 的签名条件、Mach 名称和控制协议版本 |
| 服务能启动但回放失败 | 检查 provider 版本、批次的 session/PID、回放截止时间和 `isFinal`。输入计数正确但 WAV 数据不同，可定位到会话交付或音频写入 |
| 冷启动脚本提示已有进程 | 退出对应的调试实例后重跑，脚本会保留已有的用户服务 |

## CoreHID 虚拟键盘与开发签名

Agent 的可选输出使用 CoreHID。键盘报告包含 8 个修饰键和 6 个普通键槽。显式传入 `--virtual-hid` 后，Agent 尝试创建系统键盘，按设备 ID 在 I/O Registry 核对设备名称，随后用 Dummy Remote 的语音键发送 F13（usage 0x68）的按下和释放。普通诊断使用内存键记录器。[输出适配器](../Daemon/VirtualKeyboard.swift) · [报告编码](../RemoConCore/HIDKeyboardReport.swift)

2026-11-27 在 macOS 27.2.1 和 Xcode 27.2 上，当前 Personal Team 的 Apple Development 身份可以签署常规构建。给 Agent 添加 `com.apple.developer.hid.virtual.device` 并启用自动签名后，Xcode 返回 “Personal development teams … do not support the HID Virtual Device capability”。用常规签名启动 Agent 时，`HIDVirtualDevice(properties:)` 返回 nil。系统实际枚举设备及接收报告还需要用具备此能力的开发描述文件验证。[Apple entitlement 文档](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.hid.virtual.device)

以下命令只替换 Agent target 的 entitlements。独立构建目录保证脚本使用本次签名的产物。

```sh
remocon_hid_build=$(mktemp -d)
xcodebuild -project RemoCon-macOS.xcodeproj -scheme RemoCon-macOS \
  -destination 'platform=macOS' -configuration Debug \
  -derivedDataPath "$remocon_hid_build" -allowProvisioningUpdates \
  REMOCON_AGENT_ENTITLEMENTS=Daemon/RemoConAgent-HID.entitlements build && \
python3 Tools/test-headless-provider.py \
  "$remocon_hid_build/Build/Products/Debug/RemoCon-macOS.app" --virtual-hid
```

获得权限后，成功的脚本输出应包含 registry ID 和 F13 down/up dispatched。这个结果覆盖系统枚举与发送 API。验证实际应用读到两个边沿还需在独立接收端观察。

## 后续验收

- **虚拟 HID**。用实际签名构建发布虚拟键盘，从系统枚举设备；在接收端确认按下、释放及中断后的释放。此后再将用户按键映射接至同一输出接口。
- **虚拟麦克风**。选择合适的 Core Audio 实现，让另一进程枚举并打开输入端。以 Dummy 的样本为基准，检查录制时长、连续性和结尾，同时记录所需安装方式与签名能力。
- **首个物理型号**。在设备上验证发现、连接、能力、按键和连续语音，测试断连、重连与旧批次。将解包结果与协议 fixture 对照后，复用现有会话与输出接口。
