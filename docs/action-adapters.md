# CW 动作适配器开发指南

CW 的 ServiceAgent 将用户选定的逻辑按钮映射为动作，通过本地 UNIX socket 把动作交给适配器。适配器持有目标应用的公开 API 或插件接口，执行动作并回报结果。用户可以同时启用多个适配器；每个“设备＋按钮”最多指向其中一个动作。型号驱动负责设备协议和音频解码。[型号驱动开发指南](model-driver-development.md)

## 选定集成方式

| 方式 | 如何启动 | 如何连接 | 用户在主窗口的操作 |
| --- | --- | --- | --- |
| CW 启动的子进程 | Agent 启动用户选中的可执行文件或 App bundle 中的可执行入口 | 从 `CW_ADAPTER_FD` 取得已连接的双向 UNIX socket，当前描述符为 0 | **Launch adapter…** 选择程序。内置适配器可直接点 **Use Terminal adapter** |
| 外部独立进程 | 目标 App、其插件或用户启动适配器进程 | 连接面板给出的命名 UNIX socket，以已配对凭据完成双向认证 | **Externally started adapters → External adapter ID → Pair…**，把路径和配对密钥交给该适配器 |

两种方式都使用相同的动作清单、收发协议及确认语义。外部进程保有自己的生命周期、沙盒和自动化授权。CW 关闭 socket 后，外部进程可以继续运行；它自行决定是否重新连接。CW 创建的子进程在 EOF 时完成清理并退出，Agent 在关闭写端后 1 秒对仍在运行的子进程发送终止请求。已开始的持续动作须在 EOF 时统一取消。关闭时若仍积压先前的动作，CW 丢弃未发完的数据并关闭写端；如果只剩取消消息，最多等待 500 ms 让接收端读取。客户端也应将尾帧不完整视为本次连接结束。

## 让第一个动作跑通

1. 选择一个可直接观察结果的目标操作，例如让播放器切换全屏。给适配器分配稳定的 ID，如 `org.example.player`；给动作分配 ID、显示名、类型，如 `toggleFullscreen`、切换全屏、`instant`。
2. 首次使用外部进程时，在面板中登记相同的适配器 ID。ID 支持 1–128 个 ASCII 字母、数字、点、下划线或连字符。配对面板只展示一次新生成的 256 位密钥。把路径和密钥保存到适配器的本地配置。生产适配器可以用自己的 Keychain 项保存密钥。
3. 启动进程并完成下述握手。成功后，面板按适配器名称列出连接状态。每个已登记的外部 ID 同时最多连接一个实例。CW 启动的副本按用户选中的路径和声明 ID 标识。
4. 在设备被 CW 接管后选择 **Remote → Button → Action**。动作菜单同时列出已连接适配器的名称和动作名。按一次遥控器按钮，目标应只执行一次。改变映射后，下一次按下直接使用新值。
5. **Disconnect/Unload** 结束当前连接；外部登记继续有效。**Revoke** 清除外部凭据、断开相应连接并清理指向它的映射。配对密钥遗失时先撤销，再用相同 ID 重新配对。一次登记对应一代映射；同名适配器获得新密钥后要重新指派动作。

## Python 参考客户端

SDK 只依赖 Python 3.9+ 标准库。把它加入适配器的模块路径。独立进程调用 `ActionConnection.external(socket_path, pairing_key, manifest)`。CW 启动的程序调用 `ActionConnection.inherited(manifest)`。两者都返回可用作上下文管理器的连接。[参考客户端](../SDK/Python/cw_adapter.py)

下面的接入骨架假设目标播放器提供 `toggle_fullscreen()`、`begin_scrub()` 和 `end_scrub(handle, cancelled=...)`。由开发者将这三个调用绑定到自己的目标应用，在结束时对 begin 返回的原目标句柄收尾。

```python
from cw_adapter import ActionConnection

manifest = {
    "id": "org.example.player",
    "name": "播放器",
    "actions": [
        {"id": "toggleFullscreen", "name": "切换全屏", "kind": "instant"},
        {"id": "scrub", "name": "按住快进", "kind": "hold"},
    ],
}

def serve(connection, player):
    active = {}
    with connection:
        try:
            while True:
                message = connection.receive()
                phase, action, call = (message[key] for key in ("type", "action", "invocation"))
                try:
                    if (phase, action) == ("invoke", "toggleFullscreen"):
                        player.toggle_fullscreen()
                    elif (phase, action) == ("begin", "scrub"):
                        active[call] = player.begin_scrub()
                    elif phase in ("end", "cancel") and action == "scrub":
                        if call in active:
                            player.end_scrub(active[call], cancelled=(phase == "cancel"))
                            del active[call]
                    else:
                        raise ValueError("Unsupported action")
                except Exception as exc:
                    connection.result(message, error=str(exc))
                    break
                connection.result(message)
        except (EOFError, OSError):
            pass
        finally:
            for handle in active.values():
                player.end_scrub(handle, cancelled=True)
```

