# CW 虚拟麦克风

录音或听写应用可以按用途在设备列表中选择两个麦克风。**CW - Mixed Voice** 收取所有正在送音的已连接遥控器。**CW - Selected Voice** 收取 CW 主窗口选定的主要控制设备。仅有一只遥控器送音且它正是主设备时，两路可以包含相同的声音。多只遥控器同时说话时，Mixed 包含重叠的声音；主设备静音或断开时，Selected 提供静音。

| 用途 | HAL 设备名称 | 稳定 UID | 声道 |
| --- | --- | --- | --- |
| 应用录制混音 | CW - Mixed Voice | `xyz.arianet.CouchWhip.Microphone` | 1 进 0 出 |
| 应用录制主设备 | CW - Selected Voice | `xyz.arianet.CouchWhip.SelectedVoice` | 1 进 0 出 |
| Agent 写入混音 | CW Agent Feed - Mixed | `xyz.arianet.CouchWhip.AgentFeed` | 隐藏，0 进 1 出 |
| Agent 写入主设备 | CW Agent Feed - Selected | `xyz.arianet.CouchWhip.SelectedVoice.AgentFeed` | 隐藏，0 进 1 出 |

命名迁移后，四个设备使用上表中的 CouchWhip UID。升级时若录音应用仍保存旧 UID，请重新选择 **CW - Mixed Voice** 或 **CW - Selected Voice**。Agent 按各自的 UID 定位两个送音端。

## 设备与时钟

`CouchWhipAudio.driver` 使用 macOS 的 `AudioServerPlugInDriverInterface`。四个端点共用一个时钟域，时基在驱动初始化时建立。每个样本占 4 字节，格式为单声道、16 kHz、本机字节序的 Float32。[HAL 实现](../CouchWhipAudio/Driver.c)

每路用独立的环形缓冲区把送音端的帧交给对应的录音端。环形缓冲区各保留 32,768 帧，录音端报告 2,048 帧（128 ms）固定延迟。同一路上的多个客户端可读取相同的时间段。未写入、已过期或被禁用的输入返回零。某一路的最后一个客户端停止后，该路下次启动会清空缓冲区，另一条路仍按原时钟继续运行。

两个麦克风在 Audio MIDI Setup 中分别提供输入主音量。增益在读取时施加，默认 1.0，设为 0 即静音。每路分别发布标量音量和分贝属性变更。隐藏属性控制普通设备列表的展示范围。[设备属性](../CouchWhipAudio/Properties.c)

Agent 在物理语音边沿固定目标适配器。Mixed 持续解码接收音频；每只遥控器的 Selected 路径独立按顺序等待 begin 回执、播放及排空。上一段 Selected 回执延迟时，下一段 Mixed 仍然可以录入。每个源最多缓冲 512 条 Selected 事件。超限会取消该源的 Selected 投递，在下次流开始时重新建立。用 `Tools/test-selected-delivery.swift` 与 `Service/ServiceAgent/SelectedVoiceDelivery.swift`、当前 Core.framework 编译可复测连续两段和回执等待期间的取消。

## 构建和独立验证

从仓库根目录执行下列命令可以直接加载构建产物。系统插件目录与正在运行的音频服务无需参与此项测试。

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
audio_build=$(mktemp -d)
xcodebuild -project CouchWhip.xcodeproj -scheme CouchWhipAudio \
  -configuration Release -destination 'platform=macOS' \
  -derivedDataPath "$audio_build" build
driver="$audio_build/Build/Products/Release/CouchWhipAudio.driver"
codesign --verify --strict --verbose=2 "$driver"
xcrun clang -std=c17 -Wall -Wextra -Werror Tools/test-audio-driver.c \
  -framework CoreAudio -framework CoreFoundation -o "$audio_build/audio-probe"
"$audio_build/audio-probe" "$driver"
```

测试宿主用 CFPlugIn 载入工厂，通过公开 HAL 属性检查设备清单、四个 UID、显示名称、方向、所有权和音量控件，并同时开启两条路。两个线程将不同的 1,600 帧信号写到相同样本时刻，每路的两个读取者以不同于写端的缓冲大小跨越环形边界，逐样本核对结果。测试另行验证 Mixed 半音量、Selected 禁用输入、过期数据静音，以及 Mixed 重启后 Selected 数据连续。可将 1,600 帧单声道 Int16 小端裸 PCM 的路径作为探针第二个参数，用自己的信号验证 Mixed。[独立测试宿主](../Tools/test-audio-driver.c)

## 安装与验证记录

要让系统和录音应用列出双麦克风，Core Audio 需要从 `/Library/Audio/Plug-Ins/HAL` 加载新版签名的 `CouchWhipAudio.driver`。先在 **CouchWhip → Background Services** 注册并批准 ServiceDaemon，再通过 **CouchWhip → Audio Driver** 安装、更新或卸载。管理操作完成后，应用会检查 Core Audio 是否已加载变更，并在需要时提示重启。在 Audio MIDI Setup 核对两个公开设备均显示一个输入声道，再在录音客户端中选择 Mixed 或 Selected。

### 通过系统录音客户端复测

已安装新版 HAL 的 Mac 上，以下命令编译仓库中的生产 `VoiceRouting`、两个送音端的播放器和测试信号源。将参数替换成包含当前 `Core.framework` 的构建产品目录，确保 `ffmpeg` 提供 AVFoundation 采集端。

```sh
python3 Tools/test-system-audio-routing.py /path/to/Build/Products/Release --recordings /tmp/cw-routing-takes
```

传入 `--recordings` 会新建该目录并保留两个 WAV 与两个录音日志，省略时使用临时目录。测试通过专用 UserDefaults suite 模拟主面板选择，然后在退出时删除该 suite。两个录音进程同时以设备名称打开两个公开输入，采集 16 kHz 单声道 PCM。400 Hz 和 1000 Hz 分别代表两个遥控器的输入。每阶段持续 1.5 秒，脚本在稳定部分抽取三个 100 ms 窗口，将两种频率的实测振幅与该设备的输入增益和预期频谱比较。通过的频率允许 ±10% 幅度误差，应静音的频率要求低于满幅测试音的 1.5%。[系统测试](../Tools/test-system-audio-routing.py) · [生产路由测试信号源](../Tools/route-audio-fixture.swift)

2026-12-11 在本机安装的双路 HAL 上，两个独立录音客户端实测通过了下表全部阶段。测试信号是两个合成的遥控器会话。

| 用户操作 / 来源状态 | Mixed 实录 | Selected 实录 |
| --- | --- | --- |
| 两路同时播放，选择 A | 400 + 1000 Hz | 400 Hz |
| 切到 B | 400 + 1000 Hz | 1000 Hz |
| 清除主设备 | 400 + 1000 Hz | 静音 |
| 重新选择 A | 400 + 1000 Hz | 400 Hz |
| A 断连，B 继续播放 | 1000 Hz | 静音 |
| 选择仍在发送的 B | 1000 Hz | 1000 Hz |

此前 2026-12-10 的系统录音测试使用单路驱动，在 100% 音量下完整录到参考语音的 60,240 个样本。在 50% 音量下，各样本与半幅参考值最大相差 0.5 个 Int16 量化单位。Terminal 手动打开 macOS 听写后，用户按住 RC003 语音键可将文字输入当前行。[RC003 语音实测](sayall-audio.md)
