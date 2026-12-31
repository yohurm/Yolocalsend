# Nearby Dart 协调器（D1）

本目录实现 `docs/nearby/engineering-contract.md` 第 4 节的纯 Dart 状态机、模型、原生适配器接口与假适配器。不依赖 Flutter widget、`dart_mappable` 或代码生成；时间与随机源全部可注入。

## 文件

| 文件 | 内容 |
|---|---|
| `lib/model/nearby/nearby_types.dart` | 公开模型、常量、枚举、Base64URL/描述符/attemptId 无符号比较工具、手写 `toJson/fromJson` |
| `lib/src/nearby/nearby_runtime_events.dart` | `sealed class NearbyEvent` 与全部输入事件（文件头有完整清单） |
| `lib/src/nearby/nearby_effects.dart` | `sealed class NearbyEffect` 与全部副作用（文件头有完整清单与顺序约定） |
| `lib/src/nearby/nearby_coordinator.dart` | `NearbyCoordinator` 纯状态机 |
| `lib/src/nearby/nearby_native_adapter.dart` | `NearbyNativeAdapter` 抽象接口、通道/方法/事件/能力名常量、原生事件 map 解码 |
| `lib/src/nearby/fake_nearby_adapter.dart` | 内存假适配器（记录调用、注入原生事件） |
| `test/nearby/` | 107 个确定性测试（模型、通道解码、D1-D11/T2/T4/T6 纯逻辑、乱序重放、R1–R8/F01/F03/F08–F14/F17 复审回归） |

`lib/isolate.dart` 的 re-export 属于 I1 作用域，I1 可直接 import 这些文件或补充导出。

## 公开 API

```dart
NearbyCoordinator({
  required int localRoles,                 // kRoleSend | kRoleReceive 非空组合
  required int localCapabilities,          // kCap* 位组合（保留位自动清零）
  required Set<NearbyPath> availablePaths, // 本机当前可用的数据路径
  Random? random,                          // 默认 Random.secure()
  bool Function(String fingerprint)? isRememberedFingerprint,
  String? Function(String candidateId)? rememberedFingerprintFor, // 已记住设备的期望指纹
  Set<String> rememberedFingerprints = const {},
  bool allowBackgroundAdvertising = false, // 前台切后台时是否保留广播
  int scanWindowMs = 15000,
  int advertisingWindowMs = 120000,
  int releaseTimeoutMs = kNearbyReleaseTimeoutMs, // 默认 5000ms（F08/F13）
});

NearbySnapshot get snapshot;
List<NearbyEffect> apply(NearbyEvent event, int nowMs);
List<NearbyEffect> tick(int nowMs); // 只处理到期定时器/观察过期
```

- `nowMs` 为调用方单调时钟。每次 `apply` 先处理到期的扫描/广播/观察/尝试超时，再处理事件。
- 返回的 `List<NearbyEffect>` 顺序就是执行顺序；协调器不做任何 I/O。
- `snapshot` 每次返回新副本；`NearbySnapshot.candidates` 与列表字段不可变。

### 模型补充（additive，不改冻结字段）

- `NearbyAttempt` 追加：`failure`、`localRole`（本机传输方向 `kRoleSend/kRoleReceive`）、`pathOrder`、`triedPaths`、`pathFailures`、`bindingLocked`、`targetCommitted`、`controlTransportId`、`lanReachable/lanHost/lanPort/lanNetworkGeneration`（本次尝试专属，禁止跨尝试复用）、`waitingForRelease/confirmDeadlineMs/pathDeadlineMs/releaseDeadlineMs`。
- `NearbyCandidate` 追加：`lanReachable`、`lanHost`、`lanPort`、`lanNetworkGeneration`（由 `LanReachabilityEvent` 设置；入站候选 id 为空时按 attemptId/peerFingerprint 匹配尝试）。
- `NearbySnapshot` 追加：`releasePending`、`releaseUnconfirmed`、`pendingReleaseHandles`（F08/F13 释放可见性；`restrictedEntrance` 在未确认释放期间保持 `true`）。
- `NearbyFailure` 追加 `networkUnavailable`；`isTerminal` 标记 `identityMismatch / permissionDenied / protocolError`。
- `NearbySnapshot.target` 为唯一已提交目标；`leaseId` 对 LAN 目标为 `''`（LAN 不使用直连租约）。
- `NearbyDescriptor` 构造时自动掩去能力保留位；解码时长度/版本/角色非法抛 `FormatException`，`tryDecode` 返回 `null`。
- 常量追加 `kNearbyReleaseTimeoutMs = 5000`。

## 状态图

