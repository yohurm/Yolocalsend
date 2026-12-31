# 附近发现与离线直传：工程接口契约（实现冻结版）

本文件把 [README.md](README.md) 与 [implementation.md](implementation.md) 落到可并行开发的模块边界。所有子代理必须遵守本文件的命名、字段、通道协议与文件归属；发现规范缺漏时以 README/implementation 为准，并在交付说明中列出。

## 0. 文件归属（写作用域）

| 工作包 | 独占写作用域 | 说明 |
|---|---|---|
| R1 `nearby-protocol` | `packages/core/src/nearby/{descriptor,wire,datagram,grant,lease,bind,admission}.rs`、`packages/core/tests/nearby_*.rs` | 纯逻辑 Rust 模块 + 单测/集成测试；不得改 `mod.rs`、`lib.rs`、其他 core 文件 |
| R2 `nearby-net` | `packages/core/src/nearby/{control,direct}.rs`、`packages/core/src/http/**`、`packages/core/Cargo.toml`、`packages/localsend_isolates/rust/**`、`packages/localsend_isolates/lib/rust/**` | TLS 控制会话、直连 HTTP、服务端入口、插件 FFI 与 FRB 生成 |
| D1 `dart-coordinator` | `packages/localsend_isolates/lib/model/nearby/**`、`packages/localsend_isolates/lib/src/nearby/**`、`packages/localsend_isolates/test/nearby/**` | 纯 Dart 状态机、模型、抽象适配器、假适配器、确定性测试 |
| I1 `isolate-runtime` | `packages/localsend_isolates/lib/src/isolate/**`、`packages/localsend_isolates/lib/src/task/**`、`packages/localsend_isolates/lib/util/nearby*.dart`、`packages/localsend_isolates/lib/isolate.dart`、`packages/localsend_isolates/lib/model/device.dart`（仅加字段） | 父/子 isolate 任务、原生通道适配器、协调器宿主、上传/服务端事件透传 |
| U1 `flutter-ui` | `app/lib/model/state/nearby*`、`app/lib/provider/network/nearby_*`、`app/lib/pages/nearby*`、`app/lib/widget/nearby*`、`app/lib/pages/tabs/{send_tab,receive_tab,send_tab_vm}.dart`、`app/assets/i18n/*`、`app/test/**/nearby*` | 附近候选渲染、可见倒计时、核验页、i18n |
| T1 `app-transfer` | `app/lib/provider/network/send_provider.dart`、`app/lib/provider/network/server/**`、`app/lib/provider/http_provider.dart`、`app/lib/provider/network/scan_facade.dart`、`app/lib/provider/network/nearby_devices_provider.dart`、`app/lib/provider/persistence_provider.dart`、`app/lib/model/state/send/**`、`app/lib/model/persistence/**` | 发送目标贯穿、直连请求执行、接收入口策略、记住设备存储 |
| N1 `android-native` | `app/android/app/src/main/kotlin/org/localsend/localsend_app/nearby/**`、`MainActivity.kt`（仅注册通道）、`AndroidManifest.xml`、`app/android/app/build.gradle` | Kotlin 适配器（BLE/Aware/Direct/热点/权限）+ 通道注册 |
| N2 `apple-native` | `app/ios/Runner/{Nearby*,AppDelegate.swift,Info.plist,Runner.entitlements}`、`app/macos/Runner/{Nearby*,MainFlutterWindow.swift,AppDelegate.swift,Info.plist,*.entitlements}` | Swift 适配器（CoreBluetooth、Network.framework、Bonjour、热点加入、受管流） |
| N3 `desktop-native` | `app/windows/runner/nearby*`、`app/windows/runner/{flutter_window.*,CMakeLists.txt}`、`app/linux/nearby*`、`app/linux/{CMakeLists.txt,runner/my_application.cc}` | Windows WinRT 与 Linux D-Bus 适配器 |
| 主代理 | 其余文件、`docs/nearby/engineering-contract.md`、最终集成与审查 | 接口仲裁 |

禁止两个工作包同时修改同一文件。若必须修改他人文件，先在交付说明写明并交由主代理处理。所有新增文案走 `app/assets/i18n/`（Slang）；不得在 UI 硬编码英文。Dart 新模型使用**手写** `toJson/fromJson`，不为附近模型引入 codegen（避免生成器冲突）。

## 1. 固定常量与二进制格式

- 协议/描述符版本 `1`；`DESCRIPTOR_LEN = 20`，网络字节序：
  `[0]=version`, `[1]=roles`（bit0 可发，bit1 可收，其余位必须为 0 且至少一位为 1）, `[2..4]=capabilities`（u16 BE，bit0..7 依次：GATT 控制、Aware 控制、Aware 数据、Direct、Apple 点对点、可建热点、可加入热点、受管双向流；高位读时忽略、写 0）, `[4..20]=rid`。
- `rid`、`attemptId`：16 字节随机，无填充 Base64URL 字符串（22 字符）。`ticket`：32 字节随机，无填充 Base64URL（43 字符）。
- 公开标记：`rid` 末两个字节的大写十六进制（4 字符）。
- 控制帧：4 字节大端长度 + UTF-8 JSON，正文上限 `8192`。
- 控制消息公共字段：`v=1`, `type`, `attemptId`, `pathEpoch`, `seq`。`type` 为精确大小写枚举名：`Hello, Confirm, Reject, Propose, Accept, Unavailable, LinkParameters, Ready, Grant, Abort, Released`。其余字段 camelCase。
- `PathKind` 序列化：`lan | aware | direct | appleP2p | hotspot`。
- Bind：`POST /yolocalsend/nearby/v1/bind`，请求体 ≤ 1024 字节，字段 `v, attemptId, pathEpoch, ticket, senderPort, reverseStreamId`，`senderPort` 与 `reverseStreamId` 必须且只能提供一个。成功 200 响应 `{ "v":1, "attemptId":"...", "pathEpoch":n }`；错误状态 400/403/404/409/413。
- 服务/特征 UUID、Aware 服务名、`_yolocal._tcp`、控制端口 53318 见 `packages/core/src/nearby/mod.rs`。
- Aware 发现消息分片：14 字节头 `type u8(1 数据/2 确认/3 关闭), version u8=1, streamId u64, seq u32`（BE）。窗口 4、初始帧 64、超时 500ms 起倍增、最多重传 3、重组缓存 64KiB。
- 超时初值（单调毫秒）：前台扫描 15000、接收可见 120000、单来源观察 30000、控制连接 20000、用户确认 90000、每路径建链 20000（系统授权另等至多 60000）、票据/未使用绑定 60000、TCP 连接 5000、取消耗时 ≤ 2000。

## 2. Rust core 契约（R1 精确签名，R2 依赖）

`packages/core/src/nearby/mod.rs` 常量已由主代理写入。全部模块位于 `#[cfg(feature = "http")] pub mod nearby;`。

