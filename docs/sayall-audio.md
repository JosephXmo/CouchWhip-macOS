# SayAll 如何取得 RC003 的语音 payload

SayAll 的 macOS 和 Windows 实现都订阅 BLE GATT 的 Android TV Voice（ATVV）服务。macOS 从 CoreBluetooth 的 `didUpdateValueFor` 取出 `characteristic.value`。UUID 等于音频特征时，这些字节直接交给 `handleAudio`。HID 上 F5 的按下和松开是另一条已观测到的按键路径。[macOS 回调与分发](https://github.com/HD838A/remote-mic-app/blob/decfb8876557b6671574cac678d02f64b1edbfd7/Sources/RemoteMic/XiaomiBluetoothBridge.swift#L2088-L2190)

## 服务发现与握手

下表各 UUID 的共同后缀为 `-5A21-4F05-BC7D-AF01F617B664`。[UUID 与命令编码](https://github.com/HD838A/remote-mic-app/blob/decfb8876557b6671574cac678d02f64b1edbfd7/Sources/RemoteMic/ATVVProtocol.swift#L3-L50)

| UUID 前缀 | 主机操作 | 内容 |
| --- | --- | --- |
| `AB5E0001` | 发现服务 | ATVV |
| `AB5E0002` | 写 | 能力查询、开麦、关麦等命令 |
| `AB5E0003` | 订阅通知 | 压缩音频字节 |
| `AB5E0004` | 订阅通知 | 能力响应、开麦请求、流启停、解码同步 |

1. 两个通知订阅均确认后，macOS 才向 0002 写入 `0A 01 00 00 03 03` 查询能力。0004 的 `0B` 响应给出版本、codec 能力和帧长。帧长由第 5、6 字节（下标从零起）按大端读取。SayAll 优先选择 codec `02` 对应的 16 kHz 路径。[订阅门控](https://github.com/HD838A/remote-mic-app/blob/decfb8876557b6671574cac678d02f64b1edbfd7/Sources/RemoteMic/XiaomiBluetoothBridge.swift#L1247-L1262) · [能力响应解析](https://github.com/HD838A/remote-mic-app/blob/decfb8876557b6671574cac678d02f64b1edbfd7/Sources/RemoteMic/ATVVProtocol.swift#L60-L94)
2. 收到控制 `08` 时，macOS 请求开麦。协议版本 ≥ 1.0 的 `MIC_OPEN` 为 `0C 00`，旧版为 `0C 00 <codec>`。控制 `04` 开始流，`00` 停止。Windows 实现明确考虑 RC003 直接发 `04` 的情形。macOS 还处理音频先于开始通知到达的竞态。因此实机记录应保留原始到达顺序。[控制状态机](https://github.com/HD838A/remote-mic-app/blob/decfb8876557b6671574cac678d02f64b1edbfd7/Sources/RemoteMic/XiaomiBluetoothBridge.swift#L1389-L1458) · [Windows 的 RC003 分支](https://github.com/GetSayAll/remote-mic-app-windows/blob/755f521cecb5ae404fa6501fa2ed852d5a4518a5/crates/sayall-windows/src/ble.rs#L3353-L3412)

## 从通知字节到 PCM

0003 通知的 value 整段进入累积缓冲区。SayAll 不从每次通知剥固定帧头。缓冲区按协商的压缩帧长度切分，一次通知可补齐半帧，也可产出多帧。RC001/RC003 的上游记录给出典型值 120 字节。每字节产生两个有符号 Int16 样本，所以一帧为 240 个样本，在单声道 16 kHz 下是 15 ms。[接收和解码](https://github.com/HD838A/remote-mic-app/blob/decfb8876557b6671574cac678d02f64b1edbfd7/Sources/RemoteMic/XiaomiBluetoothBridge.swift#L1518-L1566) · [分帧器](https://github.com/HD838A/remote-mic-app/blob/decfb8876557b6671574cac678d02f64b1edbfd7/Sources/RemoteMic/ATVVProtocol.swift#L175-L193)

上游将已知 RC003 固件的 IMA ADPCM 按高半字节在先解码。predictor 和 step index 跨帧延续。控制 `0A` 携带同步状态，macOS 丢弃旧半帧，在下一完整帧之前用同步的 predictor 和 step index 重置解码器。Windows 从 WinRT 的 `GattValueChangedEventArgs.CharacteristicValue()` 取 bytes，按 Audio/Control 通道投递，再由共享协议层组帧解码。[半字节顺序](https://github.com/HD838A/remote-mic-app/blob/decfb8876557b6671574cac678d02f64b1edbfd7/Sources/RemoteMic/ATVVProtocol.swift#L114-L145) · [同步状态](https://github.com/HD838A/remote-mic-app/blob/decfb8876557b6671574cac678d02f64b1edbfd7/Sources/RemoteMic/XiaomiBluetoothBridge.swift#L1445-L1460) · [WinRT 回调](https://github.com/GetSayAll/remote-mic-app-windows/blob/755f521cecb5ae404fa6501fa2ed852d5a4518a5/crates/sayall-windows/src/ble.rs#L5661-L5702) · [Rust 解码入口](https://github.com/GetSayAll/remote-mic-app-windows/blob/755f521cecb5ae404fa6501fa2ed852d5a4518a5/crates/sayall-core/src/pipeline.rs#L162-L175)

## PonyBoy 实机结果（2026-12-07）

Mac 订阅 0003 和 0004 后向 0002 写入能力查询，收到 `0B 01 00 02 03 00 78 00 00`。遥控器在连续两次按住说话时直接发出 `04 03 02 04`、`04 03 02 05`，都以 `00 02` 结束。两次均未出现 `08`，采集端只写了一次能力查询。每条音频通知均含 120 字节。按高半字节在先的 IMA ADPCM 解码，初始 predictor 和 step index 均取零，每字节产生两个样本。[同一单调时钟下的 GATT 与 HID 原始记录](../Fixtures/RC003/2026-12-07-atvv/timeline.jsonl)

| 录音 | 音频通知数 | 16 kHz 单声道 Int16 样本 | 时长 | 本地离线识别 |
| --- | ---: | ---: | ---: | --- |
| [第一段](../Fixtures/RC003/2026-12-07-atvv/voice-1.wav) | 251 | 60,240 | 3.765 秒 | 第一段1、2、3 |
| [第二段](../Fixtures/RC003/2026-12-07-atvv/voice-2.wav) | 244 | 58,560 | 3.660 秒 | 第二段456 |

IOHID 同期交付四条 ID 1 报告，对应两次 F5 按下和松开，未观察到报告 6、7、8。以 Mac 收到回调的时刻计算，第一段首包比 HID 按下晚 158.4 ms，第二段首包比 HID 按下早 29.2 ms。两段末包分别比 HID 松开早 16.1 ms 和 15.0 ms。实时采集从 ATVV 流开始时接收音频，避免等待 HID 按下时丢失首包。

型号扩展按协商帧长累积通知，跨帧保持解码状态，流结束时丢弃未完成的尾帧。已知传输中断会清除残片和解码状态，等待下一次开始。音频通知没有已验证的包序号，静默丢失一个完整包时，解码器无法单凭载荷定位缺口。当前扩展在未经本机验证的同步通知后等待下一次开始。[解码器](../RC003Remote/ATVVVoiceDecoder.swift)

运行 `python3 Tools/test-rc003-voice.py /path/to/CouchWhip.app` 可用内嵌本版 RC003Remote 的签名集成测试包复测。Agent 的 `--decode-gatt-pcm` 从标准输入读取上述 JSONL，经 XPC 将 GATT 通知交给型号扩展，并向标准输出写小端 PCM。两段 WAV 的参考样本由独立的 Python audioop 解码生成，签名扩展输出逐样本相同。回归另外覆盖跨通知拼帧、短尾帧、显式缺包和半帧时断连。实时音频由 Agent 路由到 [Mixed 和 Selected 两个虚拟麦克风](virtual-microphone.md)。[构建集成测试包](model-driver-development.md#5-构建签名集成测试包并进行第一次回放) · [回放验收](../Tools/test-rc003-voice.py)
