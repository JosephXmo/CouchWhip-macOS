# 开发与验证

从仓库根目录运行以下命令。本工程的部署目标是 macOS 27.2，已在 macOS 27.2.1 与 Xcode 27.2 上验证。签名集成测试会使用当前用户的开发证书与图形登录会话。若更换 Apple 开发团队，需要同步调整工程签名、App Group、Mach 服务名前缀，以及 App 与 Agent 的签名校验条件。[Xcode 工程](../RemoCon-macOS.xcodeproj/project.xcproj) · [签名及通信标识](../Core/AgentProtocol.swift)

## 构建与常规测试

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
remocon_build=$(mktemp -d)
xcodebuild -project RemoCon-macOS.xcodeproj -scheme RemoCon-macOS \
  -destination 'platform=macOS' -derivedDataPath "$remocon_build" test
```

常规测试覆盖音频结束与松键的顺序、中断后旧会话数据的处理，以及 Dummy 回放对错误按键和静音数据的拒绝。注册测试按需运行。要覆盖 App → 正式 LaunchAgent 的内置模拟，可在同一终端执行以下命令。该测试临时注册并在结束时注销服务。已有注册时会跳过，Xcode 测试日志会显示这一状态。[注册集成测试](../RemoCon-macOSTests/RegisteredProviderTests.swift)

```sh
TEST_RUNNER_REMOCON_TEST_REGISTERED_AGENT=1 \
  xcodebuild -project RemoCon-macOS.xcodeproj -scheme RemoCon-macOS \
  -destination 'platform=macOS' -derivedDataPath "$remocon_build" \
  -only-testing:RemoCon-macOSTests/RegisteredProviderTests test
```

面板中的 **Register & Enable** 注册用户 Agent 和系统 Daemon，并引导完成输入监控授权。**Run simulation** 在 Agent 内部向会话送入一对键边沿和 160 个静音样本。在配有 Dummy 的集成测试宿主中，**Test Dummy Remote** 会发现并启动扩展，读取它的样本、运行语音会话并检查产生的 WAV。诊断使用内存中的 F13 键记录器，每次调用都有自己的会话、输出和临时文件。面板只显示结果。AppleScript 的只读入口可用 `tell application id "xyz.arianet.RemoCon-macOS" to check agent status` 调用，这条命令可能唤起配置 App。

## 交付包与独立型号驱动

主 App 的 Release Archive 包含配置面板、Core.framework、ServiceAgent.app、ServiceDaemon.app 和 RemoConAudio.driver。Agent 与 Daemon 由 Xcode 的 Embed Agent 阶段从 Products 复制，音频驱动位于主 App 的 Contents/PlugIns。构建两个型号的独立 Release 产物并导出二进制 SDK 可执行以下命令。

```sh
xcodebuild -project RemoCon-macOS.xcodeproj -scheme RemoCon-macOS \
  -configuration Release -destination 'generic/platform=macOS' \
  -archivePath "$remocon_build/RemoCon.xcarchive" archive
for model in DummyRemote RC003Remote; do
  xcodebuild -project RemoCon-macOS.xcodeproj -scheme "$model" \
    -configuration Release -destination 'generic/platform=macOS' \
    -derivedDataPath "$remocon_build/$model" build
done
xcodebuild -create-xcframework \
  -framework "$remocon_build/RC003Remote/Build/Products/Release/Core.framework" \
  -output "$remocon_build/Core.xcframework"