### descriptor.rs
```rust
#[derive(Clone, Copy, PartialEq, Eq, Hash)] pub struct Rid(pub [u8; 16]);
impl Rid { pub fn random() -> Self; pub fn to_base64url(&self) -> String; pub fn from_base64url(s: &str) -> Result<Self, DescriptorError>; pub fn marker(&self) -> String; }
#[derive(Clone, Copy, Debug, PartialEq, Eq)] pub struct Roles(pub u8);   // SEND=1, RECEIVE=2; constants SEND/RECEIVE, contains/bits/from_bits
#[derive(Clone, Copy, Debug, PartialEq, Eq)] pub struct Capabilities(pub u16); // 常量 GATT_CONTROL, AWARE_CONTROL, AWARE_DATA, DIRECT, APPLE_P2P, HOST_HOTSPOT, JOIN_HOTSPOT, MANAGED_STREAM (bit0..7)
#[derive(Clone, Debug, PartialEq, Eq)] pub struct NearbyDescriptor { pub version: u8, pub roles: Roles, pub capabilities: Capabilities, pub rid: Rid }
impl NearbyDescriptor {
  pub fn new(roles: Roles, capabilities: Capabilities, rid: Rid) -> Self;
  pub fn encode(&self) -> [u8; DESCRIPTOR_LEN];
  pub fn decode(bytes: &[u8]) -> Result<Self, DescriptorError>;
  pub fn marker(&self) -> String;
}
#[derive(Debug, thiserror::Error)] pub enum DescriptorError { Length, Version, Roles, Rid }
```
解码：长度 ≠20、版本 ≠1、roles 有保留位或为 0、rid 非法/空 → 错误。能力保留位读时忽略。

### wire.rs
```rust
pub const CONTROL_VERSION: u8 = 1; pub const MAX_CONTROL_MESSAGE_BYTES: usize = 8192;
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)] pub struct AttemptId(pub [u8; 16]);
impl AttemptId { pub fn random() -> Self; pub fn to_base64url(&self) -> String; pub fn from_base64url(s: &str) -> Result<Self, WireError>; pub fn as_bytes(&self) -> &[u8; 16]; }

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)] #[serde(rename_all = "camelCase")]
pub enum PathKind { Lan, Aware, Direct, AppleP2p, Hotspot }
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)] #[serde(rename_all = "camelCase")]
pub enum ControlRole { Sender, Receiver }
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)] #[serde(rename_all = "camelCase")]
pub enum PairingMode { None, System, Aware, Hotspot }
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)] #[serde(rename_all = "camelCase")]
pub enum StreamKind { Gatt, Aware, DirectControl, Managed, Hotspot }

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)] #[serde(tag = "type")]
pub enum ControlBody {
  Hello { role: ControlRole, rid: String, capabilities: u16, pairing: PairingMode, stream: StreamKind },
  Confirm {},
  Reject { reason: String },
  Propose { path: PathKind },
  Accept { path: PathKind },
  Unavailable { path: PathKind, reason: String },
  LinkParameters { path: PathKind, aware_passphrase: Option<String>, ssid: Option<String>, passphrase: Option<String>, join_key: Option<String> },
  Ready { path: PathKind, port: u16, reverse_port: Option<u16>, address: Option<String>, stream_id: Option<u64> },
  Grant { ticket: String, expires_in_ms: Option<u32> },
  Abort { reason: String, failed_path_epoch: Option<u32> },
  Released { reason: String },
}
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)] #[serde(rename_all = "camelCase")]
pub struct ControlEnvelope { pub v: u8, #[serde(flatten)] pub body: ControlBody, pub attempt_id: String, pub path_epoch: u32, pub seq: u32 }
```
- 所有结构体 Option 字段 `#[serde(default, skip_serializing_if = "Option::is_none")]`，字段名外部 camelCase（`awarePassphrase` 等）。
- `LinkParameters`、`Grant` 必须手写 `Debug` 以脱敏（`[REDACTED]`）。
- `encode_frame(&ControlEnvelope) -> Result<Vec<u8>, WireError>`；`decode_frame(&[u8]) -> Result<ControlEnvelope, WireError>`（校验长度前缀、上限、`v==1`、attemptId 22 字符 16 字节、body 字段合法性：Hello.rid 16 字节、Grant.ticket 32 字节、Ready.port != 0、Propose/Accept/Unavailable/LinkParameters/Ready 的 path 存在等）。
- `write_frame<W: AsyncWrite + Unpin>(w, &ControlEnvelope) -> Result<(), WireError>`；`read_frame<R: AsyncRead + Unpin>(r) -> Result<Option<ControlEnvelope>, WireError>`（干净 EOF → `Ok(None)`）。
- 序号：`pub struct SeqTracker { ... }`，`new() -> Self`，`next_outgoing(&mut self) -> u32`（0 起），`check_incoming(&mut self, seq: u32, encoded_message: &[u8]) -> SeqCheck`，`SeqCheck { New, Duplicate, Conflict }`。同 seq 同内容 → Duplicate；同 seq 不同内容 → Conflict。已见序号集合需有界（滑窗），窗口外旧序号视为 Duplicate 不能改写。

### datagram.rs
```rust
pub const DATAGRAM_HEADER_LEN: usize = 14; pub const DATAGRAM_VERSION: u8 = 1;
pub const KIND_DATA: u8 = 1; pub const KIND_ACK: u8 = 2; pub const KIND_CLOSE: u8 = 3;
pub const INITIAL_MAX_FRAME: usize = 64; pub const MAX_IN_FLIGHT: usize = 4; pub const MAX_REASSEMBLY_BYTES: usize = 65536;
pub const RETRANSMIT_BASE_MS: u64 = 500; pub const MAX_RETRANSMITS: u32 = 3;
#[derive(Debug, Clone, PartialEq, Eq)] pub enum StreamEvent { Data(Vec<u8>), Closed }
#[derive(Debug, thiserror::Error, PartialEq, Eq)] pub enum DatagramError { Truncated, UnsupportedVersion, FrameTooLarge, InvalidFrame, TooManyInFlight, BufferOverflow, Closed }
pub struct DatagramStream { ... }
impl DatagramStream {
  pub fn new(local_stream_id: u64, now_ms: u64) -> Self;
  pub fn with_peer_limit(local_stream_id: u64, peer_max_frame: Option<usize>, now_ms: u64) -> Self;
  pub fn set_peer_limit(&mut self, peer_max_frame: Option<usize>); // 取 min(本机 64? 规范: 有效载荷 ≤ min(两端上限)-14；未通告用 64 总帧长；本机可声明上限)
  pub fn queue_data(&mut self, data: &[u8]) -> Result<(), DatagramError>;
  pub fn handle_incoming(&mut self, frame: &[u8], now_ms: u64) -> Result<Vec<StreamEvent>, DatagramError>;
  pub fn poll_outgoing(&mut self, now_ms: u64) -> Option<Vec<u8>>; // 每次返回一帧待发（数据/确认/关闭/重传）
  pub fn next_deadline_ms(&self) -> Option<u64>;
  pub fn is_closed(&self) -> bool;
  pub fn close(&mut self);
}
```
行为测试（R1 必须写）：按序/乱序/重复/丢失/超限/超过 4 个未确认/重传 500·1000·2000ms 后放弃并转为关闭/ack 驱动窗口/64KiB 上限关闭。`poll_outgoing` 重复调用在 `now_ms` 不变时不得重复发出同一未被重传计时的帧（实现须幂等：数据帧只在首次或超时后再次给出）。

