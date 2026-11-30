# RemoCon 虚拟麦克风

`RemoConAudio` 是独立的 Xcode bundle target，产物为 `RemoConAudio.driver`。它使用 macOS 的公开 `AudioServerPlugInDriverInterface`。插件工厂发布一个虚拟设备，UID 为 `xyz.arianet.RemoCon.Microphone`，显示名为 **RemoCon Microphone**。发送端可以将 PCM 播放到该设备的输出流，录音客户端从同一设备的输入流收音。[HAL 实现](../RemoConAudio/Driver.c) · [设备属性](../RemoConAudio/Properties.c)

设备的两个方向都是 16,000 Hz、单声道、原生 Float32。写入和读取共用设备采样时钟，驱动按时间戳保存最近 32,768 帧，向输入端报告 2,048 帧（128 ms）固定延迟。多个读取者可以读取同一帧，未写入或已过期的时间段返回零。最后一个客户端停止后，下次启动会重新建立时间基准并清空样本。RemoCon 的 Int16 样本可除以 32,768 转成这个设备的 Float32 样本。

## 构建与验证

在仓库根目录执行。工程的开发目标为 macOS 27.2。

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
audio_build=$(mktemp -d)
xcodebuild -project RemoCon-macOS.xcodeproj -scheme RemoConAudio \
  -configuration Release -destination 'platform=macOS' \
  -derivedDataPath "$audio_build" build
driver="$audio_build/Build/Products/Release/RemoConAudio.driver"
codesign --verify --strict --verbose=2 "$driver"
codesign -dv --verbose=4 "$driver"
xcrun clang -std=c17 -Wall -Wextra Tools/test-audio-driver.c \
  -framework CoreAudio -framework CoreFoundation -o "$audio_build/audio-probe"
"$audio_build/audio-probe" "$driver"
```

测试宿主用 CFPlugIn 从产物的 Info.plist 找到工厂，通过公开接口枚举设备和流，用大小不同的写入与读取缓冲区跨越环形缓冲区边界，逐帧比较两个读取者的结果。它还检查过期样本与重启后的静音。要使用实际 Dummy Remote 录音，可将 1,600 帧单声道 Int16 WAV 的 PCM 提取为 little-endian 裸数据，并将文件路径作为探针的第二个参数。[测试宿主](../Tools/test-audio-driver.c) · [Dummy WAV 导出](development.md)

## 签名和系统安装

此 target 用工程团队的 Apple Development 身份进行开发签名。HAL 插件通过 CFPlugIn 提供音频设备，无需为本实现申请 DriverKit 或 HID Virtual Device entitlement。

独立宿主测试可在构建目录运行。要让 macOS 的设备列表和 STT 应用看到这个麦克风，系统音频服务需要从 `/Library/Audio/Plug-Ins/HAL` 加载该 bundle。系统安装涉及管理员权限，重新启动音频服务会中断正在使用的音频。安装后的验收应从普通客户端枚举上述 UID，将输出明确绑定到该设备，再从独立录音客户端检查起始帧和末帧。当前 Agent 的音频诊断仍导出 WAV，实时写入此设备是单独的接入工作。
