# 附近发现与离线直传技术实现规范

[统一架构](README.md) · [项目调研与平台文档](research.md)

2026 年 12 月 31 日更新。Android 的路径资格、热点角色、LAN 交接、控制关闭顺序与时间预算以[双机复审及统一实现方案](field-review-2026-12-31.md)为准。[证据索引](evidence/field-recheck-2026-12-31.md)列出实测边界。

本规范将同一条发送流程落实到应用、原生无线接口、Dart isolate 和 Rust 网络层。协议号、服务 UUID、端口与超时为项目设计值。现有 LocalSend LAN 格式不变，文末验收指标尚未实测。

## 开发接口和并发约束

所有平台按下列接口接入。只有协调器持有当前路径游标。一次发送最多生成一个已提交的目标。即使同时出现多个成功回调，也只能有一次 `startSession`。

| 接口 | 输入 | 输出与约束 |
|---|---|---|
| `DiscoverySource` | 开始或停止、代次、发送或接收角色、窗口截止时间 | 发布能力变化、观察更新、来源消失。所有发现源共用。不得创建发送会话。 |
| `NearbyCoordinator` | 观察流、用户意图、已核验的控制会话引用、网络事件 | 串行更新候选表。取本地和对方能力交集，按 LAN、Aware、平台点对点 Wi-Fi、临时热点的次序逐项申请。收到首个有效目标后关闭本轮申请。 |
| `ControlSession` | 已选设备、可用的控制流和身份策略 | 完成双向证书校验、首次核验、路径提议与授权。只向协调器返回身份、结果和控制会话引用。 |
| `LinkAdapter` | 尝试 ID、路径序号、身份约束、控制会话引用和截止时间 | 返回 `LinkReady`、`Unavailable`、`Failed` 或 `Released`。就绪结果含本机路由引用、对端端点和有效期。BLE 不实现该接口。 |
| `RouteLeaseRegistry` | 原生网络注册、端点授权、撤销、指定租约拨号 | 每台设备各自登记。直连只暴露不可猜测的本地引用。入站先允许本次握手和绑定，绑定后只允许已核验的主体。 |
| `SessionTarget` | 原有设备信息、路由类别、冻结端点和身份依据 | LAN 目标沿用原设置。直连目标强制携带租约引用和证书指纹。禁止用空租约触发默认网卡回退。 |
| `V2Transfer` | 会话目标、文件集合、既有接收与取消动作 | 共用 v2 DTO、会话、文件令牌、进度和保存规则。网络执行器由路由类别决定，文件层不读取无线技术名称。 |

- 每次开启搜索递增本机 `generation`。每次选择目标创建随机 `attemptId`，每次尝试下一条路径递增 `pathEpoch`。本地 `leaseId` 不上网，也不持久化。所有定时器和系统回调携带归属信息，迟到的成功回调只释放它自己的资源。
- 每台设备同时最多一条临时数据链路。保持现有多发送会话能力，LAN 上传无需排队等待无线扫描。准备临时网络会中断其他活动传输时，拒绝切网并说明占用原因。
- 两端同时选择彼此时，在核实为同一对证书后，按无符号字节序保留较小的 `attemptId`。另一尝试保留文件并提示等待，不能关闭胜出尝试共用的资源。无关第三台设备返回忙。
- 所有文件接收入口共用 [Rust 会话槽](../../packages/core/src/http/server/common/session.rs)。控制握手和绑定不预占文件会话。准备请求在 Rust 原子地占用等待槽，用户同意后才变为活动槽。

## 仓库改动清单

表中链接指向现有文件。新增对象名表示计划中的接口。

