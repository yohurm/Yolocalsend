# 复审修复接口补充契约（F01–F20 并行实现冻结版）

依据 [review-2026-12-30.md](review-2026-12-30.md)、[README.md](README.md)、[implementation.md](implementation.md) 与 [engineering-contract.md](engineering-contract.md)。本文件补齐本轮跨层接口；凡本文件与旧契约不同处，以本文件为准。各工作包不得越界修改他人文件；接口不足由主代理仲裁。

## 0. 分工与写作用域

| 工作包 | 写作用域 | 复审项 |
|---|---|---|
| RC-core | `packages/core/src/**`、`packages/core/tests/**`、`packages/core/Cargo.toml` | F02/F11/F13/F15/F16/F01 的 core 侧、F06 所需 datagram 修正 |
| RC-plugin | `packages/localsend_isolates/rust/**`、`packages/localsend_isolates/lib/rust/**`、`packages/localsend_isolates/pubspec.yaml`（仅 FRB 版本必要变更） | F01/F02/F06/F15/F16/F19/F20 的插件/FFI 侧 + FRB 生成 |
| D1-coord | `packages/localsend_isolates/lib/src/nearby/**`（不含 I1 新增 runtime 文件）、`lib/model/nearby/nearby_types.dart`、`test/nearby/**` | F01/F03/F08/F09/F10/F11/F12/F13/F14/F17 的协调器侧 |
| I1-runtime | `packages/localsend_isolates/lib/src/isolate/**`、`lib/util/nearby*.dart`、`lib/model/nearby/nearby_transfer.dart`、`lib/src/nearby/nearby_coordinator_host.dart`、`lib/src/nearby/nearby_host_messages.dart`、`lib/isolate.dart`、`test/nearby_runtime/**` | F01/F02/F03/F05/F06/F10/F12/F13/F15/F16/F17/F19/F20 的运行时侧 |
| T1-app | `app/lib/provider/network/nearby_bridge_provider.dart`、`nearby_trust_provider.dart`、`send_provider.dart`、`server/**`、`security_provider.dart`、`persistence_provider.dart`、`app/lib/config/init.dart`、`app/lib/util/nearby/**`、`app/lib/model/persistence/trusted_nearby_peer.dart`、`app/test/unit/**` | F05/F07/F11/F12/F16/F17 的 App 侧 |
| U1-ui | `app/lib/pages/tabs/{send_tab,send_tab_vm,receive_tab}.dart`、`app/lib/pages/nearby/**`、`app/lib/pages/settings/**`、`app/lib/widget/nearby/**`、`app/lib/provider/network/{nearby_provider,nearby_actions}.dart`、`app/lib/model/state/nearby/**`、`app/assets/i18n/*`、`app/lib/gen/strings*.g.dart`、`app/test/widget/**`、`app/test/unit/{model/nearby*,provider/nearby_provider*}*` | F05/F07/F12/F17 的 UI 侧 |
| N1-android | `app/android/app/src/main/kotlin/org/localsend/localsend_app/nearby/**`、`MainActivity.kt`（仅注册）、`AndroidManifest.xml` | F03/F05/F06/F15/F17 |
| N2-apple | `app/ios/Runner/{Nearby*,AppDelegate.swift,Info.plist,Runner.entitlements}`、`app/macos/Runner/{Nearby*,MainFlutterWindow.swift,AppDelegate.swift,Info.plist,*.entitlements}` | F04/F05/F15/F17 |
| N3-desktop | `app/windows/runner/nearby*`、`app/linux/nearby*` 及其注册/CMake 文件 | F05/F17/F18 |
| QA | 新增独立测试文件 `packages/localsend_isolates/test/nearby_regression/**`、`packages/core/tests/nearby_review_*.rs`、`docs/nearby/review-fix-evidence.md` | R1–R11 回归测试、双协调器、真实 Rust 双端、回调重放、最终证据 |

## 1. 原生通道增量（Dart ↔ native，全部向后兼容可选字段）

