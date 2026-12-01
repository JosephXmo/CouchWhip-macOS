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

## 对 RemoCon 的含义

在用户态 Agent 通过 CoreBluetooth 发现 0001，订阅 0003/0004，并向 0002 查询能力。记录一次实际按住说话的控制与音频通知，尤其是能力响应、首包、末包和松开时刻。用该记录检验上述假设，再将 ATVV 命令、分帧与解码交给 RC003 型号扩展。root helper 继续承担独占 HID。这项 GATT 实验可独立于 HID 可变长报告重构推进。

目前我们自己的真机样本验证到 F5 按键边沿。上述 UUID、时序和 codec 来自固定版本的 SayAll 源码，这只遥控器的 GATT 音频与固件参数仍待抓包核对。[现有实机记录](../Fixtures/RC003/voice-control-confirmed.jsonl)