| 位置 | 具体变更 | 对外约定 |
|---|---|---|
| [发送页](../../app/lib/pages/tabs/send_tab.dart)、[发送页模型](../../app/lib/pages/tabs/send_tab_vm.dart)、[接收页](../../app/lib/pages/tabs/receive_tab.dart) | 进入发送页独立触发附近搜索。刷新时取消旧窗口。接收页显示附近可见倒计时、关闭按钮和当前连接状态。 | 分开显示 LAN 可发送设备、附近候选、正在连接、等待核验和失败原因。选定文件不因重扫丢失。 |
| [设备服务](../../app/lib/provider/network/nearby_devices_provider.dart)、[状态](../../app/lib/model/state/nearby_devices_state.dart) | 用单独的只读候选快照渲染 UI。现有 `devices` 与 `signalingDevices` 保持原义。 | 禁止伪造 `Device.ip`，禁止通过 `RegisterDeviceAction` 插入候选。 |
| [应用启动](../../app/lib/config/init.dart)、[Android 平台通道](../../app/lib/util/native/channel/android_channel.dart) | 复用授权入口和前台生命周期。只在用户开启对应功能时请求新增权限。 | 读取每种能力的缺失原因。页面离开时停止发现，系统授权弹窗引起的短暂失焦不视为主动退出。 |
| [父层任务](../../packages/localsend_isolates/lib/src/isolate/parent/actions.dart)、[同步状态](../../packages/localsend_isolates/lib/src/isolate/parent/actions_sync.dart)、[发现子 isolate](../../packages/localsend_isolates/lib/src/isolate/child/discovery_isolate.dart) | 增加开始、停止、观察、选择、建链结果、取消和失效任务。协调器串行应用状态变化。 | 长期 LAN 事件流维持原生命周期。附近任务失败不终止 LAN 流。共享状态不存放临时凭据。 |
| `packages/localsend_isolates` 内新增原生适配器与 Dart 门面 | 统一暴露能力、观察和建链操作。Android 用 Kotlin、Apple 用 Swift、Windows 用 WinRT、Linux 用 D-Bus 持有系统对象。用 MethodChannel 接收命令、EventChannel 送出观察，主 isolate 做转发。 | 不把网络句柄、平台对象或文件字节放入 isolate 消息。单元测试可注入模拟时钟和模拟适配器。 |
| [Rust 插件 HTTP 入口](../../packages/localsend_isolates/rust/src/api/http.rs)、[服务器桥接](../../packages/localsend_isolates/rust/src/api/server.rs) | 在插件进程内建立有界租约表，向 core 注入拨号能力。新增固定指纹探测与直连绑定入口。 | ID 在进程内跨 isolate 有效。引擎重启时废弃旧代次。服务事件携带受信任的入口类别与本机租约引用。 |
| [core 客户端](../../packages/core/src/http/client/mod.rs)、[v2 客户端](../../packages/core/src/http/client/v2.rs) | 集中构造 v2 请求与解析响应。LAN 复用 reqwest，直连统一用受限双向字节流、tokio-rustls 与 Hyper HTTP/1.1。 | 普通调用走原路径。直连缺租约、租约失效或地址不符时，在发出请求前失败。 |
| [core 服务器](../../packages/core/src/http/server/mod.rs)、[v2 会话](../../packages/core/src/http/server/common/session.rs)、[v2 事件](../../packages/core/src/http/server/v2.rs) | 在接受 TCP 时保留本地地址。每个 HTTP 请求分发前重新核对入口。将准入结果写入等待和活动会话。 | 复用同一会话槽、PIN 和取消保护。保留 `PendingSessionGuard`、`UploadGuard`，不新增自动接受逻辑。 |
| [发送服务](../../app/lib/provider/network/send_provider.dart)、[HTTP 客户端集合](../../app/lib/provider/http_provider.dart)、[上传子 isolate](../../packages/localsend_isolates/lib/src/isolate/child/upload_isolate.dart) | 将现有文件 ID 分配和校验计算拆为可取消的本地准备步骤，避免重复计算。将会话目标贯穿 `startSession`、准备、`IsolateHttpUploadFilesAction`、重试和取消。检查每个 `pinnedTo` 调用。 | 直连调用不进入 `_reportOutbound` 的 LAN 路径。连接池不能跨证书或租约复用。 |
| [服务端 isolate](../../packages/localsend_isolates/lib/src/isolate/child/server_isolate.dart)、[服务器服务](../../app/lib/provider/network/server/server_provider.dart)、[接收控制器](../../app/lib/provider/network/server/controller/receive_controller.dart) | 传递入口类别，绑定接收会话的取消目标。等待反向取消发送结束或超时后再释放租约。 | 直连独立检查入口，忽略 `quickSave`、`quickSaveFromFavorites` 和 `receiveViaLinkAutoAccept`。保留原保存位置选择、SAF 文件描述符、相册缓存和校验路径。 |
| [局域网接口](../../app/lib/provider/local_ip_provider.dart)、[发现桥接](../../packages/localsend_isolates/rust/src/api/discovery.rs)、[组播发现](../../packages/core/src/discovery/mod.rs) | 在用户原有黑白名单上叠加临时接口排除。对固定收藏地址和子网扫描也检查出口。 | 无法判断路由时暂停受影响的探测。不要修改持久化的用户网络设置。 |

修改服务器配置时先用 `IsolateSyncServerStateAction` 同步，再启动服务器。端口、证书、PIN 或网页模式改变导致重启时，先终止旧直连尝试。保持 [FOSS 剥离脚本](../../support/scripts/remove_proprietary_dependencies.sh)依赖的标记。所有新文案走 `app/assets/i18n/` 和 Slang。

新增 Rust 模块按责任放置。平台无关的控制帧和握手放入 `packages/core/src/nearby/`，复用现有证书校验。系统网络句柄、JNI 与原生流桥接放入 `packages/localsend_isolates/rust/src/`。在 [core 清单](../../packages/core/Cargo.toml)显式启用 Hyper 客户端能力，使用已有 HTTP/1.1、Tokio 和 rustls 依赖。普通 LAN 客户端及 CLI 无需构造平台租约。

## 可互操作的发现格式

| 载体 | 固定格式 | 校验与边界 |
|---|---|---|
| BLE 广播 | 服务 UUID 为 `f59fb957-702a-4a90-9a7f-058fede2aa9a`。 | 仅要求服务 UUID。不得依赖可自定义的厂商数据或本地名称。 |
| GATT 描述特征 | `762e4203-41f1-4b69-8497-cebeb7c5a6d3`，只读。 | 返回固定 20 字节描述。 |
| GATT 控制特征 | 上行 `8404c362-2099-40f3-901c-2cbaffadae49` 使用带响应写入，下行 `dfdee688-2214-4a57-a5a9-14aa4ff5dba9` 使用指示。 | 订阅成功后才接受控制消息。每条连接的写入串行执行。 |
| Android Aware | 服务名 `yolocal-nearby`，服务信息含相同的 20 字节描述。 | 使用当前会话的 `PeerHandle`。对不支持描述长度的设备关闭该来源。 |
| Direct DNS-SD 与 Bonjour | 服务类型 `_yolocal._tcp`。TXT 键 `v`、`role`、`caps`、`rid`。 | 整数用无符号十进制，标识用无填充 Base64URL。按会话、来源、实例和设备句柄关联 TXT，不按显示名匹配。 |