```

Xcode 导出时会移除工具链专用的二进制 swiftmodule，保留公开的 swiftinterface。签发 SDK 时，先给导出后的 framework 切片签名，再签整个 XCFramework。`remocon_signing_identity` 取本次 Xcode 签名证书的 SHA-1，可在构建日志的 codesign 命令中找到。

```sh
for slice in "$remocon_build"/Core.xcframework/*/Core.framework; do
  codesign --force --sign "$remocon_signing_identity" \
    --preserve-metadata=identifier,entitlements,flags,runtime,requirements "$slice"
done
codesign --sign "$remocon_signing_identity" "$remocon_build/Core.xcframework"
codesign --verify --strict "$remocon_build/Core.xcframework"
```

每个 scheme 在各自的 Build/Products/Release 下生成同名 .appex。外部开发者在 macOS ExtensionKit target 中链接 Core.xcframework，设置 Embed & Sign，使用自己的 bundle identifier 和签名。参照 RC003Remote，在扩展中以 `@AppExtensionPoint.Bind` 绑定宿主的 remote-provider 扩展点，将 Provider.plist 加入扩展资源。可用 `import Core` 实现 HIDRemoteDecoderProtocol 或 RemoteProviderProtocol。[RC003 示例](../RC003Remote/RC003Remote.swift) · [型号清单](../RC003Remote/Provider.plist)

## 关闭面板后导出一段音频

此项是之前内嵌 Dummy 的签名集成构建的回归命令。当前交付包等待面板安装及 Agent 加载独立扩展的下一阶段。使用已有的集成测试 App 时，退出配置面板和 Dummy Remote 调试实例，然后在同一终端运行。将最后一行的输出路径换成想保存录音的位置，已有同名文件会在验证成功后被替换。

```sh
remocon_app="/path/to/integration-build/RemoCon-macOS.app"
codesign --verify --deep --strict "$remocon_app"
python3 Tools/test-headless-provider.py "$remocon_app" --wav "$remocon_build/dummy.wav"
```

脚本从实际产品的 LaunchAgent plist 解析可执行路径，在当前登录会话创建一次性 launchd 作业。它在启动前检查面板和扩展进程，在作业退出后再次检查面板，最后卸载临时作业。这个实验测量后台应用的冷启动及读数。注册测试另外覆盖正式 Mach 服务和调用方签名。[无界面测试工具](../Tools/test-headless-provider.py)

一次成功回放应报告不同的 Agent 和扩展 PID、12 对按钮、1,600 个 PCM 样本、3 个触摸事件、1 个 IMU 事件、1 个 IR 事件以及 1,600 帧 WAV。Agent 使用 AVFAudio 写入和重开 WAV。指定 `--wav` 后，脚本再用 Python 的 `wave` 解码，检查单声道、16 位、16 kHz、1,600 帧，并将全部 PCM 与预期的 400 Hz 方波比较。省略该选项时仍运行原来的文本诊断。音频只在指定路径保留，测试无需选择默认输入设备。

## 定位失败

| 现象 | 检查位置 |
| --- | --- |
| 注册等待用户批准 | 查看配置面板的状态与系统设置中的「登录项」。AppleScript 返回的是注册状态 |
| 面板显示 “Host is not entitled observe” | 查看错误中的 host、point、driver 和底层错误域/码。这发生在 ExtensionKit 建立监视器时。核对报告路径中的 ServiceAgent.app 自己包含 `Contents/Extensions/ServiceAgent.appexpt`、定义了该 point，并且当前后台注册指向同一签名构建。 |
| bundled driver 没有 enabled identity | 观察器已打开，错误列出这个扩展点的 enabled、disabled、awaiting approval 总数。结合当前扩展注册和系统设置核对具体型号。 |
| No bundled hidDecoder matches | 包内清单选择阶段未找到匹配项。检查错误指定的 Contents/Extensions 目录、Provider.plist 格式和设备 VID/PID/transport。 |
| Agent 无法发现 Dummy | 查看错误中的 enabled、disabled、awaiting approval 计数。检查 Agent 包内的 `.appexpt` 和 `DummyRemote.appex`，以及扩展绑定的宿主标识 |
| 面板连接失败或协议不兼容 | 检查正在注册的构建、App/Agent 的签名条件、Mach 名称和控制协议版本 |
| 服务能启动但回放失败 | 检查 provider 版本、批次的 session/PID、回放截止时间和 `isFinal`。输入计数正确但 WAV 数据不同，可定位到会话交付或音频写入 |
| 冷启动脚本提示已有进程 | 退出对应的调试实例后重跑，脚本会保留已有的用户服务 |

## 后续验收

- **虚拟麦克风**。选择合适的 Core Audio 实现，让另一进程枚举并打开输入端。以 Dummy 的样本为基准，检查录制时长、连续性和结尾，同时记录所需安装方式与签名能力。
- **首个物理型号**。在设备上验证发现、连接、能力、按键和连续语音，测试断连、重连与旧批次。将解包结果与协议 fixture 对照后，复用现有会话与输出接口。
