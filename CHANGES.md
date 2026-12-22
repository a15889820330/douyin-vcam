# 本次修复说明（DouyinVCam）

对应问题：越播越卡 / 越播越闪退；关麦后声音内录跟着停。

## 1. 内存与卡顿

- **视频接收线程**：`-connectLoop` 原来把 `@autoreleasepool` 包在整个长连接外面，循环内每帧 `dataWithLength:` 的 `NSMutableData` 要等断线才释放。现在改为**每帧一个 autorelease pool**，并且帧缓冲用 `[[NSMutableData alloc] initWithLength:]` 明确持有。
- **音频接收线程**：`-readLoop` 同样改为**每块音频一个 autorelease pool**。
- **视频解码缓存**：`latestJPEG` 没换新时直接复用上次的 `CIImage`，采集帧率高于电脑帧率时不再反复解同一张 JPEG。
- **视频参数缓存**：`vcam_enabled / vcam_rotation / vcam_fill / vcam_mirror` 启动时读入内存，面板改动时同步更新；采集回调不再每帧读 4 次 `NSUserDefaults`。
- **音频推送缓存**：`pushAudioBuffer:...` 的 `NSMethodSignature / NSInvocation` 对同一个采集对象只建一次，音频块复用。
- **回调池**：视频 delegate 回调里也加了 `@autoreleasepool`，避免 `CIImage`/字符串等对象在回调之间堆积。

## 2. 麦克风与内录

- `_pushStreamEnabled` 不再是一个永不复位的全局一次性标志；现在会记住它是对**哪个采集对象**打开的。抖音 `stopAudioCapture` 后清除；下次 `startAudioCapture` 或重新打开“声音内录”时会重新 `enableAudioPushStream:`。
- `gLiveAudioCapture` / `gAudioCapturer` 从裸 `void *` 改成 `__weak id`，避免对象释放后仍被网络线程使用。
- **设备模块查找增强**：除了 KVC 属性名，还会遍历 `LiveStreamAudioCapture` 的实例变量找响应 `setCaptureVolume:` 的对象，尽量走“只静音物理麦克风”的安全路径。
- **去掉了破坏性的退路**：`applyMicMute` 不再在 `LiveStreamAudioCapture` 上调用 `setInputStreamMute: / setInputStreamVolume: / setCaptureVolume:`。这些接口会把刚推送的内录音频一起掐掉。现在只使用设备级 `setCaptureVolume:` 或采集器级 `setAudioMute:reason:`；都不行时**保留麦克风**并打日志，优先保证内录不断。
- 音频线程也增加 generation 校验：改 IP 后即使旧 `connect()` 正好返回，也不会继续使用旧 host。

## 3. 其他修复

- 视频重置线程增加 generation 校验，改 IP 后旧线程不会和新线程一起继续跑。
- 改 IP 时同时重启音频接收线程，并让音频线程自己按新 host 重连。
- `copySampleBufferForReference:` 里 `CGColorSpaceCreateDeviceRGB()` 泄漏已修复（该路径当前未使用）。
- 启动时先初始化 `gInjectEnabled`，避免音频 hook 早于 2 秒启动时误判为“内录关闭”。

## 4. 构建

文件结构已整理成可直接推送的仓库目录：`VCam.m`、`Makefile`、`.gitattributes`、`README.md`，以及 `.github/workflows/build.yml`。推送到 GitHub 后 Actions 会自动编译。`Makefile` 未改，仍然是 ARC、arm64 + arm64e、iOS 15 目标。