- `startScan({durationMs, ble, aware, direct, generation}) -> bool`：新增必填 `generation`（int）。原生把它保存在当前扫描代次并在每个 `observation`、`observationLost` 事件中**原样回传 `generation`**（字段缺失时 Dart 按当前代次兼容）。原生必须丢弃旧代次回调，不把它们当当前代次发出。
- `controlOpened{transportId, tlsClient?, maxMessageSize?}`：Aware 控制传输必须给出 `maxMessageSize`（本机单条发现消息最大字节数，正整数；未知/不支持时给保守值或失败）。`writeControl` 的布尔返回值必须被 Dart 适配器检查：`false`/异常即写入失败（见 F06）。
- `openAwarePath({pathHandle, awareHandle, passphrase, localPort, rid, initiator})`：新增 `rid`（22 字符无填充 Base64URL，对端会合标识）与 `initiator`（bool：true=数据路径发起方/文件发送方/订阅方，**不得 setPort**；false=发布端/接收方/响应方，使用 `localPort` 声明监听端口）。缺少角色所需会话时原生限时（≤20s）重新发现同一 `rid`，失败发 `linkFailed{reason:"timeout"|"unavailable"|"busy"|"permissionDenied"|"linkFailed"}`，**不得用 protocolError 表示环境/角色/API 缺失**。`linkReady{kind:"aware", host, port, localAddress, interfaceName?, networkRef?}`：`host` 为对端 IPv6（链路本地必须带 `%<本机接口 scope>`），`port` 为对端实际端口（发布端 Ready 声明的端口），`localAddress` 带本地 scope。
- 能力契约：`getCapabilities/requestPermissions/capabilitiesChanged` 仍返回 11 个 bool + `reasons`（可含 `details`）。**Apple 在受管双向文件流闭合前必须报告 `appleP2p=false`、`managedStream=false`、`direct=false`、`awareControl=false`、`awareData=false`、`hostHotspot=false`，reason=`unsupported`**；`joinHotspot` 仅当 entitlement 已签名且真机能力可用时 true。Android/desktop 不得在无权限/无适配器/无源实际启动时把对应能力报为 true。`startScan`/`startAdvertising` 无任何来源成功启动时返回 `false`（同时发 `error` 事件可选）。
- 生命周期：Dart 侧仅 `paused/hidden/detached -> foreground=false`、`resumed -> true`；`inactive`（权限弹窗/通知栏短暂失焦）不得当作离开。对应 parent action 必须转发到协调器并就绪。

## 2. Rust core 接口增量（RC-core）

- `LeaseSpec` 增加：`pub local_addresses: Vec<IpAddr>`（为空表示未提供）、`pub interface_name: Option<String>`。`RouteLeaseRegistry` 增加 `pub fn all_active(&self) -> Vec<&RouteLease>`（或等价迭代器）与 `pub fn active_for_fingerprint_on(&self, fp: &str, local_ip: IpAddr) -> Option<&RouteLease>`。
- `BindContext` 增加 `pub local_addr: Option<SocketAddr>`；`BoundLink` 增加 `pub local_addr: Option<SocketAddr>`；`BindTable::bind` 保留原逻辑，`local_addr` 存入 `BoundLink`。`BindExpectation` 增加 `pub local_addr: Option<IpAddr>`（可选，设置后绑定来源本地 IP 必须匹配）。
- `SessionOrigin::Nearby` 增加 `pub local_addr: Option<SocketAddr>`；`matches` 要求本地 IP 相同（IPv6 scope 对比忽略临时源端口；同远程 IP 不同本地入口不得匹配）。`ServerIngress` 字段保持不变。
- `nearby/server_state.rs`：`matching_bound_link(&self, remote_fp, remote_addr, local_addr: Option<&SocketAddr>)` 必须同时匹配 `BoundLink.local_addr`（按 IP+scope，非端口）。增加 `lease_accepts_local_ip(lease_id, local_ip) -> bool`：若 `lease.spec.local_addresses` 非空，则 `local_ip` 必须在集合中；为空时仅 `local_role==Sender` 的反向取消可宽松？——接收端绑定/上传要求必须非空命中；发送端反向取消要求命中或 `local_addresses` 为空且 `network_ref` 存在的 legacy 兼容不得用于新绑定（见 F15）。`active_for_fingerprint` 的调用方（`nearby_ingress.rs`）必须再按 `client_info.local_addr.ip()` 过滤 lease 的 `local_addresses`。
- `http/server/nearby_ingress.rs`：
  * `resolve_route`：LAN 分支不变；临时入口 `Bind` 分支不变；绑定匹配传 `client_info.local_addr`；上传/取消的 `SessionOrigin`/`matching_bound_link` 使用 `local_addr`；本地 Sender 反向取消选中的 lease 必须满足 `lease.local_role==Sender`、`legacy` 检查且 `local_addr.ip()` 在该 lease 的 `local_addresses` 中（或该集合为空且非绑定入口？为安全，空集合拒绝反向取消，除非 core 无法获得本地地址时显式标记——本轮全部新 lease 都带 local_addresses）。
  * `bind`：未绑定时选择 receiver lease 后，必须校验 `client_info.local_addr` 非空且其 IP 在该 lease 的 `local_addresses` 中（同时 `attempt_id`/`path_epoch`/role/fp 已匹配）。`BindContext` 写 `local_addr: client_info.local_addr`；`BindExpectation` 若 runtime 已登记 expected local_addr 也必须匹配。
