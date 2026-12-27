# VCam LiveUSB

把本次提供的 LiveUSB 0.1 源码的 USB 音画接收能力与 [vcam-ios](https://github.com/EthanArbuckle/vcam-ios) 的系统相机注入能力合并成一个方案：

```text
电脑（usbmux，6193）
        │  DSHU：H.264 + PCM
        ▼
LiveUSB App（USB 接收、音画同步播放）
        │  127.0.0.1:6299  VCAMUSB/1（H.264）
        ▼
mediaserverd 内的 VCam LiveUSB tweak
        │  VideoToolbox 解码 → 最新一帧
        ▼
BWNodeOutput hook → 其他 App / 系统相机的视频输出
```

- 电脑仍然连接手机上的 6193 端口并输入六位配对码，原 LiveUSB 协议不变。
- 手机 App 仍可在前台显示 USB 画面并播放 48 kHz PCM。
- “系统虚拟摄像头”默认开启。只要 App 的桥接服务在运行，系统相机看到的要么是 USB 画面，要么（尚未收到/暂时没有新帧时）黑屏；桥接断开后恢复真实相机。
- 切到其他 App 后继续接收由两级后台机制负责：RunningBoard 常驻（可选，需要越狱签名）和音频保活（回退）。

> **交付状态**：本工程在 Windows 上完成源码整合。当前环境没有 Xcode、iOS SDK、Theos 或真机，**没有编译过 App / tweak，也没有做过 iOS 实机验收**。原 LiveUSB 的电脑端模拟测试和本工程的静态检查已运行，结果见“当前验证记录”。

## 目录

| 路径 | 内容 |
| --- | --- |
| `App/` | 基于 LiveUSB 0.1 的本地 Swift Package 和示例 App |
| `App/Sources/LiveUSB/` | 接收器、播放器、桥接服务、后台保活、控件 |
| `App/Example/` | XcodeGen 工程、`Info.plist`、可选的越狱 entitlement 和签名脚本 |
| `Tweak/` | mediaserverd tweak：回环读取、H.264 解码、相机注入 |
| `.github/workflows/build.yml` | 没有 Mac 时用 GitHub Actions 云端打包 App 和 tweak |
| `Docs/BridgeProtocol.md` | 6299 协议的线格式、缓存和行为约定 |
| `Docs/NoMacBuild.md` | 没有 Mac 时的 GitHub 打包、下载和安装步骤 |
| `App/Desktop/`、`App/Tests/` | LiveUSB 原电脑联调脚本和测试 |

## 相对 LiveUSB 0.1 和 vcam-ios 的改动

App 侧：

- 新增 `LMVCamBridge`：监听 `127.0.0.1:6299`，把接收器送来的 H.264 转发给 tweak，并在握手时重放最新的 SPS/PPS。
- 新增“系统虚拟摄像头”按钮。校验码、USB 协议和电脑脚本保持原样。
- `LMPlayer` 在虚拟摄像头开启时把 6299 接收视为独立消费端；切后台时不再依赖预览层，音频异常也不会终止 USB 会话，优先保持视频桥接。
- 增加 RunningBoard `FinishTaskUnbounded` 保活（可选）、数字静音音频保活（回退）和 `Info.plist` 的音频后台模式。
- 控制面板增加虚拟摄像头开关、注入端数量、后台保活状态和前台预览异常提示。

tweak 侧：

- 沿用 vcam-ios 的 `BWNodeOutput -emitSampleBuffer:` hook 点，但视频源改为从 6299 实时读取。
- 在 mediaserverd 内使用 VideoToolbox 解码 H.264 Annex B；只保留最新一帧，不缓存 vcam 原版那样的一整段视频帧。
- 桥接连接期间接管相机输出；无新鲜帧时输出黑帧，避免 USB 卡顿/App 挂起时泄露真实相机。可通过 `Tweak/VCamConfig.h` 的宏改成恢复真实相机。
- 不再加载本地图片/视频文件；原 vcam-ios 的本地媒体模式不在这次交付中。

## 构建

**没有 Mac？** 直接看 [Docs/NoMacBuild.md](Docs/NoMacBuild.md)：把仓库传到 GitHub 后，`.github/workflows/build.yml` 会自动构建 App 和 tweak，并把安装文件挂到 Release，无需在本地装 Xcode 或 Theos。

前置条件：

- macOS + Xcode 15 或更新版本（构建 App）。
- [Theos](https://theos.dev/) + iPhoneOS 16.5 SDK（构建 tweak；`Tweak/Makefile` 的 `TARGET` 已固定为 16.5）。
- XcodeGen（生成 App 工程）。
- 越狱的 rootless iPhone，建议 iOS 16–17。上游 vcam-ios 只声明在 iOS 15–17 测试过，LiveUSB 要求 iOS 16+。
- 若使用系统虚拟摄像头，必须安装并注入 tweak；否则 App 只能本地播放。

### 1. 构建 App

在仓库根目录：

```sh
cd App/Example
xcodegen generate
open USBPlayer.xcodeproj
```

在 Xcode 中设置自己的开发团队和唯一 Bundle ID，然后安装到设备。工程显式引用 `Example/Info.plist`，其中已包含：

```xml
<key>UIBackgroundModes</key>
<array>
    <string>audio</string>
</array>
```

普通 Xcode 开发签名无法让 RunningBoard 路径生效，只能依靠音频后台回退。要尝试 RunningBoard 常驻，可在构建后加 entitlement：

```sh
# 仍在 App/Example 目录；需要 ldid。
# 脚本保留已有 entitlement，并追加
# com.apple.multitasking.unlimitedassertions
sh sign-jailbreak.sh /path/to/USBPlayer.app
```

然后用能保留 ad-hoc 签名和自定义 entitlement 的越狱安装方式重新安装（例如 TrollStore；其他环境可按你的越狱工具使用 AppSync Unified 等）。RunningBoard 路径使用私有接口，且本工程未在 iOS 16/17 实机上验证；申请失败时 App 会自动走音频回退，不会导致接收直接失败。

不要把 `CODE_SIGN_ENTITLEMENTS` 直接加进普通 Xcode 签名配置：该私有 entitlement 不在开发 provisioning profile 中，自动签名通常会失败。

### 2. 构建 tweak

回到仓库根目录：

```sh
cd Tweak
export THEOS=/path/to/theos
make package
```

生成的 `.deb` 在 `Tweak/packages/`。tweak 直接包含 `App/Sources/LiveUSB/include/VCamUSBProtocol.h`，构建时请保持 `App/` 与 `Tweak/` 的相对位置。安装后需要让 mediaserverd 重新加载注入库，例如用户空间重启或 `ldrestart`。如果已经安装了上游 vcam-ios（`com.yourcompany.vcam`），请先卸载，避免两个 tweak 同时 hook 同一路径。

tweak 默认使用 rootless 打包（`Makefile` 中的 `THEOS_PACKAGE_SCHEME`），针对 iPhoneOS 16.5 SDK 编译、最低 iOS 16.0。安装脚本 `Tweak/layout/DEBIAN/postinst` 会在安装后重启 mediaserverd；如果本地构建时文件没有可执行权限，先执行 `chmod +x Tweak/layout/DEBIAN/postinst`。其他越狱环境（如 roothide）请按自己的 Theos 工具链调整 `TARGET` 和打包参数。

### 3. 电脑联调

准备 Node.js 22+、带 libx264 的 ffmpeg 和已启动的 Apple Mobile Device Service。USB 连接手机、解锁并信任电脑，然后从仓库根目录：

```powershell
cd App
node Desktop/check.mjs
```

按提示选择设备、输入 App 显示的六位配对码。脚本会发送约 10 秒的竖屏 H.264 测试图和提示音。原测试的完整说明在 `App/README.md`。

## 使用流程

1. 安装 tweak（并重启 mediaserverd）、安装 App。
2. 打开 App，点“开始接收”。虚拟摄像头默认是“开”；如不需要，可以点“系统虚拟摄像头：开”切成“关”。
3. 电脑端连接并发送。App 显示配对码、画面和音频；tweak 在后台启动后会自动连接 6299。
4. 切到系统相机或其他相机 App。桥接存在且收到帧时，相机使用 USB 画面。
5. 用完回 App 点“停止接收”，或关闭虚拟摄像头。tweak 断开 6299 后，系统相机恢复真实摄像头。

界面上的相关状态：

- `系统虚拟摄像头 开 · 注入端 1`：tweak 已连接 6299。若为 0，检查 tweak 是否安装、mediaserverd 是否重新加载、6193 接收是否已经开始。
- `后台保活：RunningBoard`：已拿到无限期 RunningBoard 断言。
- `后台保活：音频（RunningBoard 不可用）`：正在用静音循环保活，适合普通 Xcode 签名。若前台相机 App 独占音频路由，仍可能被系统挂起/断开。
- `后台保活不可用`：离开前台时 App 会停止接收。
- `前台预览异常，虚拟摄像头通道仍继续接收`：预览层失败，但 6299 仍在送流；回前台后若预览仍黑，停止再重新接收。
- 连接仍在但 USB 暂时没有新帧时，系统相机默认显示黑屏而不是真实相机；`VCAM_LIVE_REAL_CAMERA_WHEN_CONNECTED=1` 可改为回退真实相机。

## 后台保活原理

另一个 App 在前台使用相机时，LiveUSB App 必须在后台继续读取 USB 网络和 6299 连接。iOS 默认会挂起后台 App，所以加了两种方式：

1. **RunningBoard 断言**（`LMSuspensionAssertion`）  
   通过 RunningBoardServices 动态查找 `RBSAssertion`、`RBSTarget`、`RBSLegacyAttribute`，申请 reason `10004`（`FinishTaskUnbounded`）、flags `1`（`PreventSuspend`）的断言。它需要 `com.apple.multitasking.unlimitedassertions` entitlement。该路径参考了较新 iOS 上的 RunningBoard 研究，**未在本工程的 iOS 16/17 目标环境中验证**；类或 entitlement 不可用时会快速失败并回退。
2. **音频保活**（`LMBackgroundAudioKeepAlive`）  
   `Info.plist` 声明 `audio` 后台模式，`AVAudioSession` 使用 `Playback + MixWithOthers`，用 `AVAudioPlayer` 循环播放一秒数字静音。它不需要额外 entitlement，但如果目标 App 启动独占音频会话（常见于录视频/视频通话），系统仍可能中断并挂起本 App。

两种方式都不可用时，App 离开前台会主动停止接收。如果音频回退被中途打断而 App 尚未被挂起，bridge 可能短暂保持连接且没有新帧，此时相机按上面的隐私策略显示黑屏。

音频会话、静音循环和 `MixWithOthers` 都是为越狱/调试场景设计的；如果准备上架 App Store，这些做法（以及私有 RunningBoard 接口）需要重新评估。

## 虚拟摄像头与解码细节

- iOS 相机输出被 mediaserverd 的 `BWNodeOutput` 分发；tweak 在 `emitSampleBuffer:` 中替换已有 `CVPixelBuffer` 的内容，因此不需要目标 App 安装插件。
- 桥接数据是 Standard H.264 Annex B。tweak 使用 VideoToolbox 解码到 420f 的 CVPixelBuffer，再由 Core Image 缩放到相机缓冲。
- 解码器只保留最新一帧，并等待 IDR 才开始输出；App 在握手时补发 SPS/PPS，但不缓存整个 GOP。运行中打开虚拟摄像头时，最多等待下一个关键帧。
- 默认缩放策略是等比适配并补黑边；把 `Tweak/VCamConfig.h` 的 `VCAM_LIVE_ASPECT_FILL` 改为 1 可改成铺满裁剪。
- 没有处理旋转元数据：目标相机可能按自己的方向请求 1920×1080、1080×1920 等不同尺寸，源流应尽量匹配目标宽高比和方向。
- 发送端应为低延迟、无 B 帧的 H.264（LiveUSB 测试源的编码参数就是 `-tune zerolatency`）。带 B 帧的源没有启用 VideoToolbox 重排处理，可能出现顺序异常。

## 已知限制

- 本整合工程没有在 Xcode、Theos 或 iPhone 上编译/运行验收；先按“实机验收清单”验证。
- USB 虚拟摄像头要求 App 活着、tweak 被注入 mediaserverd、且 bridge 连接成功。强制结束 App 会断开桥并恢复真实相机。
- 后台运行依赖越狱环境；RunningBoard 方案需要自定义签名和安装方式，音频方案不保证在目标 App 占用音频时有效。
- 目标 App 的音频/麦克风不会自动变成 USB 音频。USB PCM 只在 LiveUSB App 上播放。
- 6299 回环桥没有任何认证，设备上的本地进程可以连接/冒充；详见 `Docs/BridgeProtocol.md`。
- 没有保留 vcam-ios 原版的本地图片/视频文件虚拟摄像头模式。
- hook 会替换所有经过 `BWNodeOutput` 的相机视频，包括前摄和后摄，无法按 App 或镜头单独开关；依赖原相机数据的面容 ID、AR 测距等功能可能表现异常。
- vcam-ios 的上游 README 明确称其为 POC；本工程只针对 `BWNodeOutput` 路径，不能保证 iOS 18 及以后或未来相机管线变更后仍可用。
- LiveUSB 原协议要求 H.264 + 音画同步发送端；旧协议和不支持 `av-sync-v1` 的发送端仍会被拒绝。

## 实机验收清单

| 检查 | 通过标准 | 当前 |
| --- | --- | --- |
| GitHub Actions 构建 | App、tweak 两个任务成功，Release 里有 `VCamUSB.ipa` 和 `.deb` | 待测 |
| Mac 上构建 App | Xcode 构建成功，无 Swift/ObjC 链接错误 | 待测 |
| Mac 上构建 tweak | Theos 生成 rootless `.deb` | 待测 |
| 原 LiveUSB 配对与播放 | 正确配对，测试图/提示音正常 | 待测 |
| 系统相机注入 | 系统相机看到 USB 测试图 | 待测 |
| 第三方相机 App | 至少验证两个 App（含一个会使用麦克风的） | 待测 |
| 后台切换 | 切到其他 App 后 30 秒内仍持续收帧 | 待测 |
| 目标 App 音频 | 目标 App 使用音频时仍持续注入（RunningBoard 签名） | 待测 |
| 关闭虚拟摄像头 | 系统相机恢复真实摄像头 | 待测 |
| 停止接收/断开电脑/强杀 App | 桥断开后恢复真实摄像头，无残帧 | 待测 |
| 无新鲜帧 | 相机黑屏，不出现真实相机（默认） | 待测 |
| 前后摄像头、切换 | 注入不崩溃，mediaserverd 不退出 | 待测 |
| 长时间运行 | 30 分钟以上无 mediaserverd 崩溃、内存无持续增长 | 待测 |
| 手势/面板 | 三指长按 0.7 秒开关面板正常，按钮可点 | 待测 |

失败时先核对：App 是否显示 `注入端 1`；Console 中 `[VCamLiveUSB]` 日志（`bridge connected` / `bridge disconnected` / `H.264` 错误）；目标 App 是否有相机权限；mediaserverd 是否重新加载；是否同时装了上游 vcam-ios。

## 当前验证记录

已执行：

- Node 24.18.0 + FFmpeg 9.0（libx264），`App/Tests/check.test.mjs`：3/3 通过（FFmpeg 解码测试图、拒绝错误接收器、同步时间/窗口/音视频计数）。这些测试覆盖原 LiveUSB 电脑端协议模拟，不覆盖本次新增的 iOS 桥接、VideoToolbox 解码或相机注入。
- Python 静态校验：`Info.plist`、entitlements 可解析，tweak filter 文件可读取；`App/Example/project.yml` 和 `.github/workflows/build.yml` 可被 YAML 解析；`VCamUSBProtocol.h` 的握手长度、元数据长度和头长度与两端代码一致；`Tweak/Makefile` 列出的源文件存在；ObjC/Logos 源文件括号配对通过（仅粗略语法检查）。
- 原 LiveUSB 的 C 时钟测试需要 C 编译器，当前环境没有，未运行。

未执行：

- GitHub Actions 云端工作流尚未真正运行过；它需要你上传到自己的 GitHub 仓库后触发。
- `xcodegen generate` / `xcodebuild`，没有 Xcode 和 iOS SDK。
- `make package`，没有 Theos。
- iPhone 安装、USB 接收、RunningBoard/音频保活、mediaserverd 注入、任何相机 App 的实机测试。

## 来源与说明

- LiveUSB 0.1 源码来自本次请求提供的 `LiveUSB-0.1-source.zip`。
- [vcam-ios](https://github.com/EthanArbuckle/vcam-ios) 由 Ethan Arbuckle 提供，本工程沿用其 mediaserverd/`BWNodeOutput` hook 思路并重写了视频源与解码路径。**上游仓库没有 LICENSE 文件**；对外分发前请确认其授权状态。
- RunningBoard 断言的具体类别/参数参考了开源研究文档 [RuntimeViewer 0045](https://github.com/mxiris-reverse-engineering/runtimeviewer/blob/main/Documentations/Evolutions/0045-device-process-assertions.md)，该文档的实机结论来自更新的 iOS 版本，本项目未在 iOS 16/17 上复核。
- 整合新增部分由本次集成生成；如用于发布，请自行补充许可证、签名和安全审查。
