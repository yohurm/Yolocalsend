# Redmi Android 真机验证记录（附近发现 / 离线直传）

- 日期：2026-12-30
- 设备：Redmi `M2012K10C`（`ares`），Android 13 / API 33，`arm64-v8a`，系统版本 `V816.0.4.0.TKJCNXM`
- ADB 序列号：`<redmi-serial>`
- 被测包：`org.localsend.localsend_app.debug`（本次工作区 `dev` 构建，versionCode `1` / versionName `1.0`，minSdk 24 / targetSdk 37 / compileSdk 36）
- APK：`app/build/app/outputs/flutter-apk/app-debug.apk`，313,364,358 bytes
- 结论范围：**单台 Redmi 的设备端实机验证**。已覆盖权限、能力探测、附近可见（BLE 广播 + GATT Server）、附近搜索（BLE 扫描 + Wi-Fi Direct 发现）、续开/关闭/超时、前后台、部分权限拒绝后的降级。**没有第二台附近设备，未覆盖双机发现、核验、控制连接、Wi-Fi Direct/热点建链和文件传输端到端。**

## 1. 构建与安装

- 通过 Windows Gradle 队列构建：`assembleDebug --info --console=plain`，最终作业 `j1798620801359-9` 成功（`BUILD SUCCESSFUL in 3m 23s`，934 actionable tasks）。
- APK 内已确认包含 Rust 原生库（此前一次构建因 Cargokit 缺少 `i686-linux-android` 目标而静默未打包 Rust 库，`libFLUTTER` 启动即报初始化错误）：
  - `lib/arm64-v8a/librust_lib_localsend_app.so` 38,385,360 bytes
  - `lib/armeabi-v7a/librust_lib_localsend_app.so` 20,890,460 bytes
  - `lib/x86_64/librust_lib_localsend_app.so` 43,915,920 bytes
- 安装：`adb -s <redmi-serial> install -r app-debug.apk` → `Success`；冷启动 `am start -W ... MainActivity` → `Status: ok`，无 `FATAL EXCEPTION`、`UnsatisfiedLinkError` 或 `E flutter`。
- 构建环境临时处理（构建后已恢复，不留在跟踪文件）：
  - 从 Flutter SDK 缓存复制 `gradlew` / `gradlew.bat` / `gradle-wrapper.jar` 到 `app/android/`（均被 `.gitignore` 忽略），并修正 `app/android/local.properties`（被忽略）。
  - 本机无外网时临时用 `build/gradle-mirror.init.gradle` 切阿里云 Maven 镜像，并安装 `aarch64-linux-android`、`armv7-linux-androideabi`、`x86_64-linux-android`、`i686-linux-android` Rust targets。
  - Gradle 守护进程未带 `FLUTTER_ROOT`，临时在 `packages/localsend_isolates/rust_builder/cargokit/run_build_tool.cmd` 加默认值后已 `git checkout --` 还原；当前 `git status` 对跟踪的构建脚本/清单无改动。
- 设备端安装后监听端口：`0.0.0.0:53317` 与 `[::]:53317`；从主机经 `adb forward tcp:15317 tcp:53317` 探测，服务为 TLS-only 且要求客户端证书（`curl` 无证书时 Rust 日志分别记录 `TLS handshake error: peer sent no certificates` 与 `received corrupt message of type InvalidContentType`）。

## 2. 实机用例与结果