- `ServerConfigV2.nearby`：插件启动 server 时始终传 `Some(state)`；未通过 `nearbyConfigure` 设置身份（或身份代次失效）时，临时入口不得被接纳（`resolve_route` 返回拒绝/404，LAN 完全不变）。服务端不得把启动时读取一次的 `Option` 缓存为“永远 None”。
- `v2.rs` 最终响应顺序（F11）：`upload` 处理最后一个文件时，**先构造并完成 HTTP 响应写回，再发出 `ServerEventV2::SessionEnd`**（用 body wrapper 的 EOF/drop 回调或等价机制；禁止在 finalize_file 中先清空 slot/发 SessionEnd 再返回响应）。`PrepareUpload` 拒绝/取消/超时等既有事件顺序不变，所有既有 v2 测试保持通过。
- `nearby/direct.rs`：连接器占用的本地源端口必须由内核分配（connector 见 RC-plugin 对 `local.port` 的处理，core `DirectHttpClient` 不依赖固定源端口）；直接拨号每次新连接。控制 TLS 保持 TLS1.3；直连数据 TLS 版本策略与现有 LAN 客户端一致（文档口径统一为 TLS1.2/1.3，并加协商测试）。
- `nearby/datagram.rs`：若 `poll_outgoing`/重传/窗口语义有缺口（F06 需要可靠背压），修正并补测；不得破坏现有 14 字节帧/64KiB 限制测试。

## 3. Rust 插件 / FRB 增量（RC-plugin）

- FFI 签名（`api/nearby.rs`，FRB 重新生成 `lib/rust/api/nearby.dart`）：
  * `nearby_entrance_begin(excluded_ips: Option<Vec<String>>) -> Result<u64, String>`：枚举当前所有非回环接口地址，排除 `excluded_ips` 中的 IP 以及 `state.leases.all_active()` 中 `interface_name` 匹配的接口/`local_addresses` 中的 IP；冻结剩余 LAN IP 集合并开启 `EntrancePolicy`。若已受限则返回当前代次不重冻；枚举失败返回 `Err`。已存在的 P2P/临时接口绝不能被计入 LAN。
  * `nearby_control_create(role, kind, expected_fingerprint: Option<String>, tls_client: bool, max_message_size: Option<u16>) -> Result<String, String>`：`kind == "aware"` 时必须启用 `DatagramStream` 可靠分帧层（见 F06），`max_message_size` 为对端/本机可接受的最大单条消息字节数（15..=65535；小于 15 或缺失直接用保守 64 字节总帧上限/拒绝）；非 aware 保持原字节流行为。出站：每个 `poll_outgoing` 得到的完整分片（14 字节头+载荷，≤有效帧上限）作为独立 `ControlOutbound{controlId,data}` 事件；入站：`nearby_control_feed` 每次调用视为一条完整 Aware 消息（不得把多条拼接当一条），校验并交给 `DatagramStream.handle_incoming`；重传/ACK/close/超时由插件内部定时器驱动（500ms 起倍增、3 次、64KiB 重组、窗口 4）。队列/窗口满时对 TLS 读端施加背压，不得无界增长。封闭原因用稳定字符串（`aware_closed`、`aware_overflow`、`backpressure` 等）。
  * `nearby_bind_expect(..., local_addr: Option<String>)`：把 `local_addr`（如 `"192.168.1.5"` 或 `"[fe80::1%3]"`/`"fe80::1%3"` 解析出的 IP+scope）写入 `BindExpectation.local_addr`；解析失败返回 `Err`。
  * `NearbyLeaseSpec` 转换：把 `localAddresses`（解析允许带 `%scope`/端口形式，取 IP 部分）、`interfaceName` 写入 core `LeaseSpec`；`local` endpoint 的 TCP 端口在出站源绑定中一律忽略固定端口（使用端口 0），只保留 IP/scope/接口/`network_ref`；`networkRef` 仍为 Android network handle。`nearby_activate_lease` 对非 LAN lease 校验 `remote` 合法；本地地址列表为空且无 networkRef/interface 时仍允许登记，但 dial 时返回 `network_binding_required`。
  * `nearby_direct_prepare/upload/cancel/bind`：所有 connector 每次调用重新检查租约/代次/预期指纹，并用新流（managed 流每次消费一条，需由调用方创建新流）；本地源端口内核分配；Android network handle 在 bind/connect 之前调用 `android_setsocknetwork`（先选网络再创建/绑定套接字，禁止先 bind 本地再切网络）；IPv6 link-local 用 `local.interface_index`/scope 绑定接口。新增/维持 `nearby_activate_lease` 返回十进制 lease_id 字符串。
  * `nearby_issue_grant` 保持 `Result<String,String>`；任何失败都必须由调用方（I1）转成事件失败，插件不得自动回退。
