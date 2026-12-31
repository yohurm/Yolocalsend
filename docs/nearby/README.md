# Yolocalsend 附近发现与离线直传统一架构

[Huawei 与 Redmi 实机复审及统一实现方案](field-review-2026-12-31.md) · [双机日志与复现实验](evidence/field-recheck-2026-12-31.md) · [技术实现与验收规范](implementation.md) · [28 个高 Star 项目、4 个专项项目与平台依据](research.md)

下文记录 2026 年 12 月 30 日基于 `0ec50e58` 的目标设计。12 月 31 日复审覆盖了 DSH 的未提交实现。现有证据已到华为开热点和 Redmi 申请加入，双向收发仍待验收。选路、入网、超时和收尾按上方实机复审方案执行。

## 用户如何发送文件

发送方选文件、点附近设备。接收方看到请求，核对发送者后选文件接收。**不用选网络，不用扫码，不要求事先连同一个 Wi-Fi。** 首次连接陌生设备时，双方核对屏幕上的相同图标。已记住且证书未变的设备自动完成身份校验。系统要求配对、切换网络或加入热点时保留系统授权框。

| 实际环境 | 应用行为 | 界面给出的结果 |
|---|---|---|
| 同一局域网且对方可达 | 延续原有 LAN 发送，其他发现来源继续运行。 | 显示局域网，不等待无线扫描结束。 |
| 同一 Wi-Fi 开了客户端隔离 | 已知目标的 HTTPS 探测不可达，使用附近服务建立独立路径。 | 显示正在直连，成功后标明实际路径。 |
| 两台 Android 手机都没有路由器或互联网 | 通过 BLE 或 Wi-Fi 服务找人，优先使用 Aware，不能用时建立 Direct 组。 | 完成端到端传输，网络资源自动释放。 |
| 蓝牙已关 | 通过 Aware 服务、Direct DNS-SD 或 Apple 原生服务独立会合。 | 只要双方有共同可用的 Wi-Fi 能力，就仍能请求直连。 |
| Android 手机与 iPhone 附近互传 | 优先共享可达 LAN 或已验证互通的 Aware。没有共同直连方式时，通过已核验的 BLE 控制连接协调 Android 临时热点。 | 提示加入临时网络，用户同意后自动连接。 |
| 只发现了 BLE，对方没有可用的数据路径 | 保留设备卡，说明缺少的能力及恢复办法。 | 显示“已发现，暂时无法传输”，不会把大文件切到蓝牙。 |
| 接收端锁屏或在后台 | 按可见范围及系统许可监听。能唤醒时发系统通知，点击后恢复确认。 | 无后台运行能力时显示“请在对方设备打开接收页”。 |
| 对方仅开启了手机厂商的系统互传 | 只识别 Yolocalsend 服务和兼容的 LAN 设备。 | 不冒充 AirDrop、小米互传或华为分享。 |

目标是复用手机互传常见的“附近发现、无线建链、文件传输”分工。小米和华为公开说明了蓝牙发现与 Wi-Fi 直连，Apple 使用自己的点对点 Wi-Fi。相关技术原理见[调研报告](research.md)。使用相同无线电不带来厂商协议兼容性。

## 一套架构管理所有设备

采用一个 `NearbyCoordinator`、一个会话目标 `SessionTarget` 和一套 Rust LocalSend v2.2 文件管线。BLE 负责发现和少量控制消息。Aware、Direct、Apple 点对点 Wi-Fi 和临时热点都向协调器提供可验证的数据路径。应用从不依赖互联网、账号、厂商云服务或公网中继完成附近传输。

