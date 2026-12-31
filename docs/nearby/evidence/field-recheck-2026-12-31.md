# 双机复审证据与复现实验

[返回完整复审与架构方案](../field-review-2026-12-31.md)

## 1　样本与版本

本次复审取自 2026-12-31 的 `dev` 工作区，HEAD 为 `0ec50e58`。开始取证时 `git status --porcelain --untracked-files=all` 有 311 条，其中包括未跟踪源码、文档和证据。仅检出该提交无法复原本次样本。以下时间使用设备和本机日志的原始时间，同机计算持续时间。跨机用轮次、角色、路径和 epoch 对齐，毫秒差值不用于判断因果。

| 项目 | Huawei | Redmi |
|---|---|---|
| 型号、Android API | CET-AL00，31 | M2012K10C，33 |
| 系统 feature | BLE、Wi‑Fi Direct，未声明 Aware | BLE、Wi‑Fi Direct，未声明 Aware |
| 复审时主用户已授予 | 蓝牙扫描、连接、广播，精确位置 | 蓝牙扫描、连接、广播，附近 Wi‑Fi 设备 |
| 无线状态快照 | Wi‑Fi 与蓝牙开启，位置服务开启 | Wi‑Fi 与蓝牙开启，位置服务开启 |
| 调试包安装时间 | 09:31:38 | 09:31:21 |

两台手机均有另装的正式版。用设备包管理器定位 `org.localsend.localsend_app.debug` 的 base.apk，分别在手机上算 SHA-256，与本地 `app/build/app/outputs/flutter-apk/app-debug.apk` 一致。调试包 versionName 为 1.0，versionCode 为 1，targetSdk 为 37。文件大小 395,040,710 字节，摘要为 `e447321577e52224a6162f10cbfb4bde38e8acc68d8a51524fd6b98d7a3340ef`。

APK 文件时间为 09:30:58。arch8 早于它。DSH 主会话 #6665 在 09:36:13 删除了运行时两处提议打印，不能把当前工作区、arch8 和手机上的最后包混作同一构建。`pm`、`dumpsys`、`logcat -d` 和校验包均为只读操作。本次未清日志、切前台、改权限、改双 Wi‑Fi 设置、安装应用或发文件。

## 2　双机原始日志索引

共 14 份应用轨迹 578 行，另有 4 份系统摘录 76 行。每一格是该文件首次匹配的设备时间和行号。最后一列取最后一条带 phase 的快照中的 fail，arch10 则保留最后所处阶段。空格以「—」表示未记录。epoch 是同一次发送内的路径代次，换角色也会增加。

| 轮次与文件 | 首次核验 | Direct e0 | Redmi 主持 e1 | Huawei 主持 e2 | 首次失败终态 | 本端终值 |
|---|---|---|---|---|---|---|
| [3 huawei](android-two-device-2026-12-31/arch3_huawei.trace.txt) | 09:03:54.733 L31 | 09:04:01.400 L39 | 09:04:02.183 L44 | 09:04:03.074 L48 | 09:04:03.259 L52 | unsupported |
| [3 redmi](android-two-device-2026-12-31/arch3_redmi.trace.txt) | 09:03:55.277 L9 | 09:04:01.487 L15 | 09:04:02.154 L19 | — | 09:04:03.467 L25 | networkUnavailable |
| [4 huawei](android-two-device-2026-12-31/arch4_huawei.trace.txt) | 09:07:23.682 L38 | 09:07:30.438 L44 | 09:07:31.056 L48 | 09:07:31.544 L52 | 09:07:31.678 L53 | unsupported |
| [4 redmi](android-two-device-2026-12-31/arch4_redmi.trace.txt) | 09:07:24.070 L9 | 09:07:30.501 L15 | 09:07:31.004 L19 | — | 09:07:31.921 L25 | networkUnavailable |
| [5 huawei](android-two-device-2026-12-31/arch5_huawei.trace.txt) | 09:10:25.334 L29 | 09:10:31.426 L38 | 09:10:32.065 L43 | 09:10:32.645 L48 | 09:10:32.825 L49 | unsupported |
| [5 redmi](android-two-device-2026-12-31/arch5_redmi.trace.txt) | 09:10:25.620 L9 | 09:10:31.434 L16 | 09:10:31.996 L21 | — | 09:10:33.091 L28 | networkUnavailable |
| [6 huawei](android-two-device-2026-12-31/arch6_huawei.trace.txt) | 09:17:20.032 L33 | 09:17:26.403 L41 | 09:17:27.002 L46 | 09:17:27.739 L54 | 09:17:29.173 L59 | busy |
| [6 redmi](android-two-device-2026-12-31/arch6_redmi.trace.txt) | 09:17:20.568 L9 | 09:17:26.375 L16 | 09:17:26.961 L21 | 09:17:27.733 L27 | 09:17:29.373 L31 | networkUnavailable |
| [7 huawei](android-two-device-2026-12-31/arch7_huawei.trace.txt) | 09:22:13.588 L29 | 09:22:20.197 L38 | 09:22:20.867 L43 | 09:22:22.208 L49 | 09:22:25.324 L56 | permissionDenied |
| [7 redmi](android-two-device-2026-12-31/arch7_redmi.trace.txt) | 09:22:13.998 L9 | 09:22:20.218 L16 | 09:22:20.801 L21 | 09:22:22.166 L27 | 09:22:25.481 L33 | networkUnavailable |
| [8 huawei](android-two-device-2026-12-31/arch8_huawei.trace.txt) | 09:27:06.973 L31 | 09:27:13.650 L39 | 09:27:14.375 L44 | 09:27:15.982 L53 | 09:27:36.233 L60 | timeout |
| [8 redmi](android-two-device-2026-12-31/arch8_redmi.trace.txt) | 09:27:07.283 L9 | 09:27:13.643 L16 | 09:27:14.392 L21 | 09:27:15.955 L27 | 09:27:36.425 L34 | networkUnavailable |
| [10 huawei](android-two-device-2026-12-31/arch10_huawei.trace.txt) | 09:34:52.858 L30 | — | — | — | — | verifying |
| [10 redmi](android-two-device-2026-12-31/arch10_redmi.trace.txt) | 09:34:53.098 L9 | — | — | — | — | verifying |

