# ScrctlGui

开源远程桌面客户端，目标平台 macOS、iOS 与 iPadOS，协议核心由 Rust 共享。

选择 Sunshine，填写主机和串流端口（默认 47989），在主机管理页确认 PIN 后即可启动或恢复应用。支持最多四只手柄，需要主机安装兼容的虚拟手柄驱动。

## 下载

- **macOS**：[GitHub Releases](https://github.com/scrctl/scrctl-gui-apple/releases)。
- **iOS 和 iPadOS**：[加入 TestFlight 外部测试](https://testflight.apple.com/join/xsCBXjPM)。

## 状态

已实现：

- RFB 3.3/3.7/3.8 客户端，支持 VNC 密码认证与 Apple DH 认证（macOS 屏幕共享）
- Raw、CopyRect、RRE、Hextile、ZRLE、zlib、Tight/JPEG 解码到 BGRA 帧缓冲
- macOS（悬停即移动指针）与 Android 客户端本地光标渲染（Cursor 与 PointerPos 伪编码）；iOS 仍使用服务端合成光标
- 按连接选择 Tight JPEG 画质（Android 画质菜单），对帧更新请求限速，并在链路变慢时自动下调画质
- TCP 与 SSH（direct-tcpip）传输；跳板机支持密码或私钥认证。Android 有加密的密钥管理，macOS 直接选用 `~/.ssh` 下的私钥，iOS 可导入私钥到钥匙串（设置 → SSH Keys）
- macOS 与 iOS/iPadOS 的 SwiftUI 应用，Metal 画布
- Apple 3.889 会话：加密指针/键盘、Apple 剪贴板消息、显示列表伪编码、显示器切换与拖放上传
- 文件传输：Android 上传选择器与按远端路径下载（带进度）；Apple 端拖放上传
- 用户态 WireGuard 传输（`rfb-tunnel` + `TunnelDialer`）与 Android wg-quick 配置导入；OpenVPN 与 WireGuard 运行时验收待做
- Apple Adaptive DCT（1011）：type-0/type-2 解码已在真实 3.889 流上验证并默认优先协商；type-1 系数细化和显式／顺序缓存读取已对照 Screens 5.9 的合成输入验证，遇到未支持的复制引用会退回标准编码并请求全量刷新

待办：

- [ ] macOS 屏幕共享「通过请求许可」。在连接认证界面提供访客请求入口，无需输入远端 Mac 的用户名或密码。远端 Mac 须启用「任何人都可以请求取得屏幕控制权限」，并由现场用户批准后进入会话。在真实 Mac 上验证批准、拒绝、主动取消，以及远端未启用访客请求时的提示。

## Mac 高性能（实验性）

在 Apple 芯片 Mac 上打开「快速连接」或「新建连接」，协议选择「Mac 高性能（实验性）」。远端 Mac 需支持高性能屏幕共享并开启屏幕共享。输入可信局域网的私有 IPv4 地址和 Mac 账户，选择 720p、1080p 或 4K 单屏 SDR。连接期间远端内屏可能变黑，断开后请确认恢复。

- 此模式使用 TCP 控制和 UDP 媒体。当前仅支持直连，不会绕开已配置的隧道。直连无法验证对端身份，仅在可信网络使用。打开已保存的连接时，在连接库的「需要身份验证」表单中输入密码。密码仅用于当次连接。再次打开同一条活动连接会回到原会话。
- 初始为仅观看。启用控制后可选择共享剪贴板，自动同步之后复制的纯文本（最多 4088 个 UTF-8 字节）。切换窗口会关闭共享。画面中断时会暂停输入，请在画面恢复后确认控制状态。
- 协商与收流由进程内 Core 完成，画面在本机通过 VideoToolbox 解码、Metal 显示。无需安装命令行工具。移动端播放、音频、HDR 和多屏暂未开放。

## iPhone 的 Metal 直呈验收

iPhone 13 mini 构建 387（Core `67f4e1a`）连接 M2 Max，测试时只有一个客户端。选中 3008 × 1692 外屏、高画质和手动实时推流，两档均收到 Adaptive DCT。Mac 播放相同的 60 Hz 编号动画，在第 5 至 37 秒比较两档。临时测量包从 Metal drawable 读取一行编号，以实际呈现回调对齐 Mac 端绘制时间。每档各测一次。

| 指标 | 软件 | Metal |
|---|---:|---:|
| 每秒可辨认的画面变化 | 37.0 | 42.0 |
| 新编号首次显示延迟 P50 | 191–196 ms | 177–183 ms |
| 新编号首次显示延迟 P90 | 241–247 ms | 227–233 ms |
| 画面变化间隔 P90 | 50 ms | 33 ms |
| 超过 100 ms 的停顿 | 29 次 | 32 次 |

Metal 轮的 1,345 个新编号中有 348 个在首次呈现时直接采样解码纹理，其余经像素上传。普通签名包的调试面板也单独验证过。单次对照中典型延迟较低，长停顿仍存在。软件轮有一次编号回退，统计保留了该次变化；默认使用软件解码。

同场景的后续归因复测（Core `94461b9`）把最终 drawable、Core 帧序号与矩形类型关联起来。基线 32 秒中，974 次不同编号首呈现有 313 次直接采样解码纹理。其余包括 603 次局部 DCT 基础矩形、54 次细化更新、4 次完整基础矩形未产出可用纹理。661 次回退中，Swift 请求的序号都比最近一次原生纹理发布更新。旧的 387 记录缺少逐帧归因，无法重建原来每一次回退的原因。

临时原型支持对齐且至少含 65,536 像素的局部基础矩形。其 32 秒窗口中，459 次不同编号首呈现有 326 次直呈，均来自完整基础矩形。115 次局部基础矩形低于门槛，另有 18 次细化；新路径在此窗口命中零次。不同画面为 14.3 次/秒，基线为 30.4 次/秒，两轮实际收到的更新组合不同。这组数据不足以支持集成原型。

### 局部 GPU 合成实验

iPhone 13 mini 用 Metal 解码，对比基线 392（A）与局部合成 393（B），Core 均为 `94461b9`。用同一台 M2 Max、同一块 3008 × 1692 显示器、高画质、手动实时、同一段 60 Hz 编号动画，按 B1、A1、A2、B2 顺序测量。每轮测试前、中、后检查连接。关闭调试面板，在第 5 至 37 秒匹配源端编号和实际 drawable 呈现；每 100 ms 对当前可见画面取样。复制速率用完全落在窗口内的计数周期计算，单位为十进制 MB/s。

| 轮次 | CPU 整图 | CPU 局部 | GPU 整图复制 | 不同画面/秒 | 可见画龄 P90 (ms) | >100 ms 次数 | 最长停顿 (ms) |
|---|---:|---:|---:|---:|---:|---:|---:|
| A1 | 144.9 | 13.1 | 0.0 | 31.8 | 248–248 | 45 | 317 |
| A2 | 100.9 | 3.7 | 0.0 | 25.0 | 239–239 | 47 | 683 |
| B1 | 0.0 | 23.8 | 798.1 | 40.0 | 212–212 | 16 | 183 |
| B2 | 4.2 | 51.3 | 892.3 | 42.0 | 188–188 | 12 | 133 |

每张原始尺寸 GPU 底图约 20.36 MB。计数为逻辑像素字节；实际显存读写量和服务端各轮发送的矩形组合未固定。另在打开调试面板的 32 秒窗口中，基线为 42.8 次可见变化/秒，候选两轮为 21.3、20.0 次/秒。候选在取画面指纹前同步等待 GPU 命令完成。

### 调试面板的异步画面指纹

测量包 395 使用实验提交 `0ce45dd`，在 iPhone 13 mini 本地记录 drawable 实际呈现时间和编号。同一条 Apple Adaptive DCT 会话播放四次相同动画，按开、关、关、开的顺序切换面板。四轮使用共同有校时覆盖的第 5 至 32 秒。最后一轮缺少原定 37 秒终点后的直接校时，因此表内统一采用 27 秒。每轮 271 个可见画龄样本均可识别，时钟偏移区间最大宽度为 6.9 ms。实际帧率按手机所示编号发生变化计，画龄从 Mac 绘制编号至手机当前仍显示该编号计。

| 面板 | 不同画面/秒 | 可见画龄 P50 (ms) | 可见画龄 P90 (ms) | >100 ms 停顿次数 | 最长停顿 (ms) |
|---|---:|---:|---:|---:|---:|
| 开 | 39.0 | 143–159 | 226–243 | 35 | 167 |
| 关 | 38.8 | 151–168 | 234–251 | 38 | 183 |
| 关 | 37.8 | 175 | 259 | 47 | 200 |
| 开 | 38.7 | 182 | 249 | 39 | 217 |

两次开面板都显示了实时读数。此前构建 393 开面板时约 20–21 个可见变化/秒的回退在这四轮中未复现。各轮仍有长停顿。前置试跑出现了 ZRLE 降级，以及移动手机期间无线调试中断、旧 VNC 连接重传，这些窗口均排除。单次会话中的四轮仍可能有服务器输出和网络波动。

## iPhone 和 iPad 后台串流

短暂失焦时释放输入。进入后台后，VNC 停止请求画面并取消持续推送，回到前台时完整刷新当前视口。服务器仍可能发送在途数据或光标更新。

Mac 高性能、Sunshine、直连 SPICE 和 Proxmox 在可以重建连接时保留会话页并关闭媒体传输，回来时尝试恢复。部分连接需要重新认证，远端可能重新创建虚拟设备。Sunshine 仅恢复已配对主机上仍在运行的原应用。一次性票据和进行中的文件传输可能导致无法暂停。iOS 仍可能回收后台应用或关闭网络连接。

## iPhone 前台连接恢复

iPhone 13 mini 通过临时标准 RFB 服务显示编号色块。服务发出两帧（间隔约 320 ms）后，让旧连接双向静默并保留 TCP，同时继续接受新连接。构建 389 在静默超过 60 秒后仍显示旧色块。使用同一 Core 的构建 396（Apple GUI `b007613`）在静默 38.2 秒后自动建立第二条连接，手机显示了新颜色和编号。新连接上的桌面随后保持静止，服务响应一次完整刷新并返回相同像素，之后观察约 41 秒仍在同一连接。另起一次健康会话，在手机上确认手动断开后，服务收到 EOF，随后 12 秒未见重连。

这项真机测试覆盖前台旧连接失效而新连接可用的情况。无线接入点之间的真实漫游未在受控条件下重演。

## 目录

```
vendor/scrctl/core/crates/rfb-proto/     sans-I/O RFB 消息与 Apple DH 认证
vendor/scrctl/core/crates/rfb-codec/     矩形解码器
vendor/scrctl/core/crates/rfb-tunnel/    用户态 WireGuard 隧道
vendor/scrctl/core/crates/rfb-engine/    握手、会话循环、帧缓冲
vendor/scrctl/core/crates/rfb-io/        TCP 与 SSH 传输
vendor/scrctl/core/crates/rfb-ffi/       UniFFI 接口层
apps/apple/ScrctlGuiUI/  共享 SwiftUI 视图与 Metal 画布
apps/apple/ScrctlGuiCore/ 生成的 Swift 绑定（XCFramework 本地构建）
apps/apple/ScrctlGuiClient/ UniFFI 会话适配层
apps/macos/                macOS 应用壳
apps/ios/                  iOS/iPadOS 应用壳
```

## 构建

核心：

```sh
git submodule update --init
cd vendor/scrctl/core
cargo test
cargo clippy --workspace --all-targets -- -D warnings
```

Apple（需要 Xcode、xcodegen 与 Rust Apple targets）。先构建一次 FFI 包，再构建应用：

```sh
git submodule update --init
./scripts/build-apple-core.sh

cd apps/macos
xcodegen generate
xcodebuild -project ScrctlGui.xcodeproj -scheme ScrctlGui \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO build
```

iOS 使用同样的工程结构；签名与装机单独处理。

macOS 的签名与公证（需要 Developer ID 证书和 `notarytool` 凭据）：

```sh
DEVELOPER_ID_IDENTITY="Developer ID Application: ..." ./scripts/notarize-macos.sh <notarytool-profile>
```

Android 客户端见 [scrctl-gui-android](https://github.com/scrctl/scrctl-gui-android)。

## 画面设置与真机验收

- iPhone 13 mini 的本地构建 355 使用 Core `f8acbf2`，通过已有 Linux
  x11vnc 连接验证。进入会话工具栏的「画面设置」，确认「调试信息」默认关闭，
  开启后播放一段 12 秒的 X11 色块动画。采样时收到的 RFB 更新、Core 发布和
  实际呈现的不同画面均为约 15.9 次/秒，TCP 接收队列为 0 B。呈现前被替换的
  更新显示「未知」。关闭开关后浮层消失。
- macOS 本地调试构建基于 `585f2e9`。使用支持标准连续更新的回环测试服务，
  在会话内切换按需和实时，确认菜单显示实际模式，关闭再连接后保留所选设置。
  测试了 2× 屏幕上的「实际大小」和系统原生全屏入口。画面设置中的 Apple
  实时模式也已在本机屏幕共享回环连接中验证。
- 编号视频的取帧、实际编码和队列比较记在
  [Core 验收记录](https://github.com/scrctl/scrctl/blob/main/core/README.md)。

## 许可证

AGPL-3.0，见 [LICENSE-AGPL](LICENSE-AGPL)。

## 更新

macOS 从 GitHub Releases 检查正式版、预发行版和开发快照。iOS 和 iPadOS 测试版通过 TestFlight 分发。

## XDB · macOS

Apple 芯片的 Mac 版内嵌 XDeviceBridge 1.7.0 客户端、服务端和媒体库。构建时按 SHA-256 校验发布包，可用 XDB_MACOS_ARCHIVE 指定本地副本。在「附近」点击「设置 iPhone 或 iPad」进行配对，按需手动准备开发者镜像。配对记录单独保存在 Application Support/org.scrctl.macos/XDB。发现、设置和投屏期间，SDK 使用无需认证的随机本机回环端口。请只在可信的 Mac 上启用附近发现。iOS 版不包含 XDB。