```mermaid
flowchart TB
    View["Flutter 发送页、接收页、系统通知"] <--> Parent["Refena 与 parent actions"]
    Parent <-->|"类型化任务和快照"| Coord["discovery isolate 内的 NearbyCoordinator"]
    Lan["Rust LAN discovery 与 store"] -->|"现有 LAN 设备"| Coord
    Native["原生无线适配器"] <-->|"能力、发现、建链与撤销"| Parent
    Coord <-->|"核对身份、能力与授权"| Ctrl["Rust 控制会话"]
    Ctrl <-->|"控制字节流"| Native
    Coord -->|"唯一会话目标"| Parent
    Parent --> Send["send_provider 与 upload isolate"]
    Send --> Http["Rust v2 请求与文件流"]
    Native -->|"登记及撤销网络能力"| Lease["Rust 路由租约表"]
    Http -->|"指定路径"| Lease
    Lease --> Peer["对端 Rust 入口检查与唯一接收槽"]
    Http -->|"原有 LAN"| Peer
    Peer --> Events["ServerEventV2 经 FRB 和 server isolate"]
    Events --> Recv["ReceiveController 与原有保存流程"]
```

| 管理方 | 独占状态与决定 | 对外边界 |
|---|---|---|
| Flutter 和 Refena | 页面、选中的文件、可见性设置、授权和通知 | 分发用户意图，渲染不可变快照。页面不自行建网或重试。 |
| 发现子 isolate 的 `NearbyCoordinator` | 候选、当前尝试、路径次序、截止时间和提交记录 | 唯一允许选路和切换的组件。每个发送意图至多提交一个目标。 |
| 原生适配器 | 无线电、GATT、系统网络、组、配对窗口、后台唤醒及回调 | 报告能力和观察，取得或归还系统资源。不能授予文件访问权。 |
| Rust 发现存储 | LAN 指纹、确认状态和各地址的双向可达性 | 保持现有合并规则和 HTTPS 防降级行为。 |
| Rust 控制会话 | 双向 TLS、已核验身份、能力协商、一次性授权和消息去重 | 只交付经验证的参数和不透明引用。配对凭据不写入 Flutter 状态。 |
| Rust 插件的 `RouteLeaseRegistry` | 本机路由租约，即一次连接使用的网络、端点、有效期和释放规则 | 在每次拨号前检查租约。平台网络句柄不穿过 Dart isolate。 |
| Rust HTTP 服务端 | 入口分类、唯一等待或活动接收槽、会话 ID、文件令牌与取消 | 通过 `ServerEventV2` 请求应用决定接收和保存位置。 |

平台命令和生命周期事件由 `localsend_isolates` 封装。主 isolate 转发小消息。受管网络流通过原生插件直接接入 Rust，文件字节不穿过 Flutter 平台通道。传输层只认识经过授权的端点和字节流。

## 当前仓库的接入边界