- `start_server`：始终传 `ServerConfigV2 { nearby: Some(state), .. }`；`nearbyConfigure` 成功且证书指纹与 `state.info.token` 一致时更新 `NearbyServerState` 的 configured 状态与本地指纹（新增字段 `configured_fp: Option<String>` 或类似），`nearbyReset/invalidate` 同步清除/更新；未 configured 时 `resolve_route` 对临时入口拒绝且 LAN 正常。`notify_server_stopped` 清理租约/绑定/grant/entrance 并递增 generation。
- 事件总线（F20）：`NearbyEngine` 事件分发改为有界：控制/终态事件每连接有界队列（容量≥64，满了触发背压并最终以 `control_closed{reason:"backpressure"}` 终止该控制会话，不丢关闭/终态事件）；`directUploadProgress` 按 taskId 合并最新值，`directUploadFinished/Failed` 必须送达一次；`nearby_listen` sink 慢时控制事件要阻塞生产/断开，不无界堆内存。`ByteFeedIo` 出站写入有界队列并对 `poll_write` 施加 Pending 背压；入站 128KiB 上限保留。
- `packages/localsend_isolates/pubspec.yaml` 保持 `flutter_rust_bridge: ^2.13.0`；重新生成后运行 `cargo check -p rust_lib_localsend_app -p localsend-cli -p server` 与 `cargo test -p rust_lib_localsend_app`。FRB 生成 Dart 签名以最终 `lib/rust/api/nearby.dart` 为准并通知 I1。

## 4. Dart 协调器增量（D1-coord）

- 新增效果（sealed `NearbyEffect` 子类）：
  * `BeginEntranceRestrictionEffect { String reason }`：在 `ConnectControlEffect` 的 `transports` 含 `directTcp` 之前、或在 `StartAdvertisingEffect` 的本地能力可接纳临时网络（`kCapDirect | kCapHostHotspot | kCapJoinHotspot`）之前、或在任何非 LAN `OpenPathEffect` 之前且当前未受限时发出。协调器快照 `restrictedEntrance` 在这些时刻必须为 true（R3：仅 Direct 时选择候选后即应为 true）。
  * `EndEntranceRestrictionEffect { String reason }`：仅当无活跃尝试、无待释放/未确认路径、且不需要为接收广告维持限制时发出一次。协调器 `restrictedEntrance` 在未确认释放期间保持 true（F08/F13）。
  * 新增事件：`EntranceRestrictionFailedEvent { NearbyFailure failure }`、`ScanStartFailedEvent { int generation, NearbyFailure failure }`、`AdvertisingStartFailedEvent { NearbyFailure failure }`。
- 事件扩展：
  * `LanReachabilityEvent { String? candidateId, String? attemptId, String peerFingerprint, bool reachable, String? host, int? port, int? networkGeneration }`：可按 attemptId/candidateId/peerFingerprint 匹配活跃尝试（R5：入站候选 candidateId 为空时也必须生效）；成功时必须保存已验证的 host（含 scope）+ port 到 attempt，并在提交 LAN 目标时写入 `NearbySessionTarget.remoteHost/remotePort`（发送方）。成功探测后若路径尚未锁定且 sender，路径顺序把 `lan` 放首位；若已在协商中但尚未绑定且是首次成功，允许把 lan 提升为下一路径（不得在 bind/prepare 后换路）。去除跨尝试的旧结果复用；networkGeneration 变化使旧结果失效。
  * LAN 选择通知：sender 的 `_advancePath(lan)` 提交目标的同时发送 `SendControlEffect(type: ready, path: NearbyPath.lan, pathEpoch)`（或等价已冻结协议消息）通知对端；receiver 收到 `PathReadyEvent(path==NearbyPath.lan)` 时（即使入站候选没有 lan reachable 标志）直接提交一个 `NearbySessionTarget(path:lan, localRole:receiver, leaseId:'', remoteHost:null, remotePort:null, ...)` 并关闭控制连接。`CommitTargetEffect` 对同一 attempt 仍只发一次。receiver 不发送 Propose。
  * `IncomingAttemptEvent` 接纳条件（F10）：仅当 `_advertising == true`、当前单调时间 `nowMs < advertiseDeadlineMs`、本地角色包含 `kRoleReceive`、且 `event.rid == 当前 advertisingRid` 时受理；否则丢弃/拒绝（可发 `RejectIncomingAttemptEffect` 但不得登记 attempt）。已核验/已绑定的活动会话不因广播到期中止。