### grant.rs
```rust
pub const TICKET_TTL_MS: u64 = 60_000; pub const GRANT_IDEMPOTENCY_TTL_MS: u64 = 120_000;
#[derive(Clone, PartialEq, Eq, Hash)] pub struct Ticket([u8; 32]);
impl Ticket { pub fn random() -> Self; pub fn to_base64url(&self) -> String; pub fn from_base64url(s: &str) -> Result<Self, GrantError>; }
#[derive(Clone, Debug, PartialEq, Eq)] pub struct GrantKey { pub attempt_id: AttemptId, pub path_epoch: u32, pub receiver_fp: String, pub sender_fp: String }
#[derive(Clone)] pub struct IssuedGrant { pub ticket: Ticket, pub expires_at_ms: u64 }
#[derive(Clone, Copy, Debug, PartialEq, Eq)] pub enum GrantStatus { Fresh, Replay }
#[derive(Debug, thiserror::Error, PartialEq, Eq)] pub enum GrantError { Invalid, Expired, WrongKey, Used }
pub struct GrantStore { ... } // Default + new()
impl GrantStore {
  pub fn issue(&mut self, key: GrantKey, now_ms: u64) -> IssuedGrant;
  pub fn check(&self, ticket: &Ticket, key: &GrantKey, now_ms: u64) -> Result<GrantStatus, GrantError>; // Fresh 未用且有效；Replay 已成功提交且同一 key 在幂等期内
  pub fn commit(&mut self, ticket: &Ticket, key: &GrantKey, now_ms: u64) -> Result<GrantStatus, GrantError>;
  pub fn revoke(&mut self, ticket: &Ticket);
  pub fn purge(&mut self, now_ms: u64);
  pub fn len(&self) -> usize;
}
```
`WrongKey`/未知票据对外统一 403（不泄露细节）。重复提交同 key → `Replay`。

### lease.rs
```rust
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)] pub struct LeaseId(pub u64);
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)] #[serde(tag = "kind", rename_all = "camelCase")]
pub enum RouteEndpoint { Tcp { host: String, port: u16 }, Managed { stream_id: u64 } }
#[derive(Clone, Copy, Debug, PartialEq, Eq)] pub enum LeaseState { Active, Closing, Released }
#[derive(Clone, Debug)] pub struct LeaseSpec {
  pub kind: PathKind, pub attempt_id: AttemptId, pub path_epoch: u32, pub local_role: ControlRole,
  pub expected_fingerprint: String, pub remote: RouteEndpoint, pub local: Option<RouteEndpoint>,
  pub expires_at_ms: Option<u64>, pub network_ref: Option<u64>,
}
#[derive(Clone, Debug)] pub struct RouteLease { pub id: LeaseId, pub generation: u64, pub spec: LeaseSpec, pub state: LeaseState, pub created_at_ms: u64, pub bound: bool }
#[derive(Debug, thiserror::Error, PartialEq, Eq)] pub enum LeaseError { Unknown, NotActive, Expired, EndpointMismatch, FingerprintMismatch, Busy, GenerationMismatch }
pub struct RouteLeaseRegistry { ... } // Default + new()
impl RouteLeaseRegistry {
  pub fn new() -> Self;
  pub fn generation(&self) -> u64;
  pub fn register(&mut self, spec: LeaseSpec, now_ms: u64) -> Result<LeaseId, LeaseError>; // 非 LAN 路径仅一条 Active/Closing，否则 Busy；id 用 OS 随机 u64
  pub fn check_outbound(&self, id: LeaseId, endpoint: &RouteEndpoint, expected_fp: &str, now_ms: u64) -> Result<&RouteLease, LeaseError>;
  pub fn mark_bound(&mut self, id: LeaseId, now_ms: u64) -> Result<(), LeaseError>;
  pub fn begin_closing(&mut self, id: LeaseId, now_ms: u64) -> Result<(), LeaseError>;
  pub fn release(&mut self, id: LeaseId) -> Result<(), LeaseError>;
  pub fn invalidate_all(&mut self) -> u64; // 代次 +1，全部 Released，返回新代次
  pub fn get(&self, id: LeaseId) -> Option<&RouteLease>;
  pub fn active_for_fingerprint(&self, fp: &str) -> Option<&RouteLease>; // 仅 Active 且 kind != Lan 且 expected_fingerprint 匹配
  pub fn active_count(&self) -> usize;
}
```
`register` 若存在未释放的非 LAN 租约返回 `Busy`。租约过期由调用方/清理检查。

### bind.rs
```rust
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)] #[serde(rename_all = "camelCase")]
pub struct BindRequest { pub v: u8, pub attempt_id: String, pub path_epoch: u32, pub ticket: String,
  #[serde(default, skip_serializing_if = "Option::is_none")] pub sender_port: Option<u16>,
  #[serde(default, skip_serializing_if = "Option::is_none")] pub reverse_stream_id: Option<u64> }
impl BindRequest {
  pub fn parse(body: &[u8]) -> Result<Self, BindError>; // >1024 → PayloadTooLarge(413); 非法 → BadRequest(400)
  pub fn validate(&self) -> Result<BindRequestValid, BindError>;
}
pub struct BindRequestValid { pub v: u8, pub attempt_id: AttemptId, pub path_epoch: u32, pub ticket: Ticket, pub peer_target: PeerTarget }
pub enum PeerTarget { SenderPort(u16), ReverseStream(u64) }

#[derive(Clone, Debug)] pub struct BindExpectation { pub attempt_id: AttemptId, pub path_epoch: u32, pub peer_fp: String, pub sender_port: Option<u16> }
#[derive(Clone, Debug)] pub struct BindContext { pub local_fp: String, pub remote_fp: String, pub remote_addr: Option<SocketAddr>, pub lease_id: LeaseId, pub now_ms: u64 }

#[derive(Clone, Debug)] pub struct BoundLink {
  pub attempt_id: AttemptId, pub path_epoch: u32, pub local_fp: String, pub remote_fp: String,
  pub remote_addr: Option<SocketAddr>, pub sender_port: Option<u16>, pub reverse_stream_id: Option<u64>,
  pub lease_id: LeaseId, pub bound_at_ms: u64,
}
#[derive(Clone, Debug)] pub struct BindResponse { pub v: u8, pub attempt_id: String, pub path_epoch: u32 }
#[derive(Clone, Debug)] pub enum BindOutcome { Bound { response: BindResponse, link: BoundLink, replay: bool }, Rejected { status: u16 } }
pub struct BindTable { ... } // Default + new()
impl BindTable {
  pub fn new() -> Self;
  pub fn expect(&mut self, expectation: BindExpectation); // 登记预期；过期/释放时清理
  pub fn bind(&mut self, request: &BindRequest, ctx: &BindContext, grants: &mut GrantStore) -> BindOutcome;
  pub fn current(&self) -> Option<&BoundLink>;
  pub fn matching(&self, remote_fp: &str, remote_addr: Option<&SocketAddr>) -> Option<&BoundLink>;
  pub fn release(&mut self, lease_id: LeaseId);
  pub fn release_attempt(&mut self, attempt_id: AttemptId);
  pub fn purge(&mut self, now_ms: u64);
}
#[derive(Debug, thiserror::Error, PartialEq, Eq)] pub enum BindError { PayloadTooLarge, BadRequest }
```
`bind` 顺序：解析已由调用方完成；若当前占用为同一 (attempt, pathEpoch, remote_fp, ticket/key) 且幂等期内 → 重放 200（`replay=true`）；占用为其他 → 409；检查 `expect`（若登记则 peer_fp/path_epoch/sender_port 必须匹配，否则 403）；`grants.check/commit` 失败 → 403；成功写入 BoundLink，返回 200。`release`/`purge` 清理占用但保留有限期重放记录（或按规范实现）。