| 现有入口 | 当前行为 | 设计约束 |
|---|---|---|
| [启动流程](../../app/lib/config/init.dart)、[发送页初始化](../../app/lib/pages/tabs/send_tab_vm.dart)、[扫描门面](../../app/lib/provider/network/scan_facade.dart) | 启动服务器与长期发现监听。发送页在设备列表为空时才触发 `StartSmartScan`。先发组播和探测收藏，1 秒内无确认才扫最多 3 个接口的子网。 | 附近发现独立启动。已有 LAN 设备也要找附近设备。BLE 命中不能禁止 LAN 子网回退。 |
| [父 isolate](../../packages/localsend_isolates/lib/src/isolate/parent/parent_isolate_provider.dart)、[发现子 isolate](../../packages/localsend_isolates/lib/src/isolate/child/discovery_isolate.dart) | 当前提交有 `discovery`、`httpUpload`、`httpServer` 三个连接器。组播和子网发现共用 discovery。 | 新任务走 [parent/actions.dart](../../packages/localsend_isolates/lib/src/isolate/parent/actions.dart)。保留 [task 目录规则](../../packages/localsend_isolates/lib/src/task/README.md)。 |
| [Rust 发现存储](../../packages/core/src/discovery/store.rs)、[附近设备服务](../../app/lib/provider/network/nearby_devices_provider.dart) | `confirmed` 表示有 HTTP 交互，`verified` 表示外连已验证证书。入站可达不保证出站可达。`RegisterDeviceAction` 要求 IP，还可能更新收藏别名。 | 无 IP 的候选独立存储。未核实的无线结果不进入收藏、历史或普通 HTTP 地址池。 |
| [IP 枚举](../../app/lib/provider/local_ip_provider.dart)、[FRB 发现入口](../../packages/localsend_isolates/rust/src/api/discovery.rs) | 页面 IP 列表过滤 IPv6。Rust 组播另有 IPv6 和接口过滤。 | Aware 地址从系统网络回调取得。不能依赖页面 IPv4 列表，也不能沿用对端的作用域编号。 |
| [发送会话](../../app/lib/provider/network/send_provider.dart)、[上传子 isolate](../../packages/localsend_isolates/lib/src/isolate/child/upload_isolate.dart)、[接收控制器](../../app/lib/provider/network/server/controller/receive_controller.dart) | 准备、实际上传、发送方取消和接收方反向取消会分别取客户端。发送结果会回报 LAN 存储。 | 每条调用都要带同一会话的路由。直连结果不回写普通 LAN 地址。 |
| [Rust 服务器](../../packages/core/src/http/server/mod.rs)、[v2 处理器](../../packages/core/src/http/server/v2.rs)、[会话槽](../../packages/core/src/http/server/common/session.rs) | 服务器使用通配监听，IPv6 绑定允许失败。接收只允许一个等待或活动会话，上传和取消检查来源 IP。 | 直连接入要明确识别本地入口，保留同一会话槽。跨 IP 换路会影响会话授权。 |
| [WebRTC 信令](../../app/lib/provider/network/webrtc/signaling_provider.dart) | 当前 `webRTCEnabled` 为关闭状态。 | 保持原状。离线直连不需要改动 `server/`。 |

## 并行发现与统一设备列表

在进入发送页、恢复到前台或手动刷新时开启有时限的搜索。已有 LAN 设备、本机没有 IP、蓝牙权限被拒绝都不能提前结束其他独立来源。接收端按可见性策略发布服务。

| 来源 | 发布与查找 | 结果的含义 |
|---|---|---|
| LAN | 保持组播公告、收藏探测和子网扫描。 | 沿用现有 HTTP 交互确认结果，单向可达与双向可达分开记录。 |
| BLE | 接收端广播项目专用服务 UUID，发送端按服务过滤，读取 GATT 描述。 | 识别附近实例。选中后用同一服务建立控制连接。 |
| Wi-Fi Aware | 发布和订阅项目服务，匹配短期标识。 | 得到本次发现会话内的句柄，尚未取得可传文件的网络。 |
| Wi-Fi Direct | 用 P2P DNS-SD 发布应用实例和 TXT，按本地设备句柄关联两类回调。 | 识别应用服务。普通 Wi-Fi 列表或设备名称不能作为发送目标。 |
| Apple 原生邻近网络 | 在系统授权下浏览和发布应用服务。 | 取得可连接的系统端点。访问范围和配对由系统决定。 |

LAN 和 BLE 独立运行。Wi-Fi 硬件允许时同时发现 Aware 与 Direct 服务。发生互斥时由同一个调度器安排错开的短窗口，避免两台手机同步错过。出现匹配就保留相关会话，停止冲突扫描。任何来源都不能在用户选人之前主动切网。

### 四类标识各管一件事

| 数据 | 生命周期 | 合并规则 |
|---|---|---|
| `Observation` | 本机扫描代次、来源、临时句柄和最后观察时间 | 同源刷新。一个来源消失只移除相应记录。 |
| `NearbyCandidate` | 本机候选 ID 与本轮随机 `rid` | 版本、标识和描述一致时合并展示。冲突时拆开。未读取描述的 BLE 记录保持独立。 |
| `PeerIdentity` | 由实际 TLS 对端证书得到的完整指纹 | 双方核验成功后才与相同已验证指纹的 LAN 设备关联。姓名、MAC、IP、信号强度和 `rid` 都不能建立信任。 |
| `SessionTarget` | 一次已提交的目标、固定端点、身份和本机租约 | 在发送期间冻结。释放时清除临时端点，不改变原 LAN 记录、收藏和历史设备地址。 |