```mermaid
stateDiagram-v2
    [*] --> Searching
    Searching --> Candidate: ObservationReceived(当前代次)
    Candidate --> Searching: 30s过期 / ObservationLost移除全部观察
    Candidate --> Control: SelectCandidate (attemptId, pathOrder)
    Control --> Verifying: ControlConnected(未知证书)
    Control --> Linking: ControlConnected(已记住且匹配) + 本地Confirm
    Verifying --> Linking: UserVerification接受 + PeerConfirmed 双方确认
    Verifying --> Failed: 拒绝 / 90s超时 / PeerRejected / TrustRevoked
    Linking --> Linking: Propose → Accept → OpenPath → LinkReady/Ready → Grant → BeginBind
    Linking --> Linking: 绑定前失败 → Abort + ReleasePath → 等 PathReleased → 下一路径
    Linking --> Binding: 发出 BeginBind / BindStarted / PrepareStarted（锁定路径）
    Linking --> Failed: 所有路径失败（具体NearbyFailure） / 协议错误 / 权限撤销
    Binding --> Ready: BindSucceeded → CommitTarget（每尝试仅一次）
    Binding --> Binding: 绑定响应丢失 → QueryBindResult（同路径同租约仅一次）
    Binding --> Failed: 绑定失败/第二次丢失/60s超时/锁定后断链（不换路）
    Ready --> Searching: Cancel / SessionCompleted / 断链 → 释放资源
    Failed --> Searching: 尝试结束，保留候选列表
```

### 搜索与广播

- `SearchRequestedEvent`：`generation += 1`；旧窗口有 `StopScanEffect(oldGen, 'refresh')`，前台发 `StartScanEffect(newGen, deadline=now+15s)`。旧代次的 `ObservationReceivedEvent` / `RawObservationReceivedEvent` / `ObservationLostEvent` 一律无效；窗口过期后同代次观察也无效。
- `AdvertisingRequestedEvent`：默认 120 s，生成新 `rid`/描述符；已有窗口先 `StopAdvertisingEffect('refresh', rotateRid: true)`。到期/`AdvertisingStoppedEvent` 发 `StopAdvertisingEffect(rotateRid: true)` 并清空 `advertisingRid`；下次开启必用新 `rid`。
- 活动会话不依赖扫描/广播窗口；窗口到期或 `ForegroundChangedEvent(false)` 不会取消/释放活动尝试或已提交目标。
- `ForegroundChangedEvent(false)`：停止扫描（记为暂停并保留截止时间），默认也停止广播；尝试继续计时与推进。回到前台且窗口未过期时以剩余时长重启同一 `rid`/同一扫描代次。`allowBackgroundAdvertising: true` 时后台保留广播。
- 观察：按 `(source, sourceHandle)` 刷新 `lastSeenMs=nowMs`；30 s 到期移除；`ObservationLostEvent` 立即移除该来源。候选按 `(version, rid, roles, capabilities, displayName)` 分组，一致才合并，否则拆开；组内没有观察即删除候选。损坏描述符字节直接丢弃。BLE 观察不会改变 LAN 路径或任何扫描行为（LAN 由 runtime 独立处理）。

### 路径次序与能力

固定次序：`lan → aware → direct → appleP2p → hotspot`，并同时满足 `availablePaths` 与双方能力交集：

- `lan`：`candidate.lanReachable && availablePaths.contains(lan)`。
- `aware`：双方都具有 `kCapAwareControl | kCapAwareData`。
- `direct`：双方都具有 `kCapDirect`。
- `appleP2p`：双方都具有 `kCapAppleP2p`。
- `hotspot`：一端 `kCapHostHotspot` 且另一端 `kCapJoinHotspot`。

控制通道按 `bleGatt → awareMessage → directTcp → managedStream` 取共同能力交集；为空时选候选直接 `AttemptFailedEffect(unsupported)`。

### 路径协商与锁定