### admission.rs
```rust
#[derive(Clone, Copy, Debug, PartialEq, Eq)] pub enum EntranceKind { Lan, NearbyUnbound, NearbyBound }
#[derive(Clone, Debug)] pub struct EntrancePolicy { ... } // Default + new()
impl EntrancePolicy {
  pub fn new() -> Self; // 不受限
  pub fn begin(&mut self, frozen_lan_ips: impl IntoIterator<Item = IpAddr>) -> u64; // restricted=true, generation+=1, 返回代次
  pub fn end(&mut self, generation: u64) -> bool; // 仅代次匹配才解除；返回是否解除
  pub fn is_restricted(&self) -> bool;
  pub fn generation(&self) -> u64;
  pub fn classify(&self, local_ip: IpAddr) -> EntranceKind; // 不受限 → Lan；受限且在冻结集合 → Lan；否则 NearbyUnbound
}
#[derive(Clone, Debug, PartialEq, Eq)] pub enum ServerIngress { Lan, Nearby { attempt_id: String, path_epoch: u32, peer_fingerprint: String, lease_id: u64 } }
pub fn is_path_allowed(ingress: &ServerIngress, role: ControlRole, method: &str, path: &str) -> bool;
```
`is_path_allowed`：Lan → true（保持原路由）；Nearby + Receiver（本机收文件，对端是发送方）只允许 `POST /api/localsend/v2/{prepare-upload,upload,cancel}`；Nearby + Sender 只允许 `POST /api/localsend/v2/cancel`；web（`/`、`/i18n.json`、`download`、`prepare-download`）、内部 `show`、register、info、v3、bind 一律不在 `is_path_allowed` 内。

## 3. R2 集成契约（core 服务端与插件）

- `ServerConfigV2` 新增 `pub nearby: Option<Arc<Mutex<NearbyServerState>>>`（`std::sync::Mutex`）。`NearbyServerState` 由 R2 放在 `nearby/control.rs` 或 `nearby/mod.rs` 之外的新文件（`nearby/server_state.rs` 由 R2 创建；R1 不碰），字段至少：`leases: RouteLeaseRegistry, grants: GrantStore, bind: BindTable, entrance: EntrancePolicy, events: broadcast::Sender<BoundLink>`。
- 连接接入：`serve_connection` 在 TLS 前记录 `local_addr = tcp_stream.local_addr()`；`RequestClientInfo` 增加 `local_addr: Option<SocketAddr>` 与 `entrance: Option<EntranceKind>`（按 `nearby` 配置与 `entrance.classify(local_addr.ip())`）。`RequestClientInfo` 现有字段/方法保持兼容。
- 分发前：LAN 入口行为完全不变。受限入口（`entrance != Lan`）：仅 `POST /yolocalsend/nearby/v1/bind` 允许在未绑定状态；其他请求必须命中已绑定记录（`bind.matching(peer_fp, remote_addr)` 且 `is_path_allowed`）或（本机为 Sender 的 Active 租约 + 仅 `/v2/cancel`），否则 403。未绑定请求不得进入既有路由（尤其 web/internal/register/info/v3）。
- Bind 处理：仅 TLS 且有客户端证书；无证书 → 403/400；读体上限 1024（超出 413）；解析 → `BindTable::bind`；状态映射 200/400/403/409/413；404 用于非临时入口/未启用 nearby。成功写 `BoundLink` 并 `events.send(link)`；JSON 响应含 `v`, `attemptId`, `pathEpoch`。
- v2 会话：`PendingSessionV2`/`UploadSessionV2` 的 `sender_ip` 替换为 `SessionOrigin { Lan { ip: PeerIp } | Nearby { attempt_id: AttemptId, path_epoch: u32, peer_fingerprint: String, lease_id: LeaseId, remote_addr: Option<SocketAddr> } }`。prepare/upload/cancel 的来源比较用 `SessionOrigin`；Nearby 永不匹配 LAN（即使 IP 相同）。等待中无 sessionId 的 cancel 也按相同 origin 匹配。`PrepareUpload` 与 `CancelReceived` 增加 `ingress: ServerIngress`（LAN 仍带原 `ip`）。`FileUpload`/`SessionEnd`/`PrepareUploadAborted` 不变。
- 直连 HTTP 客户端（`nearby/direct.rs`）：`DirectHttpClient` 使用预绑定 TCP 流或受管流 + `tokio_rustls`（TLS1.3、固定指纹客户端证书、复用 `PinnedServerCertVerifier`/`CustomClientCertVerifier` 逻辑）+ Hyper HTTP/1.1，无代理/跳转/重定向，连接 5s、取消 ≤2s。支持 `prepare_upload`、流式 `upload`（File/AsyncRead/分块 + 取消）、`cancel`，与 `http/dto_v2.rs` 同 DTO/状态码语义；`ClientError::Cancelled` 等价错误。直连不得使用 reqwest。
- 控制会话（`nearby/control.rs`）：对任意 `AsyncRead+AsyncWrite` 流包 TLS1.3 双向认证（强制客户端证书、关闭早期数据、ALPN `CONTROL_ALPN`），复用现有证书合法性/指纹逻辑（可把 verifier 模块可见性调为 `pub(crate)` 或由 nearby 复用 `crypto::cert`），导出 `peer_fingerprint() -> String`（大写十六进制 SHA-256）。不包含状态机策略；只做 TLS + `ControlEnvelope` 帧读写 + `SeqTracker`。提供 `connect_control<S>(stream, cert_pem, key_pem, expected_fp: Option<String>)` 与 `accept_control<S>(stream, cert_pem, key_pem)`，返回实现 `AsyncRead/AsyncWrite` 的通道类型或提供 `send(&mut self, ControlBody)` / `recv(&mut self) -> Result<Option<ControlEnvelope>>`（精确命名由 R2 在模块文档说明，R2 同时更新本文件 3 节的实现附录）。
- 插件 FFI（`packages/localsend_isolates/rust/src/api/nearby.rs` + `frb_generated`）：R2 必须提供并由 `flutter_rust_bridge_codegen generate` 更新 Dart 绑定。要求至少覆盖：
  - 身份/代次：`nearby_configure(private_key, cert, fingerprint)`、`nearby_generation()`、`nearby_reset()`；
  - 入口与租约：`nearby_entrance_begin()`（枚举并冻结当前非回环 IP，启用入口限制，返回 generation）、`nearby_entrance_end(generation)`、`nearby_activate_lease(spec) -> lease_id`、`nearby_mark_bound(lease_id)`、`nearby_release_lease(lease_id)`、`nearby_invalidate_all() -> generation`；
  - 控制会话：`nearby_control_create(role, kind, expected_fp: Option<String>) -> control_id`，`nearby_control_feed(control_id, bytes)`（喂入线上字节），`nearby_control_send(control_id, body_json)`（Rust 分配 seq/编码帧并把输出字节抛到事件流），`nearby_control_close(control_id)`；事件：`control_outbound{controlId,data}`（Dart 调原生 `writeControl` 或本地通道）、`control_handshake{controlId,peerFingerprint}`、`control_message{controlId,envelopeJson}`、`control_closed{controlId,reason}`；
  - 直连数据：`nearby_direct_prepare(lease_id, expected_fp, payload_json, pin) -> statusCode + responseJson`、`nearby_direct_upload(cancel...)`（支持 path / fd / bytes，进度走事件 `direct_upload_progress`）、`nearby_direct_cancel(...)`；网络绑定：`Android` 传 `network_handle`（`NearbyLeaseSpec.network_ref`），Rust 通过 JNI 调 `android_setsocknetwork`/或绑定本地地址发送；Managed 流走受管流桥接；
  - 事件桥：`pub async fn nearby_listen(sink: StreamSink<NearbyEngineEvent>)` 合并 `Bound`、控制事件、直连上传事件；`NearbyEngineEvent` 为 FRB 枚举/结构。
  - FRB codegen 版本：`flutter_rust_bridge_codegen` 2.13.0 已安装，Rust crate 固定 `=2.12.0`；若无法兼容，R2 可把 Rust 插件 crate 与 pubspec 同步升到 `=2.13.0`/`^2.13.0` 并重新生成全部绑定，并在交付说明记录。
  - FOSS/CLI/旧行为不得回退：`cargo test --features full --package localsend`（已存在 1 个基线失败 `model::transfer::tests::formats_nanosecond_timestamp`，不属于本次），`cargo check --package rust_lib_localsend_app` 须通过。
  - 受管流 C ABI（供 N2/N1 直接桥接）：R2 在插件 crate 暴露 `#[no_mangle] extern "C"` 有界流队列函数：`yolocalsend_nearby_stream_create() -> u64`、`yolocalsend_nearby_stream_push(id, ptr, len) -> usize`（入站字节→Rust 读端）、`yolocalsend_nearby_stream_pop(id, buf, cap) -> usize`（Rust 写端→原生）、`yolocalsend_nearby_stream_free(id)`、`yolocalsend_nearby_network_register/handle`（如需 JNI 用）。无流时返回 0；队列上限 64KiB。