接收页显示与 `rid` 对应的临时设备标记，帮助用户区分同名手机。该标记只供找人。核验通过后展示真实别名。短期标识轮换后不跨窗口跟踪。已选中的尝试持有自己的不可变快照，刷新列表不影响传输。

## 免扫码连接与身份核验

1. **建立控制连接。** 选中候选后，优先复用已有受限连接，再按 GATT、Aware 发现消息、系统本地连接的次序取得一条可靠的控制流。只有 Direct 服务时，系统先组网，应用只开放控制握手。控制和文件传输共用同一组设备证书。
2. **确认双方身份。** 控制流使用 TLS 1.3。双方均出示本机 LocalSend 证书并证明持有私钥。已记住的指纹必须匹配。初次接触的设备只能进入待核验状态。双方使用[现有核验页](../../app/lib/pages/verify_page.dart)比对实际证书生成的完整图标序列或指纹文本，并分别确认。核验前不得发送无线口令、文件名、文本预览或 PIN。
3. **确认传输。** 核验后双方协商路径。临时网络上由接收端授予一次性绑定票据。数据连接再次核对证书，通过绑定后才允许发送文件清单。接收方可选择文件、拒绝或取消，保留接收 PIN。

“记住此设备”由用户显式选择。只保存身份指纹和本地显示名称。收藏、曾成功建立 HTTPS 连接、用户当面核验过身份是三种不同状态。证书变化时停止并提示重新核验，不能自动覆盖原记录。记住设备不等于同意收文件。

## 自动选路

先判断身份、权限和网络隔离条件，再按下表选路。发送端协调器提出路径，接收端根据本机状态应答。两个适配器不能同时争用文件会话。

| 次序 | 进入条件 | 建链行为 |
|---|---|---|
| 1. LAN | 原有可达 LAN 设备，或本地存在与已核验指纹匹配的 HTTPS 地址 | 优先沿用 LAN。附近候选只能探测本机已有且匹配该身份的地址。 |
| 2. Wi-Fi Aware | 双方有兼容的服务发现、配对及安全数据路径能力 | 申请专用网络，取得端点并验证双向连通。 |
| 3. 平台点对点 Wi-Fi | 双方共同支持 Direct，或两端都支持 Apple 点对点网络 | 按共同能力确定适配器。Android 等设备用 Direct，Apple 组合用系统点对点网络。 |
| 4. 临时本地热点 | 有独立的已核验控制流，一端可创建本地热点，另一端可加入，用户批准切网 | 经加密控制流交接入网参数，建立局部网络。 |
| 无共同路径 | 所有可用路径均已失败 | 保留已选文件，说明缺失的具体能力。提示开启相应功能或加入同一网络。 |

原 LAN 操作保留原有接收和加密设置。附近候选命中 LAN 时，须用固定指纹的 HTTPS `GET /api/localsend/v2/info` 确认可达，再交给已有 LAN 入口。原版局域网设备无需实现新控制服务。自动选路不能从 HTTPS 降级为明文，也不能因 LAN 不可达改发给同名设备。

能力缺失、资源忙和建链超时允许在绑定前回退。每条路径在一次尝试中最多申请一次。先释放旧路径，双方再确认新路径序号。若控制流随旧网络一起消失，须重新建立控制流并核对原证书。用户拒绝、证书冲突、权限撤销和协议错误直接结束。

**第一次发送绑定请求即锁定直连路径。** 绑定响应丢失时只能在原路径查询同一尝试。普通 LAN 在发出准备请求时锁定。禁止在超时后换网重放 `prepare-upload`。接收端可能已收到请求，且 v2 接收会话约束了来源地址。

## 两端如何完成一次传输