- 选择候选生成新 16 字节 `attemptId`；同一时刻只有一个活动尝试；再次选择会先按取消流程处理旧尝试。
- 发送端确认完成后从路径序列取第一条未尝试路径发 `Propose`，`pathEpoch` 从 0 起、每换一条加 1；每条路径最多一次。
- 接收端收到 `Propose` 检查本机路径序列；可用则 `Accept` + `OpenPathEffect`，不可用则 `Unavailable`。
- 任一路径失败且尚未绑定/准备：先发 `Abort`，再对本次句柄发 `ReleasePathEffect`；按 `pathEpoch` 记录 `localReleased`、`peerReleased`、`peerHadResource`（F14）。发送端只有在本地 `PathReleasedEvent` 已确认且（收到对端 `ReleasedReceivedEvent` 或失败发生在对端尚未申请/接受资源之前）才推进**一次**下一条路径；等待期间到达的 `ReleasedReceivedEvent` 会被记录。等待有绝对 `releaseTimeoutMs`（默认 5 s）：到期未确认则 `AttemptFailedEffect(timeout)`、保留 `restrictedEntrance=true` 与未确认释放记录，阻止新的非 LAN 尝试（LAN 仍可用），直到迟到的 `PathReleasedEvent`/`ReleasedReceivedEvent` 清理记录后才发 `EndEntranceRestrictionEffect`。若该路径从未打开句柄（如收到 `Unavailable`），直接推进。若没有下一条，用 `pathFailures` 的最后具体失败结束（若无则 `noSharedPath`）。
- `LinkReadyEvent` 只在 `pathHandle` 与当前路径匹配时生效，否则只产生一个针对该旧句柄的 `ReleasePathEffect(reason: 'stale')`，不会碰新租约。
- `PathReadyEvent`/`LinkReadyEvent` 各发一次 `Ready`；发送端 `LinkReady + Grant` 触发一次 `BeginBindEffect`；接收端 `both Ready` 生成 32 字节票据并发一次 `Grant`。
- `BeginBindEffect` / `BindStartedEvent` / `PrepareStartedEvent` 任一发生即 `bindingLocked = true`，此后路径失败直接终止（`bindFailed`/具体终态失败），**绝不换路**。
- `BindSucceededEvent`（含查询成功）需要已验证 `peerFingerprint` 与非空 `leaseId`，生成并只提交一次 `CommitTargetEffect`；重复 `LinkReady/PathReady/Grant/BindSucceeded` 不产生第二个提交目标。
- `BindResultLostEvent` 或 `BindFailedEvent(responseLost: true)`：提交绑定前、同路径同租约仅允许一次 `QueryBindResultEffect`；第二次丢失/查询失败/显式绑定失败都终止且不换路。
- 方向校验（违反即 `protocolError` 终止）：`Propose` 仅由发送端发出（接收端处理）；`Accept/Unavailable` 仅由接收端发出；`Grant` 仅由接收端发出；`LinkParameters` 仅由 Aware 发布端（接收端）或热点主机端发出（两端都可建热点时接收端优先）；`Ready/Abort/Released` 双向允许。核验与双方 Confirm 未完成前，所有路径/参数/绑定/票据事件都被忽略。

### 核验与信任

- `ControlConnectedEvent(peerFingerprint)`：
  - `rememberedFingerprintFor(candidateId)` 非空且不等于实际指纹 → 直接 `identityMismatch` 终止（`Reject` + 清理，不换路）。
  - 指纹在 `rememberedFingerprints` / `isRememberedFingerprint` / 期望指纹中 → `rememberedPeer=true`、直接 `Confirm`、`linking`（仍需远端 `PeerConfirmedEvent` 才开始 Propose）。
  - 否则进入 `verifying`，发 `RequestUserVerificationEffect`，等待 `UserVerificationResultEvent`（90 s 超时发 `Reject(timeout)`）。
- `UserVerificationResultEvent(accepted: true, remember: true)` → `RememberPeerEffect`；受理时只发 `Confirm`，不发送任何路径参数/清单/PIN/票据。
- `TrustRevokedEvent` → `ForgetRememberedPeerEffect`，移除本机记忆；若活动尝试正使用该指纹则以 `identityMismatch` 清理。之后同指纹/新证书都重新需要用户核验。
- 接收端 `IncomingAttemptEvent` 创建 `localRole=kRoleReceive` 的尝试；活动尝试已存在时直接 `RejectIncomingAttemptEffect(busy)`。

### 两端同时选择与忙

- `PeerAttemptObservedEvent(peerAttemptId, peerFingerprint, initiatedByPeer)`：未核验时先排队，核验完成后处理。
  - 指纹与已核验对端相同：调用 `compareNearbyAttemptIds` 按无符号字节序比较；较小者继续，较大者 `_yieldAttempt`：发 `YieldToPeerEffect` + `Abort(busy)` + 仅释放自己的句柄/租约 + 关自己的控制 + `AttemptFailed(busy)`，不提交目标、不释放胜出方资源。
  - 指纹不同且 `initiatedByPeer`：只回 `RejectIncomingAttemptEffect(busy)`，当前尝试不受影响。
- 已提交目标后不再因为并发事件让出/释放。

### 取消、断链与权限

