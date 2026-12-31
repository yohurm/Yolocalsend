# 手机系统自带的跨品牌互传怎样工作

调研日期 2026 年 12 月 31 日。范围限于两台手机用系统自带的分享入口近距离收发文件，双方都无需另装应用。下文依据厂商文档、Android 系统源码和公开协议定义，未对各机型抓包或测速。

**手机能互相发现，取决于它们能否识别同一套发现消息。能否传完文件，还取决于两端能否建网、确认身份并读懂对方的文件请求。** 比如小米和 OPPO 有兼容的互传联盟实现。华为分享同样用蓝牙和 Wi-Fi，单凭这一点无法推断它能接收小米互传的请求。

## 哪些系统入口能直接互通

| 两端选择的功能 | 公开资料可以确认什么 |
| --- | --- |
| 小米互传、OPPO 互传、vivo 互传、荣耀分享 | 小米、OPPO 和 vivo 共同推出跨品牌互传。荣耀明确支持与联盟设备双向收发。[vivo 联合发布说明](https://www.vivo.com/ua/uk/about-vivo/news/vivo-oppo-xiaomi)和[荣耀跨品牌互传说明](https://www.honor.com/cn/support/content/zh-cn15883773/) |
| 一加、realme、魅族、中兴、联想、摩托罗拉等品牌的兼容设备 | [小米的互传设备清单](https://hyperos.mi.com/continuity/abilities/ab0001)列出这些品牌。机型和系统版本仍会影响支持情况。 |
| 三星中国版 S 互传的“分享到附近的设备” | [三星中国](https://www.samsung.com.cn/apps/quick-share/)明确列出支持互传联盟协议的其他品牌安卓手机。 |
| 华为分享与支持华为分享的设备 | [华为手机说明](https://consumer.huawei.com/cn/support/content/zh-cn16125239/)确认蓝牙发现、WLAN 直连。本次未找到华为分享与小米互传原生双向兼容的官方依据。 |
| 两端都提供 Google Quick Share | [Google 与三星整合了原来的 Nearby Share 和 Quick Share](https://blog.google/products-and-platforms/platforms/android/ces-2024-android-updates/)。[Android 官方说明](https://www.android.com/quick-share/with-android/)给出的常见高速路径是蓝牙发现、本地 Wi-Fi 传文件。 |
| iPhone 与 iPhone 的隔空投送 | [Apple 平台安全指南](https://support.apple.com/zh-cn/guide/security/sec2261183f4/web)描述了低功耗蓝牙、Apple 点对点无线局域网和 TLS 加密。 |
| 支持 AirDrop 互通的 Quick Share 与 iPhone | [Google 的机型表](https://www.android.com/quick-share/with-iphone/)列出部分 Pixel、Galaxy、一加、OPPO、vivo、小米、荣耀等机型。两端直接使用各自的系统入口，能够双向传输。[Google 的互通说明](https://blog.google/security/android-quick-share-support-for-airdrop-security/) |

同一个品牌可以在不同地区、机型和系统版本上提供不同协议。以三星为例，S 互传支持联盟设备，Google 也把部分 Galaxy 列入 AirDrop 兼容名单。不能据此推出任意联盟设备都能与 iPhone 互传。

## 一台小米向一台 OPPO 发送视频时发生了什么

下表按功能解释一次典型的互传联盟直连。前后顺序可能随实现变化，尤其是接收确认与建网的先后。厂商未在所查资料中公开统一的完整报文规范。

| 阶段 | 手机在做什么 | 这一步能说明什么 |
| --- | --- | --- |
| 选择文件 | 相册把所选视频交给系统分享组件。 | 组件得到文件的读取权限，尚未把视频发给对方。 |
| 发现设备 | 一端通过低功耗蓝牙（BLE）广播，另一端扫描并识别兼容的互传服务。 | 即使两台手机没有共同的路由器，分享面板也能列出附近设备。 |
| 选定对方 | 用户点选设备。两端按互传协议协调连接，确认这次要和哪台设备通信。 | 列表中的设备名用于展示。对端身份、可见范围和接收意愿还需分别处理。 |
| 建立直连 | Wi-Fi Direct 建立点对点组。一端是组主，另一端加入。操作系统为直连接口配置网络地址。 | 两台手机形成局部网络，无需共享蜂窝流量。 |
| 确认与收发 | 接收端展示传输请求。接受后，两端通过已建立的高速链路传送文件，接收端保存。 | 建组成功、同意接收、文件保存完成是不同的状态。 |

其中，蓝牙发现和 Wi-Fi Direct 传输见[小米技术问答](https://www.mi.com/global/support/faq/details/KA-717266/)及 [vivo 联合发布说明](https://www.vivo.com/ua/uk/about-vivo/news/vivo-oppo-xiaomi)。[联盟发布时的报道](https://www.geekpark.net/news/246394)明确描述了 BLE 广播。[小米互传隐私政策](https://privacy.mi.com/MiShare/zh_CN)还区分了设备展示、验证连接和文件传输。小米另列出可用已有局域网传输的情形，因此不能假定每次都重新组网。

## Android 系统内部由谁完成这些工作

**分享面板把文件交给互传组件。** Android 开源项目（AOSP）的 [ChooserActivity](https://android.googlesource.com/platform/frameworks/base/+/master/core/java/com/android/internal/app/ChooserActivity.java#1150) 可以按系统配置选择附近分享组件。以[华为在 EMUI 上公开的示例](https://developer.huawei.com/consumer/en/codelab/ShareEngine-EMUI/)为例，调用方通过 `ACTION_SEND` 或 `ACTION_SEND_MULTIPLE` 传入文件 URI，并授予临时读取权限。之后由华为分享负责发现和传输。不同厂商可替换此处的系统组件。

**Wi-Fi 系统服务负责建网。** [Android Wi-Fi Direct 接口](https://developer.android.com/reference/android/net/wifi/p2p/WifiP2pManager)支持双方协商组主，也支持一端先创建组、另一端加入。[组配置接口](https://developer.android.com/reference/android/net/wifi/p2p/WifiP2pConfig.Builder)允许使用组名和口令。具体机型采用哪一种模式，需要单独核实。

在 AOSP 的实现中，`WifiP2pServiceImpl` 处理建组事件，通过底层 Wi-Fi 服务、硬件抽象层和芯片固件完成无线操作。硬件支持并发时，手机可以同时保持原有的 Wi-Fi 连接。参见 [Android 系统实现要求](https://source.android.com/docs/core/connect/wifi-direct)和 [vivo 关于直连时继续上网的说明](https://www.vivo.com/ua/uk/about-vivo/news/vivo-oppo-xiaomi)。

**连接授权和接收文件可以分开处理。** 在 AOSP 的 [Wi-Fi Direct 邀请处理逻辑](https://android.googlesource.com/platform/packages/modules/Wifi/+/refs/heads/main/service/java/com/android/server/wifi/p2p/WifiP2pServiceImpl.java#7299)中，如果系统找到已注册的审批组件，就把连接请求交给它。否则系统显示默认邀请框。[注册时的权限检查](https://android.googlesource.com/platform/packages/modules/Wifi/+/refs/heads/main/service/java/com/android/server/wifi/p2p/WifiP2pServiceImpl.java#8732)包括 `MANAGE_WIFI_NETWORK_SELECTION` 和附近设备权限。这解释了系统有能力整合连接提示。用户只看到一个文件接收框，无法据此判断厂商使用了哪种授权机制。

**系统还要配置 IP 地址。** 以 AOSP 的 DHCP 路径为例，[组主侧](https://android.googlesource.com/platform/packages/modules/Wifi/+/refs/heads/main/service/java/com/android/server/wifi/p2p/WifiP2pServiceImpl.java#5338)由系统管理地址分配，[加入侧](https://android.googlesource.com/platform/packages/modules/Wifi/+/refs/heads/main/service/java/com/android/server/wifi/p2p/WifiP2pServiceImpl.java#907)通过 `IpClient` 获取网络配置。系统也支持其他地址配置方式。组主地址会变化。组主负责网络，应用协议决定文件往哪边传。

**互传组件决定文件怎么发。** Wi-Fi Direct 提供可通信的网络。文件名、大小、接收或拒绝、传输进度和完成信号需要上层协议约定。公开资料还不足以断定各品牌都让发送方建组，或统一采用某个端口、HTTP 接口和加密套件。

## 各系统怎样找到对方、建立信任并切换到高速连接

### 互传联盟把不同品牌的互传功能接到一起

以荣耀接收小米发来的文件为例，小米侧打开小米互传，荣耀侧启用荣耀分享。两台手机显示各自的品牌界面，却能互相列出设备并处理收发请求。[荣耀的双向流程](https://www.honor.com/cn/support/content/zh-cn15883773/)和[三星对联盟协议的说明](https://www.samsung.com.cn/apps/quick-share/)证实了这一点。

接收条件还取决于用户关系。[小米](https://hyperos.mi.com/continuity/abilities/ab0001)在部分同账号设备上支持自动信任和接收。跨品牌场景不能沿用这个假设。蓝牙发现设备、验证设备身份和用户同意接收是三件事。

### 华为分享在蓝牙阶段就能处理连接鉴权

[华为 Share Engine](https://developer.huawei.com/consumer/cn/share-kit)披露了先通过蓝牙发现和鉴权，再建立点对点 Wi-Fi 通道的过程。其开放给第三方设备的方案包括蓝牙 PIN 码和基于口令的认证密钥交换（PAKE）。这份资料能解释如何在传大文件前验证对端，不能证明所有鸿蒙手机之间都采用同一套 PIN 流程。

华为在部分新系统中移除了独立的“WLAN 直连分享”入口，同时仍推荐华为分享。[华为的说明](https://consumer.huawei.com/cn/support/content/zh-cn00940322/)解释了为什么设置里找不到直连按钮，系统仍能通过 WLAN 直连发送文件。

### Quick Share 可以把一条连接切换到更快的链路

Google 的 [Nearby Connections 设计](https://github.com/google/nearby/blob/main/connections/README.md)允许两端先用共同支持的方式连接，再交换能力，尝试切到更高带宽的链路。例如先用蓝牙建立联系，再转到 Wi-Fi。它也解释了为什么有些场景可用蓝牙传数据，不能把蓝牙限定为只做发现。

Google 公开的两份协议定义展示了传输过程中相互独立的两项决定。

| 决定 | 协议里能看到的内容 |
| --- | --- |
| 新网络能否接替旧连接 | [连接层定义](https://github.com/google/nearby/blob/main/connections/implementation/proto/offline_wire_formats.proto)列出局域网、Wi-Fi Direct 和热点等通路。双方可分别报告新通路可用、旧通路写完、允许关闭旧通路或升级失败。首次看到新网络时，旧连接中仍可能有消息尚未送达。 |
| 对方是否愿意接收这批文件 | [分享层定义](https://github.com/google/nearby/blob/main/sharing/proto/wire_format.proto)用 `IntroductionFrame` 提交文件元数据，用 `ConnectionResponseFrame` 表达接收、拒绝等结果。网络连通后，接收端仍可以拒收。 |

这些是 Google 公开实现所支持的机制。实际手机采用的通路和优先级取决于版本、硬件及当前连接条件。[Quick Share 的可见范围](https://support.google.com/pixelphone/answer/9286773)也会影响发现结果。同一 Google 账号的设备可以自动接收，联系人和临时对所有人可见则适用各自的条件。

### AirDrop 在显示设备前就能筛选联系人

根据 [Apple 对隔空投送的说明](https://support.apple.com/zh-cn/guide/security/sec2261183f4/web)，发送端通过 BLE 发出短身份标识哈希。接收端若设置为“仅限联系人”，会先与本机通讯录匹配。没有匹配时，接收端可以保持静默。这时两台手机即使近在咫尺，发送端也看不到接收端。

匹配后，接收端通过 Apple 点对点无线局域网响应。双方进一步核对身份信息。用户选定对方后，设备通过 TLS 建立加密连接并交换身份证书。[公开研究的协议对照表](https://www.usenix.org/system/files/sec21-stute.pdf#page=4)将所测版本的底层无线链路标为 Apple Wireless Direct Link（AWDL）。该结论适用于研究覆盖的 Apple 设备，不能直接套用到所有新版跨平台传输。

[Apple 当前使用指南](https://support.apple.com/zh-cn/guide/iphone/iphcd8b9f0af/ios)还说明了新系统的陌生人投送代码，以及发起投送后离开近距离范围时通过互联网续传的行为。近场启动和全程离线是两个不同条件。

## 碰一碰和跨系统互传分别改变了什么

**碰一碰改变了选定对方的方式。** [小米贴贴分享文档](https://dev.mi.com/xiaomihyperos/documentation/detail?pId=2135)描述了用 NFC 感应区靠近触发分享。[互传联盟在 2026 年公布的跨品牌方案](https://www.ithome.com/1/002/799.htm)涉及荣耀、OPPO、vivo 和小米。NFC 帮助系统选定目标，视频正文仍可经高速无线链路传输。支持传统列表互传的机型还需要单独确认碰一碰支持情况。[华为碰一碰](https://consumer.huawei.com/cn/support/content/zh-cn16075777/)也有自己的设备和版本要求。

**安卓和 iPhone 原生互传需要系统实现协议兼容。** 对于[兼容机型](https://www.android.com/quick-share/with-iphone/)，安卓端选择 Quick Share，苹果端使用隔空投送。Google 给出的跨平台流程要求接收方按提示开启临时可见性，向 iPhone 发送时选择“所有人，10 分钟”。[Google 明确说明](https://blog.google/security/android-quick-share-support-for-airdrop-security/)这条路径由设备直接传输。其[帮助文档](https://support.google.com/pixelphone/answer/9286773)另述的不兼容机型向 iPhone 发二维码、经服务器下载的流程需要联网，不计入这里的原生直传。

**系统的“蓝牙发送”也能跨品牌，但走另一套协议。** 支持蓝牙对象推送的设备可以用 [Bluetooth OPP 与 OBEX](https://www.bluetooth.com/wp-content/uploads/Files/Specification/HTML/OPP_v1.2.1/out/en/index-en.html)直接传文件。此时文件字节由蓝牙承载。两台安卓手机能用这种方式互发，仍可能无法在对方的高速互传列表中出现。