## 4. Dart 模型与协调器契约（D1 精确命名，U1/I1 依赖）

文件：`packages/localsend_isolates/lib/model/nearby/nearby_types.dart`（全部公开）；`lib/src/nearby/nearby_coordinator.dart`；`lib/src/nearby/nearby_native_adapter.dart`；`lib/src/nearby/nearby_effects.dart`；`lib/src/nearby/nearby_runtime_events.dart`。

```dart
const int kNearbyProtocolVersion = 1;
const int kCapGattControl = 1 << 0; const int kCapAwareControl = 1 << 1; const int kCapAwareData = 1 << 2;
const int kCapDirect = 1 << 3; const int kCapAppleP2p = 1 << 4; const int kCapHostHotspot = 1 << 5;
const int kCapJoinHotspot = 1 << 6; const int kCapManagedStream = 1 << 7;
const int kRoleSend = 1; const int kRoleReceive = 2;
const String kNearbyProtocolVersionBytes... // 常量: service uuid 等与 core 一致

enum NearbySource { ble, aware, direct, appleP2p }
enum NearbyPath { lan, aware, direct, appleP2p, hotspot }
enum NearbyPhase { discovered, controlConnecting, verifying, linking, binding, ready, failed }
enum NearbyFailure { unsupported, busy, timeout, permissionDenied, identityMismatch, noSharedPath, linkFailed, bindFailed, cancelled, protocolError, networkUnavailable }

class NearbyDescriptor {
  final int version; final int roles; final int capabilities; final String rid; // rid = 22 字符无填充 b64url
  factory NearbyDescriptor.random({required int roles, required int capabilities});
  factory NearbyDescriptor.decode(List<int> bytes);
  List<int> encode(); String get marker; // 末 2 字节大写 hex
  Map<String, dynamic> toJson(); factory NearbyDescriptor.fromJson(Map<String, dynamic> json);
}
class NearbyObservation {
  final NearbySource source; final String sourceHandle; final NearbyDescriptor descriptor;
  final String? displayName; final int? rssi; final int lastSeenMs;
  ...toJson/fromJson
}
class NearbyCandidate {
  final String candidateId; // 本轮随机、本地生成
  final String rid; final String? displayName; final int roles; final int capabilities; final String marker;
  final List<NearbyObservation> observations; final NearbySource? primarySource;
  NearbyPhase get phase; final NearbyFailure? failure; // 候选级连接态由协调器派生，可放在 NearbyAttempt；U1 只读取
  ...toJson/fromJson
}
class NearbyAttempt {
  final String attemptId; final String candidateId; final String rid; final int localRoles; final int remoteRoles;
  final int localCapabilities; final int remoteCapabilities; final String? peerFingerprint; final bool peerVerified;
  final bool rememberedPeer; final NearbyPhase phase; final NearbyPath? path; final int pathEpoch;
  final String? pathHandle; final String? leaseId; // leaseId 十进制字符串（u64）
  final String? remoteHost; final int? remotePort; final int? reversePort; final int? managedStreamId;
  ...toJson/fromJson
}
class NearbySessionTarget {
  final String attemptId; final String rid; final String peerFingerprint; final NearbyPath path;
  final int localRole; final String leaseId; final String? remoteHost; final int? remotePort;
  final int? reversePort; final int? managedStreamId; final int? pathEpoch; final int? expiresAtMs;
  ...toJson/fromJson
}
class NearbySnapshot {
  final int generation; final int? scanDeadlineMs; final int? advertiseDeadlineMs; final int nowMs;
  final bool advertising; final bool restrictedEntrance; final String? advertisingRid; // 20 字节描述符可由协调器重建; marker
  final List<NearbyCandidate> candidates; final NearbyAttempt? attempt; final NearbySessionTarget? target;
  final NearbyFailure? lastFailure;
  const NearbySnapshot.empty();
  NearbySnapshot copyWith({...});
  ...toJson/fromJson
}
```
规则：不把无线候选写入 `Device`、不伪造 `Device.ip`；`NearbyCandidate.rid` 仅窗口内有效；同源刷新、异源合并仅在版本+rid+roles+caps+displayName 一致时合并，否则拆开；未读描述符的 BLE 记录独立保留。

协调器：`NearbyCoordinator({required int localRoles, required int localCapabilities, required Set<NearbyPath> availablePaths, int? Function()...})`，`NearbySnapshot get snapshot`，`List<NearbyEffect> apply(NearbyEvent event, int nowMs)`，事件/效果为 sealed class（D1 设计并在文件头注释完整列表）。必须覆盖：搜索窗口代次、15s 前台扫描、120s 可见、30s 观察过期、每路径最多申请一次、pathEpoch 递增、先释放再推进、绑定/准备后禁止换路、每尝试最多一个已提交目标、两端同时选择时较小 attemptId 获胜、第三方忙、失败分类与清理效果、CANcel/前台切换。提供内存假适配器与世界时钟无关测试（D1 编写 `test/nearby/` 下的状态机场景测试，至少覆盖 implementation.md 的 D1-D11/T2/T4/T6 纯逻辑部分）。