- `CancelAttemptEvent(attemptId?)`：任意阶段按顺序发出 `BeginCancelEffect` →（已提交时）`CancelTransferEffect(target, leaseId)` → `SendControlEffect(Abort, cancelled)`（有控制时）→ `ReleasePathEffect`（有句柄/租约时）→ `CloseControlEffect` → `AttemptFailedEffect(cancelled)`。等待释放回执期间 `restrictedEntrance` 保持 `true`，收到对应 `PathReleasedEvent` 才清除。携带不匹配 `attemptId` 的迟到取消被忽略。
- `ControlDisconnectedEvent`：绑定/提交目标前以 `networkUnavailable`（或给定类别）失败并释放；`targetCommitted` 后只清理控制会话（`controlTransportId=null`），不再 `AttemptFailed`/`ReleasePath`/清空 target（F11/R6）。迟到/旧 `transportId` 或旧 `attemptId` 的断链不影响新尝试。
- `PermissionRevokedEvent(lostCapabilities / capabilityNames)`：清对应能力位、发 `CapabilitiesUpdatedEffect`；当前路径不再满足能力交集或没有任何路径/控制通道时，以 `permissionDenied` 终止并清理，不换路。能力名到能力位映射：`gattClient/gattServer/bleScan/bleAdvertise → kCapGattControl`，`awareControl → kCapAwareControl`，`awareData → kCapAwareData`，`direct/appleP2p/hostHotspot/joinHotspot/managedStream` 各自对应。
- `TrustRevokedEvent`、`SessionCompletedEvent` 见上；`SessionCompletedEvent` 发 `ReleasePathEffect(reason: 'completed')` + `CloseControlEffect`，清目标但保留尝试为 `ready` 终态。

### 超时（单调毫秒）

| 截止 | 触发 | 结果 |
|---|---|---|
| 15000 | `SearchRequestedEvent` | `StopScanEffect('expired')`，窗口关闭；候选按 30 s 观察 TTL 继续过期 |
| 120000 | `AdvertisingRequestedEvent` | `StopAdvertisingEffect('expired', rotateRid: true)` |
| 30000 | 每条观察 `lastSeenMs` | 移除观察；候选无观察时删除 |
| 20000 | 选择候选后未 `ControlConnected` | `AttemptFailed(timeout)`，清理控制 |
| 90000 | 进入 `verifying`（或已记住直连确认）后对端未确认；本机确认不清除期限 | `Reject(timeout)` + `CloseControl` + `AttemptFailed(timeout)`（双方确认或失败才清截止） |
| 20000 | 发出 Propose 即设置（不依赖 `linkOpenRequested`）；未绑定且未提交 | 绑定前：`Abort(timeout)` + 释放 → 等回执后换路/具体失败；绑定后：终止不换路 |
| +60000 | 每条路径仅一次 `SystemAuthorizationShownEvent` | 延长该路径截止一次（系统授权框） |
| 60000 | Grant 票据 / 未绑定绑定 / 绑定响应 | 终止 `timeout` 并清理；绑定响应丢失查询只允许一次 |
| 5000（可配置） | 进入释放等待后未收到本地 `PathReleasedEvent` 或所需对端 `ReleasedReceivedEvent` | 业务尝试 `AttemptFailed(timeout)`，保留 `restrictedEntrance=true` 与未确认释放记录；新非 LAN 尝试返回忙，LAN 仍可用；迟到确认后清记录并 End |

### F01 入口限制、F09 仲裁、F10 可见门控、F12 LAN、F17 生命周期

- **F01**：新增 `BeginEntranceRestrictionEffect{reason}` / `EndEntranceRestrictionEffect{reason}`。触发：`ConnectControlEffect.transports` 含 `directTcp` 前；`StartAdvertisingEffect` 前且本地能力含 `kCapDirect|kCapHostHotspot|kCapJoinHotspot`；任何非 LAN `OpenPathEffect` 前。触发时 `snapshot.restrictedEntrance` 立即为 `true`。仅当无活跃尝试、无待释放/未确认路径、且广告不需要维持限制时才发一次 End。`EntranceRestrictionFailedEvent{failure}` 终止活动尝试、撤销需要限制的广告、记录 `lastFailure`，并复位以允许新尝试重新发 Begin。
- **F10**：`IncomingAttemptEvent` 仅在 `advertising==true && nowMs < advertiseDeadlineMs && (localRoles & kRoleReceive)!=0 && event.rid == advertisingRid` 时受理；否则发 `RejectIncomingAttemptEffect`（不登记 attempt）。已核验/已提交会话不受广告到期或 `ForegroundChanged(false)` 影响。
- **F09**：活动尝试存在时的入站 `IncomingAttemptEvent` 先进入待仲裁队列，不立即 Reject。`IncomingAttemptEvent.peerFingerprint?` 或随后的 `PeerAttemptObservedEvent(peerAttemptId, peerFingerprint, initiatedByPeer)` 提供身份后：
  - 不同证书（第三方）→ `RejectIncomingAttemptEffect(remoteAttemptId, busy)`；
  - 同证书且本机 attemptId 较小 → 忽略对端尝试，不发 Reject/Close，保留本机尝试与共享连接；
  - 同证书且对端 attemptId 较小 → 释放本机较输尝试独占资源（`Abort(busy)`、`ReleasePathEffect(yielded)`、仅旧控制会话的 `CloseControlEffect`），新活动尝试接管对端 ID：`localRole=kRoleReceive`、`candidateId/rid/remoteRoles/remoteCapabilities/controlTransportId/peerFingerprint` 来自入站，保留本地候选/文件选择；发出 `YieldToPeerEffect(attemptId: 旧ID, winningAttemptId: 对端ID, candidateId, rid, remoteRoles, remoteCapabilities, controlTransportId, peerFingerprint)` 供运行时执行接管。不关闭胜出连接，不发旧尝试的 `AttemptFailed`。旧尝试的 UI 核验/取消事件 ID 通过别名映射到接管后的活动尝试。