- 超时（F08）：所有等待使用绝对截止点（单调毫秒）：
  * 等待对端确认：`confirmDeadlineMs = now + kNearbyUserConfirmTimeoutMs(90000)` 从进入 verifying 起设置；本机先确认不得清除；双方确认或失败才清；到期失败 `timeout`。
  * 提议应答：发出 Propose 即设 `pathDeadlineMs = now + kNearbyLinkTimeoutMs(20000)`；`tick` 只要路径已打开且未 Accept/未失败就检查，不依赖 linkOpenRequested；超时按路径失败重试下一条（绑定前）。系统授权 `SystemAuthorizationShownEvent` 额外延长至多 60000ms 一次。
  * 等待释放：`releaseDeadlineMs = now + 有界值`（建议 5000ms，可配置）；`tick` 到期仍未收到本地/对端释放确认时：结束业务尝试（`AttemptFailedEffect(timeout/busy?)`）、保留 `restrictedEntrance=true` 和未确认释放记录，禁止新的非 LAN 尝试，直到收到迟到的 `PathReleasedEvent`/原生确认再清限制。不得只清空 pending 后无限 linking。
- 释放同步（F14）：按 `pathEpoch` 记录 `localReleased` 与 `peerReleased`（以及 `peerHadResource`）。路径失败时向对端发送 `Released`/`Abort`（带失败的 pathEpoch）；仅当本地确认释放且（对端确认 Released 或该失败发生在对端尚未申请/接受该路径资源之前，即 `peerHadResource=false`）才推进下一条路径；一次推进一次。等待期间收到对端的 `ReleasedReceivedEvent` 必须记录而非忽略。测试：对端释放延迟 3s、释放事件反序到达，均能进入 Direct 且只存在一个有效租约/一次 Propose。
- 同时选择仲裁（F09）：`_onIncomingAttempt` 遇到已有活跃尝试时，若入站 Hello 已绑定/可通过 session 关联到同一对证书（使用 `PeerAttemptObservedEvent` 的显式仲裁流），同对设备不得在仲裁前 `RejectIncoming`：先比较 unsigned attemptId：本机小保留本机尝试（丢掉/忽略对端尝试，不关闭共享连接）；对端小则本机让位并**接管对端尝试为活动尝试**（role=receiver，attemptId=对端 ID，保留自己的文件选择供后续重发），仅释放本机较输尝试独占的资源，不能关闭胜出尝试的会话；无关第三台设备返回 busy。`YieldToPeerEffect` 必须带出胜者 attemptId 并让运行时执行接管（不是简单跳过）。新增双协调器交错事件测试（R8）：最终两端活动 attemptId 相同、一发送一接收、至多一次绑定/CommitTarget。
- 绑定后连接独立（F11）：一旦 `CommitTarget`/绑定成功，尝试进入已提交态；此后 `ControlDisconnectedEvent` 只清理控制会话，不再 `AttemptFailed`/`ReleasePath`/清空 target（R6：目标保持 ready）。绑定前的控制断连才按失败处理并释放。
- 错误分类：只有协议违规（非法控制消息/序号冲突/明确 Abort 拒绝）为终止错误；环境/系统/角色/API/超时类 `LinkFailed` 仅令当前路径失败并继续下一共同路径（绑定前）。
- 广播轮换/前台（F17）：`ForegroundChanged(false)` 只暂停扫描与发布、保留活动已绑定的会话与 target；`StartAdvertising/StopAdvertising` 轮换 rid 不得清除活动尝试；`Advertise` 到期仅撤销新发现，不影响已提交会话。
- 测试：将复审 R1、R2、R3、R4、R5、R6、R7、R8 及 F14 反序延迟测试加入 `packages/localsend_isolates/test/nearby/`（保留原 82 测试通过或按新契约更新）。

## 5. 运行时增量（I1-runtime）