| # | 用例 | 操作与观察 | 结果 |
|---|------|------------|------|
| R1 | 首次启动无附近权限 | 全新 debug 包启动，接收页直接显示「附近接收不可用 / 缺少附近权限」，逐项列出：蓝牙广播/扫描/连接（接收/发送）、Wi-Fi Direct、临时热点（创建/加入）「缺少附近权限」；Wi-Fi Aware 控制/传输、Apple 点对点、受管传输「此设备不支持该功能」。没有假搜索/假可见状态，应用可正常切页。见 [01](evidence/android-redmi-2026-12-30/01-first-launch-no-permissions.png) | **通过**（F04/F05 首次拒绝态） |
| R2 | 请求权限与系统弹窗 | 点击「请求权限」，MIUI `GrantPermissionsActivity` 弹出「附近的设备 / 附近的 WLAN 设备」权限对话框；点击「始终允许」后 `dumpsys package` 显示 `BLUETOOTH_SCAN`、`BLUETOOTH_ADVERTISE`、`BLUETOOTH_CONNECT`、`NEARBY_WIFI_DEVICES` 均 `granted=true`；返回接收页，错误卡消失，显示「对附近设备可见」开关与「开启」。见 [02](evidence/android-redmi-2026-12-30/02-system-nearby-permission-dialog.png)、[03](evidence/android-redmi-2026-12-30/03-after-permission-granted.png) | **通过**（F05 权限请求与能力刷新） |
| R3 | 开启附近可见（BLE 广告 + GATT） | 点「开启」后 UI 显示「等待附近设备请求 117 秒 / 临时标记 DC7B」倒计时；系统蓝牙日志：`BtGatt.AdvertiseManager: startAdvertisingSet2() - packageName org.localsend.localsend_app.debug` → `onAdvertisingSetStarted() - advCount [1]`；随后扩展时观察到 `BluetoothGattServer: registerCallback()`、`onServerRegistered()`、`addService()`、`onServiceAdded() - handle=147 uuid=f59fb957-702a-4a90-9a7f-058fede2aa9a status=0`。见 [04](evidence/android-redmi-2026-12-30/04-advertising-active.png) | **通过**（真实 BLE 广播 + GATT 服务注册） |
| R4 | 进入发送页自动附近搜索 | 切到「发送」页，附近候选区显示「正在搜索附近设备… 13 秒 / 停止搜索」倒计时；系统蓝牙日志出现 `BtGatt.ScanManager: MSG_START_BLE_SCAN`；窗口结束后 UI 显示「搜索已结束，刷新可重新搜索。」且无候选（单机环境无第二台附近设备）。见 [05](evidence/android-redmi-2026-12-30/05-send-tab-scanning.png)、[06](evidence/android-redmi-2026-12-30/06-send-scan-ended.png) | **通过**（真实 BLE 扫描；无对端故无发现结果） |
| R5 | 手动刷新 / 停止搜索 | 点刷新后 `MSG_START_BLE_SCAN`（16:59:08.546），UI 重新显示倒计时；点「停止搜索」后 `MSG_STOP_BLE_SCAN`（16:59:11.636），UI 立即显示搜索已结束。见 [08](evidence/android-redmi-2026-12-30/08-send-scan-stopped.png) | **通过** |
| R6 | 续开附近可见 | 可见窗口剩余 53 秒时点「续开」：倒计时重置为 119 秒，临时标记从 `DC7B` 变为 `1A3A`，系统日志再次 `onAdvertisingSetStarted() - advCount [1]`，无崩溃。见 [07](evidence/android-redmi-2026-12-30/07-advertising-extended-new-marker.png) | **通过**（UI/计时/原生广告均生效） |
| R7 | 前后台生命周期 | 可见期间按 HOME：日志 `stopAdvertisingSet() - name org.localsend.localsend_app.debug`、`BluetoothGattServer: close()`；重新 `am start ... MainActivity`（HOT）后：`onAdvertisingSetStarted() - advCount [1]`，可见状态与 105 秒倒计时保持，并重新开始一次前台附近搜索（`MSG_START_BLE_SCAN`）。见 [09](evidence/android-redmi-2026-12-30/09-background-resume-visibility.png) | **通过**（前后台暂停/恢复；无活跃传输故 GATT Server 被关闭属预期） |
| R8 | 关闭附近可见 | 点「关闭」：UI 立即回到「附近设备不可见 / 开启」；系统日志 `stopAdvertisingSet() - advCount [1]`、`BluetoothGattServer: close()` 与 `unregisterCallback()`；退出后无残留 BLE 扫描/广告。见 [16](evidence/android-redmi-2026-12-30/16-after-manual-close.png) | **通过** |
| R9 | 120 秒可见窗口自动过期 | 开启后等待，窗口在约 120 秒时自动结束：日志 `stopAdvertisingSet()` + `BluetoothGattServer: close()`；UI 回到「附近设备不可见 / 开启」，无需手动操作。见 [10](evidence/android-redmi-2026-12-30/10-visibility-expiry-start.png)、[11](evidence/android-redmi-2026-12-30/11-visibility-expiry-ended.png) | **通过** |
| R10 | 部分权限拒绝：缺少 WLAN 附近权限 | `pm revoke ... NEARBY_WIFI_DEVICES` 并冷启动，接收页仍显示正常开关（BLE 来源可用）；点「开启」时系统弹出 WLAN 附近权限对话框，背景 UI 已进入可见状态，但原生 Wi-Fi Direct 未启动；点「拒绝」后系统日志仍出现 `startAdvertisingSet2()` → `onAdvertisingSetStarted() - advCount [1]` 与 `MSG_START_BLE_SCAN`，UI 显示「等待附近设备请求 115 秒 / 临时标记 5B69」，即缺少 WLAN 权限时按可用来源裁剪为 BLE-only 可见。见 [12](evidence/android-redmi-2026-12-30/12-partial-permission-missing-wlan-prompt.png)、[13](evidence/android-redmi-2026-12-30/13-partial-deny-ble-only-advertising.png) | **通过**（F05 部分拒绝降级） |
| R11 | 恢复权限后 Wi-Fi Direct 发现 | 再次撤销 `NEARBY_WIFI_DEVICES`，点「开启」在系统弹窗点「始终允许」后：权限表 `NEARBY_WIFI_DEVICES granted=true`；日志 `onAdvertisingSetStarted()`、`MSG_START_BLE_SCAN`、`WifiP2pService: -------discover_peers before p2pFind`，UI 显示倒计时 104 秒与标记 `5DF7`。验证结束后用 `pm grant` 恢复全部附近权限并冷启动，页面干净无错误。见 [14](evidence/android-redmi-2026-12-30/14-partial-grant-wlan-advertising-p2p.png)、[15](evidence/android-redmi-2026-12-30/15-final-clean-home.png) | **通过**（真实 Wi-Fi Direct 发现调用进入系统服务） |
| R12 | 局域网侧服务与扫描旁证 | 应用日志：`Bound UDP multicast socket (interface: tun0 (198.18.0.1))` 与 `(interface: wlan0 (10.1.8.157))`；`StartStagedScan` 正常派发并结束（`devices: {}`，本网无对端）；本机端口 53317 正常监听。 | **通过**（服务启动；未做对端发现/传输） |

