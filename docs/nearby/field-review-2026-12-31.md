# Huawei × Redmi 附近互传全量复审与统一实现方案

2026-12-31 · Android 双机联调 · [设备、逐轮日志、五个复现实验及测试结果](evidence/field-recheck-2026-12-31.md) · [协议与跨平台基线](implementation.md)

## 结论与处理决定

**当前不能验收双向收发。** 最远的一次有证据表明华为开好了热点，Redmi 已请求加入。随后双方仍停留在建链，约 20 秒的路径期限先后到达。没有证据表明 Redmi 已拿到该网络的地址，也没有两端绑定成功、接收确认、文件写入或校验结果。现有证据将故障定位到**从发现切换到可传输网络**这段。暂时没有依据把文件上传、相册或存储权限列为这几轮的首因。

现场有三个必须分开处理的问题。

1. **为何没有走局域网。** 14 份轨迹中的发送选路没有成功采用 LAN。现实现仅查询已有设备表，查空后会错过核验期间才出现的端点。补测已复现。历史日志缺少当时的候选数和探测结果，不能据此判定路由器隔离或两台手机互不可达。
2. **为何 Direct 和热点都没有接通。** 六轮从提出 Direct 到华为首次记录失败仅 251–380 ms。仅从 BLE 得到设备时，当前代码可在没有 Direct 服务句柄的情况下先提议再立即失败。后续又发生了 Redmi 热点被拆、换端字段丢失、华为接口忙、能力变化误报权限撤销、热点等待超时。各轮触发条件不同。
3. **为何改完后仍不能宣布成功。** 最后包已经延长等待，但 arch10 只记录到核验。当前代码仍有终态提前拆连接、LAN 交接后接收端不退出、总期限提前截断路径等可复现问题。仅把 Redmi 留在前台无法证明其余环节已正常。

**统一决定**　沿用一套会话协调器和 LocalSend v2 文件传输。LAN 与近场同时找设备。先验证现有 HTTPS 路径，再按真实可用条件选择 Aware、Direct、临时热点。BLE 保持独立的核验与协商通道，文件统一走经过身份校验的 IP 链路。文件方向和开热点方向独立。这对手机的离线验收固定由华为开热点、Redmi 加入，两个方向各跑一遍，随后用相同程序验证自动选择和换端。生产选路使用实际能力、近期结果和当前占用，不写品牌分支。

本报告以当前工作树和双机轨迹复核 [DSH 的架构复审](architecture-review-2026-12-31.md) 与 [前次 20 项复审](review-2026-12-30.md)。下文标注「现状」的内容可在源码或记录定位，标注「要求」的内容为统一实施决策。这里给出的选路、超时、LAN 交接与验收口径优先于旧设计中的相应描述。未改产品代码，未在本次复审中操作手机发送文件。

## 1　还原联调

### 1.1 最远的一轮 arch8，华为发送，Redmi 接收