二进制描述依次为主版本 1 字节、角色 1 字节、能力位 2 字节、随机 `rid` 16 字节，多字节数值使用网络字节序。主版本值为 1，仅标识上述应用控制格式。角色位 0 为可发、位 1 为可收。能力位 0 至 7 依次表示 GATT 控制、Aware 控制、Aware 数据、Direct、Apple 点对点、可建本地热点、可加入热点、受管双向流。保留位写零，读取时忽略。主版本不符、长度错误、角色无效或缺字段则丢弃。

接收端在一个可见窗口内共用同一 `rid`。公开标记取该值的末四个十六进制字符，用于帮助用户找设备。广播和 TXT 不含稳定设备标识、真实姓名、证书、文件信息、入网凭据或 PIN。点击后必须重新取得实际能力，不能信任广播的自述。

## 控制连接和配对

### 将不同无线接口收敛成有序字节流

| 控制载体 | 建立方法 | 失效处理 |
|---|---|---|
| BLE GATT | 发送端发起连接，读取描述并比对所选 `rid`，订阅下行指示。按平台给出的实际写入和指示长度分片。 | 断开时丢弃未完成的记录。取消订阅并释放 GATT，不能把旧字节拼到下一次连接。 |
| Aware 发现消息 | 蓝牙不可用时，订阅方和发布方使用 `sendMessage` 双向传输受限控制帧，建立安全数据路径所需的口令在核验后交接。 | 消息可能乱序、重复或丢失。超时清理本次消息队列，并报告控制不可用。 |
| Direct 受限连接 | 没有前置控制流时，先按选中的 P2P 服务请求系统建组。在用户同意且接口已隔离后，组客户端连接组主的项目控制端口 TCP `53318`。 | 端口冲突、角色不明、非本应用申请的组或无法隔离时关闭。此端口不提供 v2 文件路由。 |
| Apple 受管连接 | 对已获授权的系统端点建立有序流，按控制和数据用途分配独立连接。 | 撤销配对、系统连接失败或丢失可用路径时关闭对应引用。 |

GATT 使用平台保证顺序的带响应操作，在连续字节流上承载 TLS 记录。只在上一笔操作成功时推进，失败时终止流。Aware 发现消息没有这一保证，需补齐以下传输语义。

- 每个分片头占 14 字节，依次为类型 1 字节、格式版本 1 字节、随机流标识 8 字节、序号 4 字节。类型 1 为数据，2 为确认，3 为关闭。每方向序号独立，从零递增。确认返回下一个期望序号。
- 有效载荷不超过本机与对方上限中的较小者减去头长度。开始时使用保守的 64 字节总帧长，若系统上限更小则取该上限。双方未通告上限时全程保持该长度。无法容纳头和至少一个数据字节时关闭此通道。
- 同时最多 4 个未确认分片，按序交给 TLS。重复分片只回确认。超时从 500 毫秒开始加倍，同一分片最多重传 3 次。每流重组缓存上限 64 KiB，越界和握手超时都释放。无线层确认不等同于用户授权。
- 仅在用户开启可见的窗口内响应本服务。每个本机句柄一次只允许一条未核验流，每台设备最多保留 4 条。超额直接丢弃，避免周围设备耗尽内存。

### 核验规则