### 设备能力说明

- 系统服务 `wifiaware` 不可用（日志 `SystemServiceRegistry: No service published for: wifiaware`），与首次启动能力表把 Wi-Fi Aware 控制/传输标为「此设备不支持该功能」一致；本机没有可测试的 Aware 硬件。
- 测试期间设备处于 VPN 激活状态（`tun0 / 198.18.0.1`）并同时有 Wi-Fi 地址（`10.1.8.157`）；未出现因多接口导致的崩溃或权限错误，但多网卡/VPN 选路、链路本地 scope、热点加入/创建仍未经双机验证。

## 3. 未验证 / 后续需要第二台设备

1. 双机附近的端到端流程：BLE 广播发现、Hello/Confirm/Propose 核验、GATT 控制传输可靠分帧、Wi-Fi Direct 组主/客户端建链、LocalOnlyHotspot 创建/加入、LAN 数据回退、文件传输/取消/重传/末包 `SessionEnd`。
2. 有活跃 GATT 控制连接时续开/停止广告、切前后台、锁屏/通知栏、系统回收与迟到回调（本次仅验证无活跃连接时的广告生命周期）。
3. Wi-Fi Aware 跨设备互通（当前设备无 Aware 服务）。
4. 真无线弱网/丢包、吞吐/功耗/长稳、1 GiB 大文件与多文件校验。
5. Apple / Linux / Windows 双端真实无线与 Xcode/Gradle 发布包构建。