- **F12**：`LanReachabilityEvent{candidateId?, attemptId?, peerFingerprint?, reachable, host?, port?, networkGeneration?}` 按 `attemptId → candidateId → peerFingerprint` 匹配活跃尝试（入站 `candidateId==''` 用 attemptId/peerFingerprint 生效）。成功记录 host(含 scope)/port/networkGeneration 到 attempt（`NearbyAttempt.lanHost/lanPort/lanNetworkGeneration`）；失败清空；`networkGeneration` 变化使旧结果失效并重算路径；新尝试不复用旧结果。发送端 `_advancePath(lan)` 用已验证端点写 `NearbySessionTarget.remoteHost/remotePort` 并在提交目标时发 `SendControlEffect(type: ready, path: NearbyPath.lan, pathEpoch)`。接收端收到 `PathReadyEvent(path==NearbyPath.lan)`（即使没有本地 lanReachable 标志，候选路径顺序为空也等待）直接提交 `NearbySessionTarget(path:lan, localRole:kRoleReceive, leaseId:'', remoteHost:null, remotePort:null, ...)` 并发 `CloseControlEffect`；不发送 Propose，`CommitTargetEffect` 每 attempt 至多一次。
- **F17/F03**：环境/权限/不可用/超时类 `LinkFailedEvent` 在绑定前作为可重试路径失败进入下一路径（`protocolError` 与 `identityMismatch` 终止）；`ScanStartFailedEvent{generation, failure}` 仅对当前扫描代次生效并清扫描窗口/记录失败；`AdvertisingStartFailedEvent{failure}` 清广告状态并记录失败。广播轮换/到期与 `ForegroundChanged(false)` 不影响活动尝试或已提交目标。

## 事件与效果完整清单

`nearby_runtime_events.dart` 与 `nearby_effects.dart` 文件头按类别列出了每个 `NearbyEvent` / `NearbyEffect` 名称与含义。核心对应：

| 事件类别 | 主要事件 | 产生效果 |
|---|---|---|
| 窗口 | `SearchRequestedEvent`、`SearchStoppedEvent`、`AdvertisingRequestedEvent`、`AdvertisingStoppedEvent`、`ForegroundChangedEvent`、`TickEvent` | `StartScanEffect`、`StopScanEffect`、`StartAdvertisingEffect`、`StopAdvertisingEffect` |
| 观察 | `ObservationReceivedEvent`、`RawObservationReceivedEvent`、`ObservationLostEvent`、`LanReachabilityEvent` | 仅更新快照/候选（无副作用） |
| 能力 | `LocalCapabilitiesChangedEvent`、`PermissionRevokedEvent` | `CapabilitiesUpdatedEffect`、可能的 `StopScanEffect`/`StopAdvertisingEffect`/`AttemptFailedEffect` |
| 选择/核验 | `SelectCandidateEvent`、`IncomingAttemptEvent`、`ControlConnectedEvent`、`UserVerificationResultEvent`、`PeerConfirmedEvent`、`PeerRejectedEvent`、`TrustRevokedEvent`、`PeerAttemptObservedEvent` | `ConnectControlEffect`、`RequestUserVerificationEffect`、`SendControlEffect(Confirm/Reject)`、`RememberPeerEffect`、`ForgetRememberedPeerEffect`、`YieldToPeerEffect`、`RejectIncomingAttemptEffect`、`AttemptFailedEffect` |
| 协商 | `PathProposedEvent`、`PathAcceptedEvent`、`PathUnavailableEvent`、`LinkParametersReceivedEvent`、`PathReadyEvent`、`PathGrantedEvent`、`PathAbortedEvent`、`ReleasedReceivedEvent` | `SendControlEffect(Accept/Unavailable/Ready/Grant/Abort/Released)`、`OpenPathEffect`、`ReleasePathEffect`、`BeginBindEffect`、`CommitTargetEffect` |
| 本地链路 | `LinkReadyEvent`、`LinkFailedEvent`、`PathReleasedEvent`、`SystemAuthorizationShownEvent`、`BindStartedEvent`、`BindSucceededEvent`、`BindFailedEvent`、`BindResultLostEvent`、`BindQueryFailedEvent`、`PrepareStartedEvent`、`SessionCompletedEvent`、`ControlDisconnectedEvent`、`CancelAttemptEvent` | `OpenPathEffect`、`ReleasePathEffect`、`BeginBindEffect`、`QueryBindResultEffect`、`CommitTargetEffect`、`BeginCancelEffect`、`CancelTransferEffect`、`CloseControlEffect`、`AttemptFailedEffect` |

