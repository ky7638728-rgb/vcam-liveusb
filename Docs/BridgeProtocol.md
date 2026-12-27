# App ↔ Tweak 本机桥协议（v1）

App 原来的 USB 配对/音视频协议完全保留，电脑仍通过 usbmux 连接设备上的 TCP 6193。这里描述的是整合新增的第二条连接：App 在 `127.0.0.1:6299` 把同一份 H.264 码流交给 mediaserverd 内的 tweak。

## 角色与生命周期

- App 是 TCP 服务端。只有 `LMPlayer` 正在接收且“系统虚拟摄像头”开关打开时，`LMVCamBridge` 才监听 6299。
- tweak 是唯一预期的客户端，在 mediaserverd 加载时启动一个读取线程，持续重连 6299。
- 一个连接握手完成后，App 持续写入共享 H.264 访问单元；不发送音频。
- App 最多同时保留 2 个客户端。单个客户端写超时为 500 ms，超时或写失败就断开，不阻塞 USB 接收线程。
- tweak 连接成功就视为“虚拟摄像头已接管”：即使还没有有效帧，镜头输出也会是黑屏，而不是真实摄像头。连接断开后才恢复真实摄像头。

## 握手

1. tweak 连接 `127.0.0.1:6299`。
2. tweak 发送 10 字节：

   ```text
   VCAMUSB/1\n
   ```

3. App 校验后回 10 字节：

   ```text
   VCAMUSB/1\n
   ```

4. App 立刻把当前缓存的 SPS/PPS 作为一个 `H.264` 数据帧发送（如果已经收到过参数集），然后发送后续实时帧。

App 在收到新码流时会缓存最新的 SPS 和 PPS，并按 `0x00000001` 起始码重新打包。`LMPlayer` 在虚拟摄像头启动时也会把自己的当前 SPS/PPS 交给桥，覆盖运行中切换开关的场景。桥不缓存完整 GOP：tweak 在连接重置后会等待下一个 IDR。

## 帧格式

```text
偏移  长度  字段
0     4     uint32 big-endian：后续字节数（13 + payload 长度）
4     1     type：1 = H.264 Annex B
5     4     uint32 big-endian：sequence
9     8     uint64 big-endian：IEEE-754 double 的 hostTime 位模式
17    N     payload
```

- payload 最大 8 MiB，与 LiveUSB 原协议的 H.264 上限一致。
- `sequence` 沿用 LiveUSB 接收器给出的 H.264 序号；参数集缓存帧的序号和时间为 0。
- `hostTime` 是 LiveUSB 发送端同步时间在 iPhone host clock 上的映射（`syncPresentationTime`）。tweak 把它当作 VideoToolbox 的 PTS；如果非有限或小于等于 0，就退回本机 `CACurrentMediaTime()`。
- 负载和原 USB 协议中的 H.264 数据一样是 Annex B；参数集（NAL 7/8）可以出现在任意一帧的开头。

格式常量集中在 `App/Sources/LiveUSB/include/VCamUSBProtocol.h`，tweak 通过相对路径引用同一份头文件。

## tweak 解码行为

- 连接成功或 SPS/PPS 改变时丢弃旧解码会话，等待下一个 IDR。
- 新 SPS/PPS 可来自握手后的缓存帧，也可来自后续实时帧。
- 只用 VideoToolbox 硬件解码，输出 420f、IOSurface 兼容的 CVPixelBuffer；解码回调转换为 `CIImage` 后保存“最新一帧”。
- 送解码使用异步标志 `kVTDecodeFrame_EnableAsynchronousDecompression`，不启用 B 帧重排。发送端应保持低延迟、无 B 帧（LiveUSB 自带测试图的 x264 参数为 `-tune zerolatency`）。
- 解码线程和相机 hook 线程只共享“最新一帧”，不排队。最新帧超过 `VCAM_LIVE_MAX_FRAME_AGE`（默认 1.5 秒）后不再注入。
- 当 bridge 仍连接但没有新鲜帧时，默认输出黑帧；若想在这种情况恢复真实摄像头，把 `VCamConfig.h` 的 `VCAM_LIVE_REAL_CAMERA_WHEN_CONNECTED` 改为 1。
- 断开连接、停止接收或关闭虚拟摄像头后，bridge 关闭，tweak 清除旧帧并恢复真实相机。

## 连接状态与隐私

连接状态本身就是虚拟摄像头的开关信号，可以避免 USB 画面卡住时意外露出真实相机：

| bridge 状态 | 最新帧 | 相机输出 |
| --- | --- | --- |
| 未连接 | — | 真实相机 |
| 已连接 | 1.5 秒内 | USB 画面 |
| 已连接 | 无/过期 | 黑屏（默认，可通过宏改为真实相机） |

因此 App 被系统挂起或停止时，TCP 连接何时关闭决定了真实相机何时回来。App 退到后台时请依赖根目录 README 中描述的后台保持方案。强制结束 App 也会关闭桥。

## 安全说明

- 连接仅绑定环回地址，不经过局域网或 USB 对外端口。
- v1 没有进程认证或共享密钥。设备上的任意本地进程都可以连接 6299 读取码流，或抢先在 6299 上监听以伪装 App。仅应在可信的越狱设备上使用，不要把此端口当作安全边界。
- 电脑到 App 的配对码、信任摘要和原有 DSHU 协议不变。
- 如需对外分发，可在协议升级时加入基于签名/共享密钥的双向认证；App 和 tweak 必须同时更新版本。