这组数据中 `phase=binding`、`phase=ready` 和 `committed=true` 各出现 0 次。截取日志未覆盖每台手机的完整生命周期，不能据此统计产品总体成功率。六次进入 Direct 的发送端从首次 linking 到首次 linkFailed 分别为 380、339、301、251、291、325 毫秒。

| 系统记录 | 值得复核的行 |
|---|---|
| [arch2 Redmi AP 拆除](android-two-device-2026-12-31/arch2-redmi-miui-lohs-teardown.txt#L1-L9) | L2–6 开启副 Wi‑Fi，AP ready 后 76 ms 拆接口，106 ms 后收到停止回调。L7 的应用停止请求更晚。 |
| [arch6 Huawei 系统异常](android-two-device-2026-12-31/arch6-huawei-host-lohs-ebusy-failure.txt#L1-L8) | L3–7 接口 busy，芯片重配失败，Wi‑Fi 自恢复。仅凭这段无法唯一归因到某一个无线调用。 |
| [arch8 Huawei AP](android-two-device-2026-12-31/arch8-huawei-host-lohs-success.txt#L1-L23) | L1 请求，L7–9 启动，L17–18 更新到 2462 MHz，L19–20 结束。L24 以后的 onL2Connected 在 AP 停止之后，不能当作对端关联成功。 |
| [arch8 Redmi 网络请求](android-two-device-2026-12-31/arch8-redmi-joiner-requestnetwork.txt#L4-L15) | L4–11 请求 7142/7143 来自系统 UID 1000，含 INTERNET。L12–15 请求 7144 来自调试包 UID 10593，为同一请求分发给四个工厂。 |

### 原始对话与补充观测

本机 DSH 的 Yolocalsend 仓库目录下检索到 32 个压缩记录，主会话 `5fe1e343…`，30 份有回复的关联工作记录，另一个很小的会话未见答复。按可见消息、工具回显和工作包结论复核。为保护设备信息，本页只记录定位号和必要的去标识化结果，未复制私有对话或系统原始转储。

| 主会话消息序号 | 可以追溯的事实 |
|---|---|
| #1782、#2821、#2830 | 12-30 Redmi 单机环境、原生库打包修复及引入第二台手机。单机成功仅覆盖启动、授权和可见性。 |
| #4776、#4952、#4966 | 反向场景曾记录华为热点本机地址就绪。另一次 Redmi 18:21:52.670 完成握手，18:21:59.362 收到 Confirm，18:22:02.313 收到参数，02.347 请求加入，02.429 收到对端 Ready，10.749 控制断开。Ready 的发送方是已开热点的一侧。 |
| #5087、#5192、#5220、#5260、#6108、#6673 | 复审和副 Wi‑Fi 对照操作。曾观测设置值为 0，后来恢复为 1。一次设置值无法代表每轮有效并发状态，不能把 arch3–8 的所有 Redmi 错误都归因到副 Wi‑Fi。 |
| #6578 | 09:27:18.832 ConnectivityService 接到请求。同一设备 8 ms 后 WifiNetworkFactory 收到 7144。 |
| #6640、#6647、#6654、#6665、#6673、#6700 | arch9 后的焦点记录、arch10 脚本点击和快照、打印清理、证据归档、最终交付说明。脚本找到两个弹框并执行坐标点击，两端执行核验操作、业务事件入队、对端收到 Confirm 是三个独立事实。 |

补读在线设备时，Redmi 剩余日志仍有 09:34:53.098 到 09:35:11.971 的 verifying 和 09:36:22.422 的 binderDied。Huawei 的相关缓冲区已滚动到 10:10:59 以后。Redmi 的 P2P 服务历史在 09:27:13.698、14.034、14.412、14.417 依次为查组、查连接、停止发现、移除服务，属于接收侧，不能据此推断华为是否调用 connect。两台设备稍后均在 wlan0 的 10.1.8.x 地址上绑定过组播，相关日志有 `snap none candidates=0`。这些后续事件无法证明 09:27 同一时刻的网络、LAN 可达性、扫描是否开启或当时权限。

## 3　现有测试与补测

本机 Windows，FVM Flutter 3.41.9。所有新实验在仓库外临时副本执行，未写入产品代码或修改已有测试。复核时使用同一份 Dart 源码和本次新编译的 Windows Rust 插件。

| 检查范围 | 本次结果 | 边界 |
|---|---|---|
| app，`fvm flutter test --no-pub` 与 `fvm flutter analyze --no-pub` | 315 通过，分析无问题 | 不覆盖系统 Wi‑Fi 授权界面 |
| localsend_isolates，同上 | 原目录 222 通过，1 跳过。原目录分析报 62 项，均在独立 Cargokit build_tool。隔离副本补齐后 223 通过，分析无问题 | 独立包执行 `fvm flutter pub get --offline`。取消测试硬编码 macOS 动态库文件名，在副本给新 DLL 使用测试查找的名称，补跑了真实本机库。没有更改原目录的依赖或测试逻辑。 |
| 根目录 `cargo build --locked -p rust_lib_localsend_app`、`cargo test --locked -p rust_lib_localsend_app --no-fail-fast` | 构建成功，28 通过 | 含租约与 Bound，构建警告显示 renew_lease、set_max_lease_ttl_ms 未调用 |
| packages/core 下 `cargo test --locked --features full --no-fail-fast` | 全部测试目标合计 326 通过、1 失败 | [transfer.rs L261](../../../packages/core/src/model/transfer.rs#L261) 的 formats_nanosecond_timestamp 在 Windows 得到 7 位小数，期望 9 位。该文件和 HEAD 一致，已有基线运行记录相同。与手机本次建链断点无直接关联。 |

### 五个能重复触发的执行结果

以下五个断言用来验证设计要求，均能在现实现触发失败。它们独立于上述已有套件。运行时测试使用仓库已有的 fake 适配器、桥和发现端口。虚拟时间试验不代表实机等候了对应时长。

| 编号 | 复现起点与输入 | 实际观测 | 应通过的断言 |
|---|---|---|---|
| R1 | [运行时握手用例](../../../packages/localsend_isolates/test/nearby_runtime/runtime_effects_test.dart#L100-L182) 走到 verifying，传入 accepted=false 并排空任务 | phase=failed，已提交给桥的帧只有 Hello，出现 controlUnavailable | 对方可用时恰好一次 Reject 在关闭前交给桥，并记录原生写出结果 |
| R2 | 沿用同一用例，对端描述符 0x69，仅送入 BLE observation，双端确认并注入 Direct Accept | Hello → Confirm → Propose → Abort，direct 为 linkFailed | 没有可用的发起端服务句柄，不发该 Direct 提议 |
| R3 | 握手前注册端点解析器与恒成功的假探测。第一次返回空，核验过程中向原列表填入可用 HTTPS 端点，再双端确认 | 解析 1 次、探测 0 次，端点数已为 1，仍提出 Direct | 接收端点变化或确认时重查，实际探测成功后优先 LAN |
| R4 | [R5 LAN 双端用例](../../../packages/localsend_isolates/test/nearby/nearby_review_regression_test.dart#L533-L594) 收端完成 LAN 提交、关闭控制后，注入控制断开，tick 到 1,800,000 ms，期间没有 Nearby ingress 完成事件 | target=lan，committed=true，phase=ready | 普通 LAN 接管后 Nearby 交接有结束事件或限时回收，下一次可选 |
| R5 | [热点双端用例](../../../packages/localsend_isolates/test/nearby/nearby_hotspot_host_fallback_test.dart#L11-L81) 发送端 t=100 选择，110 控制连接，80,000 本地确认，80,001 对端确认，80,002 接受热点，150,101 推进时钟，单位 ms | OpenPath 给出 160,001，整次截止 150,100，150,101 已 failed/timeout | 各层公布和执行同一有效期限，任何阶段不得承诺超过剩余时间 |

R1 证明了在 Dart 层就可能丢掉终态帧。R2、R3 证明两种选路输入能触发异常行为，不能反推真实设备必然命中了这两个输入。R4 对照普通 LAN 接收端的完成分发，揭示无人通知时的状态残留。R5 证明当前 80 秒窗口会被外层预算裁剪。以上都不能代替系统入网和实际文件落盘验收。
