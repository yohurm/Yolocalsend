# 附近发现与离线直传调研

[架构决策](README.md) · [技术实现与验收规范](implementation.md)

## 样本与证据

2026 年 12 月 30 日，按 GitHub REST API 返回的 `full_name` 去重。主表选取 **28 个未归档且各有至少 1,000 Star 的外部仓库**。不把 [LocalSend 上游](https://github.com/localsend/localsend)、同一仓库的不同示例或重定向旧名计入。Android 和 Apple 版 Bitchat 各有独立代码仓库。即使合并同名产品，数量仍超过 20。

优先查找无线发现、无接入点传输和跨平台分享实现。再检查 BLE 角色、设备去重、连接管理和公网 P2P 的边界。每行链接指向查阅的设计说明、示例或源码。Star 只用于筛选，不能证明性能、安全性或在指定机型上能用。资料中的支持范围来自项目自身。本次没有运行这些项目或测量无线性能。

复核时，把表中的仓库名代入 [GitHub 仓库元数据接口](https://docs.github.com/en/rest/repos/repos#get-a-repository)，例如请求 `GET /repos/google/nearby`，读取 `stargazers_count` 和 `archived`。批量查询受 GitHub API 限流约束。今天的结果可能与表内快照不同。源码链接使用项目分支，后续版本可能改变实现。

## 无线发现与跨平台分享

| # | 项目及依据 | Star | 查到的行为 | 对 Yolocalsend 的意义 |
|---|---|---:|---|---|
| 1 | [google/nearby](https://github.com/google/nearby/blob/main/connections/README.md) | 1,007 | Android 矩阵按广播、扫描、数据分别列能力。Direct 在数据列，Aware 覆盖三列。[BwuManager](https://github.com/google/nearby/blob/main/connections/implementation/bwu_manager.cc) 处理升级、冲突和回退。 | 用分角色的能力表。先释放失败路径，再试下一种无线方式。 |
| 2 | [permissionlesstech/bitchat-android](https://github.com/permissionlesstech/bitchat-android) | 8,093 | README 将 BLE、Wi-Fi Aware 和统一选择器分开，另有联网消息路径。 | 将离线选择器与公网入口分开。首期只处理两台相邻设备。 |
| 3 | [espressif/esp-idf](https://github.com/espressif/esp-idf/tree/master/examples/wifi/wifi_aware) | 19,874 | [订阅示例](https://github.com/espressif/esp-idf/blob/master/examples/wifi/wifi_aware/nan_subscriber/README.md)在匹配后可发短消息，也可请求数据路径。 | 分别记录服务匹配与网络就绪。嵌入式示例不能证明手机间互通。 |
| 4 | [microsoft/Windows-universal-samples](https://github.com/microsoft/Windows-universal-samples/tree/main/Samples/WiFiDirect) | 9,692 | 演示 Direct 广播、发现、连接和套接字。[旧 Services 示例](https://github.com/microsoft/Windows-universal-samples/tree/main/Samples/WiFiDirectServices)标明相应命名空间已弃用。 | Windows 使用 WinRT 适配器，核对进程配对和端点地址对，单独验证 Android DNS-SD 互通。 |
| 5 | [Martichou/rquickshare](https://github.com/Martichou/rquickshare/blob/master/core_lib/src/lib.rs) | 3,703 | BLE 广播、监听和 mDNS 分开管理。[说明](https://github.com/Martichou/rquickshare)仍要求共享 LAN。 | BLE 唤起可见性与建立高速链路是两项能力。 |
| 6 | [grishka/NearDrop](https://github.com/grishka/NearDrop) | 6,388 | macOS 实现明确要求同一局域网，并说明了蓝牙广播限制。 | 设备卡展示实际可用路径，不把协议兼容推断成无线能力对等。 |
| 7 | [seemoo-lab/opendrop](https://github.com/seemoo-lab/opendrop) | 10,005 | 项目依赖 Apple Wireless Direct Link，即 AWDL，另列 BLE 触发方面的限制。 | AWDL 与 Android Wi-Fi Direct 分开评估。使用系统公开接口处理 Apple 设备间互传。 |
| 8 | [permissionlesstech/bitchat](https://github.com/permissionlesstech/bitchat) | 37,434 | 使用本地蓝牙多跳与独立的联网消息路径。 | 参考离线可见性。文件直传无需转发他人的数据，也不自动切换到公网。 |

### 三处直接影响架构的实现

1. Google Nearby 的 [Direct 处理器](https://github.com/google/nearby/blob/main/connections/implementation/mediums/wifi_direct/wifi_direct_bwu_handler.cc)在启动监听失败时检查组是不是本次创建的。只有本次创建的组才由本次操作停止。Yolocalsend 的适配器需要在建组成功时立即登记资源归属，不能等 TLS 成功才登记。
2. 同一项目的 [Aware 处理器](https://github.com/google/nearby/blob/main/connections/implementation/mediums/wifi_aware/wifi_aware_bwu_handler.cc)在订阅前提供预期对端信息，并在连接成功或失败后停止相应订阅。Yolocalsend 将发现句柄、网络路径、已核实会话分开管理，生命周期以本机系统回调为准。
3. Bitchat 的 [UnifiedMeshService](https://github.com/permissionlesstech/bitchat-android/blob/main/app/src/main/java/com/bitchat/android/mesh/UnifiedMeshService.kt)汇总多个来源的节点，并分别检查蓝牙和 Wi-Fi 的连接状态。Yolocalsend 只允许协调器决定路径。文件上传任务接收已经确定的目标。

## BLE 扫描、广播与 GATT

GATT 是蓝牙设备提供和读取服务、特征值的机制。扫描与发起连接通常由中心设备完成，广播与接受连接通常由外围设备完成。选库时需要分别核对扫描、广播、GATT 客户端和 GATT 服务端。

| # | 项目及依据 | Star | 查到的行为 | 对 Yolocalsend 的意义 |
|---|---|---:|---|---|
| 9 | [android/platform-samples](https://github.com/android/platform-samples/tree/main/samples/connectivity/bluetooth/ble) | 1,771 | 同一目录给出扫描、连接、广告和 GATT 服务端示例。 | Android 适配器使用系统 API，扫描和广播能力分别报告。 |
| 10 | [nordicsemi/Android-BLE-Library](https://github.com/nordicsemi/Android-BLE-Library) | 2,443 | 支持操作排队和 GATT 服务端。 | 同一连接中的读写串行执行。断开时清空该连接的任务。 |
| 11 | [dariuszseweryn/RxAndroidBle](https://github.com/dariuszseweryn/RxAndroidBle) | 3,537 | 示例监听适配器状态，释放订阅即可停止扫描。 | 绑定页面生命周期，避免刷新叠加扫描和权限撤销后仍收事件。 |
| 12 | [chipweinberger/flutter_blue_plus](https://github.com/chipweinberger/flutter_blue_plus/blob/master/packages/flutter_blue_plus/README.md) | 1,012 | README 说明仅支持中心角色，并单列商业许可条件。 | 单独使用无法让两部手机互相广播。引入前核对所选版本许可。 |
| 13 | [deviceplug/btleplug](https://github.com/deviceplug/btleplug) | 1,209 | Rust 跨平台 BLE 客户端明确限定为中心角色。 | 适合验证桌面扫描，无法单独承担手机端双向发现。 |
| 14 | [hbldh/bleak](https://github.com/hbldh/bleak) | 2,611 | 提供异步扫描与 GATT 客户端。 | 可作为独立观察端核对服务 UUID 和特征读取，避免两端同时调试。 |
| 15 | [AltBeacon/android-beacon-library](https://github.com/AltBeacon/android-beacon-library/blob/master/lib/src/main/java/org/altbeacon/beacon/BeaconManager.java) | 2,914 | 区分扫描周期、间隔和区域离开时间。 | 处理广播间歇，单次漏报不立即删除候选。 |
| 16 | [dotintent/react-native-ble-plx](https://github.com/dotintent/react-native-ble-plx) | 3,447 | 跨平台 API 支持扫描、连接与特征发现，排除手机作为外围设备的通信。 | 评估 Flutter 封装时也按角色检查，避免仅看支持平台列表。 |
| 17 | [bluekitchen/btstack](https://github.com/bluekitchen/btstack) | 2,172 | 明确支持中心与外围角色，区分广告、GATT 和数据通道。 | 能力模型允许只扫、只播或双角色。手机端沿用系统蓝牙栈。 |
| 18 | [h2zero/NimBLE-Arduino](https://github.com/h2zero/NimBLE-Arduino/blob/master/examples/NimBLE_Server/NimBLE_Server.ino) | 1,160 | 服务端示例发布服务 UUID，断连后重新广播。 | 可用独立外设复现断开与重连，验证旧回调不会复活已关闭的发现窗口。 |

## 局域网去重、P2P 选路与传输

| # | 项目及依据 | Star | 查到的行为 | 对 Yolocalsend 的意义 |
|---|---|---:|---|---|
| 19 | [syncthing/syncthing](https://github.com/syncthing/syncthing/blob/main/lib/discover/manager.go) | 92,305 | 聚合多个发现源，分别缓存成功与失败。[本地发现](https://github.com/syncthing/syncthing/blob/main/lib/discover/local.go)过滤不可拨地址。 | 让每个来源独立过期。某条路径失败不能把整台设备标为离线。 |
| 20 | [linuxmint/warpinator](https://github.com/linuxmint/warpinator/blob/master/src/server.py) | 1,612 | 注册和撤销 Zeroconf 服务，并在指定地址上浏览。 | 切换网卡时先撤旧记录。LAN 发现不能意外广播到临时 P2P 接口。 |
| 21 | [libp2p/go-libp2p](https://github.com/libp2p/go-libp2p/blob/master/p2p/discovery/mdns/mdns.go) | 6,931 | mDNS 服务负责发现和通知，关闭时取消浏览。 | 发现事件与发起文件发送分离，关闭要覆盖挂起任务。 |
| 22 | [libp2p/rust-libp2p](https://github.com/libp2p/rust-libp2p/blob/master/protocols/mdns/src/behaviour.rs) | 5,680 | mDNS 行为按节点及地址跟踪有效期，并产生过期事件。 | 每个无线观察都有来源、代次和过期时间，不能只更新设备级时间戳。 |
| 23 | [n0-computer/iroh](https://github.com/n0-computer/iroh) | 13,499 | 以端点身份建立连接，支持打洞与公共中继回退。 | 借鉴身份与地址分离。公网打洞需要可用 IP 网络，无法代替无线建链。 |
| 24 | [schollz/croc](https://github.com/schollz/croc) | 41,295 | 文件传输可经直连或中继。 | 界面要说明实际路径。离线模式不能悄悄将文件改走中继。 |
| 25 | [magic-wormhole/magic-wormhole](https://github.com/magic-wormhole/magic-wormhole) | 23,191 | 使用一次性配对码，并说明邮箱服务与传输中继的分工。 | 一次性邀请可减少误选。无网方案仍需要本地会合方式。 |
| 26 | [schlagmichdoch/PairDrop](https://github.com/schlagmichdoch/PairDrop) | 12,130 | 跨网络场景会用 TURN 中继。 | 浏览器分享保留原入口。WebRTC 连接成功不代表流量点对点直达。 |
| 27 | [pion/webrtc](https://github.com/pion/webrtc) | 17,004 | 支持 ICE 和数据通道。 | 分别诊断候选地址、连通性和数据通道。文件仍走现有 HTTP 流。 |
| 28 | [webrtc-rs/webrtc](https://github.com/webrtc-rs/webrtc) | 5,219 | Rust 数据通道有独立的连接状态、错误与关闭通知。 | 借鉴错误分层。已有 Rust WebRTC 依赖不会替应用创建 Aware 网络或 Direct 组。 |

## 专项补充

以下样本未达到主表门槛，但更贴近手机建链的具体问题。均不计入 28 个项目。

| 项目 | Star | 值得追踪的实现 | 使用边界 |
|---|---:|---|---|
| [getknit/knit](https://github.com/getknit/knit) | 236 | [Aware 传输](https://github.com/getknit/knit/blob/main/app/src/main/java/app/getknit/knit/mesh/wifiaware/WifiAwareTransport.kt)与 [Direct 组真机探测](https://github.com/getknit/knit/blob/main/app/src/androidTest/java/app/getknit/knit/transfer/DirectGroupProbeTest.kt) | 最接近多无线并行的 Android 样本。只借鉴组生命周期和真机用例，不引入多跳。 |
| [UstadMobile/Meshrabiya](https://github.com/UstadMobile/Meshrabiya) | 201 | 用 Direct 组或本地热点建网，通过连接链接交接参数。 | 研究双方无法通过同一 LAN 会合时如何加入网络。热点模式需单独标注。 |
| [ignotusbucius/open-quickshare](https://github.com/ignotusbucius/open-quickshare) | 122 | Linux 端把 BLE 会合、LAN 和 Direct 或热点路径分开。 | 可作桌面验证参考，不能直接推定所有驱动、Android 版本都可互通。 |
| [espressif/esp-wifi-apps](https://github.com/espressif/esp-wifi-apps/tree/master/components/wifi_aware) | 4 | 有独立的 Aware 发布、订阅及 IPv6 数据路径示例。 | 适合作为协议观察端。仍须用目标系统验证配对兼容性。 |

## 品牌互传的可借鉴行为

| 厂商公开资料 | 确认的能力 | 对应设计 |
|---|---|---|
| [小米互传](https://www.mi.com/global/support/faq/details/KA-717266/) | 蓝牙发现，Wi-Fi Direct 传输，也支持局域网场景。 | 用户选人，应用决定实际网络，发现阶段无需扫码。 |
| [华为分享](https://consumer.huawei.com/cn/support/content/zh-cn16125239/) | 通过蓝牙找设备，再建立 WLAN 直连。 | 分开处理找人和建链，主动处理无线能力冲突。 |
| [Apple AirDrop](https://support.apple.com/en-ie/guide/security-pdf/sec2261183f4/web) | 使用 BLE 和 Apple 点对点 Wi-Fi，在身份确认后传输。 | Apple 端使用公开的网络框架。应用层采用自己的身份和授权协议。 |

这三份资料说明了设备如何发现和连接，无法证明厂商的私有协议与 LocalSend 互通。Yolocalsend 的兼容目标是运行本应用的设备，以及通过 LAN 使用原有 LocalSend 文件协议的设备。

## 以平台文档约束方案

| 需要决定的事 | 官方依据与约束 |
|---|---|
| 是否能同时开多个无线通道 | [Android Wi-Fi Aware](https://developer.android.com/develop/connectivity/wifi/wifi-aware) 从 API 26 提供，受硬件和运行状态限制。部分设备运行 Direct、SoftAP 或共享网络时无法启用 Aware。发现消息可能丢失、重复、乱序。 |
| Aware 何时可传文件 | [NetworkSpecifier.Builder](https://developer.android.com/reference/android/net/wifi/aware/WifiAwareNetworkSpecifier.Builder) 与 [NetworkInfo](https://developer.android.com/reference/android/net/wifi/aware/WifiAwareNetworkInfo) 从 API 29 提供所选接口。发布端在安全数据路径上设置端口，订阅端读取对端 IPv6 和端口。 |
| 如何在没有路由器时找到应用 | [Android Direct 服务发现](https://developer.android.com/develop/connectivity/wifi/nsd-wifi-direct)允许在组网前发布和搜索服务。普通 [Wi-Fi Direct 设备发现](https://developer.android.com/develop/connectivity/wifi/wifip2p)只能说明附近存在无线设备。普通 LAN mDNS 也不能凭空建立网络。 |
| 谁来当组主 | [WifiP2pManager](https://developer.android.com/reference/android/net/wifi/p2p/WifiP2pManager) 提供自主建组。[WifiP2pConfig.Builder](https://developer.android.com/reference/android/net/wifi/p2p/WifiP2pConfig.Builder) 支持已知网络名与口令的场景。[WifiP2pInfo](https://developer.android.com/reference/android/net/wifi/p2p/WifiP2pInfo) 提供实际组主和地址。 |
| 如何限制流量出口 | [Android Network](https://developer.android.com/reference/android/net/Network) 与 [NDK 网络 API](https://developer.android.com/ndk/reference/group/networking) 支持逐套接字选择网络。仍需验证目标机型能否获得对应网络，以及 Rust HTTP 客户端能否在连接前执行绑定。 |
| 附近权限能否替代局域网权限 | 分别核对 [BLE 权限](https://developer.android.com/develop/connectivity/bluetooth/bt-permissions)、[Wi-Fi 权限](https://developer.android.com/develop/connectivity/wifi/wifi-permissions)和 [Android 17 局域网权限](https://developer.android.com/privacy-and-security/local-network-permission)。同一权限组可能共用弹窗，实际调用前仍应检查各项。 |
| 能否常驻广播 | [Android BLE 扫描指南](https://developer.android.com/develop/connectivity/bluetooth/ble/find-ble-devices)要求设置时限。[Apple 广播 API](https://developer.apple.com/documentation/corebluetooth/cbperipheralmanager/startadvertising%28_%3A%29)仅接受本地名与服务 UUID，后台有额外限制。不能要求所有手机广播自定义字节。 |
| Apple 设备支持哪些直连 | [TN3111](https://developer.apple.com/documentation/technotes/tn3111-ios-wifi-api-overview)、[采用 Wi-Fi Aware](https://developer.apple.com/documentation/wifiaware/adopting-wi-fi-aware)与[配对后连接](https://developer.apple.com/documentation/wifiaware/connecting-paired-devices)区分系统版本、设备、授权和配对。Android 与 Apple 还需验证 [Aware 配对流程](https://developer.android.com/reference/android/net/wifi/aware/DiscoverySession)。 |
| 桌面端怎么验证 | [Windows 桌面 Direct](https://learn.microsoft.com/en-us/windows/win32/nativewifi/using-the-wi-fi-direct-api)和 [Linux NetworkManager WifiP2P](https://networkmanager.dev/docs/api/latest/gdbus-org.freedesktop.NetworkManager.Device.WifiP2P.html)可用于能力探测。驱动、应用打包方式、配对交互和服务匹配仍需真机验证。 |
| 能否直接使用 Nearby Connections | [Google Nearby Connections](https://developers.google.com/nearby/connections/overview)可在离线时发现并交换数据。[Android 集成](https://developers.google.com/nearby/connections/android/get-started)依赖 Google Play services，[数据 API](https://developers.google.com/nearby/connections/android/exchange-data)交付 Payload。需要另做适配，不能假定能拿到可供现有 Rust 客户端拨号的 IP。 |
| 直连不可用时怎么办 | [Android 本地热点](https://developer.android.com/develop/connectivity/wifi/localonlyhotspot)可以建立无互联网的临时网络。需要用户同意及热点持有者管理生命周期。它与 Wi-Fi Direct 和 Aware 分开统计。 |