```mermaid
sequenceDiagram
    participant S as 发送设备
    participant N as 系统无线适配器
    participant R as 接收设备
    R->>N: 按可见性发布应用服务
    S->>N: 并行发现 LAN、BLE 和 Wi-Fi 服务
    N-->>S: 返回多来源候选
    S->>S: 选择设备并准备本地文件
    opt 选中附近候选
        opt 仅有系统点对点服务
            S->>N: 请求配对和受限网络
            N-->>R: 系统授权，暂时只开放控制
        end
        S->>R: 建立双向 TLS 控制会话
        R-->>S: 核对双方身份和能力
    end
    alt 匹配的 LAN 目标可达
        S->>S: 沿用原 LAN 会话目标
    else 需要临时网络
        S->>R: 提出路径与序号
        R-->>S: 确认路径和本机授权
        S->>N: 取得或复用协商的网络
        N-->>R: 本机入口就绪
        N-->>S: 数据端点和出口就绪
        R-->>S: 经控制连接发送单次授权
        S->>R: 固定证书并绑定数据连接
        R-->>S: 确认唯一目标
    end
    S->>R: v2 prepare-upload 和原有 PIN 交互
    R->>R: 确认文件和保存位置
    R-->>S: 会话 ID 与选中文件的令牌
    S->>R: v2 upload 流式上传
    R-->>S: 返回文件处理结果
    S->>S: 关闭本地任务和租约
    R->>R: 释放接收槽与本次网络
```

## 网络适配器

### Wi-Fi Aware

Android 接收端发布，发送端订阅。双方保留当前发现会话和对应的 `PeerHandle`。即便控制流走 BLE，也必须在 Aware 上匹配同一应用实例。双方通过已核验的控制流交换独立的随机口令。接收端确认 IPv6 监听成功后，在安全数据路径请求中声明实际端口，再让发送端提交匹配的请求。

发送端等到 `Network`、`LinkProperties` 和 `WifiAwareNetworkInfo` 齐备，读取实际端口与对端 IPv6。仅收到 `onAvailable` 时不能提交目标。[PeerIp](../../packages/core/src/http/server/peer_ip.rs) 和[带作用域的主机名处理](../../packages/core/src/http/client/scoped_host.rs)可以复用。IPv6 作用域取自拨号方本地接口，不能复制对方的接口索引。

Apple 使用系统服务声明、系统配对与受管连接。只有服务描述、配对方法、数据通道及双向取消均已验证互通的组合，才能登记为共同的 Aware 能力。

### Wi-Fi Direct

服务匹配后通过 `WifiP2pManager.connect` 请求系统协商。查询 `requestConnectionInfo` 和 `requestGroupInfo` 核对组、角色、接口和 `groupOwnerAddress`。不能写死 IP，也不能预设接收方一定是组主。

组客户端向组主打开限定在该组接口上的控制连接。组主由连接的实际源地址取得客户端端点。**网络组主不决定文件方向。** 如果发送方是组主，它通过已核验的控制连接获得接收端地址和端口，再主动向接收端上传。两种角色均需验证反向取消可达。

### Apple 点对点 Wi-Fi

原生层通过 Network.framework 浏览和发布应用服务，启用 `includePeerToPeer`。从系统端点建立受管字节流，在流内运行相同的身份校验和 v2 请求。系统可能使用已有局域网。无法确定底层承载时，界面显示“系统点对点连接”。

### 跨设备临时热点

没有共同原生直连能力时，由能创建无互联网热点的一端承担主机角色。两端都能创建时优先接收方。Android 使用 LocalOnlyHotspot 并持有系统发放的 reservation。热点就绪后，SSID 和动态口令只通过已核验且独立于 Wi-Fi 的控制流交接。加入方通过系统接口确认入网。

加入端主动连接主机的受限控制监听器，取得双方实际端点。热点主机也可以是文件发送者。无法确认热点接口或取得用户授权时，不能通过猜测网关或扫描整个网段继续。结束时释放自己的 reservation 和临时加入配置，保留用户原来保存的 Wi-Fi。