新增事件：`EntranceRestrictionFailedEvent`、`ScanStartFailedEvent`、`AdvertisingStartFailedEvent`；扩展事件：`LanReachabilityEvent`、`IncomingAttemptEvent.peerFingerprint`、`PathReleasedEvent.leaseId/path`。

新增效果：`BeginEntranceRestrictionEffect`、`EndEntranceRestrictionEffect`；扩展效果：`YieldToPeerEffect`（adoption 字段）。

### 给 I1 的 F09/F01/F12 事件顺序要求

1. 入站控制 Hello（TLS 握手与证书指纹已获得）：依次 apply `IncomingAttemptEvent(attemptId, rid, remoteRoles, remoteCapabilities, controlTransportId, peerFingerprint: 可传可选指纹)` → `ControlConnectedEvent(attemptId, peerFingerprint, transportId)` → `PeerCapabilitiesUpdatedEvent` → `PeerAttemptObservedEvent(peerAttemptId: hello.attemptId, peerFingerprint: fp, initiatedByPeer: true)`。活动尝试存在时协调器在 PeerAttemptObserved/指纹齐全前不会 Reject。
2. 处理 `YieldToPeerEffect(attemptId, winningAttemptId, controlTransportId, ...)`：停止旧 attemptId 的本地待处理控制/路径（协调器已同时给出旧 Abort/ReleasePath/CloseControl 仅针对旧资源），保留本地文件选择，把 `_controlsByAttempt[winningAttemptId]`（Hello 时已映射的入站控制会话）作为当前接收尝试继续收/发控制消息；不要为此发 `CancelAttemptEvent` 或本地失败通知。若本机 ID 较小（协调器无 Yield/Reject/Close），忽略对端入站尝试即可。
3. 第三方拒绝：`RejectIncomingAttemptEffect(remoteAttemptId, busy)` 在该入站控制会话发送 Reject 并关闭。
4. F01：执行 `BeginEntranceRestrictionEffect` 调 `nearbyEntranceBegin(excludedIps: 当前活动/待释放路径的 localAddresses/interfaceName IP)`；失败则发 `EntranceRestrictionFailedEvent` 且不得继续建链。仅在 `EndEntranceRestrictionEffect` 且全部路径已确认关闭/租约释放后调 `nearbyEntranceEnd(gen)`。
5. F12：`LanReachabilityEvent` 必须带 attemptId（首选）/candidateId/peerFingerprint 与 `host(含 scope)`、`port`、`networkGeneration`；`PathReleasedEvent` 带 `pathHandle`、`attemptId`、`pathEpoch`（有则 `leaseId`）。收到发送端 `PathReady(path=lan)` 后接收端协调器自动提交 LAN 目标并关闭控制。

## 给 I1（isolate runtime / 宿主）的调用示例

```dart
final coordinator = NearbyCoordinator(
  localRoles: syncState.roles,
  localCapabilities: descriptorCapabilities,
  availablePaths: runtimeAvailablePaths,
  isRememberedFingerprint: trustStore.isRemembered,
  rememberedFingerprintFor: (candidateId) => trustStore.expectedForCandidate(candidateId),
);

var lastNowMs = 0;
int monotonicMs() => ...; // Stopwatch/单调时钟

void onRuntimeEvent(NearbyEvent event) {
  final now = monotonicMs();
  final effects = coordinator.apply(event, now);
  executeInOrder(effects);
  publishSnapshot(coordinator.snapshot);
}

// 定时器：按最近截止时间调用 tick 或周期 ~100ms 调用
Timer.periodic(const Duration(milliseconds: 100), (_) {
  final now = monotonicMs();
  final effects = coordinator.tick(now);
  executeInOrder(effects);
  publishSnapshot(coordinator.snapshot);
});
```

执行效果示例（顺序执行，不要并行）：