新连接执行一次握手。目标程序需要持续重连时，在 `serve` 外设置退避重试。遇到未登记、密钥已撤销或服务端证明错误时，展示重新配对入口。工作连接应及时读取 socket，耗时持续动作在 begin 已真正开始时回复，然后由其执行器继续运行。

## 握手和帧格式

传输为 `AF_UNIX/SOCK_STREAM`。每个帧是一个 UTF-8 JSON 对象，以 LF 结尾。单帧连同 LF 最多 16,384 字节。接收方需要缓存未完成的帧，并能处理一次 read 含多个帧。双方都处理 EOF、短写和断开；适配器派生其他子进程时关闭该描述符或设置 `FD_CLOEXEC`。普通日志可写 stderr。

### 独立进程的认证前导

面板显示的 socket 由用户 Agent 在其 App Group 中创建。运行时路径以面板值为准。目录权限为 `0700`，socket 为 `0600`。服务端用 `getpeereid` 核对同一有效用户，按登记 ID 单独认证。CW 在独占锁保护下回收上次异常退出留下的 socket。已登记的适配器可在 Agent 重新启动后使用原配置重连。

| 顺序 | 消息 |
| --- | --- |
| 客户端 → Agent | `{"type":"connect","version":"1","id":"org.example.player","nonce":"<C>"}` |
| Agent → 客户端 | `{"type":"challenge","version":"1","nonce":"<S>","proof":"<server proof>"}` |
| 客户端 → Agent | 验证服务端证明后发送 `{"type":"authenticate","proof":"<client proof>"}` |
| Agent → 客户端 | 验证客户端证明后发送 `hello`，继续标准握手 |

`C`、`S` 各为新生成的 32 字节随机数，使用带填充的标准 Base64 编码。将配对密钥作 Base64 解码，用所得 32 字节作 HMAC-SHA256 密钥。消息是 UTF-8 编码的五行文本，依次为 `CW-adapter-v1`、角色（`server` 或 `client`）、适配器 ID、`C` 和 `S`。各行仅以一个 LF 分隔，最后一行无 LF。两个 nonce 在文本中保留规范 Base64 字符串。对 32 字节 HMAC 结果再次 Base64 编码，用恒定时间比较验证。原始配对密钥不经过 socket。服务端将配对材料原子保存在当前 Agent 的 Application Support/CW/AdapterTrust 中，目录和文件权限分别为 `0700`、`0600`。[协议实现](../Service/ServiceAgent/ExternalAdapterTrust.swift)

独立实现可以使用以下固定向量验证序列化与证明算法。这组公开值只用于测试。

```text
id           org.example.player
key          AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=
C            ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8=
S            QEFCQ0RFRkdISUpLTE1OT1BRUlNUVVZXWFlaW1xdXl8=
server proof gMLUDsx0AKQmXqdRISnC8Z23bZE579J0PodoZgbPTb8=
client proof Plh/udZbU8HzQdt+Ui2naK7Fu0KiESKKnocVYhDnCAI=
```

**沙盒边界。** 实测通过普通独立 Python 进程和有共享 App Group 访问权的独立签名沙盒 App。即便知道路径和密钥，独立沙盒 App 仍须具有系统允许的 UNIX 端点访问权。与宿主没有共同容器授权时，仅添加 `com.apple.security.network.client` 的测试客户端对 Agent 私有容器路径得到 `EPERM`。第三方分发包的签名、沙盒与目标应用授权按其实际形态验收。继承 FD 的模式由 Agent 建连并启动子进程，已经在签名 App Sandbox 运行环境中验证。

### 标准握手

```jsonl
{"type":"hello","version":"1"}
{"type":"ready","version":"1","adapter":{"id":"org.example.player","name":"播放器","actions":[{"id":"toggleFullscreen","name":"切换全屏","kind":"instant"},{"id":"scrub","name":"按住快进","kind":"hold"}]}}
```

`hello` 由 Agent 发送，`ready` 由适配器回复。版本字段为字符串。由 CW 启动的适配器 ID 应避开路径与 ID 之间的保留分隔符 `#`。清单必须声明 1–128 个动作，每项有唯一 ID、显示名和类型。外部连接的 `adapter.id` 必须与完成认证的登记 ID 相同。版本、清单或认证错误会关闭该连接。完整握手期限为 5 秒，最多同时接受 16 个尚未就绪的外部连接。SDK 返回后，以面板列出 Connected 作为就绪验收。

## 按键、回执与异常

| 阶段 | 执行要求 |
| --- | --- |
| `invoke` | 一次性动作首次按下时执行一次。 |
| `begin` | 建立持续操作，按 `invocation` 保存目标和句柄。 |
| `end` | 正常松开，对同一调用完成操作。 |
| `cancel` | 设备中断、用户撤销或卸载，清理同一调用。 |

