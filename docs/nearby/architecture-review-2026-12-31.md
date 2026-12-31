# Nearby 自底向上架构复审（2026-12-31）

范围：`packages/core/src/nearby`、`packages/localsend_isolates/rust/src/nearby_runtime`、`packages/localsend_isolates/lib/src/{nearby,isolate/nearby_runtime.dart}`、Android `app/android/.../nearby/*.kt`、Flutter App 集成层与 `docs/nearby` 文档。
方法：五路并行只读复审（Rust 核心 / 插件运行时与 Dart 运行时 / Dart 协调器 / Android 原生 / App 集成）+ 联网核对 Android 平台文档与 AOSP 行为 + Redmi(Android 13, MIUI) 与 Huawei(Android 12, EMUI) 真机日志与实验。本文只记录能从源码、平台文档或真机日志证实的内容；推断均标注为推断。

---

## 1. 系统全貌（复审后的真实数据/控制流）

```
Flutter UI / Refena providers (nearby_provider / nearby_bridge_provider / send_provider / receive_controller)
        │  intents & snapshots (NearbyUiState)
        ▼
NearbyBridge (app/lib/provider/network/nearby_bridge_provider.dart)
        │  host messages (actions) + runtime events (snapshots, verification, target, errors)
        ▼
discovery isolate: NearbyCoordinatorHost → NearbyCoordinator (纯确定性状态机)
        ▲  events                                    │ effects (StartScan/Advertising, Connect/SendControl, Open/ReleasePath, Bind, CommitTarget, Cancel…)
        │                                             ▼
main isolate: NearbyRuntime (nearby_runtime.dart) ── FRB ──► Rust plugin NearbyEngine (TLS 1.3 控制会话, RouteLeaseRegistry, BindTable, GrantStore, Direct HTTP client, NearbyServerState)
        │  MethodChannel / EventChannel                          │
        ▼                                                        ▼
Android NearbyPlugin → NearbyBle / NearbyDirect / NearbyAware / NearbyHotspot      HTTP v2 服务端 nearby_ingress (Route::Lan | Bind | NearbyBound)
```

关键不变量（复审确认成立）：
- 只有 `NearbyCoordinator` 可以选路/切路/提交目标；每个发送意图最多一次 `CommitTargetEffect`；绑定/准备开始后路径冻结。
- 控制面（BLE GATT + TLS）与数据面（热点/Direct/Aware/Apple P2P 的本地 HTTPS）分离；数据面每一跳都要 leaase + bind + grant + 入口分类。
- 原生层持有无线资源句柄；Rust 持有证书/租约/票证/绑定/入口策略；Dart 运行时只是桥接，但**目前同时承担了串行调度器**（问题根源之一）。

复审发现的系统性问题集中在五个设计边界：
1. **路径/角色选择是静态的**：hotspot 主持方只由能力位决定，主持方创建 AP 失败后没有“换端作 host”的回路。
2. **超时是多个私有计时器的叠加**：BLE/热点/协调器/Rust 各自起算，互不感知，也没有 attempt 级总预算（真机已因 20s BLE setup 超时误杀健康会话）。
3. **无线资源没有统一所有权/租约**：为某条路径“清场”的代码会直接停掉属于发现会话的广告/扫描（`quiesceWirelessForPath`），且无通知/恢复。
4. **控制通道可靠性假设过强**：单一 FIFO 队列在平台长调用处 await 会饿死 TLS 控制流；发送成功不等于载体写出；关闭会话可能丢弃已排队的 Reject/Abort。
5. **失败后的收尾/恢复不完整**：提交后失败无跨端收尾、失败终态阻塞重选、文件级重试复用已释放租约、信任映射被空 candidateId 污染。

---

## 2. Android 平台事实核查（联网调研 + 真机证据）