- **F01**：`StartAdvertisingEffect` 前若 descriptor 能力含 `kCapDirect|kCapHostHotspot|kCapJoinHotspot`，以及 `ConnectControlEffect` transports 含 `directTcp` 前、任何非 LAN `OpenPathEffect` 前，确保已调用 `nearbyEntranceBegin(excludedIps: [...])`；excludedIps 包含当前所有活动/待释放路径记录的 localAddresses/interfaceName 的 IP；失败（bridge 抛错/枚举失败）→ 发 `EntranceRestrictionFailedEvent`，取消当前尝试/停止相关广告，不得继续调用原生建链。只有协调器发 `EndEntranceRestrictionEffect` 且所有路径记录已确认原生关闭+租约释放后才调用 `nearbyEntranceEnd(gen)`；释放未确认时保持限制并记录失败状态。
- **F02**：`NearbyLeaseSpec.local` 对 TCP 只传源 IP/scope（端口 0），绝不把 `_localPort()` 服务端口放入 `local.port`；Ready 的 `port/reversePort` 仍为本机 v2 HTTPS 服务端口（仅当 server healthy 且 >0，见 F16）。`_pendingPaths` 记录 localAddresses/interfaceName。
- **F03**：`OpenPathEffect(aware)` 调 adapter.openAwarePath 时传 `rid`（attempt.rid）与 `initiator: attempt.localRole == kRoleSend`；receivers pass localPort = server port。LinkFailed 映射 `timeout/unavailable/busy/permissionDenied/unsupported` 为 `LinkFailedEvent`（可重试），不得映射 protocolError；缺少角色会话由原生限时重发现。
- **F05**：执行 `StartScanEffect` 前根据 ble/aware/direct 请求能力集合调用 adapter.requestPermissions（用户触发的搜索/刷新/开启可见），重新 getCapabilities，仅对可用来源调用 `startScan(generation: effect.generation/durationMs)`；若 adapter 返回 false/抛错/无来源启动 → 发 `ScanStartFailedEvent(generation, failure)` 并同步 `NearbyPlatformCapabilitiesEvent`；不得显示扫描中。StartAdvertising 同理：请求 `bleAdvertise/gattServer/awareControl/awareData/direct/hostHotspot/joinHotspot` 中对应能力，按实际可用能力掩码裁剪 descriptor 后调用 startAdvertising；无可用能力/返回 false → `AdvertisingStartFailedEvent`。`NearbyPlatformCapabilitiesEvent.available` 规则：至少一个无线来源真实可用才为 true，否则 false 并给出合并失败原因（permissionDenied 优先，其次 disabled/unsupported）；新增 `Map<String, NearbyFailure> capabilityFailures` 供 UI 展示逐项原因。
- **F06**：adapter.writeControl 检查 bool：false 视为写入失败；Aware 控制会话按原生 `maxMessageSize` 调 `nearbyControlCreate(..., maxMessageSize)`；Aware 的每个 native `controlBytes` 事件作为独立消息调用一次 `controlFeed`，早到缓存保留分块边界；组合/超限失败转 ControlDisconnected（原因 backpressure/protocol 等）。`nearby_control_feed` 异常处理保持。
- **F10**：入站 Hello 只在本地 snapshot `advertising==true` 且当前时间 < `advertiseDeadlineMs`、本地角色含接收、Hello.rid == `snapshot.advertisingRid` 时接纳并登记；否则发 Reject/关闭且不创建 attempt。所有后续控制消息必须来自该 attempt 已绑定的 control session 且 envelope.attemptId == session.attemptId；不匹配直接协议错误关闭，不得用其他连接/旧会话改变活跃 attempt。`PeerAttemptObserved`/仲裁事件只由已认证 Hello/控制会话产生。控制器关闭/尝试结束时清理全部相关会话。
- **F11**：收到 D1 的已绑定状态后，控制断开不再触发取消；`NearbyCancelTransferEvent` 只在协调器业务失败/取消时发出。最终响应竞态：接收端 App 侧延迟释放（T1），运行时不得在 SessionEnd 立即销毁路径资源（仅 T1 SessionCompleted 触发释放）。
- **F12**：`_probeLanForAttempt` 返回成功 endpoint 的完整信息（host 带 scope、port、fingerprint、networkGeneration），发给协调器的 `LanReachabilityEvent` 必须带 attemptId/candidateId/peerFingerprint/host/port/networkGeneration；不得只发 bool。缓存按 attemptId+networkGeneration，不复用旧尝试/旧网络结果；resolver endpoint 来源支持多地址逐项成功。探测在 ControlConnected 前完成（已有）、networkGeneration 变更时使活动探测结果失效并重新探测；探测失败/无端点发 reachable=false。
- **F13**：统一 `_PathRecord { pathHandle, attemptId, pathEpoch, localRole, localAddresses, interfaceName, leaseId?, nativeClosed: bool, releasing: bool, releasedReported: bool }`。原生早到 `linkReady` 后激活租约时就补写 leaseId；早到 `pathClosed` 标记 nativeClosed，若随后/此前拿到 leaseId 必须幂等 release；任何 `ReleasePathEffect`/取消/超时均按该记录幂等清理。`closePath` 抛错或 `nearbyReleaseLease` 抛错时不得报告已释放、不得解除入口限制；保持记录与限制，记录 error，只有原生 pathClosed 确认且 lease 释放成功（或已不存在）后才发 `PathReleasedEvent` 并允许 EndEntranceRestriction。
- **F15**：透传 native linkReady.localAddress/interfaceName/networkRef 中的 scope；给 Rust `NearbyLeaseSpec.localAddresses` 精确列出本机实际接口地址（含 scope）；`nearbyBindExpect` 传本机 server bind 的 local_addr（选择实际接收临时接口地址，而非通配地址）；发送端反向 cancel/Ready 的本地地址同理。受管流（Apple 关闭能力后不走）不伪造。
- **F16**：新增真实服务健康状态：parent action `IsolateNearbyServerHealthAction({bool healthy, bool tls, int? port, String? certificateHash, bool v2Enabled})` 或等价，由 T1 在 HTTP server 成功启动/停止/重启/证书变更时 dispatch；runtime 保存，仅当 `healthy && tls && v2Enabled && port>0 && certificateHash==securityContext.certificateHash` 时认为 nearby direct 可用；不可用时执行 StartScan/StartAdvertising/ConnectControl/OpenPath 前发 failure 事件（`NearbyFailure.unsupported`/权限语义）、不伪造 Ready 端口（禁止 port=1 fallback），不建立临时路径；LAN 不受影响。server stop/restart 清理所有 nearby 尝试。`nearbyConfigure` 失败必须使 nearby 不可用而非静默继续。
- **F17**：adapter.startScan 传 generation；native observation/lost 带 generation 时使用它构造 `RawObservationReceivedEvent`（旧代次由协调器丢弃）；缺失才用当前 generation。`ForegroundChangedEvent` 来自 App bridge，runtime 不再自行假设前台。广播 rid 轮换只调用 startAdvertising 新 descriptor，不触发关闭活动控制。
- **F19**：`issueGrant` 抛错/返回空 → 不发送 Grant；立即发 AttemptFailed/关闭控制并走释放记录，绝不用协调器原始票据。`bindExpect` 失败 → 拒绝继续绑定路径（释放并失败）。绑定成功或尝试终止（取消/失败/完成/控制关闭）立即清除该 attempt 的 `_linkParams`、`_pendingBinds`、相关缓存；测试检查 map 清空。
- **F20**：不要在全局串行队列内 `await` 2s LAN 探测或上传/网络 I/O：握手处理把探测与 ControlConnected 顺序放在 per-session 异步任务（探测不在队列里 await；结果应用与 ControlConnected 入队顺序一致），期间该会话的 incoming control messages 缓冲（有界）等待；其他 attempt 的控制事件不被阻塞。Dart 侧入站 controlBytes 缓存有界（保留 8KiB/transport）；上传进度事件按 taskId 合并节流，控制/终态事件不丢；对外队列有界，慢消费触发明确失败/断开。