原生通道（I1 实现，N1/N2/N3 对齐）：
- MethodChannel `org.localsend.localsend_app/nearby`；EventChannel `org.localsend.localsend_app/nearby_events`。
- 方法：`getCapabilities`, `requestPermissions({capabilities:[String]})`, `startAdvertising({rid, descriptor:Uint8List(20), roles, capabilities, durationMs})`, `stopAdvertising()`, `startScan({durationMs, ble:bool, aware:bool, direct:bool})`, `stopScan()`, `connectControl({transport, sourceHandle, host?, port?}) -> {transportId}`, `writeControl({transportId, data:Uint8List})`, `closeControl({transportId})`, `openAwarePath({pathHandle, awareHandle, passphrase, localPort})`, `openDirectGroup({pathHandle, serviceHandle})`, `closePath({pathHandle})`, `startHotspot({pathHandle}) -> {ssid, passphrase, localAddress, interfaceName}`, `stopHotspot({pathHandle})`, `joinHotspot({pathHandle, ssid, passphrase})`, `leaveHotspot({pathHandle})`, `openManagedStream({pathHandle, endpointRef})`, `writeManagedStream({pathHandle, data:Uint8List})`, `closeManagedStream({pathHandle})`。
- 事件（map，`type` 字段）：`observation{source, sourceHandle, descriptor:Uint8List, displayName?, rssi?}`、`observationLost{source, sourceHandle}`、`capabilitiesChanged{...}`、`controlOpened{transportId}`、`controlBytes{transportId, data}`、`controlClosed{transportId, reason?}`、`linkReady{pathHandle, kind, host?, port?, localAddress?, interfaceName?, networkRef?}`、`linkFailed{pathHandle, kind, reason}`、`pathClosed{pathHandle}`、`managedStreamBytes{pathHandle, data}`、`managedStreamClosed{pathHandle}`、`error{code, message?}`。
- `transport`: `bleGatt | awareMessage | directTcp | managedStream`；`kind`: `aware | direct | appleP2p | hotspot`；`reason` 为 8 节失败类别字符串（如 `timeout`, `permissionDenied`, `busy`, `unsupported`, `cancelled`, `protocolError`）。
- 权限/能力名（capabilities map 键）：`bleAdvertise, bleScan, gattServer, gattClient, awareControl, awareData, direct, appleP2p, hostHotspot, joinHotspot, managedStream`，值 bool；`reasons` map 用同一键 → `unsupported|permissionDenied|disabled|busy`。

## 5. 平台实现要点

- N1 Android：`compileSdk 36 / targetSdk 37 / minSdk flutter.minSdkVersion`；Manifest 增加非必需 `uses-feature`：`android.hardware.bluetooth_le`、`android.hardware.wifi.aware`、`android.hardware.wifi.direct`、`android.hardware.wifi`（全部 `required=false`）；权限 `BLUETOOTH_SCAN(neverForLocation?)`、`BLUETOOTH_ADVERTISE`、`BLUETOOTH_CONNECT`、`ACCESS_WIFI_STATE`、`CHANGE_WIFI_STATE`、`ACCESS_NETWORK_STATE`、`CHANGE_NETWORK_STATE`、`NEARBY_WIFI_DEVICES`（`usesPermissionFlags="neverForLocation"`，maxSdk? 按 target 37）、`ACCESS_FINE_LOCATION maxSdkVersion=32`、`ACCESS_COARSE_LOCATION maxSdkVersion=30`、`BLUETOOTH/BLUETOOTH_ADMIN maxSdkVersion=30`、`POST_NOTIFICATIONS`、`FOREGROUND_SERVICE_CONNECTED_DEVICE`；保持旧 LAN 权限和所有 `[FOSS_REMOVE]` 标记。`MainActivity.configureFlutterEngine` 注册 `NearbyMethodHandler` 与 `NearbyEventStreamHandler`（EventChannel）。Kotlin 实现：BLE 广播（服务 UUID + 仅服务 UUID；不依赖厂商数据）、扫描（按服务过滤、合并回调）、GATT Server（描述特征只读 20 字节、控制上行写响应/下行指示，分片按 MTU-3，写入串行）、GATT Client（读描述、订阅指示、按实际 MTU 分片）、Aware（publish/subscribe `yolocal-nearby` + 20 字节描述、`sendMessage` 控制、`requestNetwork` 安全数据路径 API29+ 读取 `WifiAwareNetworkInfo` 对端 IPv6 + 端口、`network_handle` 通过 `Network.getNetworkHandle()` 传出）、Direct（`WifiP2pManager` + `WifiP2pDnsSdServiceInfo/_yolocal._tcp` + `discoverServices`/`addServiceRequest` + `connect`/`requestConnectionInfo`/`requestGroupInfo`，组主开 53318 受限控制 ServerSocket 绑定组接口；不写死 IP）、热点（`LocalOnlyHotspot` + reservation；加入端 `WifiNetworkSpecifier`/NetworkRequest 绑定到本应用并回调 `onAvailable/onCapabilitiesChanged/onLost`；结束时移除请求，不改默认网络）、`openManagedStream` 不适用（声明不支持）、网络绑定通过 `networkRef=Network.getNetworkHandle()` 字符串传出由 Rust 使用。所有回调整代次校验、释放幂等、接口不可判断时上报 unsupported/permission。
- N2 Apple：iOS/macOS `NearbyBluetooth.swift`（`CBCentralManager`/`CBPeripheralManager`，服务 UUID、描述特征只读、控制写/指示、后台模式 `bluetooth-central`/`bluetooth-peripheral` 与状态恢复）、`NearbyBonjour.swift`（`NWBrowser`/`NWListener` `_yolocal._tcp`，`includePeerToPeer=true`，TXT 键 `v,role,caps,rid`）、`NearbyHotspot.swift`（`NEHotspotConfigurationManager` 加入）、`NearbyAware.swift`（`#if canImport(WiFiAware)`/iOS 26 可用则实现发布/订阅 + 受管流，否则声明不支持）、`NearbyStreams.swift`（`NWConnection` 受管流读写→受管流 C ABI 桥接或通道回退）、`NearbyPlugin.swift`（通道分发与事件广播）。Info.plist 增加 `NSBluetoothAlwaysUsageDescription`、`NSBonjourServices` 含 `_yolocal._tcp`；entitlements 补 `com.apple.developer.wifi-aware`（条件能力，若工程允许）；保留现有本地网络/组播声明。`AppDelegate`/`MainFlutterWindow` 注册插件。所有系统回调用串行队列与 generation 检查。
- N3 Desktop：Windows runner 新增 C++/WinRT `nearby_adapter`（BLE `BluetoothLEAdvertisementWatcher` + `GattServiceProvider`、Wi-Fi Direct `WiFiDirectAdvertisementPublisher`/`WiFiDirectDevice`、热点加入 via `WiFiDirectDevice`/`NetworkOperatorTetheringManager` 按能力可用性报告），经 MethodChannel/EventChannel（Flutter Windows 的 `flutter::MethodChannel`/`EventChannel` + `EncodableValue` 支持 Uint8List）注册；CMake 加 `windowsapp` 链接。Linux runner 用 C++ GDBus/BlueZ（`org.bluez.LEAdvertisingManager1`、`GattManager1`、`org.bluez.GattService1/GattCharacteristic1`）与 NetworkManager `Device.WifiP2P`/`org.freedesktop.NetworkManager` 能力探测；若构建环境无对应开发包，用 `pkg-config` 条件编译并在缺失时报告 unsupported。两端都实现能力表/权限错误，不可用的能力不得虚报。
- Apple/Windows/Linux 的桌面与移动组合真机互通无法在本机验证的，按规范如实上报 unsupported。