## 文件会话、隔离和撤销

### 同一请求链必须使用同一网络

每台设备在本机登记一份 `RouteLease`。两端的 ID 各自生成，不在网络间传递。租约包含代次、路径类型、系统网络能力引用、本机接口和地址、对端端点、预期证书及撤销信号。连接池按租约和证书隔离。每个新建连接都要重新检查代次、有效性和允许的端点。

- 有 Android `Network` 时，由 Rust 插件在 TCP 连接前调用 [android_setsocknetwork](https://developer.android.com/ndk/reference/group/networking)。不修改整个进程的默认网络。
- Direct 并不保证像 Aware 一样交付可用的 `Network`。没有匹配句柄时，验证组接口、绑定源地址及路由唯一性。若重叠网段下无法确定出口，就把该组合标记为不可用。不能回退到默认网卡试发。
- [现有 v2 客户端](../../packages/core/src/http/client/mod.rs)统一负责请求构造、响应解析、错误和取消。普通 LAN 保留 reqwest。所有临时网络固定使用一个 Hyper HTTP/1.1 执行器，接收预绑定的 TCP 流或原生受管字节流，经 tokio-rustls 使用同一证书验证逻辑。禁止代理、跳转和无租约重拨。Direct 和 Aware 不各自实现 HTTP。
- 现有通配监听必须在分发请求前检查本地目的地址、接口归属、远端作用域和当前租约。申请任何临时网络前先启用入口限制，冻结已知 LAN 接口清单。新增或归属不明的接口默认不放行。无法可靠隔离时拒绝建链，不能让临时网络进入 LAN 的网页、注册、下载、内部 `show` 或其他路由。
- 为直连的等待与活动会话追加入口代次、实际证书和来源检查。来自 LAN 的请求也不能凭相同 IP 操作直连会话。保留 v2 的源地址、会话 ID 和文件令牌校验。取消等待中的请求时仍要覆盖尚无会话 ID 的情况。

同一物理网卡可有多个逻辑接口。新接口不能仅靠名称前缀识别。LAN 组播、子网扫描、收藏探测和已有 HTTP 连接都要遵守接口隔离。释放直连后等系统确认接口消失或完成重新分类，再恢复 LAN 接口集。网卡尚未清理时继续阻断该入口。

### 同一个状态机处理所有路径

```mermaid
stateDiagram-v2
    [*] --> Searching
    Searching --> Candidate: 应用服务匹配
    Candidate --> Searching: 来源全部过期
    Candidate --> Ready: 原 LAN 目标可用
    Candidate --> Control: 选中附近设备
    Control --> Verified: 双方核验完成
    Control --> Closing: 拒绝或超时
    Verified --> Ready: 已验证 LAN 可达
    Verified --> Linking: 申请临时路径
    Linking --> Linking: 释放后推进路径序号
    Linking --> Closing: 无可用路径
    Linking --> Binding: 端点和出口就绪
    Binding --> Ready: 绑定成功
    Binding --> Closing: 绑定失败
    Ready --> Pending: 发出准备请求
    Pending --> Active: 同意接收
    Pending --> Closing: 拒绝或断链
    Active --> Closing: 完成、取消或断链
    Closing --> Searching: 仍在前台
    Closing --> [*]: 已关闭
```

任何状态都可以取消。先禁止新任务，在原租约内尝试发送取消，再撤销租约、关闭连接池并释放本次网络。断链时两端独立清理。用户重新发送会创建新尝试和新会话，不能静默续传到变化后的地址。

## 完整性判断

新增无线技术只需实现对应的发现、控制流或数据路径接口并声明能力。文件选择、接收授权、PIN、进度、保存和取消沿用统一的业务语义。完成标准是[实现与验收规范](implementation.md)中的全部适用场景通过，尤其是蓝牙关闭、不同品牌、错误身份、网络重叠、锁屏和传输中断。
