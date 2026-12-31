# Yolocalsend 路线 A · Nearby 与文件传输服务优化方案

2026 年 12 月 31 日　｜　设计提案　｜　基于本地 `dev` 工作区，HEAD 为 `0ec50e58`，包含未提交的 Nearby 实现和双机记录。单独检出该提交无法复原本次基线。

**先让华为和 Redmi 在没有共同网络时，两个方向都能连续、可靠地传完文件。** 保留现有 Nearby 协调器、原生网络适配器和 Rust LocalSend v2.2 文件服务。第一阶段的判断标准是收件人能打开正确的文件，双方能立即开始下一次传输。

双方都安装 Yolocalsend。用户选文件、点设备，首次连接核对身份，接收方决定接收哪些文件。系统要求入网授权时保留系统提示。近场模式不依赖外网、账号或云中继。原生互传联盟、华为分享、Quick Share 和 AirDrop 协议兼容均不在本次范围内。

| 如果只看一部分 | 建议先读 |
| --- | --- |
| 决定先做什么 | [实机基线](#实机基线)和[分批交付](#分批交付) |
| 排查搜不到、连不上或切错网络 | [发现和选路](#发现和选路)和[直连与回退](#直连与回退) |
| 排查大文件、接收失败或连续发送 | [传输服务](#传输服务)和[结束与回收](#结束与回收) |
| 判断是否可以开放给用户 | [实机验收](#实机验收)和[发布与回退](#发布与回退) |

## 实机基线

### 已经打通的流程

上午的[现场复审](field-review-2026-12-31.md#L19-L38)记录了热点加入超时。下午的[复审追加记录](architecture-review-2026-12-31.md#L220-L246)和双端日志把基线推进到了 **华为发送、Redmi 接收、预配置 Wi-Fi Direct 组、一个 15 B 文件落盘**。记录称两端摘要一致。本方案复核了归档日志，没有重新读取手机上的文件。

下面只计算同一台设备的日志间隔。两台设备靠同一轮跟踪号 `89a61afb` 关联。时间来自日志，不代表多轮性能。

| 设备和事件 | 同机时间 | 这次观测说明什么 |
| --- | --- | --- |
| [华为进入控制连接，随后进入核验](evidence/android-two-device-2026-12-31/direct-verified-huawei-trace.txt#L121-L125) | 15:56:05.739 至 15:56:07.654 | 约 1.915 秒。没有搜索起点，不能据此给出发现耗时。 |
| [华为开始 Direct 建链，随后提交目标](evidence/android-two-device-2026-12-31/direct-verified-huawei-trace.txt#L151-L282) | 15:56:44.382 至 15:56:48.320 | 约 3.938 秒，含建组、入网与绑定。前面的核验等待单列。 |
| [Redmi 提交目标，接收控制器登记请求](evidence/android-two-device-2026-12-31/direct-verified-redmi-trace.txt#L28-L32) | 15:56:48.176 至 15:56:48.659 | 相隔 483 毫秒。后续等待用户决定不计入无线建链。 |
| [Redmi 创建上传会话、写入并报告收齐](evidence/android-two-device-2026-12-31/direct-verified-redmi-trace.txt#L36-L40) | 16:00:13.970 至 16:00:14.876 | 文件成功保存。此前约 205 秒属于请求登记到创建会话之间的等待，不能用来计算吞吐。 |
| [华为结束](evidence/android-two-device-2026-12-31/direct-verified-huawei-trace.txt#L600-L607)及 [Redmi 结束](evidence/android-two-device-2026-12-31/direct-verified-redmi-trace.txt#L42-L47) | 各端先记 `sessionCompleted`，后记 `entranceEndRejected` | 文件结果与临时入口清理结果需要独立记录。仅凭该错误不能断定持续泄漏，也不能证明下轮已可用。 |

这次日志支持 Direct 路径成功，无法单独证明测试时两台手机已经隔绝所有其他网络。反向 Direct、临时热点双向、大文件、重复发送及 iPhone 组合仍需独立验收。此前本工作区的 Rust 控制与直传测试共 33 项通过，覆盖协议和本地连接行为，不覆盖无线环境。

### 哪些问题值得优先处理

| 优先级 | 证据与风险 | 第一项验证 |
| --- | --- | --- |
| P0 | [接收方在提交目标后等待 30 秒](../../app/lib/provider/network/nearby_bridge_provider.dart#L775-L808)，[发送方可以在此时逐文件计算摘要](../../app/lib/provider/network/send_provider.dart#L276-L321)。开启校验时，大文件准备可能耗尽等待窗口。属于代码推断。 | 在发送方注入超过 30 秒的读文件延迟，对照开启与关闭校验两组。 |
| P0 | [租约默认最长 15 分钟](../../packages/core/src/nearby/lease.rs#L18)。[桥接层已有续租接口](../../packages/localsend_isolates/lib/util/nearby_rust_bridge.dart#L356-L364)，当前业务代码未找到调用。长传后的下一次拨号、下一文件或取消存在过期风险。 | 让第一文件跨过租约期限，再发第二个文件并独立测试取消。不能推断正在写的连接一定会在第 15 分钟断开。 |
| P0 | 成功样本出现收尾拒绝。当前[运行时已加入有界重试](../../packages/localsend_isolates/lib/src/isolate/nearby_runtime.dart#L1690-L1724)，该样本未覆盖后续修订。 | 文件完成后立刻反向发送，检查旧绑定、租约、组和入口限制。 |
| P0 | [桥接层在建链完成后重新读取全局文件选择](../../app/lib/provider/network/nearby_bridge_provider.dart#L575-L632)。核验期间清空或替换选择会造成晚取消或发送内容与点选时不一致的风险。 | 核验等待期间清空选择、换文件、撤销源文件授权，分别检查结果。 |
| P1 | [目标没有局域网 IP](../../app/lib/provider/network/send_provider.dart#L170-L186)时，[设备组件](../../app/lib/widget/list_tile/device_list_tile.dart#L64-L75)显示 WebRTC。[华为截图](evidence/android-two-device-2026-12-31/direct-verified-huawei-waiting.png)与同轮 Direct 日志相矛盾。 | 用同一轮的实际路径核对发送、接收、历史详情三个界面。 |

## 架构与责任

[小米互传](https://www.mi.com/global/support/faq/details/KA-717266/)把蓝牙发现与 Wi-Fi 传输分开。[华为 Share Engine](https://developer.huawei.com/consumer/cn/share-kit)在建立高速通道前验证连接。[Google Nearby](https://github.com/google/nearby/blob/main/connections/README.md)协商共同可用的链路，其[协议定义](https://github.com/google/nearby/blob/main/connections/implementation/proto/offline_wire_formats.proto)分别描述新通路可用和旧通路可关闭。[Apple 的可见范围设计](https://support.apple.com/zh-cn/guide/security/sec2261183f4/web)将发现资格与接收决策分开。路线 A 借鉴这些分工，保留本项目自己的身份、授权和文件协议。

```mermaid
flowchart TD
    UI["Flutter 选择文件、核验、接收确认、进度"] --> BR["NearbyBridge 保存本轮发送意图"]
    BR --> C["发现 isolate 内的 NearbyCoordinator"]
    D["LAN、BLE、Aware、Direct、Bonjour 观察"] --> C
    C -->|"指定本轮操作"| R["NearbyRuntime 执行和回报"]
    R <--> N["Kotlin 和 Swift 持有无线资源"]
    R <--> K["Rust 校验证书、绑定与租约"]
    R -->|"事件带尝试和路径代次"| C
    C -->|"每次至多一次"| T["NearbySessionTarget"]
    T --> L["已验证 LAN 端点"]
    T --> P["临时路径的有效租约"]
    L --> F["LocalSend v2 文件会话"]
    P --> F
    F --> S["Rust 流式传输、接收端保存"]
    S --> UI
    F -->|"传输结果与回收请求"| BR
```

| 现有模块 | 保留的职责 | 优化后的边界 |
| --- | --- | --- |
| [NearbyProvider](../../app/lib/provider/network/nearby_provider.dart#L194) 和 [NearbyBridge](../../app/lib/provider/network/nearby_bridge_provider.dart#L575) | 用户动作、文件选择、核验界面、接收请求 | 主 isolate 保留本次文件快照。选择有变化时提示重新确认。仅向协调器传意图标识和状态。 |
| [NearbyCoordinator](../../packages/localsend_isolates/lib/src/nearby/nearby_coordinator.dart#L1072) | 唯一选路、决定重试与终态 | 用注入时钟处理超时。只有它可以下发建链、释放和提交目标的决定。 |
| [NearbyRuntime](../../packages/localsend_isolates/lib/src/isolate/nearby_runtime.dart#L1724) | 执行动作、调用原生和 Rust 接口 | 控制帧保持有序。耗时建网与探测可取消，完成后回报事件。取消和资源回收不排在长操作之后。 |
| [Android 插件](../../app/android/app/src/main/kotlin/org/localsend/localsend_app/nearby/NearbyPlugin.kt)和 [iOS 插件](../../app/ios/Runner/NearbyPlugin.swift) | 发现、系统授权、组或热点、网络句柄 | 每个回调归属一次操作。各端只回报自身可证实的网络状态。过期成功回调归还它创建的资源。 |
| [Rust 核心](../../packages/core/src/nearby/mod.rs)和 [FRB 插件](../../packages/localsend_isolates/rust/src/nearby_runtime/mod.rs) | 控制连接、一次性授权、路由租约、请求准入 | 由 Rust 判断租约和绑定是否有效。临时入口只允许绑定身份和既定用途，控制凭据不进 UI、历史或日志。 |
| [发送服务](../../app/lib/provider/network/send_provider.dart#L156)、[上传 isolate](../../packages/localsend_isolates/lib/src/isolate/child/upload_isolate.dart#L182)、[接收控制器](../../app/lib/provider/network/server/controller/receive_controller.dart#L546) | 清单、PIN、接受和拒绝、文件读写、取消 | 普通 LAN 与直连共用一套文件状态和接收槽。文件字节不经过 Flutter 平台消息。 |

采用现有 `attemptId` 识别一次发送意图，`pathEpoch` 区分该意图下的每次建网，`leaseId` 指向本机有效路由，`sessionId` 标识 v2 文件会话。系统回调另带本次操作和网络标识。仅凭设备名、IP 或一个成功事件都不能替换当前目标。

## 发现和选路

### 用户看到什么

1. **先确定发什么。** 允许空列表时搜索设备。此时点设备先打开文件选择，完成前不启动核验和建网。已有文件时，点设备即固定本轮清单、文件标识和来源引用。用户改选只影响下一轮。清空当前任务要显式取消。
2. **同一台设备只展示一个可确认的目标。** 未核验时按短期随机标识关联不同发现来源。核验成功才按证书指纹与 LAN 记录合并。同名不同指纹保留两张卡。跨标识只能靠猜测时宁可分开。已验证 HTTPS 记录不允许被同名或同指纹自报的 HTTP 地址覆盖。
3. **区分看到设备和能够发送。** 未确定路径时显示“已发现”或“正在连接”。只有 BLE 且缺少共享数据路径时保留卡片，给出双方缺少的能力。若接收端未开放可见窗口，提示在对方设备打开接收页。
4. **首次核验与接收分开。** 首次按项目现有图标核验。记住设备后仅在证书仍匹配时跳过核验。接收确认、PIN、保存位置和自动接受规则继续由接收端管理。证书变化时终止本次连接，明确提示用户重新核验。
5. **显示真实路径。** 从 [NearbySessionTarget](../../packages/localsend_isolates/lib/model/nearby/nearby_types.dart#L832)取路径，在[发送页](../../app/lib/pages/send_page.dart#L124-L153)和接收会话展示“局域网”“Wi-Fi 直连”“临时热点”等。HTTPS 单独表示传输保护。设备类型未知时显示通用图标。路径关闭后保留无敏感信息的展示快照。

### 发现和网络探测同时进行

- 发送页按可用能力同时启动 LAN 监听和附近发现。已有 LAN 设备不应阻止 BLE 扫描。收到 BLE 广播也不应终止局域网探测。默认前台扫描 15 秒、接收可见 120 秒、过期观察保留 30 秒，沿用[当前常量](../../packages/localsend_isolates/lib/model/nearby/nearby_types.dart#L44-L63)。过期观察不得启动新建链，扫描结束不拆正在传输的网络。
- 保留 [20 字节描述符](../../packages/core/src/nearby/descriptor.rs)和现有服务标识。公开广播只提供会合和能力提示。控制通道完成双向 TLS 和身份核验后，才允许分享网络参数。广播中的角色或能力不能替代真实授权。
- 确定对端证书后，以该指纹查 [LAN 候选端点](../../app/lib/util/nearby/nearby_lan_endpoint_source.dart)，使用[固定对端证书的 HTTPS 探测](../../app/lib/util/nearby/nearby_lan_probe.dart#L40)。沿用[运行时](../../packages/localsend_isolates/lib/src/isolate/nearby_runtime.dart#L3172-L3220)现有的端点集合签名与网络代次。最多两个并发探测，单端点 1.5 秒，一批 3 秒。确认过程中端点变化时使旧结果失效。取消或网络变化后不采用迟到结果。
- 接收方服务未启动、无法监听或已有活动接收会话时，尽早告知原因。最终以 [Rust v2 的单接收槽](../../packages/core/src/http/server/v2.rs#L327-L345)为准。发现时的“可接收”信息不能预占或保证该槽。

### 首版维持确定性选路

[现有顺序](../../packages/localsend_isolates/lib/src/nearby/nearby_coordinator.dart#L1072-L1092)是可达 LAN、Aware、Direct、Apple P2P、临时热点。按实际能力过滤后再尝试。第一批保留顺序，用可验证的前置条件减少无效尝试。没有同机型对照数据前，不增加品牌优先级或动态打分。

| 场景 | 首选和备选 | 允许进入该路径的条件 |
| --- | --- | --- |
| 可以通过局域网到达同一设备 | LAN，失败时再走共同近场能力 | 已核验的 HTTPS 端点可达，保留 IPv6 作用域。网络名称相同不足以判定可达。普通 LAN 发送保持原行为。 |
| 现有华为和 Redmi | 预配置 Direct 组，失败后临时热点 | [两机均未声明 Aware](evidence/field-recheck-2026-12-31.md#L9-L13)。双方具备 Direct 组能力且当前控制会话为 GATT。 |
| 两台支持 Aware 的 Android | 已验证的 Aware，后备 Direct 和热点 | 双方具备控制与数据能力、服务已匹配且当前可用。[Android 说明](https://developer.android.com/develop/connectivity/wifi/wifi-aware)指出部分硬件上 Aware 与 Direct 或热点互斥。 |
| 旧版 Android 或没有 GATT | 已发现的 Direct 服务、可用的 Aware | Direct 发送端须持有本轮有效的 DNS-SD 服务句柄。缺失时跳过。不能仅凭“支持 Direct”等待连接。 |
| Android 与 iPhone | 可达 LAN，后备 Android 开本地热点 | 双方有已验证的参数交换通道。iPhone 负责加入，文件可以由任意一端发送。 |
| 两台 Apple 设备 | 可达 LAN，后备 Bonjour 与 Apple 点对点网络 | 通过实际发布、浏览和连接确认。独立验证前不开放 Android 与 iOS 的 Aware 路径。 |
| 仅具备 BLE | 继续等待其他路径或提示恢复 | BLE 仅用于发现、核验和少量控制消息。此版不经 BLE 兜底发送大文件。 |

**交接规则。** 发送端协调器独占选路权。可并行发现和验证已有 LAN，同一尝试只启动一个会改变网络的建链操作。确认 LAN 后，把该次验证的地址交给原有客户端，接收端退出 Nearby 等待。临时网络在建链失败、尚未绑定时可以回退。开始绑定后锁定路径。绑定响应丢失仅允许[针对原绑定查询一次](../../packages/localsend_isolates/lib/src/nearby/nearby_coordinator.dart#L3127-L3166)。文件请求发出后不静默换路或重发，避免对方收到两次。局域网此时恢复也只供下一次发送使用。

## 直连与回退

### Android 预配置组作为首批验收主路径

```mermaid
sequenceDiagram
    participant S as 发送端
    participant R as 接收端
    participant W as 系统无线服务
    S->>S: 固定清单，源文件预检，按设置准备摘要
    S->>R: 发现并建立控制连接
    R-->>S: 核验身份，确认双方能力
    S->>R: 提议 Direct 并指定路径代次
    R->>W: 创建一次性组，接收端为组主
    W-->>R: 组名、角色、接口和本机地址就绪
    R->>S: 通过受保护的控制连接发送入组参数
    S->>W: 加入该组
    W-->>S: 关联、地址与路由就绪
    S->>R: 交换就绪信息，确认对端和路由
    R->>S: 授予本轮一次性绑定票据
    S->>R: 经指定网络发起受限 HTTPS 绑定
    R-->>S: 绑定结果
    S->>R: 提交待发文件清单
    R-->>S: 用户决定后返回会话和文件令牌
    S->>R: 流式发送已接受的文件
    R-->>S: 每个文件的 HTTP 结果
    R->>R: 完成目标保存和必要的后处理
    S->>S: 确认上传结果，回收发送端资源
    R->>R: 分别处理网络结束和保存结果
```

图示为目标顺序。两端分别处理结束事件，沿用 v2 请求与响应。图中末尾的本地保存与发送端回收可以交错执行。

- 在[运行时预配置分支](../../packages/localsend_isolates/lib/src/isolate/nearby_runtime.dart#L4145-L4179)检查双方的 `kCapDirectGroup` 和已核验 GATT 控制会话。接收端生成本轮组名和口令，先建组。[接收端取得本地就绪事件](../../packages/localsend_isolates/lib/src/isolate/nearby_runtime.dart#L4521-L4539)后下发参数。此时只代表组主能接受加入，不代表对方已经联网。
- 发送端使用 [WifiP2pConfig](https://developer.android.com/reference/android/net/wifi/p2p/WifiP2pConfig.Builder)加入。两端校验预期组名、组主角色、接口和地址。IPv4 未就绪时等待系统后续事件。目标地址采用对端的就绪信息，禁止写死组主 IP，禁止拿本机地址代替对端。
- **两种 Direct 流程分别验收。** [当前 Kotlin 实现](../../app/android/app/src/main/kotlin/org/localsend/localsend_app/nearby/NearbyDirect.kt#L1187-L1215)在预配置分支报告 `linkReady` 后直接返回，继续使用既有 GATT 控制通道。另一分支才会启动独立控制套接字。旧复审提过的 53318 不能作为预配置组的统一成功条件。日志记录组网方式、控制方式和最终数据路径三项即可。
- 临时路径建立前限制 HTTP 入口。绑定同时核对身份、路径代次、本地及对端地址、接口归属与单次票据。加入端绑定指定网络，组主侧使用已验证的接口和源地址。不能证明出口时终止该路径，不允许经系统默认网络补发。沿用 [Rust 请求准入](../../packages/core/src/http/server/nearby_ingress.rs#L143-L207)及[按角色限定的请求范围](../../packages/core/src/nearby/admission.rs#L595-L622)。
- 对短暂的空连接信息沿用当前连续探测机制。明确丢失已选网络、组被替换、身份不符、权限撤销时立即停止新拨号。健康检查不能把另一个刚创建的组误拆。

### 临时热点作为独立的恢复路径

1. 尚未绑定且 Direct 无法使用时，先确认旧组和待处理连接已归还。保留仍有效的控制连接。双方按能力协商热点主机，网络角色独立于文件方向。[已有换端逻辑](../../packages/localsend_isolates/lib/src/nearby/nearby_coordinator.dart#L1801-L1834)允许条件满足时换端一次。
2. 首批诊断固定华为开热点、Redmi 加入，分别发送和接收。再恢复自动选择，专门验证 Redmi 主持失败后的换端。仅在诊断时固定角色。产品根据当前可开、可加入、无线占用和本次失败选择。不能要求用户永久关闭双 Wi-Fi 或 VPN。
3. [Android 热点适配器](../../app/android/app/src/main/kotlin/org/localsend/localsend_app/nearby/NearbyHotspot.kt#L594-L648)按同一个操作和 `Network` 汇合可用回调、能力、接口、地址和路由。先保存新证据再决定就绪。网络变化时清掉旧证据。`onUnavailable` 可能来自拒绝或连接失败，只有明确拒绝事件才能提示“已拒绝”。参见 [Android 入网流程](https://developer.android.com/develop/connectivity/wifi/wifi-bootstrap)和[网络回调顺序](https://developer.android.com/develop/connectivity/network-ops/reading-network-state)。
4. 用户明确拒绝、取消、证书变化或服务关闭时终止本轮。不给另一个主机自动弹第二次授权框。主机启动失败、系统繁忙、无可用路由等可恢复故障，须在剩余时间足够且旧资源已确认释放后才能换端。

### 平台限制要直接反映在产品上

- **Android。** 保留 [Android 原生权限声明](../../app/android/app/src/main/AndroidManifest.xml#L19-L45)，按操作区分扫描、广播、连接、创建网络和局域网访问。针对 [Android 17 本地网络权限](https://developer.android.com/privacy-and-security/local-network-permission)补测首次拒绝、运行中撤销和设置恢复。长传复核前台任务和取消通知。先验证现有服务，只有系统确实中断长传时再评估[用户发起的数据传输任务](https://developer.android.com/develop/background-work/background-tasks/uidt)。
- **iOS。** [加入热点](../../app/ios/Runner/NearbyHotspot.swift#L170-L236)继续使用 [NEHotspotConfigurationManager](https://developer.apple.com/documentation/networkextension/nehotspotconfigurationmanager)，核对目标网络与地址，随后做路径内绑定。授权成功本身不足以交付连接。Apple 设备间采用 [Bonjour](../../app/ios/Runner/NearbyBonjour.swift#L97) 和 [includePeerToPeer](https://developer.apple.com/documentation/network/nwparameters/includepeertopeer)。保留 [Aware 能力开关关闭](../../app/ios/Runner/NearbyAware.swift#L46)，直到双向实机验证通过。
- **后台。** 前台接收窗口是首版保证范围。已在传输时切后台、锁屏、返回前台都要重新确认当前会话及路径。系统弹窗导致短暂失焦时保留待处理操作。受 [iOS 后台蓝牙限制](https://developer.apple.com/library/archive/documentation/NetworkingInternetWeb/Conceptual/CoreBluetooth_concepts/CoreBluetoothBackgroundProcessingForIOSApps/PerformingTasksWhileYourAppIsInTheBackground.html)影响时引导对方打开接收页，不承诺常驻可发现。桌面先保护已有 LAN 互通。

## 传输服务

### 先把文件准备时间移出接收方等待窗口

当前默认[关闭发送端预计算摘要](../../app/lib/provider/persistence_provider.dart#L424-L428)。用户打开校验时，发送端会读完整批文件。只延长接收端计时器会让失联的发送端更久地占用资源。建议先调整本机顺序，保持 v2 请求格式不变。

| 时点 | 建议行为 | 失败或取消 |
| --- | --- | --- |
| 用户点选目标 | 在发送页创建本轮不可变文件清单，固定文件 ID、来源、显示名、大小与可获得的修改标识。提前检查 URI、读取权限和可重开性。 | 选择为空时留在选文件界面。无法读取时指出具体文件，本轮不建组。 |
| 开启摘要校验 | 在建立需要对端等待的会话前，调用已有 Rust 摘要实现。显示准备进度，同时维持被动发现。摘要只在本次输入身份和版本不变时复用。 | 取消触发原有哈希取消令牌。耗时超过候选有效期时重新发现、核对目标。没有稳定身份时要求重新点选。 |
| 数据路径提交前 | 再核对源文件是否变更。若应用来自系统分享，确认临时读取授权和可重新打开的描述符仍有效。 | 内容变化或权限丢失时使本次清单失效。不可重开来源需要先取得稳定来源或提示重新选择，避免空文件或误发。 |
| 提交之后 | [发送服务](../../app/lib/provider/network/send_provider.dart#L481-L535)直接使用准备好的清单发 `prepare-upload`。接收端只等匹配本次绑定的首个请求。 | 首次请求到达即停止首请求计时。对端忙、PIN 错误、用户拒绝、等待决定、无响应分别处理。不能把决定时间计为建链超时。 |
| 用户接受 | 保存端只为被接受的文件准备目标。上传端仅使用响应中的会话和文件令牌。 | 拒绝或空接受集不启动上传。错误 PIN 按现有规则处理，不以换网重试绕过。 |

第一版将准备完成作为开始附近连接的条件。若实测大批文件导致等待过长，再评估选文件阶段异步预计算。不能为了缩短等待静默关闭用户选择的校验，也不能在重试时重新读取无关的新选择。

### 租约必须覆盖仍有进展的会话

路由租约表示本轮允许使用的网络、端点、身份和有效期。发送端每次新建请求都要检查本机租约，接收端[在请求入口判断相应租约](../../packages/core/src/http/server/nearby_ingress.rs#L107-L117)。只给发送端续租仍会在下一文件失败。

1. **先补可重复的边界测试。** 用测试时钟缩短租约。分开验证上传连接已建立后跨期、过期后发第二个文件、接收侧等待用户、完成前取消。记录有效期、续租结果及下一次准入结果，避免把系统断网误判为过期。
2. **双端各自续租。** 复用 [Rust 续租原语](../../packages/core/src/nearby/lease.rs#L161-L172)和[插件同步元数据的实现](../../packages/localsend_isolates/rust/src/nearby_runtime/mod.rs#L795-L817)。由运行时按当前会话登记一个本地检查任务，Rust 负责最终校验。以有效期的三分之一作为初始检查间隔，默认 15 分钟对应 5 分钟，留出后续检查余量。按 Rust 返回的实际截止时间重新计算，暂停恢复后立即复查。
3. **进展决定是否保留。** 上传读写字节增加、合法文件请求、正在处理的有效接收决定可作为不同阶段的依据。等待决定只在其明确的业务期限内保留。仅有定时器、BLE 可见或旧页面仍打开都不能续期。长时间零进展要先报告停滞，按业务期限取消。业务等待上限与链路建立上限分开配置。
4. **关闭优先于续租。** 仅续当前尝试、同一路径代次、有效且未关闭的租约。撤销、到期、网络切换、身份变化或服务重启后禁止复活。进入关闭状态时停止定时器，拒绝新上传，只按既有授权尝试取消与回收。不得通过禁用 TTL 解决长传。

### 文件吞吐与资源占用

保留 [Rust Direct 客户端](../../packages/core/src/nearby/direct.rs#L1-L61)的路径绑定、按请求新建 HTTP/1.1 连接和流式写入。当前读取块为 128 KiB，队列容量为 4。[上传 isolate](../../packages/localsend_isolates/lib/src/isolate/child/upload_isolate.dart#L20-L30)最多并发 2 个文件。两个满队列的数据约为 1 MiB，不包含正在处理的数据、TLS、套接字、Dart 内存来源或系统缓存。首版先测真实峰值。

| 负载 | 先测什么 | 优化及保留条件 |
| --- | --- | --- |
| 单个大视频 | 源读取、每次连接与 TLS、首字节、稳定吞吐、目标写入、进程峰值内存 | 优先路径或文件描述符流式读取，限制完整字节数组复制。先定位读盘、无线或写盘瓶颈。保留背压，文件大小放大不应引发等比例内存增长。 |
| 大量小文件 | 每文件拨号、握手、目标创建、回调数量、总完成时间 | 先比较并发 1 与现有 2。仅在小文件握手确实主导时另做同租约内连接复用试验。现有测试要求新连接，改变前需单独评审隔离与取消语义。 |
| 目录、相册和 Android SAF | 同名处理、目标可重开性、描述符释放、相册导入耗时 | 复用[接收 isolate 的目标准备和后处理](../../packages/localsend_isolates/lib/src/isolate/child/server_isolate.dart#L647-L767)。分别记录缓存写完、导入完成、实际文件可读。只清理由本次任务创建的未完成对象。 |
| 多文件进度 | 平台消息频率、界面掉帧、取消响应 | 按累计已完成字节和当前有效尝试的字节计算。重传不重复累计。可合并中间进度，文件终态、错误、完成和取消必须即时交付。零字节文件按结果计数。 |

**失败处理。** 保留可选校验和 [Rust 的 422 重试上限](../../packages/core/src/http/server/v2.rs#L799-L829)，同一文件最多 3 次上传，含首次。仅原会话、原文件令牌、源可重开且目标能安全重置时重试。响应丢失而接收端可能已写完时标为“结果待确认”，不自动重复创建文件。已释放的路由不得用于重试。断点续传、跨网无缝迁移和新文件协议列为后续独立设计，需要对端确认已保存范围和幂等语义。

## 结束与回收

### 区分文件结果、网络结果和用户操作

[接收控制器](../../app/lib/provider/network/server/controller/receive_controller.dart#L546-L562)收到 `SessionEnd` 时，[最终 HTTP 响应](../../app/lib/provider/network/server/controller/nearby_completion_scheduler.dart#L1-L20)仍有可能在途。双机记录中网络会话结束日志也早于保存完成日志。两条异步路径的先后顺序不应决定最终结果。

| 事件 | 允许做什么 | 仍需等待或保留什么 |
| --- | --- | --- |
| 发送端收到单文件成功响应 | 将该文件标为上传完成 | v2 无额外的远端相册回执时，不显示“已导入对方相册”。 |
| 接收端文件数据写完 | 核对结果并执行时间戳、相册或目标文件处理 | 直到目标可用才报告本地保存成功。相册失败时说明是否有可访问的备用文件。 |
| 最后一份响应与会话结束 | 记录网络结果。保留当前约 1.2 秒的接收端宽限机制作为兼容保护 | 优先验证末响应能否显式报告已交给传输层。交给传输层不能证明对方已收到。长时间本地后处理不必占着无线组。 |
| 主动取消或对方取消 | 停新任务，取消读取和待决请求，按会话发一次取消通知 | 通过原授权路径发送，不得回退到默认网卡。无法通知对端时仍完成本地清理。 |
| 连接中断、结果不明确 | 保留每个已确认文件的结果和未确认清单 | 不将普通断网显示为“对方拒绝”。重新发送要由用户明确发起。 |
| 资源释放失败 | 单列“正在结束连接”或“连接清理失败” | 已确认保存的文件仍算成功。临时网络未清理前限制新的冲突操作。 |

在现有 [SessionCompleted 处理](../../packages/localsend_isolates/lib/src/nearby/nearby_coordinator.dart#L3169-L3210)中，终态仍可保留 `phase=ready`。建议将文件业务结果、是否完成网络交接、是否已回收分开表达。界面优先读取终态，其次读阶段。按尝试和会话去重，不能把 `sessionCompleted`、`handoffCompleted` 或进度到 100% 直接当作所有文件已保存。

### 专项处理双机出现的入口清理拒绝

[Rust 的入口结束函数](../../packages/localsend_isolates/rust/src/nearby_runtime/mod.rs#L657-L695)对多种情况都返回 `false`，包括代次不符、已无入口限制、绑定尚在、活动或正在关闭的临时租约。现有 [Dart 重试](../../packages/localsend_isolates/lib/src/isolate/nearby_runtime.dart#L5085-L5107)间隔为 300 毫秒，最多尝试 20 次。优先补可解释的状态，再调整重试次数。

1. 终态只登记一次。停止新拨号及续租，排空可交付的末响应或取消消息，再发起关闭。记录尚未结束的请求数。
2. 对照[释放路径逻辑](../../packages/localsend_isolates/lib/src/isolate/nearby_runtime.dart#L5009-L5183)，核实本轮原生网络资源、Rust 租约和对应绑定都已归还。允许回调乱序，按标识分别记账。旧代次只处理自己的资源。
3. 没有在用资源才结束这一代入口限制。对已结束的同代请求幂等处理。遇到新代次时停止旧请求，不改变新入口。仍占用时等待释放事件并有限重试。若目前的布尔返回值不足，先在 Rust 侧输出脱敏原因，再评估是否扩展 FRB 返回类型。
4. 超时后保留限制并显式标记未回收。恢复前台或重启网络服务时重新核对真实资源，确认归还后再开放。禁止直接清空全局授权状态、拆掉用户原有热点或把临时请求放行到普通 LAN。
5. 成功标准是下一轮能立即反向收发，旧入口不再接受上一轮请求，普通 LAN 行为恢复。仅日志里没有错误不算通过。

### 时间预算

沿用[协调器常量](../../packages/localsend_isolates/lib/model/nearby/nearby_types.dart#L44-L63)作为首轮基线。所有同一进程内的阶段耗时建议用单调时钟记录。不同设备只交换阶段和剩余预算，不能比较各自的绝对时钟。

| 阶段 | 当前值 | 约束 |
| --- | --- | --- |
| 控制连接与首次核验 | 20 秒、90 秒 | 分别计时。核验超时不归类为 Wi-Fi 失败。 |
| 双方确认后的建链总预算 | 150 秒 | 只约束提交前。剩余预算不足时给出明确失败，不能开始必然被截断的第二轮热点授权。 |
| 普通建链与热点就绪 | 20 秒、80 秒 | [Android 加入端保护时间](../../app/android/app/src/main/kotlin/org/localsend/localsend_app/nearby/NearbyHotspot.kt#L51-L58)为 85 秒。按协调器剩余时间取消原生请求，不允许迟到回调重新激活。 |
| 票据有效期与绑定 | 各 60 秒 | 绑定前检查票据和剩余总预算。路径绑定后不受发现窗口影响。 |
| 接收端等待首请求 | 30 秒 | 从非 LAN 目标提交至匹配的首个请求，和接收决定分开。 |
| 取消与释放确认 | 2 秒、5 秒 | [Rust 取消请求](../../packages/localsend_isolates/rust/src/nearby_runtime/direct.rs#L230-L249)与协调器释放确认分别计时。300 毫秒入口重试不能掩盖旧组仍未释放。 |

**按剩余时间决定换端。** 两个完整的热点窗口至少需要 160 秒，已经超过 150 秒总预算。假设 Direct 用掉 20 秒、归还资源用掉 5 秒、首次热点等待耗尽 80 秒，此时最多剩 45 秒，还要留出再次释放与绑定时间。建议仅在第一个主机较早失败、仍能给另一个主机完整的授权窗口并留有绑定余量时自动换端。余量根据首批实测的释放与绑定 P95 校准。其余情况给出失败阶段和明确的“重新连接”操作，让用户重新发起一次尝试。

**单独测量取消到可再次发送的时间。** 当前重试最多 20 次，按 300 毫秒间隔估算约为 6 秒，已接近或超过 5 秒释放确认窗口。两者起点不同。日志需区分“原生路径已释放”“本机租约已释放”“临时入口已恢复”，才能判断究竟是哪一步拖慢了下一轮。

## 分批交付

建议依次合入可单独验证和回退的改动。先证明问题能够复现，再改对应层。以下都是后续工作，并非本次已完成的改动。

| 批次 | 改动范围 | 验证完成的条件 |
| --- | --- | --- |
| 0 · P0 基线 | [双机证据](evidence/field-recheck-2026-12-31.md)、运行时日志、设备列表及路径标签。固定测试包、设备和样本。 | 双端可按同一尝试还原发现、核验、绑定、首请求、保存和入口回收。实际走 Direct 时不出现 WebRTC 标签。 |
| 1 · P0 发送意图 | [发送页模型](../../app/lib/pages/tabs/send_tab_vm.dart#L89)、NearbyBridge、SendProvider。先固定文件，再准备摘要和连接。 | 空选择不建网。改选不误发。慢速校验不占用对端首请求窗口。重复点击和回调只发起一个会话。 |
| 2 · P0 Direct 和回收 | [NearbyDirect](../../app/android/app/src/main/kotlin/org/localsend/localsend_app/nearby/NearbyDirect.kt)、协调器、运行时、Rust 入口。先验证已存在的重试和探测修订。 | 无共同 LAN 时双向收发。旧组移除后立刻反向发送。迟到的旧回调不能关闭新组，重复结束不污染下一轮。 |
| 3 · P0 长传与保存 | 租约续期、[上传通道](../../packages/localsend_isolates/rust/src/nearby_runtime/direct.rs)、[接收后处理](../../packages/localsend_isolates/lib/src/isolate/child/server_isolate.dart#L647-L767)、完成调度。 | 跨 15 分钟后第二文件能成功。中断可取消，拒绝不重复请求，目标可读且摘要相同。 |
| 4 · P0 回退 | LAN 端点探测、[热点实现](../../app/android/app/src/main/kotlin/org/localsend/localsend_app/nearby/NearbyHotspot.kt)、主机换端、系统授权。 | 可达 LAN 不建组。局域网隔离会进入直连。Direct 无法使用时热点可双向传输，拒绝后不再次弹框。 |
| 5 · P1 平台扩展 | 支持 Aware 的 Android 组合、Apple P2P、Android 主持热点与 iOS 加入。补后台、权限和电量回归。 | 各路径按平台和方向独立验收。未满足条件的路径保持关闭，其他已验证路径可用。 |
| 6 · P2 性能实验 | 首字节、批量小文件、进度频率、连接开销、功耗。每次只改变一个参数。 | 在相同网络、文件及温度条件下比较前后分布。收益必须能重复，不能以可靠性、隐私或内存回退为代价。 |

批次 1 至 4 保持 LAN 协议、Nearby v1 描述符、兼容控制消息和现有文件接口。若必须增加跨端能力，另行定义版本协商、旧端行为和双版本测试。单端诊断字段不占用广播能力位。修改 FRB 公共接口时，Rust 插件、生成绑定与 Dart 适配器同批验收。

## 实机验收

### 先跑这六个回归实验

| 用例 | 条件和操作 | 预期结果及定位依据 |
| --- | --- | --- |
| A1 · 双向直连 | 两机关闭移动数据，断开共同路由器并保留 Wi-Fi、蓝牙。先华为发，再 Redmi 发。分别发送已知内容的小文件和 100 MiB 文件。 | 两轮都走预配置 Direct，接收端为组主。核验实际接口、双方角色、绑定及最终文件。每轮完成后交换角色，不重启应用。 |
| A2 · 连续传输和迟到回调 | 在建组前、地址就绪后、绑定中和上传中分别取消。立刻重新发送。测试环境重放旧网络可用、旧路径关闭及重复完成事件。 | 每轮最多一个接收请求和一个终态。无待处理旧租约、组、热点或入口限制。上一轮回调不得影响下一轮。 |
| A3 · 慢准备和长传 | 在测试替身延迟摘要 35 秒。实机采用限速或大文件使首文件传输超过 15 分钟，紧接第二文件。另跑一次跨期后取消。 | 35 秒刻意超过现有 30 秒首请求窗口。接收方只在发送端准备完成后计时。两端租约保持有效，停止后不再续租。 |
| A4 · 路径回退 | 先允许 LAN，再启用客户端隔离。测试构建分别模拟 Direct 不可用、主机启动失败、迟到授权、明确拒绝。 | 有可达 LAN 时直用 LAN。隔离时独立建链。换端前旧路径已释放。明确拒绝即停止，无错误出口。 |
| A5 · 存储与响应 | 测试 0 B、同名文件、嵌套目录、1,000 个小文件、1 GiB 视频、SAF、相册、空间不足、校验失败与末响应丢失。 | 逐文件核对名称、大小、独立计算的 SHA-256 和真实保存位置。相册另核对系统可读性。若平台改变导出格式，保留原始写入样本单独核验。无静默覆盖或重复文件。 |
| A6 · 身份与生命周期 | 同名不同证书、已信任证书更换、错误 PIN、同时点发送、切后台、锁屏、权限撤销、VPN 和多网卡、服务重启。 | 不误合并、不降级、不跨会话取消。用户清楚知道何时需要返回前台。重启后旧票据和旧路由不可重用。 |

每次记录测试包版本、系统版本、是否同网、路由器隔离、蓝牙和 Wi-Fi 状态、前后台、校验设置、保存目标、冷启动或热启动。蜂窝网络或互联网状态不能单独证明真实文件路径。双端日志以本轮随机标识关联，依据路径类型、代次、绑定确认、实际接口归属及接收结果交叉核对。

### 怎样计算通过率

沿用[仓库验收指标](implementation.md#L249-L260)和[双机复审门槛](field-review-2026-12-31.md#L303-L314)。新增的样本与故障注入用于定位风险，不是承诺的设备性能。

| 指标 | 统计规则 |
| --- | --- |
| 正常完成 | 华为和 Redmi 分普通 LAN、附近发现后使用 LAN、自动离线三组，每组两个方向，每方向 20 轮，共 120 轮。每个 20 轮小组至少 19 轮发现、建链、接收并校验成功。不得用总平均掩盖反向失败。 |
| 指定路径覆盖 | 为了防止热点回退掩盖 Direct 问题，记录首选路径、最终路径及每次失败。指定路径实验发生回退，按该路径失败计。单独开放热点或 Aware 等能力时也按方向验收。 |
| 发现耗时 | 允许开始搜索至首次显示正确候选，P95 不超过 15 秒。20 轮采用升序第 19 个样本，未发现记为超时并保留在失败计数中。 |
| 可恢复性 | 每个待发布组合连续 20 轮取消或断链，旧租约、旧绑定和自建无线资源残留为零。必须验证下一轮能开始。 |
| 不能接受的结果 | 错投、越权、错误网络出口、重复接收请求、文件损坏任一出现，暂停对应能力发布。故意拒绝与注入故障单列，普通样本中的自然失败不得剔除。 |

### 诊断和性能基线

建议每个阶段记录本机单调时间、临时关联号、方向、控制方式、计划和实际路径、代次、状态、剩余时间、归类错误、收发字节数与回收结果。关联号仅用于本次诊断。禁止写出 PIN、票据、无线口令、完整设备指纹、MAC、明文文件名、完整地址和原始控制载荷。归档前从系统日志中移除相同敏感字段。

| 量测项 | 起止或口径 | 用于判断 |
| --- | --- | --- |
| 控制、核验、入网和绑定 | 分别记录控制通道建立、等待用户、系统授权、拿到本机地址、对端可达、绑定成功的时间 | 定位慢在蓝牙、用户交互、组网、地址分配还是应用协议。 |
| 首字节 | 从用户接受至接收端首次实际写入，使用同一接收端时钟 | 判断文件源准备、请求创建或目标打开的开销。 |
| 有效吞吐 | 接收成功的原始文件总字节除以接收端首字节到最后写完的秒数，再除以 1,048,576 得 MiB/s。重传字节不重复计入。 | 同批小文件另报总时长和每秒文件数。单独报告保存后处理与端到端时间。 |
| 稳定性与代价 | 按方向报告成功数、失败分类、P50、P95、峰值内存、取消到回收耗时和下一轮可用时间 | 用普通 LAN、开启 BLE、再开启 Wi-Fi 发现三组对照空闲耗电。无实测前不设厂商宣传速度目标。 |

### 自动化测试落点

- [协调器路径测试](../../packages/localsend_isolates/test/nearby/nearby_coordinator_paths_test.dart)与[双端交错测试](../../packages/localsend_isolates/test/nearby_regression/dual_coordinator_interleavings_test.dart)覆盖首次确认、冲突让位、迟到代次、绑定回执丢失、总期限和一次提交。
- [平台回调回放](../../packages/localsend_isolates/test/nearby_regression/platform_callback_replay_test.dart)和[运行时控制通道测试](../../packages/localsend_isolates/test/nearby_runtime/nearby_runtime_control_io_lane_test.dart)覆盖建网阻塞时仍可取消、异步授权、旧连接回调、队列满和清理重试。
- [桥接测试](../../app/test/unit/provider/nearby_bridge_target_test.dart)、[发送测试](../../app/test/unit/provider/nearby_send_provider_test.dart)、[接收结束调度](../../app/test/unit/provider/nearby_completion_scheduler_test.dart)覆盖清单快照、慢摘要、正确标签、末响应与保存先后变化。
- [Rust 控制](../../packages/core/tests/nearby_control.rs)、[直传](../../packages/core/tests/nearby_direct.rs)、[入口](../../packages/core/tests/nearby_ingress.rs)及[插件运行时](../../packages/localsend_isolates/rust/src/nearby_runtime/tests.rs)覆盖双端有效期、过期与撤销、身份不符、受限接口、422 上限、响应丢失和幂等释放。

后续每批按改动范围执行检查。在 `packages/core` 使用 `cargo test --features full` 与 `cargo clippy --features full`，在插件 crate 运行 `cargo test` 和 `cargo check`。在 `packages/localsend_isolates` 运行 `fvm flutter test test/nearby test/nearby_runtime test/nearby_regression`，在 `app` 和受影响的 Dart 包运行 `fvm flutter analyze`、`fvm flutter test` 并检查格式。系统授权、厂商 Wi-Fi 并发和锁屏表现由实机验收补齐。

## 发布与回退

1. **保留现有 LAN 基线。** 先记录未改动版本的双向结果，再逐批对比。按能力独立控制预配置 Direct、Aware、Apple P2P 和热点。停用某能力时，同步停止广播对应能力位并移出新尝试的可选路径。
2. **先验证新旧版本混用。** 新端对旧端缺少的能力直接跳过。新旧端互换发送方向，确保普通 LocalSend v2 设备仍能发现和收发。附近核验失败时不静默换成明文 HTTP。
3. **遇到回归只撤对应能力。** 可用性故障停止新尝试，已建立且安全的传输允许自然结束。身份、出口或文件完整性异常立即取消相关任务并隔离该路径。保留可验证的其他路径，说明影响范围。
4. **第一批完成的标志。** 在没有共同网络的华为与 Redmi 上连续双向收发，完成慢准备、跨租约、大文件、取消及立即重连实验。提交带分母的结果和脱敏日志。iOS 与其他硬件组合按各自记录独立开放。