## 6. 验收与回归

- R1：`cargo test --features full -p localsend nearby`（全部新测试通过）。
- R2：`cargo test --features full -p localsend`、`cargo clippy --features full --all-targets`（允许既有基线失败与既有警告，但新代码零警告）、`cargo check --package rust_lib_localsend_app`、FRB 生成成功、`cargo check --package localsend-cli`。
- Dart/Flutter：使用 Flutter 3.41.9（`E:\Dev\Env\flutter-3.41.9\bin\flutter.bat`，无 fvm）执行 `pub get`、`dart format`（150 列）、`flutter analyze`、`flutter test`。至少新增测试：D1 状态机场景、原生通道协议编解码、附近 provider/UI 渲染、发送目标路由选择、信任存储。
- 回归：既有 `app/test`、`packages/localsend_isolates/test`、`core` v2/server/discovery 测试通过；FOSS 标记保留（`grep FOSS_REMOVE`）；`git diff` 不得删改无关行为。
- 诊断日志禁止记录票据、控制流原文、PIN、热点口令、完整指纹、文件名、MAC。

## 7. 实现落地记录（主代理复核）

本节记录实际落地时相对第 1-6 节的补充与偏差，均以代码为准。

### 7.1 Rust core 与插件 FFI

- `packages/core/src/nearby/` 实际文件：`mod.rs`、`descriptor.rs`、`wire.rs`、`datagram.rs`、`grant.rs`、`lease.rs`、`bind.rs`、`admission.rs`、`control.rs`、`direct.rs`、`server_state.rs`；服务端接入在 `packages/core/src/http/server/nearby_ingress.rs` 与 `http/server/{mod.rs,v2.rs,common/session.rs}`。
- `ControlChannel<S>` 公开：`connect_control` / `accept_control`（TLS 1.3 双向认证、ALPN `yolocal-nearby/1`）、`send(body, attempt_id, path_epoch)`、`recv() -> Ok(Option<ControlEnvelope>)`（重复序号跳过、冲突毒化通道）、`peer_fingerprint()`、`local_fingerprint()`；另实现 `AsyncRead/AsyncWrite`。
- `DirectHttpClient` 公开：`prepare_upload`、`upload`（字节/path/fd/AsyncRead + 进度 + 取消）、`cancel`、`bind(&BindRequest, cancel) -> BindHttpResult { status, body }`（正文 >1024 在出网前拒绝）。直连 TLS 沿用现有 LAN 客户端的 TLS 1.2/1.3 策略，控制通道强制 TLS 1.3。
- `NearbyServerState` 字段：`leases`、`grants`、`bind`、`entrance`、`bound_tx: broadcast::Sender<BoundLink>`；方法 `subscribe_binds()`、`publish_bound()`、`matching_bound_link()`、`begin_entrance_restriction()`、`end_entrance_restriction()`、`purge()`。时间统一用 `nearby::server_state::now_ms()`。
- `ServerConfigV2.nearby: Option<Arc<std::sync::Mutex<NearbyServerState>>>`；`RequestClientInfo` 新增 `local_addr`、`remote_addr`、`entrance`；`SessionOrigin::{Lan, Nearby}`；`ServerEventV2::PrepareUpload` / `CancelReceived` 新增 `ingress: ServerIngress`（Nearby 携带 attemptId、pathEpoch、peerFingerprint、leaseId）。
- FRB 版本从 2.12.0 同步升级到 2.13.0（Rust 插件 crate 与 `packages/localsend_isolates/pubspec.yaml`），`rust/src/frb_generated.rs` 与 `packages/localsend_isolates/lib/rust/**` 全部由 `flutter_rust_bridge_codegen` / `build_runner` 重新生成；插件新增 `nearby_runtime/{mod,control,direct,managed,tests}.rs` 与 `api/nearby.rs`。生成函数签名见 `packages/localsend_isolates/lib/rust/api/nearby.dart`；关键入口：`nearbyConfigure`、`nearbyReset`、`nearbyInvalidateAll`、`nearbyEntranceBegin/End`、`nearbyActivateLease`、`nearbyMarkBound`、`nearbyBeginClosingLease`、`nearbyReleaseLease`、`nearbyBindExpect`、`nearbyIssueGrant`、`nearbyControlCreate/Feed/Send/Close`、`nearbyListen`、`nearbyDirectPrepare/Upload/Cancel/CancelSession/Bind`、`nearbyManagedStreamAttach/Register/Write/Read/Close`。
- `RsServerEvent.PrepareUpload` / `CancelReceived` 新增必填 `RsServerIngress`（`.lan()` / `.nearby(attemptId, pathEpoch, peerFingerprint, leaseId)`）。插件同时导出受管流 C ABI：`yolocalsend_nearby_stream_{create,push,pop,free}`（每流每向 64 KiB 有界队列；每个 C 流 ID 只允许一条 HTTP 连接）。
- 平台 FFI 细节：`nearbyControlCreate(role, kind, expectedFingerprint, tlsClient)` 的 `tlsClient` 表示“哪一端打开了控制字节流”，与文件方向无关；`nearbyDirectUpload` 的 `taskId` 为 `PlatformInt64`，`leaseId/streamId/networkRef` 为十进制字符串。

### 7.2 Dart 协调器、isolate 与 App