| 设备时间 | 设备与证据 | 可以确认的状态 |
|---|---|---|
| 09:27:06.973 / 07.283 | [华为 L31](evidence/android-two-device-2026-12-31/arch8_huawei.trace.txt#L31) · [Redmi L9](evidence/android-two-device-2026-12-31/arch8_redmi.trace.txt#L9) | 双端进入 verifying，之后进入 linking，控制协商已越过人工核验。 |
| 13.650 → 13.975 | [华为 L39–41](evidence/android-two-device-2026-12-31/arch8_huawei.trace.txt#L39-L41) | Direct 首次失败间隔 325 ms。两端能力位以十六进制打印，0x69 表示 GATT、Direct、可开热点、可加入热点。它不包含 Aware，也不保证已发现 Direct 服务。 |
| 14.380 → 15.647 | [Redmi L20–23](evidence/android-two-device-2026-12-31/arch8_redmi.trace.txt#L20-L23) | e1，接收方作热点主机。原生报 networkUnavailable。未保留这轮同等细度的 Redmi AP 拆除日志。 |
| 15.950 / 15.981 | [Redmi L26](evidence/android-two-device-2026-12-31/arch8_redmi.trace.txt#L26) · [华为 L52](evidence/android-two-device-2026-12-31/arch8_huawei.trace.txt#L52) | e2，双方同意发送方主持。两台时钟有偏差，按消息和代次匹配。 |
| 16.863 → 17.859 | [华为系统 L1–9](evidence/android-two-device-2026-12-31/arch8-huawei-host-lohs-success.txt#L1-L9) | 华为请求本地热点，996 ms 后系统报可用。此时还没有接收端取得 IP 的证据。 |
| 18.832 → 18.840 | DSH #6578 · [Redmi 系统 L12–15](evidence/android-two-device-2026-12-31/arch8-redmi-joiner-requestnetwork.txt#L12-L15) | 调试包请求 7144 到达 Wi‑Fi 工厂。此前 7142/7143 属于 Android。四条 7144 是同一请求的分发。 |
| 35.977 / 35.997 | [Redmi L31](evidence/android-two-device-2026-12-31/arch8_redmi.trace.txt#L31) · [华为 L58](evidence/android-two-device-2026-12-31/arch8_huawei.trace.txt#L58) | 两端各自首次出现 hotspot:timeout。Redmi 从工厂收到请求到此仅 **17.137 s**，华为从 e2 提议到此 **20.016 s**。缺少事件级日志，不能断言哪端先独立触发超时。 |
| 36.030 → 36.425 | [华为 AP L19–20](evidence/android-two-device-2026-12-31/arch8-huawei-host-lohs-success.txt#L19-L20) · [华为应用 L60–61](evidence/android-two-device-2026-12-31/arch8_huawei.trace.txt#L60-L61) · [Redmi L33–34](evidence/android-two-device-2026-12-31/arch8_redmi.trace.txt#L33-L34) | 华为 AP 在 36.030 仍运行，36.243 停止。华为先标 timeout 后报 controlUnavailable。Redmi 终值 networkUnavailable 覆盖了更早的超时。 |

**定位边界**　主机在请求加入后仍运行了一段时间。未见 7144 的用户选择结果、匹配 AP、关联完成、DHCP、onAvailable、有效 LinkProperties 或 Redmi 发出的 Ready。可能发生在系统等待选择、未匹配到 AP、关联失败、地址未就绪或回调漏记。现有摘录无法在它们之间作唯一判定。AP 停止后的 onL2Connected 也不能用来证明 Redmi 已加入。

### 1.2 DSH 已做的改动，哪些结论仍然成立

| 轮次 | 实际证据 | 复审判断 |
|---|---|---|
| 12-30 单机与反向 | [单机记录](android-redmi-device-evidence.md)、DSH #4776、#4952、#4966、[反向 Redmi 现场](evidence/android-two-device-2026-12-31/rev2_redmi_a.png) | 早期原生库打包、BLE 通知订阅、分片上限和建连计时器确实值得修复。反向曾收到华为 Ready，再进入系统选择流程，仍没有反向文件成功记录。 |
| arch2 | [Redmi 系统 L1–9](evidence/android-two-device-2026-12-31/arch2-redmi-miui-lohs-teardown.txt#L1-L9) | 副 Wi‑Fi 启动和 AP 拆除相邻，AP ready 后 76 ms 接口消失。可将本机主持标为暂不稳定，缺乏依据要求所有用户永久关闭双 Wi‑Fi。 |
| arch3–5 | [华为发 hostRole=1](evidence/android-two-device-2026-12-31/arch5_huawei.trace.txt#L47-L49) · [Redmi 收 host=null](evidence/android-two-device-2026-12-31/arch5_redmi.trace.txt#L26-L28) | arch5 直接证实换端信息消失，arch3/4 只有相似结果。当前 [Rust Propose](../../packages/core/src/nearby/wire.rs#L121-L125) 已携带 host，[arch6 接收 L26](evidence/android-two-device-2026-12-31/arch6_redmi.trace.txt#L26) 证实字段已往返。 |
| arch6 | [华为系统 L1–8](evidence/android-two-device-2026-12-31/arch6-huawei-host-lohs-ebusy-failure.txt#L1-L8) | 申请热点时 wlan0 busy 并触发系统恢复。停止 P2P 后再开热点是合理处理，现有证据不足以保证固定延时适用于所有设备。 |
| arch7 | [华为 L54–59](evidence/android-two-device-2026-12-31/arch7_huawei.trace.txt#L54-L59) | 能力由 0x69 变 0x01，相继出现 unsupported、permissionDenied、controlUnavailable、entranceEndRejected。当前 [能力分类](../../packages/localsend_isolates/lib/src/isolate/nearby_runtime.dart#L1147-L1191) 已区分权限和临时可用性，仍需验证释放是否完整。 |
| arch8 | 见上表 | 已确认华为启动成功，Redmi 请求到达系统，尚欠入网结果。现有代码给热点两端 80 秒，原生 join 看门狗 85 秒。这项修改不能回填 arch8 的结果。 |
| arch9–10 | DSH #6640、#6647、#6654、[发送端截图](evidence/android-two-device-2026-12-31/arch10_sender_b.png)、[华为末帧](evidence/android-two-device-2026-12-31/arch10_huawei.trace.txt#L37)、[Redmi 末帧](evidence/android-two-device-2026-12-31/arch10_redmi.trace.txt#L18) | arch9 后有其他应用取得焦点的记录。arch10 脚本报告向双方点击，末帧都在 verifying。留存材料无法判定哪一端完成本地确认，也不能判定另一应用是唯一原因。该轮没有验证 80 秒逻辑。 |

### 1.3 当前双机能力边界

手机上的调试包与本地最后 APK 相同。两端都支持 BLE 和 Wi‑Fi Direct，均未声明 Wi‑Fi Aware。复审时当前用户已授予对应系统权限。双机可验证 LAN、BLE 控制、Direct 和临时热点。需要另用两台支持 Aware 的设备验收 Aware。用户可得到与手机厂商互传相似的「附近找人，确认后自动选高速链路」体验，现有证据没有表明可与厂商系统互传协议互通，第三方应用也必须尊重系统授权。

## 2　现有代码的阻断点

优先级按对用户的影响排列。P0 会阻止建链、后续重试或破坏入口边界，P1 会影响特定网络、长传输或异常恢复。R1–R5 的输入、输出和断言在[实验记录](evidence/field-recheck-2026-12-31.md)内。

| 等级 | 发现与定位 | 修改要求和通过条件 |
|---|---|---|
| P0 · R1 | [核验拒绝](../../packages/localsend_isolates/lib/src/nearby/nearby_coordinator.dart#L1403-L1415) 产生 Reject，[失败处理](../../packages/localsend_isolates/lib/src/nearby/nearby_coordinator.dart#L3153-L3174) 可产生 Abort。[运行时](../../packages/localsend_isolates/lib/src/isolate/nearby_runtime.dart#L1316-L1355) 却先执行 [结束回收](../../packages/localsend_isolates/lib/src/isolate/nearby_runtime.dart#L1440-L1463)，[实际发送](../../packages/localsend_isolates/lib/src/isolate/nearby_runtime.dart#L3156-L3161) 查不到控制会话。实验仅提交了 Hello。 | 将结束拆成停止新工作、发终态消息、确认或超时、清理。拒绝立即显现在对端。清理错误只附在主因下，不改写用户看到的失败。 |
| P0 · R2 | [路径排序](../../packages/localsend_isolates/lib/src/nearby/nearby_coordinator.dart#L1046-L1067) 看双方能力，[实际打开 Direct](../../packages/localsend_isolates/lib/src/isolate/nearby_runtime.dart#L3388-L3402) 才发现缺发送方句柄。实验出现 Propose → Abort。 | 在 Propose 前验证发起所需服务记录。暂缺时短暂刷新，仍缺则跳过，不触发路径失败和对端开组。接收端可无句柄等待入组。 |
| P0 · R3 | [端点解析](../../app/lib/provider/network/nearby_bridge_provider.dart#L798-L829) 仅读指纹对应的 HTTPS 条目，[握手探测](../../packages/localsend_isolates/lib/src/isolate/nearby_runtime.dart#L2691-L2779) 缓存本 attempt 与网络代次的结果，多个端点串行共用 3 秒，[单端点请求](../../app/lib/util/nearby/nearby_lan_probe.dart) 内部又使用 5 秒。晚到端点实验的探测次数为 0。 | 绑定设备表变更和版本号，核验后补取受限的对端地址提示，最终选路前重新检查。保留原始失败类型，避免首个过期地址占完全部时间。 |
| P0 · R4 | [接收端 LAN Ready](../../packages/localsend_isolates/lib/src/nearby/nearby_coordinator.dart#L2108-L2148) 提交空 lease 并关闭控制。[桥接层](../../app/lib/provider/network/nearby_bridge_provider.dart#L430-L461) 对接收角色直接返回，普通 LAN 没有 [Nearby ingress 映射](../../app/lib/provider/network/server/controller/receive_controller.dart#L55-L91)。[已提交时断开控制](../../packages/localsend_isolates/lib/src/nearby/nearby_coordinator.dart#L3045-L3057) 不结束尝试，30 分钟后仍 committed。 | LAN 收端完成控制交接即回收 Nearby 槽位。后续 v2 接收仍由原服务单会话管理。连续正反向发送均可重新选中。 |
| P0 · R5 | [常量](../../packages/localsend_isolates/lib/model/nearby/nearby_types.dart#L45-L56) 与 [截止处理](../../packages/localsend_isolates/lib/src/nearby/nearby_coordinator.dart#L320-L372) 同时限制确认 90 秒、热点 80 秒、全程 150 秒。[发给平台的截止](../../packages/localsend_isolates/lib/src/nearby/nearby_coordinator.dart#L1993-L2009) 可以超出总期限。 | 选路时只分配剩余预算，期限和 UI 倒计时一致。双方确认后才进入单独的建链预算，避免用户核验挤掉入网时间。 |
| P0 · 热点状态 | [加入端](../../app/android/app/src/main/kotlin/org/localsend/localsend_app/nearby/NearbyHotspot.kt#L204-L291) 能证明请求已提交，Dart 随即上报 [SystemAuthorizationShownEvent](../../packages/localsend_isolates/lib/src/isolate/nearby_runtime.dart#L3457-L3471)，[等待参数分支](../../packages/localsend_isolates/lib/src/isolate/nearby_runtime.dart#L3633-L3646) 也如此。没有系统界面已出现的可靠回执。 | 改为 JoinRequested，继续等同一 Network 上的能力、地址、路由和对端可达性。缺回调和明确失败分开呈现。 |
| P0 · 无线资源 | [主持前等待 700 ms](../../app/android/app/src/main/kotlin/org/localsend/localsend_app/nearby/NearbyPlugin.kt#L693-L733) 的 Runnable 只查 disposed，[早退关闭](../../app/android/app/src/main/kotlin/org/localsend/localsend_app/nearby/NearbyPlugin.kt#L664-L679) 找不到尚未登记的路径也会回 closed。[Dart 迟到清理](../../packages/localsend_isolates/lib/src/isolate/nearby_runtime.dart#L3529-L3548) 只能事后补救。 | 延时前先占用唯一无线资源槽并登记可取消的任务。测试在 0、350、699 ms 取消，系统不得新开 AP，旧任务不得抢占新 epoch。 |
| P0 · 入口 | [admission](../../packages/core/src/nearby/admission.rs#L63-L69) 和 [resolve_route](../../packages/core/src/http/server/nearby_ingress.rs#L139-L175) 仍主要按本地 IP 和冻结集合决定 LAN。仅新增接口元数据无法完成策略。 | 入口必须能证明原网络归属。新网、同地址不同接口、未知归属都不能继承普通 LAN 快速接收。单独做准入测试，此问题未被证明是 arch8 的断点。 |
| P1 · 热点参数 | [主机只取名称与口令](../../app/android/app/src/main/kotlin/org/localsend/localsend_app/nearby/NearbyHotspot.kt#L372-L396)，[有口令一律 WPA2](../../app/android/app/src/main/kotlin/org/localsend/localsend_app/nearby/NearbyHotspot.kt#L192-L212)。[回调](../../app/android/app/src/main/kotlin/org/localsend/localsend_app/nearby/NearbyHotspot.kt#L228-L281) 可替换 network，但未同步清除旧 capsOk 与 linkProperties。 | 传真实安全类型，同一代 Network 聚合回调，换网立即清旧证据。未查明 arch8 的实际安全类型，不把 WPA 类型写成既定故障。 |
| P1 · 长传输 | [核心上限为 15 分钟](../../packages/core/src/nearby/lease.rs#L18)，[Rust 插件续租](../../packages/localsend_isolates/rust/src/nearby_runtime/mod.rs#L763-L785) 尚无 Dart 生产调用。上传途中失效和后续请求可能得到不同结果。 | 两端接入续租、会话级取消和可查询的最终状态。超过 15 分钟和跨文件边界仍需成功。不能靠取消过期机制解决。 |
| P1 · 接收收尾 | [发送侧已处理 prepare 前失败](../../app/lib/provider/network/send_provider.dart#L760-L774)，但 [失败事件](../../app/lib/provider/network/nearby_bridge_provider.dart#L394-L403) 的取消回调[面向发送方](../../app/lib/provider/network/nearby_bridge_provider.dart#L790-L795)。已提交且尚未收到 prepare 时没有可靠的远端兜底。 | 接收方建立等待 prepare 的期限，绑定到真正 session 后由服务事件收尾。网络中断、发送方退出和迟到取消均只回收对应 attempt。 |

### 前次复审逐项回验

下表将 [F01–F20 修复记录](review-fix-evidence.md) 与当前实现、当前测试和本轮设备范围分开。代码已接入只表明存在实现，真机结论以第 1 节为准。

| 旧编号 | 当前复审结论 |
|---|---|
| F01、F15 | 入口预限制、地址排除和租约元数据已有改进。仍须完成按接口、网络代次、地址作用域和来源匹配的判定。 |
| F02 | [本地端口已传 0](../../packages/localsend_isolates/lib/src/isolate/nearby_runtime.dart#L3794-L3804)，[Rust 按网络和源地址建连](../../packages/localsend_isolates/rust/src/nearby_runtime/direct.rs#L360-L385)。保留此改动，实机再核查实际源和目的。 |
| F03、F06 | Aware 已区分发布与订阅，分片与背压有测试。[原生 peerRef](../../app/android/app/src/main/kotlin/org/localsend/localsend_app/nearby/NearbyAware.kt#L1470) 在 Dart 控制与开链间尚未完整透传。双机无法覆盖该项。 |
| F04、F18 | Apple 未完成的受管流继续关闭能力。Linux 临时连接配置依 DSH 记录已有调整。本轮没有 Apple、Linux 或 Windows 无线端到端验收。 |
| F05、F07 | 运行时申请权限、核验入口和信任管理已有实现。真实弹框出现得到支持，确认是否到达双方仍需事件级验证。 |
| F08、F14 | 已有路径、释放记录及总期限。R5、对端释放未确认和跨代次迟到回调仍需回归。 |
| F09、F10 | 保留同时发起仲裁、可见期和连接归属守卫。双向同时点击要验证只产生一个会话。 |
| F11、F13 | 提交后允许独立控制连接断开、末包响应延迟释放、迟到路径补偿已有实现。R1、R4 与无线资源早退仍未闭环。 |
| F12、F16 | 已传递验证成功的 LAN 端点，临时路径已有 HTTPS 服务健康门槛。R3 的晚到和多地址、R4 的收端交接仍需修正。 |
| F17 | 已有扫描代次和可见性暂停恢复。原生因建链暂停发现时需同步真实状态并按剩余窗口恢复，避免 UI 仍显示可见。 |
| F19、F20 | 保留先登记绑定预期、授权失败清理、有界事件队列和 Bound 统一分发。还要验证终态帧真正写出、消费者重连后可恢复及敏感参数按代清除。 |

## 3　统一架构与执行顺序

### 3.1 一次点击只产生一个有效文件会话

```mermaid
flowchart TD
    A[LAN 组播及已有通道] --> C[设备候选与来源记录]
    B[BLE / Aware / Direct 服务发现] --> C
    C --> D[控制握手与双方核验]
    D --> E{验证过的 LAN 端点可达}
    E -->|是| F[确认交接并回收 Nearby 收端槽]
    E -->|否| G[按可执行条件选唯一临时路径]
    G --> H[冻结入口并取得无线资源]
    H --> I[双方网络就绪和端点交换]
    I --> J[租约与接收端授权]
    J --> K[绑定并确认唯一目标]
    K --> L[LocalSend v2 接收确认与传输]
    F --> L
    H -->|可恢复失败| M[双方释放本代资源]
    I -->|可恢复失败| M
    M -->|还有可行项且未提交| G
    M -->|耗尽或已取消| N[显示首因与恢复操作]
    L --> O[确认写入和结果，清理会话]
```

普通 LAN 设备仍能通过原有 LocalSend 入口发送，不以蓝牙授权为前提。图中描述从「附近」卡片发起的流程。对于新发现的匿名设备，先通过控制链路确认身份，再将其与 LAN 设备合并。没有控制通道的传统 LAN 对端继续遵循原有协议，不能标成已经通过附近核验。

| 组件 | 唯一职责 | 禁止跨越的边界 |
|---|---|---|
| Flutter / Refena | 选择文件、展示来源和核验、呈现系统授权提示、保存用户决定、显示传输结果 | 不根据按钮点击或原生 API 返回值自行把状态推进到成功 |
| Dart 协调器 | 管理尝试、确认、路径顺序、角色、期限、绑定提交、取消和资源归还 | 所有状态变化由带标识的事件驱动，平台任务不能自行发起下一条路径 |
| Dart 运行时与现有 isolate | 执行效果，维护控制连接、原生回调与租约映射，通过 parent actions 同步服务器状态 | 状态串行处理，控制 I/O 按连接排序，平台等待可取消。慢调用不能挡住拒绝、释放或超时 |
| Android 原生 | 暴露分项能力，管理 GATT、P2P 组、热点 reservation、NetworkCallback 与接口事实 | 每条临时 Wi‑Fi 路径只有一个所有者。只回收自己创建或持有的资源 |
| Rust 插件与 core | 控制消息编解码、TLS 身份、准入分类、租约、绑定、按指定网络拨号以及 v2 文件流 | 绑定及授权状态以 Rust 为准，Dart 可查询恢复。每次尝试只提交一个文件目标 |

**标识规则**　发现用 `source + generation + sourceHandle`，候选暂用滚动标记。完成握手后才按证书指纹关联。一次点击生成 attemptId，路径每次重新分配都递增 pathEpoch。原生任务携带 pathHandle 和 operationId。网络变化用本机 networkGeneration，租约用 leaseId，文件阶段再加入 sessionId 与 fileId。两端时间、Network 句柄、接口序号和本地租约号都只在本机解释。迟到事件只回收其原代资源，不得推进当前代。对端重复消息复用已确定的响应。

### 3.2 发现、核验和局域网优先

1. **并行发现。** LAN 监听持续运行。前台搜索按现有 15 秒窗口启动 BLE 和设备允许的 Wi‑Fi 服务发现，可见期 120 秒，观察有效期 30 秒。登记实际启动结果与拒绝原因，扫描和广播分别显示。只有 BLE 记录时，UI 写「已通过蓝牙发现，正在检查传输方式」。发现有效期届满可以移除普通候选，但不能拆掉已选择且仍在核验的控制连接。
2. **建立控制。** 复用可信连接，否则按 GATT、实际可用的 Aware、具备服务记录的 Direct 控制依次建立一条连接。需要先建组的控制方式必须在建组前限制入口。保留 BLE 的通知订阅、单片最多 512 字节且不超过协商 MTU 减去协议开销、8 秒单操作看门狗。20 秒建连计时在 OPEN 后停止。保留 GATT 时可停扫描，不能连带关闭正在使用的 GATT server。
3. **确认身份。** 两台设备显示相同核验内容。本地点击后记录 localConfirmed，收到对端 Confirm 才记录 peerConfirmed。UI 明确显示「本机已确认，等待对方」。前后台变化按 attemptId 恢复仍待处理的提示，不能把窗口消失视为同意。信任只绑定已核验证书，变更要求重新核验，仍保留文件接收决定。
4. **探测已有 LAN。** 在 TLS 身份可用后查询同指纹设备的 HTTPS 通道。监听通道变更，缓存键包含 attempt、网络代次和端点集合版本。一次最多并发两个探测，总预算 3 秒。旧网络或取消时主动关闭请求。核验期间增加端点即使网络代次不变也要失效负缓存。第一次查空，双方确认后再做一次最终解析。
5. **补足组播受阻的场景。** 新端在双方核验后通过加密控制消息互换本次可用 LAN 地址和 v2 监听端口。只接受当前相连网络上可证明同链路的有限数量 IP 字面量，排除自身、回环、组播、广播和无关网络。禁止域名、代理、重定向及任意 URL。IPv6 链路本地地址按本端接口补 scope。提示只用于探测，必须用控制连接确认的指纹固定 HTTPS 身份，GET `/api/localsend/v2/info` 成功才进入选路。探测失败保留原因，继续离线路径。若已验证的身份发生冲突，停止该次协商并提示重新核验。
6. **LAN 交接。** 发送方用验证过的实际 host、port、指纹生成一次性目标，双方对 Ready 与接管结果达成一致。接收端无需临时路径租约，完成控制交接即终结本次 Nearby 协商并归还槽位，保留短时去重记录。普通 v2 的 prepare、人工决定、文件进度和取消继续归原服务。不得让普通 LAN 的下一笔请求按 IP 猜测属于哪个附近会话。发送方等待普通发送结果后完成一次本地通知。对旧端收到了 LAN Ready 也要在本地独立完成交接。

### 3.3 确定性选路和热点角色

**所有路径先检查真实可执行条件，再按表中顺序选择第一条。** 提议方固定为文件发送方，接收方核对本机条件后 Accept 或给出可解释的 Unavailable。对端看不见的本地资源只声明能否使用，禁止把另一台手机的原生句柄当成本机句柄。

| 顺序 | 参与条件 | 不满足时的行为 |
|---|---|---|
| 1　LAN | 同指纹 HTTPS、真实端点、当前代可达 | 保留探测结果，继续下面的评估 |
| 2　Aware | 双端硬件、运行时、权限均满足，存在当前发现会话的 peer 对应关系，支持所需的入站与出站能力 | 本次两机直接跳过。支持设备要把被动端 peerRef 对应至本轮路径。参见 [Android Aware](https://developer.android.com/develop/connectivity/wifi/wifi-aware)。 |
| 3　Direct | 可复用已核验的组，或发起端有该候选当代有效的 DNS-SD 服务句柄、对端可响应，当前没有冲突的无线任务 | 缺句柄时只做一次最多 2 秒服务刷新，仍缺记为 skipped/noServiceHandle。普通 peer 列表和 BLE 地址不作为 Direct 目标。[Android 服务发现](https://developer.android.com/develop/connectivity/wifi/nsd-wifi-direct) |
| 4　临时热点 | 至少一组 host + join 的角色组合可行，双端具备受限 v2 监听及存活控制连接 | 两个角色组合都不成立时返回具体能力缺口，保留文件选择。不得自动改系统设置。 |

**热点选择算法**　对「本端主持、对端加入」和「对端主持、本端加入」各计算一次资格。排除本轮已试角色、缺权限、系统明确不支持或已有其他路径占用的组合。对剩余组合依次比较近期同环境完整传输成功、近期 AP 稳定且收到对端 Ready、近期 AP 稳定启动、无记录、刚刚 busy 或 AP 被系统快速拆除。并列时接收方主持。候选排序只由发送方计算，提议明确带 host，接收方只能接受或回拒。临时故障记录按本机无线环境代次及短时有效期衰减，建议初值 5 分钟，网络环境变化重新检查。一次尝试最多交换一次主持角色。用户明确取消、身份不符和权限被撤销均停止，不换端绕过决定。

两机初次运行没有历史时仍可能先尝试 Redmi 主持。若现场需要隔离变量，测试构建提供仅限调试的路径和主持角色约束，不改生产优先级。确认华为主持更稳定后，近期记录使两种文件方向均优先华为主持。调试约束和自动选路必须分别记分。

| 文件方向 | 华为 | Redmi | 发起 v2 绑定与上传 | 接收并决定是否保存 |
|---|---|---|---|---|
| 华为 → Redmi | 开热点，发布华为本地地址 | 加入，取得自身分配地址 | 华为拨 Redmi 的加入端地址和监听端口 | Redmi |
| Redmi → 华为 | 开热点，发布华为本地地址 | 加入，取得自身分配地址 | Redmi 用指定 Network 拨华为的热点地址和监听端口 | 华为 |

谁是热点主机、谁是 Direct 组主、谁发起控制 TLS、谁发文件是四个不同的角色。**华为发文件时，热点能开成功还需要华为能连入 Redmi 的服务。** 只测试加入端到网关的连通性无法覆盖这个方向。

## 4　不在同一局域网时，如何把文件实际送达

### 4.1 原生无线资源和系统入网

应用在第一次可能创建或接纳临时网络前完成入口登记。Android 用单一资源管理器协调 Direct、Aware 和热点，BLE 控制与该槽位独立。每个操作都要有申请、持有、释放中、已释放四种状态。现有 [NearbyPlugin](../../app/android/app/src/main/kotlin/org/localsend/localsend_app/nearby/NearbyPlugin.kt#L693-L761)、[Direct 发现](../../app/android/app/src/main/kotlin/org/localsend/localsend_app/nearby/NearbyDirect.kt#L389-L428) 和 [热点实现](../../app/android/app/src/main/kotlin/org/localsend/localsend_app/nearby/NearbyHotspot.kt#L101-L164) 统一遵循以下执行顺序。

1. **停止冲突工作。** 接受热点路径后，两端暂停冲突的 Wi‑Fi 扫描、服务注册与本应用持有的未完成组操作，保持 BLE。跟踪停止操作结果、组状态与网络变化。系统回调只表明相应操作的结果，不能作为底层无线芯片必然空闲的证明。若控制连接本身依赖将被拆除的组，必须先完成替代控制通道的身份确认和交接，否则结束该次协商。不能边拆控制组边等原组发热点参数。
2. **保证撤销生效。** 在主线程延时或异步调用前登记 pending 操作。closePath、失去前台导致的显式取消、超时和 dispose 都移除 pending 任务并递增操作代次。平台回调到达时重新核查所有者。已过期的 reservation 立即关闭，迟到 NetworkCallback 立即注销。只有释放动作完成或确认本端从未启动，才能发送 Released。释放未确认时保留入口限制，阻止另一条临时路径抢跑。
3. **主持端创建本地热点。** 使用系统 LocalOnlyHotspot 并持有其 reservation。记录 onStarted、接口候选、实际地址和 onStopped/onFailed。当前实现通过接口差异推断 AP 地址，遇到多网卡新增、wlan0 复用和多个私网地址时必须校验来源，无法唯一归属时停止猜测。确认监听覆盖新地址后才发布参数。只有在尚未调用系统开热点、资源预检仍忙时，才在剩余预算内等一次资源释放并复查。系统启动失败则保留原始错误码，走本代释放和换端规则，同一角色不重复开热点。
4. **双方明确无线参数。** 热点取得的 SSID、真实 securityType、凭据及适用频段只通过已核验的控制通道传输。仅当平台能够可靠取得时附加频段信息。WPA2 和 WPA3 使用相应的系统构造方法，过渡模式选择双方共同支持且 AP 明确允许的方式，未知安全类型、非法口令、意外开放的热点直接报不兼容。禁止把未知类型当作无密码。释放时清空参数，不保存到普通 Wi‑Fi 配置、数据库或日志。[SoftApConfiguration](https://developer.android.com/reference/android/net/wifi/SoftApConfiguration) 和 [WifiNetworkSpecifier.Builder](https://developer.android.com/reference/android/net/wifi/WifiNetworkSpecifier.Builder) 给出了相应接口。
5. **加入端由系统授权。** 请求 Wi‑Fi transport 的本地网络，移除 INTERNET 要求，保持请求回调至传输结束。发起前显示「请在系统提示中选择连接，临时网络可能无法上网」。系统可复用既往批准记录，不能要求每次都出现弹窗。无响应时提示回到应用检查系统选择界面，给出取消或重新发起操作。显式重试必须先注销旧请求，使用新代次，不在后台自动反复弹框。Android 的 [网络请求流程](https://developer.android.com/develop/connectivity/wifi/wifi-bootstrap) 和 [本地热点要求](https://developer.android.com/develop/connectivity/wifi/localonlyhotspot) 是本段依据。
6. **确认同一个网络已可用。** 聚合键为 pathHandle、operationId、Network。先记录 onAvailable，再用回调参数收集能力和 LinkProperties，要求 Wi‑Fi、非 VPN、有效本机地址、接口及到对端的适用路由。SSID 被系统隐藏时不以空值误报拒绝，也不能靠未知 SSID 放行文件，仍需路径内双向身份验证。Network 改变时清除旧地址与能力。onLost 只影响对应 Network。onUnavailable 记录「系统未提供可用网络」，无明确用户动作时不写成用户拒绝。参见 [NetworkCallback](https://developer.android.com/reference/android/net/ConnectivityManager.NetworkCallback)。
7. **区分请求与实际路由。** [加入端 emitLinkReady](../../app/android/app/src/main/kotlin/org/localsend/localsend_app/nearby/NearbyHotspot.kt#L615-L633) 当前给出的是自己的地址。内部模型应改名为 localIp，不得用作 remoteHost。对端地址来自对方 Ready。加入端用本地 Network 句柄在 connect 之前逐 socket 绑定，主机在无可用 Network 对象时绑定已证实属于 AP 的源地址及临时源端口。保留 [Rust 现有实现](../../packages/localsend_isolates/rust/src/nearby_runtime/direct.rs#L348-L409)，增加拨号后的实际源、接口与对端校验。不得绑定整个进程或静默退回默认网卡。多 STA 支持只作为提示，见 [WifiManager](https://developer.android.com/reference/android/net/wifi/WifiManager) 与 [Android NDK 网络接口](https://developer.android.com/ndk/reference/group/networking)。

### 4.2 绑定、接收和传输的严格顺序

以华为发送、华为开热点为例。Redmi 发送时保持开热点的角色，交换下图从 Grant 到文件结果的收发方向。两端都需启动健康的 v2 HTTPS 监听，并使用实际端口。

```mermaid
sequenceDiagram
    participant H as 华为 发送方及热点主机
    participant R as Redmi 接收方及加入端
    participant A as Redmi Android 网络服务
    H->>R: Propose(hotspot, host=sender, epoch)
    R->>H: Accept(epoch)
    Note over H,R: 各自限制入口，确认冲突无线资源已释放
    H->>H: 开热点，确认本机接口和监听
    H->>R: LinkParameters(受保护的网络参数)
    H->>R: Ready(华为地址和监听端口)
    R->>A: requestNetwork
    A-->>R: 可用网络、能力与链路属性
    R->>H: Ready(Redmi 地址和监听端口)
    Note over H,R: 各自用本机网络和对方端点创建本地租约
    R->>R: 登记绑定预期，生成本代授权
    R->>H: Grant(一次性票据及有效期)
    H->>R: 在指定网络上进行 mTLS 和 bind
    R->>R: 校验入口、对端和租约，发布 Bound
    R-->>H: 返回绑定结果
    H->>R: v2 prepare-upload
    R-->>H: 用户选择接收的文件
    H->>R: v2 upload
    R->>R: 写入、校验、确认目标可见
    R-->>H: 返回每个文件最终结果
    Note over H,R: 完成在途响应，释放租约和网络，恢复发现
```

- **Ready 是本端事实。** 热点两侧都必须交换地址和 v2 监听端口。LinkParameters 与 Ready 到达顺序可以互换，只有等待条件都成立才执行后续动作。发送方须有 localReady、remoteReady、本代租约和 Grant。现有 [协调器发送条件](../../packages/localsend_isolates/lib/src/nearby/nearby_coordinator.dart#L2201-L2255) 没有显式检查 remoteReady，[运行时](../../packages/localsend_isolates/lib/src/isolate/nearby_runtime.dart#L3929-L3949) 无租约就报绑定失败。新条件把缺远端端点记为等待或协议错误，不能把本机地址填进去。
- **绑定前授权。** 接收方先完成本代租约和 bindExpect，再发 Grant。保留 [运行时先登记再执行关键效果](../../packages/localsend_isolates/lib/src/isolate/nearby_runtime.dart#L1395-L1415) 的顺序，登记失败禁止发票。使用现有 `POST /yolocalsend/nearby/v1/bind`，校验双方证书、本机入口、对端地址、attemptId、pathEpoch、有效票据和对应 lease。绑定响应丢失时只对原绑定查询或幂等重放一次，结果不明时禁止并行换网和重复 prepare。
- **准入收紧。** 对原 LAN 冻结网络标识、接口索引、地址及 IPv6 scope、前缀和允许的路由策略。接入时联合校验本地目的、对端来源、实际接口证据与临时路径登记。地址反查只能提供接口候选。接口重叠、来源无法确认或平台无法判别时，不授予普通 LAN 权限。未绑定临时入口只允许绑定端点。已绑定只允许所属会话的必要 v2 操作。只有明确的原 LAN 可以继续原策略。过期、取消或换网立即关闭该代准入。
- **文件结果。** 只在绑定成功后发一次 prepare。附近核验用于确认身份，接收端仍决定接收哪些文件。保留核心的单上传会话与服务事件，区分对方拒绝、忙碌、服务端 PIN、存储不足、SAF 写入失败、校验失败和对端中断。每个文件关联最终落盘状态，缓存转相册、文件重命名或目标提交失败不能显示全成功。最后响应写出与文件句柄完成后才释放网络。用户取消走当前会话的反向取消，未取得 remoteSessionId 时登记待取消并在返回后执行一次。
- **无重复发送。** 一旦已提交目标，禁止由协调器自动换网重传。断线时保留已完成文件结果和未成功的选择。重试重新协商租约和会话，明确排除已成功文件。控制独立掉线后让已验证的数据会话继续，数据网络丢失再按会话失败处理。

### 4.3 控制消息契约与交接

保留现有控制信封 v、type、attemptId、pathEpoch、seq。对协议的以下扩展属于待实施内容。双方在 Hello 中各自声明可识别的可选扩展，只有双向声明成功才使用新消息。保留现有广播描述符长度和 v2 文件协议。不能在现有只读低八位的能力掩码中直接增加未经协商的必需位。

| 消息或事件 | 执行约束 |
|---|---|
| Hello、Confirm、Reject | 每条消息绑定当前控制连接和尝试。Confirm 幂等。用户拒绝用独立原因，避免和权限缺失混用。 |
| 新增 RouteHints | 双方确认后限次交换 LAN 端点、可主持与可加入的健康摘要、角色限制。不能广播稳定身份或内网地址。旧端只按已有设备表探测。 |
| Propose、Accept、Unavailable | 热点提议必须明确 host，支持扩展时 Accept 回显路径、角色与本代标识。旧端不支持显式换端时只按共同理解的默认角色协商，防止两端同时开热点。 |
| LinkParameters、Ready | 用统一结构承载安全类型与匹配信息。Ready 表示真实网络和本机监听就绪。LAN 交接增加接管确认，旧端采用有界写出与本地交接结束。 |
| Grant、Bound | Grant 属于当前代。Bound 为 Rust 的本地绑定事实，发送方依赖绑定响应。进程内消费者断订后可按当前尝试查询快照，不靠猜测补发 Grant。 |
| Abort、Released、终态回执 | 中止路径与取消整笔尝试分开。可恢复的路径失败等双端 Released，旧代回执只更新原释放记录。终态消息记录入队、载体写完、对端回执三层结果。 |
| 本地 TransferFinished | 结果包含阶段、成功项、失败项、取消原因、是否收到最终响应。接收和发送都有结束路径，重复通知不重复释放。 |

所有扩展必须同时修改 [Rust 控制结构和验证](../../packages/core/src/nearby/wire.rs#L107-L183)、插件编解码、[Dart 收包](../../packages/localsend_isolates/lib/src/isolate/nearby_runtime.dart#L2866-L2945)、[发包](../../packages/localsend_isolates/lib/src/isolate/nearby_runtime.dart#L3163-L3275)、原生适配与测试。增加 Dart → 真实 Rust 编解码 → Dart 的固定样本往返检查，逐字段断言，并覆盖新旧端混用、缺字段和未知类型。仅验证 Dart map 无法防止 arch5 再次出现。

## 5　超时、结束与数据完整性

### 5.1 统一时间来源

**要求**　取消「点选后固定 150 秒覆盖一切」的外层计时方式，改为连续的分段预算。每段由协调器持有唯一业务截止时间，采用单调时钟，传给另一端的是剩余时长。新端在应答中把双方可承诺的较短时长作为有效值。每次调用、排队、重试都扣减经过的时间，不能重新计满。UI、Dart、原生和 Rust 展示或执行同一个有效剩余量。

| 阶段 | 建议初值与依据 | 超时后唯一动作 |
|---|---|---|
| 控制连接 | 总计 20 秒，沿用现值。GATT 单操作最多 8 秒且不超过剩余时间 | 取消未完成连接。OPEN 后停止 setup 计时，后续仅管在途操作。 |
| 双方核验 | 从可呈现核验起 90 秒，沿用现值。记录哪边尚未确认 | 通知对端核验超时并回收。不能把核验超时报成热点失败。 |
| 选路至绑定 | 双端确认后共用 150 秒。保留旧总量作为独立建链上限，覆盖常见快速失败和一轮完整的热点等待 | 任一阶段到期先判断可恢复性。总量用完即退出并保留具体断点。 |
| 选路与网络准备 | 最终 LAN 探测 3 秒，Direct 补发现 2 秒，普通临时路径 20 秒。热点提议到双端 Ready 最多 80 秒，其中包括主持端启动和用户等待。主持端本地启动看门狗沿用 15 秒 | 以阶段预算和建链剩余量中较小者为准。操作开始前确认证据与时间足够，避免最后数秒再弹系统框。 |
| 绑定 | 沿用票据最长 60 秒、单次 TCP 连接 5 秒。绑定有效期再取建链剩余量的较小值 | 明确未绑定才可回退。票据过期或状态不明时结束本次，不将旧票据带入下一轮。 |
| 结束与释放 | 终态帧写出及确认最多 2 秒，释放确认最多 5 秒。取自现有取消和释放窗口 | 对端不可达也要完成本端回收。无线资源状态不明时记录待清理，不并发开第二个临时网络。 |
| 已绑定等待 prepare | 接收方等待首个 prepare 建议 30 秒，在文件列表和必要元数据已预备好时才允许提交网络目标 | 逾期查询一次是否已有活跃服务会话。无会话则结束并释放，已经进入人工接收决定则切换到接收流程的等待策略。 |
| 长传输 | 继续使用 15 分钟租约上限。活跃端建议每 5 分钟续租，并在下一个文件前核对剩余量。5 分钟留出两次额外续期机会 | 恢复前台立即检查。失效或接口丢失时停止新文件并取消在途会话，进度停滞需检查真实写入和网络状态，禁止无限空续。 |

这些是待验证的工程初值。80 秒是路径上限，不能再追加第二个 60 秒。原生 85 秒只用于进程异常时保底清理，收到取消应立刻停止。若用户明确拒绝，立即退出，不等待业务期限。两次完整热点尝试的最大值超过 150 秒，因此不保证第二次也有完整窗口。换端前先扣除必要的释放与绑定余量，没有合理等待时间就提供显式重试。

### 5.2 控制通道必须能把最后一条消息发出去

按 attemptId 串行处理 closing → terminalWritten → resourcesReleased。进入 closing 后拒绝新的开链和文件提交，保留传输映射并冻结首因。发送 Reject、Abort 或最后交接消息，等待载体完成或到达清理期限。再执行 [关闭会话](../../packages/localsend_isolates/lib/src/isolate/nearby_runtime.dart#L2608-L2645)、清空凭据与尝试记录。终态事件应包括 primaryFailure、lastProgress、cleanupErrors 三类信息。

单改 Dart 调用顺序还不够。[Rust 控制任务](../../packages/localsend_isolates/rust/src/nearby_runtime/control.rs#L740-L768) 返回与原生链路写完是不同事件。需将控制消息序号关联至最后一片出站字节。在原生 GATT 写入或 indication 获得完成回调后再通知运行时。支持终态回执的对端再确认已处理。即使控制已经断开，本地也能按原始错误关停。禁止因一次 cleanup 异常把「加入热点超时」替换成「此设备不支持」。

### 5.3 失败恢复与所有权

| 当前状态 | 事件 | 收敛规则 |
|---|---|---|
| 未提交 | 临时资源忙、明确路径不可用 | 发送本代 Abort，双方关闭平台路径和租约，确认 Released，再提议未试的组合。旧代迟到确认只回写原记录。 |
| 未提交 | 权限撤销、用户取消、身份冲突 | 终止整笔，回收本端所有资源。恢复后须由用户重新发起。 |
| 已提交、无 prepare | 发送端准备失败、异常退出 | 本端通知会话失败，接收方按同一 attempt 清理。对端完全失联由等待 prepare 期限兜底。 |
| 传输中 | 控制断开，数据仍通 | 继续已有数据面。不得启动第二次 prepare。 |
| 传输中 | 数据失联、取消、租约到期 | 停止新请求，按 sessionId 取消已接收的上传，明确临时文件和 SAF 句柄状态，完成错误结果后释放。 |
| 已结束 | 重复 Bound、取消、迟到平台回调 | 通过 attempt、epoch、lease 和操作标识检查，重复处理不重复打开文件、完成通知或释放其他路径。 |

保留[接收完成调度](../../app/lib/provider/network/server/controller/nearby_completion_scheduler.dart)和核心末包响应机制。为 Rust 服务增加可观测的响应结束事件，按会话关联最后一次写入。清理顺序为停止新提交、完成或取消在途文件、结束响应、注销绑定和租约、关闭本应用持有的组或网络请求、核实接口归属后结束入口限制、恢复剩余可见与扫描窗口。崩溃恢复时只核对本应用拥有的残留任务，不自动重发文件。

## 6　具体实现落点与复审门槛

这些是同一交付的依赖关系。每一项都要覆盖成功、拒绝、取消、重复事件与乱序回调，不能独立据此宣称收发正常。

| 工作范围 | 应修改的接口与行为 | 可核验结果 |
|---|---|---|
| Flutter 交互 | [bridge](../../app/lib/provider/network/nearby_bridge_provider.dart)、[生命周期](../../app/lib/widget/nearby/nearby_lifecycle_listener.dart)、[发送](../../app/lib/provider/network/send_provider.dart)、[接收](../../app/lib/provider/network/server/controller/receive_controller.dart) | 两端确认位各自可见。系统授权期间不误取消。LAN 接管后收端释放，失败后保留文件与重新选择入口。 |
| 发现与选路 | [协调器](../../packages/localsend_isolates/lib/src/nearby/nearby_coordinator.dart)、[事件](../../packages/localsend_isolates/lib/src/nearby/nearby_runtime_events.dart)、[效果](../../packages/localsend_isolates/lib/src/nearby/nearby_effects.dart)、[LAN 设备表](../../app/lib/provider/network/nearby_devices_provider.dart) | 路径计划包含能力、可用来源、跳过原因、主持角色、剩余时间和历史健康。真实句柄仅在本机使用。R2、R3、R5 转为通过。 |
| 运行时 | [NearbyRuntime](../../packages/localsend_isolates/lib/src/isolate/nearby_runtime.dart)、[原生适配器](../../packages/localsend_isolates/lib/util/nearby_native_channel_adapter.dart)、[Rust 桥](../../packages/localsend_isolates/lib/util/nearby_rust_bridge.dart) | 先发送后收尾，支持 LAN 交接、精确授权阶段、更新期限、操作令牌、Bound 恢复和续租。R1、R4 转为通过。 |
| Android | [Plugin](../../app/android/app/src/main/kotlin/org/localsend/localsend_app/nearby/NearbyPlugin.kt)、[Capabilities](../../app/android/app/src/main/kotlin/org/localsend/localsend_app/nearby/NearbyCapabilities.kt)、[BLE](../../app/android/app/src/main/kotlin/org/localsend/localsend_app/nearby/NearbyBle.kt)、[Direct](../../app/android/app/src/main/kotlin/org/localsend/localsend_app/nearby/NearbyDirect.kt)、[Aware](../../app/android/app/src/main/kotlin/org/localsend/localsend_app/nearby/NearbyAware.kt)、[Hotspot](../../app/android/app/src/main/kotlin/org/localsend/localsend_app/nearby/NearbyHotspot.kt) | 分离可扫描、可广播、可建控制、能开热点和能加入。取消先于延迟启动生效。同一 Network 的地址、能力和路由一致。回调与 reservation 成对归还。 |
| Rust 核心和插件 | [wire](../../packages/core/src/nearby/wire.rs)、[入口](../../packages/core/src/http/server/nearby_ingress.rs)、[lease](../../packages/core/src/nearby/lease.rs)、[direct](../../packages/localsend_isolates/rust/src/nearby_runtime/direct.rs)、[FRB API](../../packages/localsend_isolates/rust/src/api/nearby.rs) | 跨语言字段往返一致，临时入口识别准确，终态写出可确认，续租和失效能通知对应服务会话。更新 FRB 后重新生成绑定。 |
| 质量与用户提示 | 现有 app 和 isolates 测试、Rust full、原生事件回放、双机验收，以及 Slang 源文案 | 自动化以阶段条件等待，使用可识别控件，状态不符即保存证据，脚本点击返回不计业务成功。 |

## 7　双机复测与定位手册

### 7.1 每次联调只改变一个变量

1. 记录两个调试包的摘要、权限快照、网络拓扑、是否冷启动、发送方向、是否首次核验，使用专用的无敏感内容样本。预先记录字节数和 SHA‑256。确保两机测试过程中可交互。脚本检查当前前台归属，只在本应用或预期系统选择界面继续操作。意外切出时归类为中断，保留此前所有事件。
2. 先在同一可通信局域网用普通 v2 发送小文件，两个方向各一次，验证监听、接收决定和保存。随后仍在同一网络通过附近卡片发送，确认命中 LAN，临时网络申请次数为零。再模拟设备表初始为空、稍后出现和组播不可用三种情况，核查真正的探测次数。
3. 验证离线能力时保证两机没有可达的共同 LAN，保留蓝牙和 Wi‑Fi 无线功能。先用诊断约束让华为直接主持，保持 Redmi 加入，暂时去掉无关 Direct 和 Redmi 主持重试对结果的干扰。两个方向分别从 1 KiB 已知内容文件开始，成功后再扩大样本。日志必须证明上传 socket 实际使用临时路径。
4. 同样拓扑恢复完整自动选路，验证无 Direct 句柄跳过、已有服务记录时 Direct 真正建组、首个主持失败后只换端一次、旧资源释放后可以重试。诊断约束下的成功不计入自动选路通过数。
5. 另外复测系统切换焦点、显式拒绝、延迟确认、无回调、取消、对端退出及恢复前台。对比双 Wi‑Fi 配置时单独记录环境因素，不将修改系统配置作为正常使用条件。

### 7.2 诊断日志必须能回答的问题

每条事件写入本轮随机 traceId、设备角色、本机单调时间、序号、path、epoch、网络代次、操作代次、阶段、结果、标准错误、原生原因码、剩余预算。跨端按控制消息 seq 与收发方向对齐。日志使用有限容量缓冲，结束后按双方同一 traceId 导出。只保留地址族、接口类别、是否命中选定网络等必要事实。禁止记录原始 SSID、口令、BSSID、MAC、PIN、票据、完整指纹、文件名或控制帧内容。

| 最后成功的事件 | 还缺什么 | 下一处检查 |
|---|---|---|
| 发现候选 | 没有控制 OPEN | 服务记录所属代、GATT 订阅与分片回调、握手耗时、是否健康监听 |
| 两端弹框 | 没收到双方 Confirm | 各端 dialogShown、confirmTapped、localConfirmed、控制写出、peerConfirmed 和生命周期。点击记录单独保存。 |
| 已确认但未选 LAN | LAN 端点或探测结果缺失 | 记录解析版本和数量、查空、连接超时、证书不匹配或 HTTP 状态。无 LAN 时再看 Direct 的 handlePresent 与本代服务发现是否匹配。 |
| Direct 已提议 | 无组形成 | 发起端是否进入系统 connect、操作结果、groupFormed、GO、接口和控制端口。无句柄时根本不应出现提议。 |
| 主机 onStarted | 没有对端加入请求 | 检查本机接口是否确认、参数是否完整、LinkParameters 是否实际送达、加入端是否可交互。 |
| requestNetwork 已提交 | 没有 onAvailable | 关联请求号，检查系统选择、AP 是否仍在、是否匹配、安全类型、系统终止回调和应用主动注销时刻。没有证据则报告「等待系统入网超时」。 |
| onAvailable | 没有加入端 Ready | 逐一检查同 Network 的 capabilities、LinkProperties、IPv4、接口名、到对方的路由和服务监听。 |
| 双端 Ready | 没有 Grant 或 bind | 检查双方端点是否颠倒、租约登记与 bindExpect 的结果、实际拨号网络、TCP、mTLS 和绑定响应。禁止在未绑定的临时入口增加普通 info 探测。 |
| 已绑定 | 没有接收弹窗 | 检查 Bound 分发与恢复、唯一目标、所选文件、prepare 是否发出、HTTP 响应、服务单会话占用和接收决定。 |
| 已有传输进度 | 不能完成或下一次卡住 | 对照两端字节数、临时文件提交、校验、最后响应、SessionEnd、释放回执、网络请求数和下次候选可选性。 |

### 7.3 完整验收矩阵

| 场景 | 必须覆盖 | 成功判据 |
|---|---|---|
| 普通 LAN、附近转 LAN | 华为发、Redmi 发，冷启动和热启动，晚到端点、失效首地址、仅组播受阻 | 路径选择与探测一致，未无故开组。接收结束后立刻互换方向仍可收发。 |
| 离线固定华为主持 | 双向各自尝试授权首次出现、已获同意、用户明确拒绝、等待 25 秒和 60 秒 | 有效等待不在旧 20 秒处结束。拒绝能明确收尾，成功用例有同一临时网络的绑定和落盘证据。 |
| 完整自动离线 | 双向分别覆盖只有 BLE 观察、真实 Direct 服务记录、Redmi AP 快速停止、华为 busy、同代重复消息 | 正确跳过、建组或切换主持，只有一次目标提交和一次接收请求。无需用户手动修改系统配置。 |
| 竞争和生命周期 | 同时点发送、核验期间切出并返回、系统弹窗、权限撤销、取消延迟启动、迟到 Ready 和 Released | 一次尝试一个明确终态，旧回调不能改变下一次选路。无残余 AP、组或卡死的按钮。 |
| 多网卡与准入 | 蜂窝和原 Wi‑Fi 并存、VPN、相同私网前缀、IPv6 scope、网络代次变化 | 路由与租约一致。临时入口不继承普通 LAN 自动接收，无法确认网络归属时停止。 |
| 文件与异常 | 小文件、空文件、100 MiB、多文件、超过 15 分钟的传输、空间不足、SAF 与相册、两端主动取消、末包断网 | 成功文件字节数和摘要与发送样本一致，真实目标可读，无重复落盘。失败项有独立结果和新的重试入口。 |
| 启用其他平台能力 | 额外的 Aware 双机、跨平台服务与受管流 | 单独记录平台实测与版本。无对应验证的能力不宣称具备厂商级互通。 |

**发布门槛**　沿用[原验收指标](implementation.md#L249-L260)，普通 LAN、附近转 LAN、自动离线各自按方向统计，每组 20 轮，至少 19 轮完成发现、连接及文件校验，发现 P95 不超过 15 秒。专项诊断和故意中断单列，意外中断与失败保留在原始记录中，不用成功样本替换。连续 20 轮取消或断链后残留为零。错投、错误出口、越权、重复接收或文件损坏任一出现即不通过。

**本次状态**　已有材料能确认控制协商、换端和华为 AP 启动曾分别成功。自动离线正反向均没有可验收的文件传输样本。下一条最有价值的证据是同一轮 Redmi 的网络回调、地址和 Ready 与华为的接收记录。取得这些以后，继续用相同 traceId 核对绑定、prepare、上传、落盘及撤网，直到两种文件方向都能从空闲开始并回到空闲。