## 6. 原生适配增量

- **N1 Android**：
  * F03：查阅本机 Android SDK 中 `WifiAwareNetworkSpecifier.Builder` API 29/30/31+ 签名实现正确角色：`initiator==true`（subscriber）用有效订阅会话 + PeerHandle 的 Builder（**不 setPort**，PSK）；`initiator==false`（publisher）用发布方 Builder（API31+ `Builder(publishSession)`；API29/30 使用带 serviceName/serviceSpecificInfo/matchFilter/pskPort 的兼容构造）并 `setPort(localPort)`。本地无对应会话时用传入 `rid` 限时启动临时订阅/发布匹配（核对 20 字节描述符 rid），≤20s 超时；任何构造/API 缺失异常上报 `linkFailed(reason=unsupported|busy|timeout|permissionDenied|linkFailed)`，不得 `protocolError`。`connectControl(transport=awareMessage)` 的控制消息路径需同样具备角色会话。
  * F05：权限请求逐项结果准确；`startScan/startAdvertising` 在缺权限/无来源实际启动时返回 false；`getCapabilities` 的 reasons 准确；不要在没有尝试任何无线来源时返回成功。
  * F06：`controlOpened` for aware 带 `maxMessageSize`（使用实际 Android API：`WifiAwareManager.getCharacteristics` 相关最大消息长度，查阅 SDK）；`writeControl` 对超限或 `sendMessage` 失败/不接受返回 false；Aware 发送队列/接收以完整消息为单位。
  * F15：IPv6 链路本地地址带 `%<本机接口 scope>`（本地/对端地址分别用本地接口 index，不从对端拷贝 scope）；`linkReady.host` 对链路本地链路地址附带 scope；保留 interfaceName/networkRef。
  * F17：`startScan` 接受 generation 并原样回传 `observation/observationLost.generation`；实现 Aware↔Direct 互斥分时调度（同一调度器、3s 发送方/6s 接收方+随机偏移、busy 退避，总时长内节流，命中来源保留会话）；广告 rid 轮换/stopAdvertising 不关闭 GATT Server、不断开已建立 GATT 订阅/控制传输（仅更新广播/新连接 descriptor）；GATT 推送/断开按代次与 id 清理。
  * F01 原生配合：Direct 组创建/接管前 Native 自身不主动建组（由 connectControl/openDirectGroup 显式触发）；`startAdvertising` 不创建或加入组；若系统已有非本应用组不得纳入本应用资源/不得作为 LAN 路径。