```dart
for (final effect in effects) {
  switch (effect) {
    case StartScanEffect(:final generation, :final durationMs, :final ble, :final aware, :final direct):
      currentScanGeneration[transportId] = generation; // 观察事件必须带此代次
      await adapter.startScan(durationMs: durationMs, ble: ble, aware: aware, direct: direct || effect.appleP2p);
    case StopScanEffect():
      await adapter.stopScan();
    case StartAdvertisingEffect(:final rid, :final descriptor, :final roles, :final capabilities, :final durationMs):
      await adapter.startAdvertising(
        rid: rid,
        descriptor: descriptor.encode(),
        roles: roles,
        capabilities: capabilities,
        durationMs: durationMs,
      );
    case StopAdvertisingEffect():
      await adapter.stopAdvertising();
    case ConnectControlEffect(:final attemptId, :final transports, :final sourceHandles):
      // 按 transports 顺序尝试 connectControl，记录 transportId -> attemptId 映射，
      // 随后把 Rust 控制设备证书验证得到的指纹通过 ControlConnectedEvent 送回协调器。
      ...
    case SendControlEffect(:final attemptId, :final type, :final path, :final pathEpoch, :final failure, :final ticket, :final expiresInMs):
      // 调用 Rust nearby_control_send，seq 由 Rust 分配；本地 LinkParameters/Ready 的系统端口由 runtime 补全。
      // Confirm/Reject 由 UI/信任回调驱动；Propose/Accept/Unavailable/Grant/Abort/Released 按 type 填字段。
      ...
    case OpenPathEffect(:final attemptId, :final path, :final pathEpoch, :final pathHandle, :final localRole):
      // Aware: openAwarePath（先由 LinkParameters 拿到口令）；Direct: openDirectGroup；
      // Hotspot: 主机端 startHotspot、加入端 joinHotspot；Apple: openManagedStream。
      // 原生 linkReady/linkFailed 回来时补上 attemptId、pathEpoch、leaseId（Rust 租约登记结果）再 apply。
      ...
    case BeginBindEffect(:final attemptId, :final path, :final pathEpoch, :final pathHandle, :final leaseId, :final ticket):
      // 调用直连 bind 客户端（Rust）；发出即视为锁定；结果回来 BindSucceededEvent / BindFailedEvent / BindResultLostEvent。
      ...
    case QueryBindResultEffect(:final attemptId, :final pathEpoch, :final leaseId):
      // 在同一路径同一租约重查一次，不得换路重发。
      ...
    case ReleasePathEffect(:final pathHandle, :final leaseId):
      await adapter.closePath(pathHandle: pathHandle ?? '');
      // Rust 释放租约并确认接口消失后，向协调器 apply(PathReleasedEvent(pathHandle: pathHandle))
      ...
    case CommitTargetEffect(:final target):
      // 唯一一次 startSession：把 target 透传给 parent/发送服务（T1）。
      ...
    case CancelTransferEffect(:final target):
      // 在原会话/原租约内停止上传并发送 v2 cancel。
      ...
    case RequestUserVerificationEffect(:final attemptId, :final peerFingerprint):
      // 显示现有核验页图标序列（由证书 DER 得到）；用户选择后 apply UserVerificationResultEvent。
      ...
    case RememberPeerEffect(:final peerFingerprint):
      // 用户显式“记住此设备”：写入信任存储（仅指纹+确认时间+可选名称）。
      ...
    case AttemptFailedEffect(:final failure):
      // 渲染具体失败原因；保存文件/等待等业务由 U1/T1 处理。
      ...
    // 其余效果：BeginCancelEffect/CancelTransferEffect/CloseControlEffect/YieldToPeerEffect/
    // RejectIncomingAttemptEffect/CapabilitiesUpdatedEffect/ForgetRememberedPeerEffect/CommitTargetEffect...
  }
}
```

原生事件到协调器事件的映射要点：

| 原生/上层来源 | 协调器事件 |
|---|---|
| `observation{source, sourceHandle, descriptor(20B), displayName?, rssi?}` | 当前扫描代次 + `RawObservationReceivedEvent(generation, ...)`（损坏字节自动丢弃）或先 `tryDecode` 再 `ObservationReceivedEvent` |
| `observationLost` | `ObservationLostEvent(当前扫描代次, ...)` |
| `capabilitiesChanged` / 权限回调 | `PermissionRevokedEvent(capabilityNames: [...])`、`LocalCapabilitiesChangedEvent`；重新计算 `availablePaths` |
| `controlOpened`/Rust `control_handshake{peerFingerprint}` | `ControlConnectedEvent(attemptId, peerFingerprint, transportId)` |
| Rust `control_message` | 按 `type` 映射到 `PeerConfirmedEvent` / `PeerRejectedEvent` / `PathProposedEvent` / `PathAcceptedEvent` / `PathUnavailableEvent` / `LinkParametersReceivedEvent` / `PathReadyEvent` / `PathGrantedEvent` / `PathAbortedEvent` / `ReleasedReceivedEvent`；`Hello` 能力通过 `PeerCapabilitiesUpdatedEvent` |
| `controlClosed` / 控制流失效 | `ControlDisconnectedEvent(attemptId, transportId, failure)` |
| `linkReady{pathHandle,kind,host?,port?,...}` | 绑定本地尝试 ID/epoch/leaseId 后 `LinkReadyEvent(...)`；若尝试已取消/已换路，直接按返回的 `ReleasePathEffect` 释放该句柄 |
| `linkFailed` | `LinkFailedEvent(pathHandle, path, pathEpoch, failure: NearbyFailure.parse(reason))` |
| `pathClosed` / Rust 租约释放确认 | `PathReleasedEvent(pathHandle)` |
| Rust bind 结果 | `BindStartedEvent`（发出）、`BindSucceededEvent(leaseId, endpoints, expiresAtMs)`、`BindFailedEvent` / `BindResultLostEvent`；成功响应重复到达也只会有一个 `CommitTargetEffect` |
| 系统授权框 | `SystemAuthorizationShownEvent`（每路径一次） |
| 上传/接收会话开始/结束 | `PrepareStartedEvent`、`SessionCompletedEvent` |
| 取消 | `CancelAttemptEvent(attemptId)`（携带当前尝试 ID，迟到的旧取消不会影响新尝试） |