### 2.1 LocalOnlyHotspot（LOHS）与 MIUI 的二次发现
- 官方语义：`WifiManager.startLocalOnlyHotspot` 是异步的，成功/失败分别回调 `onStarted(reservation)`/`onFailed(reason)`（`ERROR_NO_CHANNEL`、`ERROR_INCOMPATIBLE_MODE`、`ERROR_TETHERING_DISALLOWED`、`ERROR_GENERIC`）；已经连接/使用其他热点或并发模式冲突时会失败。API 33+ 需要 `NEARBY_WIFI_DEVICES`，targetSdk≤32 或旧系统需要 `CHANGE_WIFI_STATE + ACCESS_FINE_LOCATION`。来源：[Android WifiManager 文档](https://developer.android.com/reference/android/net/wifi/WifiManager)、[AOSP WifiServiceImpl](https://android.googlesource.com/platform/packages/modules/Wifi/+/61bf520022aa3da0998ce20fcd3c1411d54f16fe/service/java/com/android/server/wifi/WifiServiceImpl.java)。
- Redmi 真机事实（`build/e2e/run5_*`、`run6_*`、`arch2_*`，MIUI V816.0.4.0.TKJCNXM）：
  - 我们的 App 调 `startLocalOnlyHotspot` 后，系统日志显示 `WifiService: start lohs` → `SoftApManager[ap0]: SoftAp is ready for use` → `WifiService: lohs.onStateChanged currentState=13`：**AP 实际启动成功**。
  - 约 50–150ms 后系统日志：`SlaveWifiService: enable slave wifi from 1000`（仅这一条，来自 system_server 线程）→ `WifiActiveModeWarden: Starting additional ClientModeManager in role: ROLE_CLIENT_SECONDARY_LONG_LIVED` → `WifiClientModeManager[wlan1]: StartedState` → `wificond: tearDownApInterface ap0` → `LocalOnlyHotspotCallbackProxy: hotspot stopped`；App 侧收到 `onStopped()`（而非 `onFailed`），随后我们的清理逻辑调用 `stopLocalOnlyHotspot`。
  - 同一时机总会出现 `WifiP2pNative: Teardown P2P interface`；MIUI 的“双 WLAN 加速/slave wifi”在 P2P 接口拆除时被系统启用，抢占出第二个 STA 接口 `wlan1`，随后拆掉 AP。
  - 日志中的 `AppOps: Bad call made by uid 10593. Package "android" does not belong to uid 10593` 是 `WifiServiceImpl.startLocalOnlyHotspot → ActiveModeWarden.canRequestMoreSoftApMeans → WorkSourceHelper` 对 WorkSource 调用者包名的 AppOps 校验异常（MIUI 把包名填成 `"android"`），属于 ROM 侧噪声，**不是** AP 被拆的直接原因；继续授权/重试无效。
  - 结论（架构级）：**能力位只能说明 API 可用，不能说明该设备在当前射频/系统状态下一定能主持热点**。主持方选择必须是可失败的尝试，并且失败后必须能切换对端主持。
- Huawei Android 12 作为 host 在同一流程中 `SoftApManager[wlan0]: Soft Ap is ready for use` 并持续可用（rev2 日志），说明 LOHS 本身在对方设备正常工作。

### 2.2 WifiNetworkSpecifier 加入临时热点
- 官方文档（[WifiNetworkSpecifier.Builder](https://developer.android.com/reference/android/net/wifi/WifiNetworkSpecifier.Builder)）：`ConnectivityManager.requestNetwork(NetworkRequest, NetworkCallback)` 会弹系统配对/确认框；`onUnavailable` 表示用户拒绝或超时；`onAvailable` 后还需要等待 `NetworkCapabilities` 与 `LinkProperties`。设备可能只支持本地无互联网网络，或只支持特定频段。`onLost/onUnavailable` 后**必须显式 `unregisterNetworkCallback`**，否则请求残留在 ConnectivityService 中（见 [NetworkCallback 文档](https://developer.android.com/reference/android/net/ConnectivityManager.NetworkCallback)）。
- 实现必须区分：请求受理 ≠ 已连上；系统授权框可能停留 20–60s；协调器的路径超时必须覆盖“等待用户授权”的时间（本仓库已存在 `SystemAuthorizationShownEvent` 与 `kNearbySystemGrantExtraMs`，但运行时从未发出该事件，属于“死设计”）。

### 2.3 Wi-Fi Direct / 权限
- Wi-Fi Direct 的 `discoverPeers/discoverServices/requestPeers` 在 Android 12/13 要求 Location Mode 开启；API 33+ 声明 `NEARBY_WIFI_DEVICES`（`neverForLocation` 场景不能依赖 fine location）。来源：[Wi-Fi Direct 文档](https://developer.android.com/develop/connectivity/wifi/wifi-direct)。
- 发现/组网接口在 STA+AP 模式下能否工作取决于芯片/厂商；我们的 quiesce 假设“先停 P2P 才能开热点”并不被 AOSP 文档保证，且实测在 Redmi 上 stop P2P 反而与 MIUI slave wifi 启动相关。

### 2.4 BLE GATT 控制通道
- 属性值最大长度 512 字节（`GATT_MAX_ATTR_LEN`）；MTU 517 时一次最多写 512（若按 mtu-3=514 会被截断，已在真机复现并修复）。
- 客户端必须先 `setCharacteristicNotification(desc, true)` 再写 CCCD（仅写 CCCD 不会注册本地回调；Huawei 服务端 indication 无人接收的日志已证实）。
- 写/指示是单操作串行的：必须依赖 `onCharacteristicWrite` / `onNotificationSent` 完成回调；OEM 蓝牙栈可能丢回调，因此每一笔操作都需要看门狗（本轮加入）。
- GATT server 生命周期必须独立于 advertiser：停止广播时若仍有活跃 server transport，应只 draining，不得 `close/cancelConnection`。

---

## 3. 复审发现清单（按层，严重度排序）

### 3.1 Rust 核心（`packages/core/src/nearby/`、`http/server/nearby_ingress.rs`）
| 级别 | 问题 | 本质与后果 | 状态/方案 |
|---|---|---|---|
| Blocker | **B1 入口分类只看本地目的 IP**（`admission.rs`、`nearby_ingress.rs`、`mod.rs` 冻结集） | 无接口/scope 归属与 on-link 校验；临时网络（hotspot/Direct）内对端把包发给宿主既有 LAN IP 时 `local_addr` 命中冻结 LAN 集，进入 `Route::Lan`，绕过 Nearby 人工接收策略。 | 已给出设计（见 §5.6）；完整实现需 (local_addr, ifindex, scope, peer on-link) 与逐接口测试，本轮由 impl-core 评估能力边界。 |
| High | **H1 `release_lease` 按 attempt 清绑定** | 同一 attempt 旧 epoch 的迟到释放会抹掉新 epoch 已建立的绑定 → 后续 prepare/upload 403。 | **已修复**：插件 `nearby_runtime/mod.rs` 的 `release_lease` 只 `bind.release(lease_id)`，不再 `release_attempt`。 |
| High | **H2 绑定重放跨租约**（`bind.rs`、`nearby_ingress.rs`） | history 命中即返回 200 但不 `mark_bound/publish`；新租约可“重放成功却未绑定”，导致后续 403 与对端悬挂。 | 本轮回调 impl-core 修复：replay 必须匹配当前可绑定 lease，否则按 fresh bind。 |
| Medium | **M1 租约无核心侧寿命** | 生产 `expiresAtMs` 恒为 null，过期/回收路径失效；漏释放会永久占用唯一非 LAN 槽并阻止 entrance_end。 | 设计：lease TTL/心跳 + entrance_end 前 purge；impl-core 评估实现。 |
| Medium | **M2 兜底表无界增长** | BindExpectation、lease_meta、issued_tickets、tracked_attempts 无 TTL；过期 lease_meta 污染入口冻结集。 | impl-core 统一清理 + 测试。 |
| Medium | **M3 Bound 走独立 broadcast(64)** | `Lagged` 被忽略，FRB 无 bound 快照查询；慢消费者/晚订阅会永久错过 Bound；与 EventBus 无全序。 | impl-core 评估纳入有序通道/快照。 |
| Medium | **M4 租约失效不取消在途 v2 会话** | 上传流已获准后 release/invalidate 不自动取消；单槽被占。 | 待修复（roadmap）。 |
| Medium | **M5 IPv6 scope/源地址合约不一致** | `LeaseSpec` 丢 scope；入口只比 IP；link-local 多地址可能选错源。 | 待修复（roadmap）。 |

### 3.2 Rust 插件运行时 + Dart 运行时（`nearby_runtime/*`、`isolate/nearby_runtime.dart`）
| 级别 | 问题 | 本质与后果 | 状态/方案 |
|---|---|---|---|
| Blocker | **B1 发送成功 ≠ 已写出；close 丢帧** | Rust `send` 只入内存出站缓冲；Dart 随后 `closeSession` 会丢弃队列中的 Reject/Abort/带原因关闭帧，对端只能等超时。 | 待实现：发送分层确认 + 关闭前有界排空；roadmap。 |
| Blocker | **B2 单一 FIFO 等待平台慢调用** | `_tail` 串行所有事件/效果/控制字节，`startHotspot`/`joinHotspot`/`directBind`/`closePath` 的 await 期间 TLS 控制流饥饿。 | 本轮 impl-runtime 正在重构为“状态 lane + 优先控制 I/O lane + 可取消平台任务”。 |
| High | **H1 多层私有超时互不知情** | Rust 20s 握手从 create 起算；Dart 保存 deadline 未用；BLE client 20s 总超时直到 close 才取消（真机已误杀健康会话）；无 attempt 总预算与已提交后的空闲检测。 | **部分已修复**：BLE setup 超时在 OPEN 时取消；GATT 每操作 8s watchdog；JOIN_TIMEOUT 85s；系统授权事件 + 协调器预算由 fix-coordinator 完成。 |
| High | **H2 无线资源生命周期未建模** | runtime 假设停广告不影响控制；原生 quiesce 实际停 BLE 广告/扫描/Direct/Aware 且不通知 Dart；GATT server 与 advertiser 共享关闭逻辑。 | **已修复**：删除 quiesceWirelessForPath；BLE GATT server 有活跃 transport/connection 时仅 draining；原生单 Wi-Fi 路径互斥；原生启动失败/停止事件（待 Dart 解码配套）。 |
| High | **H3 释放把永久失败当瞬时/错误被后续成功掩盖** | stopHotspot 失败后 closePath 成功会清 lastCloseError；pathClosed 丢失无探测；releaseLease 无分类退避；bind 无统一取消令牌。 | 待实现（roadmap）。 |
| High | **H4 Bound 依赖可丢通道** / 事件无全序 | 见 M3。 | 与 impl-core M3 合并。 |
| Medium | M1 Managed stream id 混用/半关闭缺失（当前能力表关闭）；M2 失败信息被吞、无阶段可观测性。 | 需要结构化诊断与强类型 id。 | 部分：本轮删除临时 NearbyDiag 后需补正式结构化日志（roadmap）。 |

### 3.3 Dart 协调器（`nearby_coordinator.dart`、`nearby_effects.dart`、`nearby_runtime_events.dart`）
| 级别 | 问题 | 本质与后果 | 状态/方案 |
|---|---|---|---|
| Blocker | **热点 host 静态选定、失败无换端回退**（`_hotspotHostRole` 固定接收方优先 host，`triedPaths` 每尝试只试一次） | 双方均报告 host+join 时永远选接收方；Redmi 作接收方时 MIUI 拆掉 AP → 整次尝试“unsupported”，Huawei 本可作 host 却不重试。 | **已修复**：Propose 携带 host 角色（`host: sender|receiver`），attempt 维护 `hotspotHostRole/hotspotHostsTried`；首 host 启动失败释放后 `_advancePath` 用对端 host 重试同一 hotspot 路径一次（新 pathEpoch）；新增 `nearby_hotspot_host_fallback_test.dart`。 |
| High | **H2 释放握手单槽 + 旧 epoch Released 被丢弃** | Accept 延迟/丢失或旧 epoch Released 迟到时，对端被 `Unavailable(busy)`/unconfirmed release 卡死，两端终态不一致。 | 本轮 fix-coordinator 按 pathEpoch 维护释放记录并补测试。 |
| High | **H3 接收端确认后无 Propose 期限/无 attempt 总超时** | 对端沉默时接收端永久 linking 且入口限制不释放；全流程最长可达数分钟。 | fix-coordinator 增加期限与 attempt 预算。 |
| High | **H4 系统授权 60s 延长无生产事件源；20s 路径超时 vs 原生 60s join 超时** | `SystemAuthorizationShownEvent` 从未发出；系统弹框“正在搜索设备…”未操作时协调器 20s 就 Abort & leaveHotspot。 | **已修复**：运行时在记录 `joinHotspot` 成功后发 `SystemAuthorizationShownEvent`（原始与等待参数两条路径），路径预算 20s+60s；原生 JOIN_TIMEOUT 85s；BLE 控制不再 20s 被误杀。 |
| Medium | M5 能力/路径集合变化不刷新广告描述符/pathOrder；M6 能力位粒度过粗（4 个 BLE 能力折叠为 1 位）；M7 90s 核验 vs 30s 观察 TTL 导致候选消失；M8 宿主 100ms 定时器在终态尝试后不空闲。 | 撤销权限后描述符仍宣称旧能力；只读/只广播设备被宣告双向 GATT；长核验时候选卡消失。 | fix-coordinator 处理 M5/M7/M8；M6 待改（roadmap）。 |

### 3.4 Android 原生（`app/android/.../nearby/`）
| 级别 | 问题 | 本质与后果 | 状态/方案 |
|---|---|---|---|
| Blocker | **热点能力宣称—选择—失败回退闭环缺失**（`NearbyCapabilities.kt` 静态 hostHotspot/joinHotspot=true；SecurityException 一律 permissionDenied） | 同 3.3 Blocker；错误分类还会把平台/ROM 限制误报成权限问题。 | 协调器侧换端重试已修；**仍待**：原生能力健康度校准（会话级 failure → capabilitiesChanged 降级 + 原因，TTL 后恢复）。 |
| High | **quiesceWirelessForPath 跨层破坏** | 每次 start/join hotspot 抢先拆除属于 Dart 的广告/扫描/Direct/Aware 资源且不通知不恢复。 | **已修复**：整体移除；资源操作仅限本适配器职责。 |
| High | **NetworkCallback 泄漏**（Hotspot join 与 Aware path 的 onLost/onUnavailable 传 unregister=false） | 拒绝/断开后请求仍留在 ConnectivityService，可能自动重连；state 已移除后无法注销。 | **已修复**：onLost/onUnavailable 也 unregister（两处适配器）。 |
| High | **异步启动“返回 true=已启动”语义失真** | `onStartFailure`/扫描失败只 emitError，Dart 不改状态 → UI 显示可见但从未广播。 | 本轮 impl-android 新增 `advertisingStartFailed`/`scanStartFailed` 事件（Dart 解码配套待接）。 |
| High | **BLE/Aware 数据面无逐操作看门狗** | 丢一次 write/indication 回调即永久 inFlight 假活。 | **已修复**：Server/Client opTimeout 8s；迟到 ack 由 impl-android 用 pendingIndications FIFO 隔离。 |
| High | **Wi-Fi 路径并发模型缺失** | host 与 join / 多 SSID join 可并存。 | 本轮 impl-android 加 hotspot host/join 互斥与跨路径 busy 检查。 |
| Medium | 能力事件语义混用（每次 advertising/scan 启停都 emit capabilitiesChanged → Dart `_networkEpoch++` 清 LAN 缓存）；Direct channel 丢失清理顺序；Aware API29/30 多订阅者 peerHandle；入站背压；dispose 悬挂 Result/回调；Aware onNotificationSent 身份确认；生命周期无前台服务兜底。 | | impl-android 已处理大部分（Direct 顺序/chan 世代、capabilitiesChanged 去抖、PendingResult dispose、Direct 入站背压、Aware peerRef 匹配）；Aware peerRef Dart 透传待接。 |

### 3.5 App 集成层（`app/lib/...`）
| 级别 | 问题 | 本质与后果 | 状态/方案 |
|---|---|---|---|
| Blocker | **失败终态后无法再选/重试** | 快照 `attempt` 保留最后一次终态，UI `attempt != null` 拒绝选择，重试只重扫不清终态。 | **已修复**：`NearbyUiState.attemptTerminal`；provider 与候选 enabled 条件允许 terminal 后重新选择；协调器 `_onSelectCandidate` 本就会清 `_lastTerminalAttempt`。 |
| High | **文件级重试复用已释放租约** | 首次发送循环结束即 `_completeNearbyAttempt` 释放租约，progress_page 重试仍用旧 target。 | impl-app 已改为拒绝并提示重新选择（长期方案：租约生命周期与会话解耦）。 |
| High | **提交后失败无跨端收尾** | prepare 前失败仅本地 SessionCompleted，接收端已 committed 永久悬挂。 | impl-app 在准备前失败改发 CancelAttempt（协调器 Abort 对端并释放）；建议长期给 `SessionCompletedEvent` 加失败语义 + 接收端在 `AttemptFailedEvent` 关闭已 committed 会话。 |
| High | **信任候选映射被空 candidateId 污染** | 入站尝试 candidateId 恒空 → 映射 `''→A`，他人入站被误判 identityMismatch。 | **已修复**：`nearbyRememberedFingerprintByCandidate` 空键返回空映射。 |
| Medium | 信任持久化失败仍更新内存与协调器；UI 乐观改写权威快照；候选可选性忽略控制载体；桥事件流 onDone/错误 5 次后静默；取消竞态（发送端尚无 remoteSessionId）；候选控制载体；等。 | | impl-app 已修复：持久化先成功后更新+错误暴露、UI 不再乐观清快照、控制载体交集、Bridge 重连状态机、pending reverse cancel 缓存、trust card 失败 SnackBar。 |

### 3.6 文档可信度审计
- `README.md`：架构目标书，开头已声明“目标行为/未实测”，不能当验收证据；`README.md:119,124` 与当前仲裁/让位实现不一致。
- `implementation.md`：目标规范（自述“验收指标尚未实测”）；其中“两个发送方向均可由 Android 主持热点”在真机上被 MIUI 行为否定，现由“可失败 + 换端重试”替代。
- `review-2026-12-30.md`：区分复现/推导/真机，可信但已过时（F04–F19 已改动）。
- `review-fix-contract.md`：接口大体一致；未规定失败重试租约寿命、已提交对端超时。
- `review-fix-evidence.md`：“F01–F20 已闭合、未发现生产 bug”属过度声称：F11 写 1000ms 实际 1200ms；R10 记录权限框未决时 UI 先显示“可见”却记为通过。
- `android-redmi-device-evidence.md`：单机证据可信，明确未做双机。

---

## 4. 真机验证记录（Redmi `<redmi-serial>` + Huawei `<huawei-serial>`）

### 4.1 已证实的真实链路（修复后）
- 真实 BLE 发现（候选卡：蓝牙 / 可发送 / 可接收 / 可用路径：Wi-Fi Direct / 临时热点 / 标记 XXXX）。
- 真实 GATT 连接 + MTU 517 + TLS 1.3 双向握手（`rustHandshake`），服务端/客户端 512 字节分片与 indication ACK 正常。
- 双方核验弹窗同时出现，临时标记一致、16 图标网格一致，双端确认后进入路径协商。
- Direct 快速失败后回退 hotspot（`openPath direct → linkFailed → openPath hotspot`）。
- Huawei 作热点 host 时 `SoftApManager[wlan0]: Soft Ap is ready for use`，Redmi join 触发系统 `WifiNetworkSpecifier` 请求与“正在搜索设备…”覆盖层。
- 修复的四个真机 BLE 缺陷：CCC 未 `setCharacteristicNotification` → Huawei 收不到 indication；514 字节分片被截断为 512 → TLS 流损坏；客户端 20s setup 超时未在 OPEN 取消 → 健康会话被杀 + `controlUnavailable`；未直接落地的 Direct 无句柄等待 20s 不快速失败。

### 4.2 正向（Huawei 发送方 → Redmi 接收方）逐轮真机推进
证据目录：`docs/nearby/evidence/android-two-device-2026-12-31/`。
| 轮次 | 构建内容 | 观察到的真实结果 | 归因与后续修复 |
|---|---|---|---|
| arch2 | host 回退初版 | 双端确认 → Direct 失败 → 接收方 Redmi LOHS 启动成功但被 MIUI 拆掉；发送方最终“此设备不支持该功能”。Huawei 未启动 SoftAp。 | 后续溯源发现两个独立问题：换端 Propose 的 `host` 字段被 Rust ControlBody 丢弃（arch5 实证 `rxPropose host=null`）；能力位/换端逻辑本身正常。 |
| arch3–arch5 | 增加 trace/线协议字段验证 | 证明 `txPropose hostRole=1` 已发出但 `rxPropose host=null`；修复 Rust `ControlBody::Propose.host` 后 arch6 起 `rxPropose host=sender` 正常，接收方接受重试。 | **wire 契约遗漏已修复**（见 §5.1）。 |
| arch6 | host 字段生效 | 发送方 Huawei 以 host 角色调用 LOHS；系统 `startLocalOnlyHotspot` 后 `setup failure when creating ap interface` / `Could not set interface flags for wlan0 (Device or resource busy)`；P2P 仍在 search/listen。 | **P2P 射频占用导致 HAL 重配失败** → 原生在 host 前 quiesce Direct/Aware + 700ms settle（§5.3）。 |
| arch7 | quiesce 后 | Huawei LOHS 成功（`Soft AP is started`），但约 0.4s 后 `lc=1`、`PermissionRevokedEvent` 杀掉尝试。 | **自身射频切换引起的瞬时能力丢失被当作权限撤销** → 运行时能力事件分类修复（§5.2）。 |
| arch8 | 能力分类修复 + 700ms settle | Huawei `Soft Ap is ready for use` 且保持运行（`lc=69`）；Redmi 收到 `Propose(host=sender, epoch=2)`、收到 `LinkParameters` 并在 09:27:18.832 发起 `WifiNetworkSpecifier requestNetwork`（`arch8-redmi-joiner-requestnetwork.txt`）；但 host 在 20.25s 触发 `hotspot:timeout`（arch8 两端 trace），尝试失败。 | **host 端路径预算未覆盖 joiner 系统授权窗口** → `_linkBudgetMs` hotspot 两端 80s（§5.2）。 |
| arch9/arch10 | 80s 预算构建 | arch9：Redmi 被系统切到媒体应用，未扫描到候选；arch10：重新发起，双端发现+核验弹窗出现并尝试确认，但 Redmi 在核验弹窗出现后被外部切到 `com.yomediahub.yo_media_hub`，确认点击未生效，两端停在 verifying（`arch10_*_trace.txt`、`arch10_sender_b.png`）。 | **设备被占用导致本轮无法继续交互**；应用侧已实现 terminal 后可重试，但需要 Redmi 保持前台才能跑完 join→绑定→传输。 |

### 4.3 反向（Huawei 接收方作 host，Redmi 发送方 join）
`rev2/rev3`（12-30）：Huawei host 成功（`linkReady host=192.168.43.1 iface=wlan0`），Redmi `joinHotspot requestNetwork` 触发系统“正在搜索设备…”覆盖层（`rev2_huawei_a.png`/`rev2_redmi_a.png`）。当时阻塞点是 Redmi 端 20s BLE setup 超时误杀（已修）。本轮统一构建未再跑反向完整数据面（设备占用，见 §4.2）。

---

## 5. 本轮系统性修复设计

### 5.1 热点主持方可失败、可换端（核心闭环）
- 协议：`Propose` 增加可选 `host: "sender" | "receiver"`（`NearbyPath.hotspot` 必带）。向后兼容：缺省时按静态能力规则推导（旧版对端仍可工作）。
- 状态：`_AttemptWork.hotspotHostRole` + `hotspotHostsTried`；`NearbyAttempt.hotspotHostRole` 进快照；`SendControlEffect.hotspotHostRole` 随效果传递；运行时 `_isHotspotHost` 优先读快照，消除“运行时重复推导”。
- 回退：host 启动失败（onFailed/onStopped/抛错）→ 现有 release 握手 → 发送方 `_advancePath` 发现 hotspot 已试但另一角色可 host 且未试 → 新 pathEpoch、host 改为对端 → Propose；接收方 `_onPathProposed` 允许 hotspot 以“未试过的 host 角色”再次被提议，重复旧 host 返回 `Unavailable(unsupported, alreadyTried)`。
- 不会无限重试：`hotspotHostsTried` 每个角色最多一次；两个角色都失败才作为最终失败（保留原 `pathFailures` 最后值）。
- 测试：`nearby_hotspot_host_fallback_test.dart`（双协调器：首 host=接收方 → 失败/Abort → 释放握手 → epoch1 host=发送方 → Accept/OpenPath 方向正确；重复旧 host 被拒）。
- 跨层契约教训（真机发现）：Dart 运行时在 `Propose` JSON 里新增的 `host` 字段最初在 Rust 插件 `parse_control_message` 被 `serde_json` 反序列化进 `ControlBody` 时**静默丢弃**（`ControlBody::Propose { path }` 未声明该字段，serde 默认忽略未知字段）。表现为接收方收到的 `host=null`，按旧静态规则推导 host，导致换端提议被当作 `alreadyTried`。已修复：`packages/core/src/nearby/wire.rs` 新增 `HotspotHostRole` 枚举与 `Propose.host: Option<...>`（`skip_serializing_if = "Option::is_none"`，非 hotspot 路径携带 host 视为 `InvalidBody`），并新增 wire 往返单测。**任何新增控制消息字段必须同时更新 Rust `ControlBody` 模式**。

### 5.2 超时与生命周期分层
- BLE 客户端 20s 只覆盖 setup；进入 OPEN 立即取消。
- 每个 GATT write/indication 8s watchdog，丢回调即关闭 transport（避免永久 inFlight）。
- `joinHotspot` 后发 `SystemAuthorizationShownEvent` → 路径 deadline +60s；原生 JOIN_TIMEOUT 85s > 20+60，协调器持有唯一超时权。
- 真机发现：hotspot 路径的 20s 预算必须**两端**都覆盖系统授权窗口。首次打通主机后，joiner 的 20s 被 `SystemAuthorizationShownEvent` 延长到 80s，但 host 仍在 20s 到期中止（实测 20.25s 触发 timeout，joiner 此时刚发起 `WifiNetworkSpecifier requestNetwork`）。已修复：`_linkBudgetMs(path)` 对 hotspot 两端统一 20s+60s=80s；hotspot 的 SystemAuthorizationShown 不再二次叠加。
- 真机发现：`_applyCapabilities` 把任何“能力丢失”都当作 `PermissionRevokedEvent(permissionDenied)`。无 STA+AP 并发的设备（Huawei）启动 LOHS 时必须销毁 STA 接口，系统瞬时报告 Wi-Fi 能力 disabled/busy → 刚启动的 AP 被自己的能力事件判为“权限撤销”而失败。已修复：只有 reason 为 permission/denied 才算权限撤销；linking/binding 期间临时网络路径的 Wi-Fi 能力瞬时丢失保留旧能力位、不终止尝试；非路径过渡期的可用性变化用 `LocalCapabilitiesChangedEvent` 更新协调器而非权限撤销。
- fix-coordinator：接收端等待 Propose 期限、attempt 总预算、终态后宿主空闲。

### 5.3 资源所有权解耦
- 删除 `quiesceWirelessForPath`（hotspot API 不需要、且破坏发现资源）。
- 真机发现：host 启动 LOHS 前必须暂停 **Wi-Fi Direct/Aware** 的射频使用并等待其收敛，否则 HAL 报 `Could not set interface flags for wlan0 (Device or resource busy)`（Huawei 发送端刚扫完 P2P 时复现）；但不能动 BLE 广告/GATT 控制流。实现：`NearbyPlugin.handleStartHotspot` 在调用 `hotspot.startHotspot` 前执行 `aware.stopSubscribing + direct.stopDiscovery + direct.stopAdvertising` 并延迟 700ms 启动，BLE 完全不受影响。修复后 Huawei 发送端成功 `Soft AP is started`（见 `evidence/android-two-device-2026-12-31/arch8-huawei-host-lohs-success.txt`）。
- BLE GATT server：停止 advertising 时若有活跃 transport/connection，只 draining；空闲才 close；server pendingIndications FIFO 隔离迟到 ack。
- 单一 Wi-Fi 临时路径互斥（host XOR join）；跨路径 busy 检查。
- 原生广告/扫描异步失败通过明确事件上报（`advertisingStartFailed`/`scanStartFailed`），Dart 解码后驱动 `AdvertisingStartFailedEvent`/`ScanStartFailedEvent`；`capabilitiesChanged` 仅在真实能力变化时发送。

### 5.4 控制通道可靠性（进行中/规划）
- impl-runtime：状态 lane + 优先控制 I/O lane + 可取消平台任务（消除 B2）。
- 待实现：发送分层确认 + 关闭前排空（B1）；结构化可观测性（阶段/队列入队/载体确认/关闭原因）。

### 5.5 Rust 绑定/租约（impl-core 进行中）
- replay 租约一致性、TTL 清理、Bound 可靠通道、B1 入口接口归属评估。

### 5.6 入口分类（B1）设计
`resolve_route` 需在 accept 时取得 `(local_addr, local_port, peer_addr, peer_addr_scope)`，并用 `getifaddrs`/netlink 反查 `local_addr` 所属接口与 prefix；仅当对端地址属于该接口 on-link（或明确配置的 VPN 路由）且该接口属于冻结 LAN 集时允许 `Route::Lan`；临时网络（hotspot ap0 / p2p / aware）内对端访问宿主其他 LAN 地址仍归 `NearbyUnbound`（需要正确 lease/bind 才放行）。IPv6 以 `(addr, scope_id)` 比较。

### 5.7 真机诊断方法与本轮结论
- 临时诊断已移除（运行时/原生 `NearbyDiag`、`txPropose/rxPropose` print 全部删除）；保留 `app/lib/provider/network/nearby_bridge_provider.dart` 中 **仅 `kDebugMode`** 生效的 `NearbyTrace` 快照/错误摘要输出（携带 phase/path/epoch/host/role/tried/fails/waiting/committed/capability bits），用于后续真机按跳定位；不需要时可直接删除该 `if (kDebugMode)` 块。
- 诊断结论：`arch2` 的“unsupported”最终归因为 wire 层丢弃 `host` 字段（已修）；此后依次暴露出 host 射频占用（已修）、瞬时能力丢失误判（已修）、host 端 20s 预算不足（已修）。当前最后一个已观察到的阻塞是**测试环境交互**（Redmi 用户在核验阶段切走应用），不是已证实的应用缺陷；下一次在 Redmi 保持前台的窗口内应可直接验证 join → bind → 文件传输。

---

## 6. 仍待完成的高风险项（roadmap）
1. Rust B1 入口接口/on-link 归属（安全边界）。
2. Rust 插件 B1 关闭前排空已接受的控制帧（Reject/Abort 可达性）。
3. 租约 TTL/心跳与会话级取消（M1/M4）。
4. 原生热点能力健康度校准（失败→capabilitiesChanged 降级→TTL 恢复）+ 真机复测。
5. 协调器 H2/H3/M5/M7/M8 与 runtime B2 的子代理结果整合与全量回归。
6. 提交后失败/接收端悬挂的协调器级正式语义（SessionCompleted 失败字段或 AttemptFailed 收尾）。
7. 结构化可观测性（替代临时 NearbyDiag）。

---

## 7. 参考来源
- [Android WifiManager API](https://developer.android.com/reference/android/net/wifi/WifiManager)（LocalOnlyHotspot 权限/错误码/行为）
- [AOSP WifiServiceImpl.java](https://android.googlesource.com/platform/packages/modules/Wifi/+/61bf520022aa3da0998ce20fcd3c1411d54f16fe/service/java/com/android/server/wifi/WifiServiceImpl.java)（startLocalOnlyHotspot 权限与 WorkSource 路径）
- [WifiNetworkSpecifier.Builder](https://developer.android.com/reference/android/net/wifi/WifiNetworkSpecifier.Builder)（本地网络/频段组合/系统确认框）
- [ConnectivityManager.NetworkCallback](https://developer.android.com/reference/android/net/ConnectivityManager.NetworkCallback)（onAvailable/onLost/onUnavailable 及注销要求）
- [Wi-Fi Direct 指南](https://developer.android.com/develop/connectivity/wifi/wifi-direct)（NEARBY_WIFI_DEVICES/Location Mode）
- 真机日志：`build/e2e/run5_*`、`run6_*`、`rev2_*`、`arch2_*`（本轮最终证据归档至 `docs/nearby/evidence/`）。

---

## 8. 本轮追加：发现 → 预配置 Direct 组直连（真机已跑通）

### 8.1 能力位与路径选择
- 旧 APK（13:41）描述符 `lc=69 rc=69`（0x69 = GATT + Direct + HostHotspot + JoinHotspot），**无 `kCapDirectGroup`(0x100)**，只能走 DNS-SD 服务句柄路径；而 `MethodChannelNearbyAdapter` 未实现 `NearbyDirectServiceRefresher`，Direct 必然等待约 2 秒后 `noServiceHandle` 跳过，落入 hotspot。
- 新 APK（15:48，含 `NearbyCapabilities.kt` 的 `KEY_DIRECT_GROUP` 与 Dart `descriptorCapabilities`/`_advertisingCapabilityMask` 接线）实测 `lc=169 rc=169`（0x169 = 0x69 + 0x100）。`_canBootstrapDirect` 要求双方 `kCapDirectGroup` 且控制会话 `kind == 'gatt'`，满足后走**预配置组**（组名 + 口令经已校验的 GATT TLS 控制通道传递，不依赖 DNS-SD）。

### 8.2 预配置组时序（15:56:48 实测，trace `89a61afb`）
- 华为（发送方 `local=1`）经 GATT 控制通道下发 `Propose(direct)` → 接收方 Redmi（`local=2`）生成 `DIRECT-YL-<12>` 组名 + 43 字符口令并 `openDirectGroup(groupName, passphrase, groupOwner=true)` → `WifiP2pManager.createGroup`（`P2P-GROUP-STARTED p2p0 GO ssid="DIRECT-YL-..."`，GO 地址 192.168.49.1）。
- 发送方收到 `LinkParameters` 后 `openDirectGroup(..., groupOwner=false)` → `WifiP2pManager.connect`（WPA-PSK/CCMP，DHCP 拿到 192.168.49.x）。
- 双方 `networkName` 与 `isGroupOwner` 校验通过后进入 `completeGroupFormation`：GO 起 53318 `ServerSocket`，GC `Socket.connect(owner:53318)` 并 `network.bindSocket`；`onControlSocketReady` → `controlOpened(transportId, tlsClient)` + `linkReady`。
- 之后按既有控制/数据面流程：`Ready`/`Grant`/`BeginBind` → `phase=binding` → 接收方 `prepare-upload` 经 Direct 租约进入 → `phase=ready` → 用户接受 → 文件写入。

### 8.3 真机结果（Huawei `<huawei-serial>` 发送 → Redmi `<redmi-serial>` 接收）
- 发送：`/sdcard/Download/message.txt`（15 B，md5 `5c098b242933c34123819f2db522a912`）。
- 接收：`/sdcard/Download/message.txt`（15 B，md5 一致，mtime 保留为 2026-11-25 16:08，写入时间 2026-12-31 16:00:14）。
- 日志：接收端 `[HttpServerIsolate] Saving message.txt` → `Saved message.txt.` → `[ReceiveController] Received all files.`；两端 `NearbyTrace done ... reason=sessionCompleted`。
- 证据归档：`docs/nearby/evidence/android-two-device-2026-12-31/direct-verified-{huawei,redmi}-trace.txt` 及 `direct-verified-*.png`。

### 8.4 本轮修复
1. `NearbyDirect.kt` 健康检查/连接变化校验：此前 `requestConnectionInfo` 单次瞬时负结果即 `endPath(networkUnavailable)` 拆组（15:40 与 15:50 两次在 `ready` 后约 0.1–0.2 s 被误拆，直接导致华为 `cancelled`）。改为 `handlePathProbeResult`：连续 `HEALTH_FAILURE_THRESHOLD=2` 次负结果才结束路径，且 `groupOwnerAddress` 任一为空时不比较地址；同时输出 `NearbyDirect` 诊断日志。
2. 发送端 `files.isEmpty` 时 `_onTargetReady` 会 `_cancelTarget` 并发 `cancelled`，是 15:40/15:50 取消的直接原因（非组网问题）；验证前需先在发送页选中文件。
3. `nearby_runtime.dart` 的 `_maybeEndEntrance`：会话结束后 Rust 侧可能短暂仍持有刚关闭的非 LAN 租约/绑定，`entranceEnd` 返回 false 时此前只打印 `entranceEndRejected` 且不再重试，入口限制可能残留。现改为有界退避重试（`_maxEntranceEndAttempts=20`，复用 300 ms `_schedulePathRetry`），并接入 `_hasRetryablePathWork`。

### 8.5 验证
- Dart：`dart analyze`（nearby_runtime / nearby_coordinator / nearby_native_adapter / nearby_native_channel_adapter）无问题；`flutter test test/nearby test/nearby_runtime` 191 项全部通过。
- 真机：预配置 Direct 组建组 → 控制端口 53318 → TLS/绑定 → 传输 15 B 文件成功。
- 收尾：`app/build` 已删除（释放约 5.08 GB，D 剩余 54.2 GB）；`cargokit` 两个临时构建辅助文件已还原。