- **N2 Apple**：F04 立即关闭 `appleP2p/managedStream` 能力（false/unsupported）并让 `startScan` 不报告 appleP2p 观察、`openManagedStream` 返回 unsupported；保留 BLE/热点加入（热点能力按 entitlement 条件 true）。F15 热点加入必须同时确认 SSID（fetchCurrent 匹配）与本机 Wi-Fi IPv4 地址后才 `linkReady/markJoined`，任一缺失超时/失败 `permissionDenied|networkUnavailable`。F17 `startScan` 接收并回传 generation。F05 能力 reasons 精确。
- **N3 Desktop**：F18 Linux `AddAndActivateConnection2` 的 options 使用 `"persist": <"volatile">`（不再传布尔 save=false），连接生命周期绑定本应用 bus connection（bus 断开即清理），退出/异常结束只恢复本次改变的网络；F17 generation 回传、互斥/实际启动布尔语义；F05 reasons；stopAdvertising 不关闭 GATT server 活跃传输（Windows/Linux）。
- 所有平台 `startScan/startAdvertising` 返回 false 的条件与 Dart runtime 处理一致；`writeControl` 返回 false 表示失败。

## 7. App/UI 增量（T1-app、U1-ui）

- **F05**：runtime 自动在 StartScan/StartAdvertising 执行前请求权限（由进入发送页/点刷新/开启可见触发）；UI 根据 `NearbyPlatformCapabilitiesEvent`（含 per-capability failures）展示缺失原因与设置入口；全部不可用时 `available=false/failure=permissionDenied|...`，不得显示正在搜索/可见；`getCapabilities` 不触发权限弹窗。LAN 行为完全不受附近权限影响。
- **F07**：核验入口统一：U1 提供并在 `NearbyBridge` 事件分发中触发共享核验弹窗（Routerino.navigatorKey），发送页/接收页/前台任意页都弹出；按 `attemptId + peerFingerprint` 去重，退出/超时/尝试结束清理；不依赖相机。U1 在接收页附近卡片与设置页提供已记住设备列表 + 单设备撤销按钮；撤销走 `nearbyTrustProvider.revoke` 同步协调器。保留陌生证书重新核验，不用名称/rid 推断长期身份。
- **F12**：T1 LAN target 使用 `target.remoteHost/remotePort`（已验证 endpoint，含 scope）构造 LAN Device，不再查表首地址；缺失则取消。U1 候选在有 `lanReachable` 时即使没有无线数据路径也可选择（且显示 LAN 可用），不再错误禁用。
- **F16**：T1 在 `serverProvider` 启动成功/停止/重启/证书变更时 dispatch 服务健康 action；明文 HTTPS=off/端口无效/未启动时 nearby 不可用提示，LAN 保持原行为。
- **F17**：U1 生命周期 observer 对 `paused/hidden/detached` 调 `onForegroundChanged(false)`，`resumed` 调 true；`inactive` 不触发退出；T1 `NearbyBridge` 初始化时前台 true。T1/UI 处理 `ScanStartFailed/AdvertisingStartFailed/EntranceRestrictionFailed` 文案。
- **F11**：接收端对 Nearby `SessionEnd`/最终结果使用有界收尾延迟（如 1000ms，可在取消时立即清理）再 dispatch `IsolateNearbySessionCompletedAction`，确保最后 HTTP 响应送达；发送端完成/失败释放在收到最终响应后。测试模拟顺序/延迟。
- **F04**：UI 不得展示 Apple P2P/managed 可传；能力表驱动。
- i18n 新增 key 写入 en/zh-CN 并重生成 Slang。

## 8. 验证与回归（QA + 主代理）

- 把 R1–R11 写成仓库回归测试（新文件）；其中 R1–R8 协调器用例、R9 真实回环多连接 Rust 测试、R10/R11 适配器/运行时测试。
- 新增：两协调器互联交错事件测试、真实 Rust 两端 TLS 控制+受限入口+bind+prepare/upload/cancel 集成测试、platform 回调录制重放测试、多地址 LAN 探测、入口失败/释放不确定、backpressure 有界测试。
- 全量：core `cargo test --locked --features full --no-fail-fast`（仅接受既有基线失败 `formats_nanosecond_timestamp`）、clippy、插件 tests、CLI/server 测试、app/isolates analyze+test、dart format、cargo fmt（新增/修改文件）与 `flutter build windows --debug --no-pub`（若环境允许）。
- 更新 `docs/nearby/review-fix-evidence.md`：逐条 F01–F20 修复说明/测试/未验证项；不得把未真机验证写成通过。