## 给 T1（发送/接收传输）的接入说明

1. 只从 `snapshot.target` 读取已提交目标（`NearbySessionTarget`），不要再从候选拼端点；`leaseId` 原样贯穿 `startSession`、准备、上传、重试和取消；`peerFingerprint` 用于连接池隔离。LAN 目标 `leaseId == ''` 并沿用原有 LAN 规则。
2. 发出 `prepare-upload` 前 apply `PrepareStartedEvent(attemptId)`，此后路径锁定。上传/接收结束 apply `SessionCompletedEvent(attemptId)`；断链 apply `ControlDisconnectedEvent`；用户取消 apply `CancelAttemptEvent(attemptId)`。
3. 信任存储：实现 `isRememberedFingerprint` / `rememberedFingerprintFor`，执行 `RememberPeerEffect` / `ForgetRememberedPeerEffect`，并在撤销信任/证书重置时 apply `TrustRevokedEvent(fingerprint)`。未核验指纹不得写入目标或收藏。
4. 候选列表与 `Device` 清单完全分离：禁止写入 `Device.ip` 或 `RegisterDeviceAction`；只有 `CommitTargetEffect` 才产生可用于传输的目标。

## 给 U1（Flutter UI）的接入说明

- 只读 `NearbySnapshot`：`generation/scanDeadlineMs/advertiseDeadlineMs/nowMs/advertising/advertisingRid/restrictedEntrance` 用于倒计时与状态；`candidates` 渲染设备卡（`displayName ?? marker`，`marker` 为 `rid` 末 2 字节大写 hex）；`attempt.phase/failure`、`target`、`lastFailure` 渲染连接/失败/成功。
- 操作：进入发送页/刷新 → `SearchRequestedEvent`；接收页可见窗口 → `AdvertisingRequestedEvent` / `AdvertisingStoppedEvent`；可见窗倒计时结束由 coordinator 自动轮换 `rid` 并停止广播。
- 用户选设备 → `SelectCandidateEvent(candidateId)`；收到 `RequestUserVerificationEffect` 后展示核验页 → 用户确认/拒绝 → `UserVerificationResultEvent(attemptId, accepted, remember)`；取消 → `CancelAttemptEvent(attemptId)`；前后台切换 → `ForegroundChangedEvent(foreground)`；权限被撤销 → `PermissionRevokedEvent`。
- 核验前 UI 不展示真实别名/文件清单/入网参数；核验通过后才展示真实别名。失败后保留已选文件，由用户主动重试（重新选择候选）。
- 无共同路径/权限不足等具体原因直接使用 `NearbyFailure.wireName`（走 Slang i18n 映射文案，不在 UI 硬编码英文）。

## 与契约的补充说明

- `StartScanEffect.appleP2p` 单独给出；契约通道 `startScan` 只列 `ble/aware/direct`，I1 可按平台把 `appleP2p` 合并进 `direct` 或忽略（Apple 平台 BLE/Bonjour 独立控制）。
- `NearbyNativeLinkReadyEvent` 携带 `networkRef` 字符串，`LinkReadyEvent.leaseId` 由 runtime 在 Rust 登记租约后填入；协调器要求非 LAN 目标在 `BindSucceededEvent` 时具备非空 `leaseId`。
- 接收端在本地 `BindStartedEvent` 前 `bindingLocked` 为 false（允许在发送端发出绑定前换路）；`BeginBindEffect`/`BindStartedEvent`/`PrepareStartedEvent` 之后锁定。
- 协调器在 `Grant` 上生成 32 字节票据（43 字符无填充 Base64URL），票据只出现在 `SendControlEffect.ticket` 与 `BeginBindEffect.ticket` 中，不进入公开快照/日志。