控制流使用 [TLS 1.3](https://www.rfc-editor.org/rfc/rfc8446.html)，关闭早期数据。由打开流的一端担任 TLS 客户端。文件发送者和 TLS 客户端不必相同。两端均使用 [securityProvider](../../app/lib/provider/security_provider.dart)中的设备证书，复用 [服务端证书验证器](../../packages/core/src/http/client/server_cert_verifier.rs)与[客户端证书验证器](../../packages/core/src/http/server/common/client_cert_verifier.rs)的签名校验和证书合法性检查。控制入口必须收到对方证书，网页服务的匿名例外不能继承。若用户关闭了传输加密，明确提示必须先启用加密，保留现有 LAN 功能。

握手验证私钥归属，未知证书仍处于待核验状态。双方从 TLS 取得证书 DER，使用仓库既有的大写十六进制 SHA-256 指纹和 [CombinedFingerprint](../../app/lib/pages/verify_page.dart)显示同一组图标。用户确认的对象必须绑定本次握手、两端证书和尝试 ID。核验未完成前只允许交换版本、角色、临时标识、所选目标、能力与同意或拒绝状态。禁止传送文件清单、真实别名和网络秘密。

在本机独立保存用户确认过的完整证书指纹、确认时间与可选名称，允许查看和撤销。设备凭据重置时清理本机旧授权，通知所有子 isolate 释放旧会话。陌生证书重新核验时显式显示变化。对方自称已记住本机不能替代本机核验。前台可见时仍存在被主动连接者观察到证书的隐私风险，因此限制可见时长、连接频率和通知次数。

### 控制消息与路径提交

控制消息用 4 字节大端长度加 UTF-8 JSON 编码，单条上限 8 KiB。帧长只计算正文，读取前检查上限。共同字段为 `v`、`type`、`attemptId`、`pathEpoch`、`seq`。所选设备的 `rid` 和尝试 ID 各为 16 个随机字节，采用无填充 Base64URL。`v` 固定为 1，`type` 使用下表中的大小写。`pathEpoch` 是从零起的无符号 32 位整数。每条流的每个方向从零独立递增 `seq`。相同序号及相同内容的重复消息只返回已有结果，序号冲突关闭会话。

| 消息 | 内容与前置条件 | 接收约束 |
|---|---|---|
| `Hello` | 本轮角色、目标 `rid`、实际可用能力、配对和流类型。由文件发送方发起。 | 本机角色、所选目标和控制协议兼容才继续。尚未核验时只在前台显示临时标记。 |
| `Confirm`、`Reject` | 本机用户核验结果或已保存且匹配的证书确认。 | 双方都确认才能交换入网参数。任何拒绝立即清理。 |
| `Propose`、`Accept`、`Unavailable` | 路径序号、建议承载、各端角色、是否会影响当前网络。 | 只由发送端提出。接收端在系统和用户授权范围内应答。不能通过对端消息直接改本机网络设置。 |
| `LinkParameters` | Aware 独立随机口令，或热点端系统发放的临时加入参数。 | 只允许当前路径、已核验的控制流。系统管理配对的模式不传私有配对材料。 |
| `Ready` | 实际监听端口、入口已就绪以及控制流所对应的网络证据。 | 从本机系统回调和已建立连接确认对端地址。不得按对端提供的任意 URL 拨号。 |
| `Grant` | 接收端生成的 32 字节一次性随机票据，绑定已核验双方、路径序号及有效期。 | 从系统安全随机源生成。仅在两端就绪、尚未提交和未占用其他临时链路时发出。 |
| `Abort`、`Released` | 失败类别、失效的路径序号及清理结果。 | 只有未绑定的尝试可以继续选路。控制流丢失时本地先清理，不能把超时当作对方授权。 |

控制连接与候选不在同一条无线链路时，对新增的本地连接也要求固定已核验的对端证书。Direct 组客户端和热点加入方使用项目控制端口确认真实来源。受管端点只允许当前系统连接对象，不允许退回无约束的 IP 拨号。

若 Aware 同时承载控制消息和失败的数据路径，双方在释放发现会话前只确认原尝试 ID 和退出原因。本机收到释放回执后，通过其他共同可用的控制载体重新会合，以相同的已核验指纹重新握手，再提议新路径。控制流重新建立时重置流内序号，旧授权和未完成的用户确认作废。

### 受限流和实际文件执行

原生层在插件内分配双向流引用。每个引用绑定本机租约、连接方向、预期身份和取消令牌。Android 从当前 `Network` 取网络句柄，Rust 通过 NDK 将未连接的套接字绑定到它，再执行 TCP 连接。Apple 端在受管流上提供异步读写与关闭回调。原生层只在 Rust 仍有缓冲预算时继续读取。每次回调先验证代次，停止后到达的回调只归还缓冲区。任何实现都不得临时设置进程的默认网络。

临时网络建立前先为原通配监听器设置入口限制，再申请系统网络。接口归属未决时只允许既有且明确的 LAN 路径。Direct 组主及临时热点主机在本机实际接口上开放受限控制端口，加入方从系统给出的组主地址或已核验控制流确认的本次热点接口地址取得端点。热点地址只允许落在本机刚加入的专属子网内，且必须通过原证书固定校验。没有安全的地址证据时停止。控制端口与用户配置的 v2 端口冲突时，该控制载体报告不可用，不占用原服务端口。

将文件准备、绑定和上传分开计时。沿用现有校验值计算与取消令牌，先在本机准备清单。绑定仅在准备就绪后申请。v2 的准备、上传和取消共用一份 `SessionTarget`。上传子 isolate 仍按现有并发池和文件令牌工作，Android SAF 重试时重新打开文件描述符。任何一次新建套接字都要检查相同的租约及证书。完成后核对最后一份文件结果再释放，不能在最后一次写入系统缓冲区时就宣布成功。

### 数据连接的准入

`POST /yolocalsend/nearby/v1/bind` 是新应用之间的受限控制请求。它只存在于本次临时入口。数据连接重新执行双向 TLS，两个方向都固定在控制流中核验的指纹。请求体最多 1 KiB，字段为 `v`、`attemptId`、`pathEpoch`、`ticket` 和 `senderPort`。票据不进入 URL、持久化或日志。发送端的反向监听端口必须与控制流登记的信息一致。仅支持系统受管流时，双方在 `Hello` 中确认该能力，绑定请求改用 `reverseStreamId` 指向已打开并校验的反向流。二者必须且只能提供一个。

| 结果 | 处理 |
|---|---|
| 200 | 原子记录本机租约、两端证书、实际来源、端口和尝试信息。回显版本、尝试 ID 和路径序号。完全相同的重试只读原结果。 |
| 400 或 413 | 字段错误或请求体过大。 |
| 403 | 票据不符、过期或其他身份复用。对外不透露详细状态。证书握手失败时直接断开。 |
| 404 | 普通 LAN 或未启用的入口。不得降级继续发送。 |
| 409 | 本机临时链路已被其他尝试占用。 |

每份票据只允许一次首次提交。绑定成功后销毁未使用的入网参数，保留有限期的幂等记录。绑定超时后在同一租约内只允许重查一次。收到有效答复后关闭不再需要的控制连接，保留维持数据路径所需的系统会话。终止后销毁授权记录。

入站分发器按实际 TLS 身份、租约、路径和 HTTP 方法建立白名单。接收端仅允许对应身份的 v2 `prepare-upload`、`upload` 和 `cancel`。发送端仅开放对应接收方的反向取消。服务事件使用 `event.senderFingerprint`，不能信任请求体的 `info.fingerprint`。反向取消同时核对发送会话的远端 ID、对端证书、IP 和入口租约。仍在等待接收时，允许发起者依据原 v2 语义发送不带会话 ID 的取消，但也必须匹配原证书和入口。

对只提供受管流的平台，以本地受管连接 ID 和绑定后的对端证书替代临时网络的 IP 比较。保留普通 IP 会话的既有来源检查。为受管会话新增明确的端点类型，不能伪造 IP。不能提供受限反向流的平台不报告该路径可用。

### 时间与资源边界

以下是工程初值，随真机结果校准。所有本地超时使用单调时钟。连接与握手的时限不限制大文件传输总时长。

| 对象 | 限制 | 设计理由 |
|---|---|---|
| 前台扫描 | 每轮 15 秒 | 控制耗电，允许一轮扫描覆盖互斥的 Wi-Fi 服务。完成后由用户刷新。 |
| 接收可见 | 默认 120 秒，用户可主动关闭或续开 | 限制跟踪窗口，期满撤销发布并轮换 `rid`。已核验的活动会话独立于广播窗口。 |
| 单来源观察 | 30 秒，明确丢失立即移除 | 容忍单轮漏报，避免和仍可用的其他来源一同删除。 |
| 无线互斥 | 每次一个 GATT 读取和一条临时数据链路 | 搜索时接收端每 6 秒轮换，发送端每 3 秒轮换并加随机偏移。遇系统限流退避。 |
| 握手和核验 | 控制连接 20 秒，用户确认 90 秒 | 区分无人确认和连接失败，防止长期占用无线资源。 |
| 无线建链 | 每路径 20 秒，系统授权框最多另等 60 秒 | 不重复弹框。关闭授权框或拒绝时不得绕道。 |
| 票据及未使用的绑定 | 分别 60 秒 | 限制重复使用。发送端先准备文件 ID 和校验值，避免大文件计算耗尽票据时限。 |
| TCP 连接、取消通知 | 沿用固定指纹客户端的 5 秒连接时限，取消最多等 2 秒 | 断网或对方离开时也能结束本地会话。 |

## 平台、后台与权限

### Android

[Gradle 配置](../../app/android/app/build.gradle)当前为 compile SDK 36、target SDK 37。[Manifest](../../app/android/app/src/main/AndroidManifest.xml)已有 `INTERNET` 与 `ACCESS_LOCAL_NETWORK`。[MainActivity](../../app/android/app/src/main/kotlin/org/localsend/localsend_app/MainActivity.kt)和 [init.dart](../../app/lib/config/init.dart)已有 Android 17 本地网络权限请求。先检查合并后的 Manifest，再补缺项。新无线硬件能力都声明为非必需，不能影响原 LAN 设备安装。

| 条件 | 实施要求 | 缺失时 |
|---|---|---|
| Android 11 及以下的 BLE | 声明旧蓝牙权限并限制到 API 30。前台扫描按版本申请精确位置。 | 只停用需要该授权的操作。不申请后台定位，Android 10、11 只做前台 BLE 发现。 |
| Android 12 及以上的 BLE | 按扫描、广播和 GATT 操作检查 `BLUETOOTH_SCAN`、`BLUETOOTH_ADVERTISE`、`BLUETOOTH_CONNECT`。分别检查扫描器、广播器和 GATT 服务能力。 | 只具备中心角色的设备仍可找人。使用 `neverForLocation` 前核实不推断位置，并验证所需广播未被过滤。 |
| Aware 和 Direct | 核对 `ACCESS_WIFI_STATE`、`CHANGE_WIFI_STATE`、`ACCESS_NETWORK_STATE`、`CHANGE_NETWORK_STATE` 和 `INTERNET`。API 33 起按目标版本申请 `NEARBY_WIFI_DEVICES`，更早系统核对 `ACCESS_FINE_LOCATION`。 | Direct 的 `discoverPeers`、`discoverServices`、`requestPeers` 还需系统位置模式开启。单独提示开关状态。 |
| Aware | API 26 起有发现接口。安全数据路径使用 API 29 起的 Builder 和 NetworkInfo。检查 `FEATURE_WIFI_AWARE`、`isAvailable`、可用会话和实际 IPv6 监听结果。 | 关闭相应能力。无可用数据路径时不能发布可传文件的 Aware 标志。 |
| Direct | 检查 `FEATURE_WIFI_DIRECT`、频道初始化、服务发现和系统组协商。按系统实际分配的角色建链。 | 无法受控入组或无法区分网络时，撤销此次尝试。 |
| Android 17 且目标 API 37 及以上 | 复用应用已有的 `ACCESS_LOCAL_NETWORK` 授权。验证组播、入站和出站套接字实际可用。不能把附近 Wi-Fi 弹窗当作本地网络授权成功。 | 保留仍可用的发现。阻止无权限的本地传输，并展示设置入口。 |
| 临时热点 | 用 [LocalOnlyHotspot](https://developer.android.com/develop/connectivity/wifi/localonlyhotspot) 创建，Android 加入端用 [Wi-Fi Network Request API](https://developer.android.com/develop/connectivity/wifi/wifi-bootstrap) 请求本次网络。 | 不能创建或用户拒绝时停止，不切换整个应用的默认网络。 |

### 可见范围与后台状态

| 场景 | 发现与通知规则 | 结束条件 |
|---|---|---|
| 附近可见关闭 | 不发布附近服务，不接收新直连请求。原 LAN 监听仅受原有设置控制。 | 用户主动开启。 |
| 前台附近可见 | 在接收页显示倒计时和设备标记。收到明确发起的请求才提示，单纯扫到设备不弹窗。 | 用户关闭或窗口过期。 |
| 用户允许后台接收 | 在系统允许的剩余可见时间内维持可用的低功耗监听。锁屏通知只显示“有附近设备请求连接”。 | 通知点击后重新检查权限、身份和尝试有效性，过期通知不能复活会话。 |
| 已开始传输 | 停止无关无线扫描，以系统允许的方式保留本次传输和进度通知。 | 完成、用户取消、系统回收或网络失效。 |

Android 使用 [BLE 后台通信](https://developer.android.com/develop/connectivity/bluetooth/ble/background)允许的过滤扫描和 `PendingIntent` 处理发现唤醒。扫描不能代替接收端广播。保留接收广播需用户在前台显式开启，且系统允许相应的外设或[连接设备前台服务](https://developer.android.com/develop/background-work/services/fgs/service-types)。遵循[后台启动限制](https://developer.android.com/develop/background-work/services/fgs/restrictions-bg-start)和[通知权限](https://developer.android.com/develop/ui/compose/notifications/notification-permission)。不能通知或广播时恢复为前台接收，禁止后台强拉页面。

现有 [ForegroundService](../../packages/localsend_isolates/lib/util/foreground_service.dart) 和 [TransferNotification](../../packages/localsend_isolates/lib/util/transfer_notification.dart)按活动传输计数。保持原进度通知职责。接收可见服务与文件 `dataSync` 的声明、运行条件和停止原因分开处理。按[系统时限](https://developer.android.com/develop/background-work/services/fgs/timeout)停止服务，不能用持续扫描掩盖运行超时。

Apple 按 [Core Bluetooth 后台规则](https://developer.apple.com/library/archive/documentation/NetworkingInternetWeb/Conceptual/CoreBluetooth_concepts/CoreBluetoothBackgroundProcessingForIOSApps/PerformingTasksWhileYourAppIsInTheBackground.html)配置实际需要的 `bluetooth-central` 与 `bluetooth-peripheral`，启用状态恢复。后台广告字段会受到系统限制，不能保证 Android 能发现后台 iPhone。无后台执行资格或进程被终止时不承诺接收。无法保持传输时显示中断，不冒报成功。

桌面端在应用进程或用户明确启用的托盘进程内监听。退出进程、休眠或撤权时清理未提交的尝试。恢复后重新枚举硬件和网络，不能复用休眠前的网络对象。

### 平台接入与互通判定

| 平台组合 | 适配器与授权 | 自动得到的路径 |
|---|---|---|
| Android 与 Android | Kotlin 调用系统 BLE、Aware、P2P 服务发现及组协商。分别报告广告、中心角色、建组和加入能力。 | LAN、双方兼容的 Aware、Direct、临时热点，按可用性依次判断。 |
| iPhone 与 iPad | Swift 使用 Core Bluetooth。iOS、iPadOS 26 及兼容硬件使用 [WiFiAwareServices](https://developer.apple.com/documentation/bundleresources/information-property-list/wifiawareservices)、`com.apple.developer.wifi-aware`、系统配对及 Network.framework。 | LAN、兼容的 Aware、Apple 点对点 Wi-Fi。 |
| Android 与 Apple 移动设备 | Aware 必须成功完成共同服务发现、兼容配对和双向会话。Android 可提供本地热点，Apple 端通过 [NEHotspotConfigurationManager](https://developer.apple.com/documentation/networkextension/nehotspotconfigurationmanager)申请本次加入，配置对应能力并尊重系统确认。 | 先 LAN，再判断 Aware 互通，最后用已核验的 BLE 连接协调本地热点。两个发送方向均可由 Android 主持热点。 |
| macOS 与 Apple 移动设备 | 用 [Network.framework](https://developer.apple.com/documentation/technotes/tn3213-moving-from-multipeer-connectivity-to-network-framework) 浏览和监听，设置 [includePeerToPeer](https://developer.apple.com/documentation/network/nwparameters/includepeertopeer)。 | LAN 或 Apple 点对点 Wi-Fi。运行时能力检查通过才登记 Aware。 |
| Windows | 用 WinRT 的 BLE 观察器及 [GATT Server](https://learn.microsoft.com/en-us/windows/apps/develop/devices-sensors/gatt-server)。检查实际打包权限、网卡、Direct 配对和双向端口。 | LAN、与对端实际互通的 Direct，或经已验证的 BLE 连接加入临时热点。 |
| Linux | 使用 BlueZ 的 [GATT](https://bluez.readthedocs.io/en/latest/gatt-api/) 和[广播](https://bluez.readthedocs.io/en/latest/advertising-api/)接口。通过 NetworkManager WifiP2P 和当前用户授权管理组。 | LAN、经驱动及服务互通验证的 Direct，或已授权的临时热点。 |
| 其他跨平台组合 | 取双方支持的控制载体、数据路径、角色和系统授权的交集。不能仅按操作系统名称判断。 | 无法安全建链时保留可达 LAN。没有可用 LAN 时明确显示限制。 |
| 旧 LocalSend、CLI 和浏览器 | 保持原路由与网页入口。 | 不要求支持新协议，浏览器无权访问临时直连服务。 |

Apple 端补齐 [蓝牙使用说明](https://developer.apple.com/documentation/bundleresources/information-property-list/nsbluetoothalwaysusagedescription)，保留 [iOS 本地网络说明](../../app/ios/Runner/Info.plist)和[组播授权](../../app/ios/Runner/Runner.entitlements)。在 Bonjour 服务声明中加入本应用服务类型。系统受管流通过原生读写回调直接连接 Rust 的异步字节流，使用有界队列和背压。应用不能导出系统套接字时，不能尝试从显示的地址另开默认网络连接。

Android、Windows 与 Linux 的 Direct 支持均需以普通用户身份实测。只有能解析同一服务、完成系统配对、限制接口并提供双向连接的组合才可声明支持。不能因为两个系统都有 Wi-Fi Direct 开关就推断互通。支持表存放的是能力条件，实际产品可用性取决于运行时检查和真机结果。

## 错误与清理

| 条件 | 协调器处理 | 允许自动换路 |
|---|---|---|
| 当前路径未支持、资源忙、建立数据路径超时 | 释放本次申请，等待释放回执。保留其他来源的候选。 | 仅限发出绑定或文件准备请求之前，且下一条路径已获同意。 |
| 当前网络不能安全隔离 | 关闭相关能力，记录不含地址的失败类别。 | 未发出敏感请求且能确认旧资源释放时，才可继续。 |
| 证书冲突、票据失效、入口错误、用户拒绝 | 停止当前尝试，撤销本次授权。 | 否 |
| PIN 错误、接收端忙、文件校验失败 | 沿用原会话提示。PIN 在原路径重输，校验失败只沿用现有 422 有界重试。 | 否 |
| 绑定响应丢失 | 同一尝试在同一租约重取结果。仍不确定时撤销。 | 否 |
| 准备响应丢失、传输中断网、进程重启 | 终止本地会话。确认旧资源已失效后才允许新尝试。 | 否 |

释放时先将租约置为“正在关闭”，只允许已有会话的取消通知。停止上传任务，必要时分发 `IsolateHttpServerCancelSessionAction`。关闭所有相关连接以及网络回调，按本次记录撤销服务、停止 GATT、关闭 Aware 会话、释放热点或退出本应用申请的组。只对本应用创建且持有的组执行移除。若系统迟迟未确认释放，保持接口隔离，禁用后续直连并提示重新检查网络。重复取消或迟到回调不能释放新租约。

## 验收用例

先用模拟时钟重放相同的一组乱序事件。对每种事件顺序，观察应用真正发起的操作次数。断言每次尝试最多提交一个目标，任何时刻最多一条临时无线数据链路，非当前代次无法改变用户选择。把 LAN 成功、Aware 成功、Aware 释放后 Direct 成功及所有路径失败分别作为固定用例。

### 发现、连接与授权

| 编号 | 操作 | 预期结果 |
|---|---|---|
| D1 | 对方已通过 LAN 可见，再打开附近搜索。另放一台无共享 LAN 的设备。 | 已有设备仍能发送，同时出现新的附近候选。 |
| D2 | 双方脱离 AP，关闭蜂窝。只开 BLE，交换发送和接收角色。 | 按服务发现并读到会合标识。没有虚假 IP、收藏更新或可直接上传按钮。 |
| D3 | 禁用蓝牙，分别只启用 Aware 和 Direct 服务发现。 | 两种来源均能独立发现本应用。附近其他 Wi-Fi 设备不会混入。 |
| D4 | 同一设备被三种来源发现，随后逐一关闭。再模拟同名不同证书、相同 `rid` 不同描述。 | 同一候选按来源过期。冲突不合并身份。BLE 结果不压制 LAN 子网扫描。 |
| D5 | 反复刷新、退出、关闭位置开关、拒绝一项权限、切换飞行模式再单独恢复无线。 | 权限说明准确。恢复时不重复注册，不处理旧代次事件，原 LAN 行为不受无关权限影响。 |
| D6 | 两端刻意错开扫描时间，模拟 Aware 与 Direct 互斥。 | 不同时建链。记录每个窗口的覆盖率，重扫和退避不会累积系统回调。 |
| D7 | 禁止相机权限，首次连接，分别确认、拒绝、忽略和故意核对不同图标。 | 所有直连均无需相机，核验未通过时不发送秘密、文件清单或 PIN。 |
| D8 | 选择记住设备，重新连接，再重置证书和撤销信任。 | 已记住且匹配的身份跳过重复核对，证书改变必须停止。收藏不会自动授权直连。 |
| D9 | 对 GATT 注入断连，对 Aware 短消息注入重复、乱序、丢失和超限长度。 | 不把错误片段交给新会话。能在预算内恢复，超限后释放资源。 |
| D10 | 前后台切换、锁屏、通知拒绝、进程回收、点击已过期通知。 | 未授权不自启动，不在锁屏显示文件名，不产生过期的接收确认。 |
| D11 | 双方同时点击对方，同时收到第三方的请求。 | 同一对设备只有一次建链提交，失败的尝试不释放胜出者的资源。 |

### 传输、取消与兼容性

| 编号 | 操作 | 预期结果 |
|---|---|---|
| T1 | 两台真机断开路由器与蜂窝，分别强制只保留一种直连能力。交换方向发送空文件、文本、100 个小文件和 1 GiB 文件。 | Direct 和 Aware 都能独立完成。逐文件比较校验值。无公网 DNS、信令、STUN、TURN 或中继依赖。 |
| T2 | LAN 开启客户端隔离，模拟 Aware 超时。重复一次，让 LAN 恢复正常。 | 可用时优先原 LAN。否则在绑定前自动进入 Direct，只有一次有效绑定且只出现一次文件接收请求。 |
| T3 | 同时启用蜂窝、VPN、普通 Wi-Fi 与临时组，构造相同私网地址和不同接口上的相同 IPv6 链路本地地址。 | 通过实验设备的接口抓包或受控端点记录验证探测、绑定、准备、每个上传连接和双向取消。错误出口传输为零，无法判断时明确失败。 |
| T4 | 替换证书、重放票据、让第二台发送设备抢占、用同 IP 不同证书取消、在临时接口请求网页和内部路由。 | 拒绝错误主体。证书不符时不发票据、文件清单或 PIN。无匿名接收、跨会话取消或快速保存。 |
| T5 | 开启网页接收和收藏快速保存，同时发起 LAN 与直连请求。 | 临时入口仍要求客户端证书与手动确认。两个入口合计只有一个等待或活动接收会话。 |
| T6 | 在等待确认、计算校验值、上传中及完成边界分别由双方取消。再拔掉网络并模拟迟到成功通知。 | 处理无会话 ID 的等待取消和带 ID 的反向取消。无旧组、回调、连接池或会话槽泄漏。新一轮能正常发送。 |
| T7 | 更改 PIN、端口、证书，重启服务。测试 SAF 文件、相册保存、校验失败和空间不足。 | 旧租约不能复活。文件保存、错误反馈和重试沿用现有规则。 |
| T8 | 关闭所有新增功能，对旧版、CLI、IPv4、IPv6、手动 IP 和网页接收执行原有场景。 | 无新权限依赖或字段要求，原 LAN 和网页行为不变。 |
| T9 | 让文件发送方分别担任 Direct 组主和组客户端。再关闭蓝牙执行两次。 | 控制连接方向可变，上传方向始终正确，双方取消都走本次网络。 |
| T10 | Android 和 iPhone 无共同 LAN，在无互联网情况下由 Android 建热点，交换文件方向。 | 只有通过核验的对端收到热点参数。用户拒绝加入时不继续。成功后验证原网络恢复和临时配置清理。 |
| T11 | Apple 原生受管流分别测试成功传输、单向可达、配对被撤销、流异常结束。 | 单向端点不能被提交，取消和失效必须清理对应的服务端授权。 |
| T12 | Windows、Linux 和手机组合分别测试无管理员权限、驱动缺失和系统拒绝配对。 | 只展示真实能力。在无法互通的组合上给出可执行的恢复提示，不能虚报连接成功。 |

## 测量、回归与运行控制

先在相同设备和距离下跑原 LAN 基线。对每种已启用的设备组合和方向，分别记录冷启动、热启动、发现时间、建链时间、首字节时间、有效吞吐、取消耗时和资源释放结果。用户等待时间与系统耗时分开。记录失败总数与分母，不能只统计成功样本。

| 验收目标 | 计算口径 | 设定理由 |
|---|---|---|
| 每个方向 20 轮，至少 19 轮完成发现与传输 | 对相同硬件和系统版本分别计数，互换方向重测。 | 以小样本筛查明显不稳定的组合，不外推为生产可靠率。 |
| 发现耗时 P95 不超过 15 秒 | 从允许开始搜索到首次出现匹配候选。超时计入失败。 | 对齐一个前台搜索窗口。 |
| 连续 20 轮取消或断链后，旧租约及自建组残留为零 | 每轮重新申请并检查上一轮网络资源。 | 发现只能在第二次或后续连接暴露的问题。 |
| 错投、越权、错误网卡发送、重复接收请求与文件损坏均为零 | 任一用例出现上述情况即停止对应能力发布。 | 这些问题不能靠平均成功率抵消。 |

诊断信息只记录随机的本轮跟踪号、平台版本、能力状态、路径、阶段、耗时和错误类别。禁记票据、控制流原文、PIN、无线口令、完整指纹、文件名、硬件地址和原始服务载荷。对比纯 LAN、LAN 加 BLE、再加 Wi-Fi 发现三组的同机耗电。取得真机基线前不承诺固定速率或续航。

实现后使用仓库固定的 FVM 工具链执行格式、分析和 Flutter 测试。回归[设备列表](../../app/test/unit/provider/nearby_devices_provider_test.dart)、[取消](../../packages/localsend_isolates/test/task/server/cancel_session_repro_test.dart)、[文件保存](../../packages/localsend_isolates/test/task/server/file_saver_test.dart)、[Rust 发现](../../packages/core/tests/discovery.rs)和 [v2 服务端](../../packages/core/tests/v2_server.rs)。core 运行 `cargo test --features full` 和 `cargo clippy --features full`。FRB 变更后按仓库配置重新生成并检查插件、CLI 及 FOSS 构建。单元测试覆盖状态和协议，真机覆盖无线行为。

运行时分别检查发现、控制流和各条路径的可用性。未通过对应平台验收的能力默认不可用。关闭任一适配器时，协调器先停止新申请并清理对应租约。全部关闭后只留下原有 LAN 入口，无需迁移收藏或回滚存储格式。