```jsonl
{"type":"begin","action":"scrub","invocation":"I1","request":"R1"}
{"type":"result","request":"R1"}
{"type":"end","action":"scrub","invocation":"I1","request":"R2"}
{"type":"result","request":"R2"}
```

示例中缩短了标识。实际 `invocation` 和 `request` 都是 UUID 字符串：同一持续动作共用一个 invocation，每条消息拥有独立 request。每条动作须在 5 秒内回复原 request；单连接最多 64 条未确认请求。发生错误可回复 `{"type":"result","request":"R1","error":"目标应用不可用"}`。对于在目标开始前就明确失败的麦克风 begin，可附 `"outcome":"notStarted"`，面板会显示原因并保留连接。状态不确定的失败会断开该连接，适配器须在 EOF 时释放持有的操作。其他适配器可以继续工作。

一个语音手势的 HID 按下与 ATVV 开始来自不同通道。Agent 在先到的边沿保存映射，后到的边沿使用同一选择。Agent 在开始时固定接收方、动作及调用 ID。按住期间改为另一适配器，原接收方仍会得到 end 或 cancel。连接断开后重新握手，CW 恢复仍有对应动作的保存映射，只发送新调用。离线映射在面板中显示为 Offline，可解除或改到其他接收方。更新动作清单时重新建连，保留兼容动作的 ID。CW 启动的程序按“路径＋声明 ID”识别；独立启动的程序按“授权登记 ID＋配对凭据”识别。[路由与会话清理](../Service/ServiceAgent/AdapterHost.swift)

## 接入遥控器语音

听写适配器可声明 `{"id":"dictate","name":"听写","kind":"hold","microphone":true}`，它可以映射到逻辑 voice 键。Agent 在 ATVV 流开始时固定动作，按音频排空时机交付 end；设备中断走 cancel。Mixed Voice 接收所有来源，保持采集，不等待某个适配器的 begin 回复。Selected Voice 取自主面板的主要控制设备，适配器准备期间由音频路由保留该来源的开头。适配器只从动作 socket 接收执行指令，目标应用从 Core Audio 选择相应的虚拟输入。用户切换主要控制设备时的路由和缓冲行为见音频说明。[音频设备与验收](virtual-microphone.md)

内置 Terminal 适配器声明 `activate`（显示 Terminal）和 `dictate`（在 Terminal 中听写）。2026-12-10 已验证映射即时生效，手动点击 Terminal 的 Edit → Start Dictation… 后按住 RC003 说话可以在输入行出字。自动点按菜单曾返回 AX -25204，同期内核记录了子进程继承的 App Sandbox 拒绝访问辅助功能服务。用户授予辅助功能权限后仍有此限制。用户决定是否执行输入行的内容。独立运行的第三方适配器具有自己的进程身份和权限，需在对应分发环境中核对目标 API。

## 可复现的验收步骤

1. 启动一个自行连接的适配器，再加载一个由 Agent 启动的适配器。给两者声明同名 `toggle`，分别映射不同设备或按钮，确认各自只收到自己的动作。
2. 在 A 持有 `begin` 时将该按钮改映射到 B。松开应只给 A 原 invocation 的 end，再次按下应给 B 新 invocation。
3. 按住时断开遥控器，记录 cancel。再让适配器进程异常退出，确认 Agent 保留其他连接；复连后直到新按键前保持安静，旧 toggle、end 和 cancel 均无重放。
4. 用错误密钥、无登记 ID、与登记不符的 ready ID 和已被占用的 ID 尝试正规握手，确认都不能成为动作接收者。撤销一项登记时，活动调用应取消，其他登记不受影响。
5. 重启 Agent，已登记的自动连接程序应能在原路径重新握手。用户重新加载 CW 启动的程序后，其兼容映射应恢复。最后用真实目标应用验证一次 visible action 和一次持续动作的收尾。

2026-12-11 在隔离目录中按上述路径测试：签名沙盒宿主、继承 FD 的原生子进程、独立 Python 进程、共享测试 App Group 的签名沙盒客户端，以及 Python SDK 均通过动作收发。测试源和配对密钥留在测试环境，主仓库提供协议实现及通用 SDK。

## 本机 ChatGPT 接入记录

2026-12-10 检查的安装包是 ChatGPT 26.1204.51411（36969），bundle ID 为 `com.openai.codex`。其 Info.plist 将 `NSAppleScriptEnabled` 设为 false，注册了 `codex`、`http`、`https` URL scheme。应用包没有公开的 sdef，系统的 `sdef` 查询返回 -192。当前未验证可预填或提交提示词的公开入站事件。后续若目标应用公开该接口，应独立验证预填和提交两种效果。