- D1 交付：`NearbyCoordinator`（41 事件 / 21 效果）、`NearbyNativeAdapter` 抽象、`FakeNearbyAdapter`、模型与 82 个确定性测试；`NearbyNativeControlOpenedEvent.tlsClient`（可空，兼容旧平台事件）用于确定控制 TLS 角色，Direct 组主/组客户端两种方向均已覆盖。
- 运行时：`NearbyCoordinatorHost` 运行在 discovery isolate；主 isolate `NearbyRuntime` 执行全部效果并经 `NearbyDiscoveryPort` 驱动宿主；`NearbyNativeAdapter` 的真实通道实现为 `MethodChannelNearbyAdapter`；Rust 桥为 `RustNearbyBridge`（直接调用生成绑定）。新增 parent actions 全部从 `packages/localsend_isolates/lib/isolate.dart` 导出（`IsolateNearbyListenAction`、`IsolateNearbyStartSearchAction`、`IsolateNearbyStopSearchAction`、`IsolateNearbySetAdvertisingAction`、`IsolateNearbySelectCandidateAction`、`IsolateNearbyCancelAttemptAction`、`IsolateNearbyVerificationAction`、`IsolateNearbyTrustUpdateAction`、`IsolateNearbyTrustRevokedAction`、`IsolateNearbyPrepareStartedAction`、`IsolateNearbySessionCompletedAction`、`IsolateNearbyLanReachabilityAction`、`IsolateNearbyDirectViaCancelAction` 等）。
- LAN 优先：出站控制在发出 `ControlConnectedEvent` 前经 `NearbyRuntimeHooks.lanEndpointResolver/lanProbe` 固定指纹 HTTPS 探测（硬超时约 2s，无 hooks/无端点直接 false），确保 D1 在协商前得到 `LanReachabilityEvent`；`NearbyBridge` 在订阅前安装真实 hooks（仅匹配指纹的 HTTPS 地址），LAN path 的 `NearbySessionTarget` 走现有 `sendProvider.startSession` 而不是直连；完成后 dispatch `SessionCompleted`。
- 上传子 isolate：`HttpUploadFilesTask/HttpUploadFile.nearbyTarget: NearbyUploadTarget?`；直连分支使用 `nearbyDirectUpload` 与 `NearbyUploadEventRouter`，仅 LAN 分支懒创建 `httpProvider.pinnedTo(...)`；422 最多 3 次尝试，取消时取消 token + `nearbyDirectCancel`。
- 服务端：`HttpServerPrepareUploadEvent/CancelReceivedEvent.ingress` 透传；`ReceiveController` 对 Nearby 强制人工接收（quick-save / 收藏快速保存 / 网页自动接受全部禁用），反向取消按入口严格匹配（Nearby 匹配 attemptId/pathEpoch/peerFingerprint/leaseId/sessionId，LAN 匹配 ip/sessionId，同 IP 不跨入口）。
- App 实现：`app/lib/provider/network/nearby_bridge_provider.dart`（唯一事件订阅 + `NearbyActions` 真实实现 + LAN 探测 hooks + target 路由）、`nearby_trust_provider.dart` 与 `TrustedNearbyPeer`（持久化 key `ls_nearby_trusted_peers`，安全上下文重置时清空，证书变化不覆盖旧记录）、`send_provider.dart`（`startNearbySession`、`nearbyDirectPrepare`、PIN/状态映射、取消走原租约、完成去重）、`receive_controller.dart`；`init.dart` 以 `nearbyActionsProvider.overrideWithBuilder` 绑定真实 actions 并启动 bridge。U1 的 Nearby UI / 94 个 i18n key 通过 Slang 重新生成。

### 7.3 原生适配器

- Android：`app/android/app/src/main/kotlin/org/localsend/localsend_app/nearby/` 10 个 Kotlin 文件（BLE 广播/扫描/GATT 服务端与客户端、Aware 发布订阅/消息/数据路径、Direct DNS-SD + 组协商 + 53318 受限控制、LocalOnlyHotspot + WifiNetworkSpecifier 加入、权限与能力探测、通道分发）；`AndroidManifest.xml` 新增权限与 required=false feature；`controlOpened` 事件带 `tlsClient`。使用 kotlin-compiler-embeddable 对 android-36 / 37.2 编译 0 error（无真机 / 完整 Gradle 构建：仓库无 gradlew.bat）。
- Apple：`app/ios/Runner/Nearby{Protocol,Bluetooth,Bonjour,Hotspot,Aware,Plugin}.swift` 共享实现，iOS/macOS 两个 Xcode 工程已加入引用（macOS 以 `NearbyShared` 组引用 `../ios/Runner`）；Info.plist/entitlements 更新；WiFi Aware iOS 26 条件封装默认不登记能力（未经真机互通验证，如实 `unsupported`）；Apple 受管流的 Rust C ABI 直连需后续在 Xcode 工程联调（当前控制/受管流字节走通道回退）。本机无 Xcode 未编译。
- Desktop：Windows `app/windows/runner/nearby_adapter.{h,cpp}`（WinRT BLE watcher/GATT client/GATT server 条件支持、WLAN 热点加入；Direct/Aware/热点创建如实 unsupported），MSVC `/W4 /WX` 编译通过；Linux `app/linux/nearby_adapter.{h,cc}`（GDBus BlueZ 扫描/广告/GATT 服务端与客户端、NetworkManager 热点创建与加入；Direct/Aware unsupported），stub 语法检查通过；完整桌面构建与真机均未验证。

### 7.4 验证结果与未验证项

- 已验证（本机）：Rust core `cargo test --features full --no-fail-fast` 除既有基线失败 `model::transfer::tests::formats_nanosecond_timestamp` 外全部通过（lib 187/188，全部集成测试与新增 nearby 测试通过；新增 nearby 控制 13、直连 18、入口 5、协议 4 等）；插件 `cargo test --package rust_lib_localsend_app` 7 通过；`cargo check --package rust_lib_localsend_app --package localsend-cli --package server` 通过；app `flutter analyze --no-pub` 与 `flutter test --no-pub` 252 通过；isolates `flutter analyze --no-pub lib test` 与 `flutter test --no-pub` 133 通过（4 个原有 Rust dylib 未构建跳过项）；Dart format 检查 0 变更。
- 未验证（需真机/平台环境）：BLE 广播/扫描/GATT MTU 与后台、Wi-Fi Aware 跨品牌互通、Wi-Fi Direct 系统组、LocalOnlyHotspot/热点加入、Apple 受管流与 iOS 26 Aware、Android 整包 Gradle/APK 构建、Windows/Linux 完整 Flutter 构建及所有跨设备端到端传输与取消/重启场景。按规范，这些能力在相应平台验收通过前不得默认宣称可用；本实现所有能力均运行时探测并如实上报 `unsupported/permissionDenied/disabled/busy`。
- 已知限制：Apple 受管流文件数据尚未经 C ABI 原生桥接（仅控制字节走通道回退）；Android 在非回环 TCP 直连前必须有 `local`/本地地址/`interfaceName` 或 `networkRef`，否则 `network_binding_required`；`NearbySessionTarget.expiresAtMs` 目前恒为 null（超时由协调器与租约显式释放驱动）。

### 7.5 复审修复（2026-12-30 第二轮，F01–F20）

复审发现及关闭状态见 [review-2026-12-30.md](review-2026-12-30.md)、跨层增量契约见 [review-fix-contract.md](review-fix-contract.md)、实现与回归证据见 [review-fix-evidence.md](review-fix-evidence.md)。

- F01–F20 已在代码与自动化测试层修复；R1–R11 已转为仓库回归测试，并新增双协调器互联、真实 Rust 双端 TLS 回环、平台回调录制重放、背压与进度合并测试。
- **F04 口径更新**：Apple P2P/受管流在正向/反向受管流闭合前已从能力表关闭（`appleP2p=false`、`managedStream=false`，reason=`unsupported`）；Apple 仅保留 BLE 与按 entitlement 条件可用的热点加入；不再把 Bonjour 控制端点当普通 HTTPS 数据端口。
- **F18**：Linux 临时热点/加入配置使用 NetworkManager `AddAndActivateConnection2` 的 `persist="volatile"` 与 `bind-activation="dbus-client"`，并修正连接/active connection 路径解析与清理。
- **验证边界**：Windows Debug 构建成功；Android Kotlin 对 android-36/37.2 编译 0 error；Linux stub 语法检查通过；Android Gradle 整包、Apple Xcode 编译与所有真实无线端到端场景仍需真机/对应平台环境验收，详见 [review-fix-evidence.md](review-fix-evidence.md) 第 4–5 节。