## 4. 日志摘录（关键行）

```text
# 权限授予（MIUI）
PackageManager: android.permission.NEARBY_WIFI_DEVICES is granted, packageName: org.localsend.localsend_app.debug
PackageManager: android.permission.BLUETOOTH_CONNECT is granted, packageName: org.localsend.localsend_app.debug
PackageManager: android.permission.BLUETOOTH_ADVERTISE is granted, packageName: org.localsend.localsend_app.debug

# 首次开启可见：真实 BLE 广告 + GATT
12-30 16:58:23.839  BtGatt.AdvertiseManager: startAdvertisingSet2() - packageName org.localsend.localsend_app.debug
12-30 16:58:23.907  BtGatt.AdvertiseManager: onAdvertisingSetStarted() - packageName org.localsend.localsend_app.debug
12-30 16:58:23.907  BtGatt.AdvertiseManager: onAdvertisingSetStarted() - advCount [1]

# 续开（新 rid）时 GATT 服务注册
12-30 16:59:37.897  BluetoothGattServer: registerCallback() - UUID=e2a5fbe0-1975-4ab6-9a5f-d8de3e6300fc
12-30 16:59:37.902  BluetoothGattServer: onServerRegistered() - status=0 serverIf=16
12-30 16:59:37.903  BluetoothGattServer: addService() - service: f59fb957-702a-4a90-9a7f-058fede2aa9a
12-30 16:59:37.909  BluetoothGattServer: onServiceAdded() - handle=147 uuid=f59fb957-702a-4a90-9a7f-058fede2aa9a status=0
12-30 16:59:38.004  BtGatt.AdvertiseManager: onAdvertisingSetStarted() - advCount [1]

# 发送页附近搜索：启动 / 停止
12-30 16:59:08.546  BtGatt.ScanManager: msg.what = MSG_START_BLE_SCAN
12-30 16:59:11.636  BtGatt.ScanManager: msg.what = MSG_STOP_BLE_SCAN

# 后台暂停 / 恢复
12-30 16:59:48.047  BtGatt.AdvertiseManager: stopAdvertisingSet() - name org.localsend.localsend_app.debug
12-30 16:59:48.047  BluetoothGattServer: close()
12-30 16:59:51.551  BluetoothGattServer: onServerRegistered() - status=0 serverIf=16
12-30 16:59:51.588  BtGatt.AdvertiseManager: onAdvertisingSetStarted() - advCount [1]
12-30 16:59:51.596  BtGatt.ScanManager: msg.what = MSG_START_BLE_SCAN

# 可见窗口到期
12-30 17:02:56.425  BtGatt.AdvertiseManager: stopAdvertisingSet() - name org.localsend.localsend_app.debug
12-30 17:02:56.427  BluetoothGattServer: close()
12-30 17:02:56.427  BluetoothGattServer: unregisterCallback() - mServerIf=16

# 部分拒绝 WLAN 权限后仍启动 BLE-only 广告
12-30 17:04:33.761  BtGatt.AdvertiseManager: startAdvertisingSet2() - packageName org.localsend.localsend_app.debug
12-30 17:04:33.774  BtGatt.AdvertiseManager: onAdvertisingSetStarted() - advCount [1]
12-30 17:04:33.782  BtGatt.ScanManager: msg.what = MSG_START_BLE_SCAN

# 允许 WLAN 权限后：Wi-Fi Direct 发现进入系统服务
12-30 17:04:09.893  WifiP2pManager: Ignored {...}
12-30 17:04:09.908  WifiP2pService: -------discover_peers before p2pFind

# Rust 服务 / 网络
localsend_rust: localsend::multicast::socket: Bound UDP multicast socket (interface: tun0 (198.18.0.1), group: 224.0.0.167, port: 53317)
localsend_rust: localsend::multicast::socket: Bound UDP multicast socket (interface: wlan0 (10.1.8.157), group: 224.0.0.167, port: 53317)
localsend_rust: localsend::http::server: TLS handshake error: peer sent no certificates
```
