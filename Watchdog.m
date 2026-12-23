/*
 * 外部看门狗（不修改 VCam.m 里的视频/音频实现）
 *
 * 只通过现有的 VCamClient / VCamAudio 公开方法和 KVC 观察状态：
 *   - 视频 0.8 秒没有新帧且最近还在收帧：重启视频接收通道
 *   - 音频 2 秒没有新块且最近还在推流：重启音频接收通道
 *   - 每 30 秒清一次视频解码缓存（不丢最后一帧）
 *   - 直播活跃时每 5 分钟做一次软重置
 *
 * 不改动音频注入、麦克风静音、PCM 缓冲等音频逻辑。
 */

#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>

@interface VCamClient : NSObject
+ (instancetype)shared;
- (NSUInteger)frameCount;
- (NSTimeInterval)latestAt;
- (void)restart;
@end

@interface VCamAudio : NSObject
+ (instancetype)shared;
- (BOOL)isEnabled;
- (BOOL)targetAvailable;
- (NSUInteger)pushedChunks;
- (void)restart;
@end

static dispatch_source_t gVCamWatchdogTimer = NULL;
static NSUInteger gVCamWatchdogLastFrames = 0;
static NSUInteger gVCamWatchdogLastAudioChunks = 0;
static NSTimeInterval gVCamWatchdogLastFrameAt = 0;
static NSTimeInterval gVCamWatchdogLastAudioAt = 0;
static NSTimeInterval gVCamWatchdogLastVideoRestart = 0;
static NSTimeInterval gVCamWatchdogLastAudioRestart = 0;
static NSTimeInterval gVCamWatchdogLastCacheTrim = 0;
static NSTimeInterval gVCamWatchdogLastPeriodicReset = 0;

static void VCamTrimVideoCache(id client)
{
    if (!client) return;
    SEL setJPEG = NSSelectorFromString(@"setCachedJPEG:");
    SEL setImage = NSSelectorFromString(@"setCachedImage:");
    if (![client respondsToSelector:setJPEG] && ![client respondsToSelector:setImage]) return;

    // VCamClient 里的解码缓存读写用 @synchronized(self)，这里用同一个锁
    @synchronized (client) {
        if ([client respondsToSelector:setJPEG]) {
            [client setValue:nil forKey:@"cachedJPEG"];
        }
        if ([client respondsToSelector:setImage]) {
            [client setValue:nil forKey:@"cachedImage"];
        }
    }
}

static void VCamWatchdogTick(void)
{
    @autoreleasepool {
        NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
        id client = [VCamClient shared];
        id audio = [VCamAudio shared];
        if (!client || !audio) return;

        NSUInteger frameCount = [client frameCount];
        if (frameCount != gVCamWatchdogLastFrames) {
            gVCamWatchdogLastFrames = frameCount;
            if (frameCount > 0) gVCamWatchdogLastFrameAt = now;
        }

        NSUInteger audioChunks = [audio pushedChunks];
        if (audioChunks != gVCamWatchdogLastAudioChunks) {
            gVCamWatchdogLastAudioChunks = audioChunks;
            if (audioChunks > 0) gVCamWatchdogLastAudioAt = now;
        }

        NSTimeInterval latest = [client latestAt];

        // 视频断帧：最近 15 秒还在收帧，但突然 0.8 秒没新帧，就在回落到真实摄像头前先重连
        if (frameCount > 0 && latest > 0 &&
            now - latest < 15.0 &&
            gVCamWatchdogLastFrameAt > 0 &&
            now - gVCamWatchdogLastFrameAt > 0.8 &&
            now - gVCamWatchdogLastVideoRestart > 1.5) {
            gVCamWatchdogLastVideoRestart = now;
            NSLog(@"[vcam-watchdog] 视频断帧 %.2fs，重启接收通道",
                  now - gVCamWatchdogLastFrameAt);
            [client restart];
        }

        // 音频断块：同样只作用于 VCamAudio 的接收线程，不改它的注入逻辑
        BOOL audioOn = [audio isEnabled] && [audio targetAvailable];
        if (audioOn &&
            gVCamWatchdogLastAudioAt > 0 &&
            now - gVCamWatchdogLastAudioAt < 15.0 &&
            now - gVCamWatchdogLastAudioAt > 2.0 &&
            now - gVCamWatchdogLastAudioRestart > 3.0) {
            gVCamWatchdogLastAudioRestart = now;
            NSLog(@"[vcam-watchdog] 音频断块 %.2fs，重启接收通道",
                  now - gVCamWatchdogLastAudioAt);
            [audio restart];
        }

        // 定时清视频 JPEG/CIImage 解码缓存，正在用的最后一帧保持不动
        if (now - gVCamWatchdogLastCacheTrim > 30.0) {
            gVCamWatchdogLastCacheTrim = now;
            VCamTrimVideoCache(client);
        }

        // 正常直播时每 5 分钟软重置一次接收通道
        BOOL videoActive = frameCount > 0 && latest > 0 && now - latest < 60.0;
        BOOL audioActive = gVCamWatchdogLastAudioAt > 0 &&
                           now - gVCamWatchdogLastAudioAt < 60.0;
        if (now - gVCamWatchdogLastPeriodicReset > 300.0 && (videoActive || audioActive)) {
            gVCamWatchdogLastPeriodicReset = now;
            VCamTrimVideoCache(client);
            if (videoActive) {
                [client restart];
                gVCamWatchdogLastVideoRestart = now;
            }
            if (audioOn && audioActive) {
                [audio restart];
                gVCamWatchdogLastAudioRestart = now;
            }
            NSLog(@"[vcam-watchdog] 5 分钟软重置完成");
        }
    }
}

static void VCamWatchdogStart(void)
{
    if (gVCamWatchdogTimer) return;

    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    gVCamWatchdogLastFrames = 0;
    gVCamWatchdogLastAudioChunks = 0;
    gVCamWatchdogLastFrameAt = 0;
    gVCamWatchdogLastAudioAt = 0;
    gVCamWatchdogLastVideoRestart = now;
    gVCamWatchdogLastAudioRestart = now;
    gVCamWatchdogLastCacheTrim = now;
    gVCamWatchdogLastPeriodicReset = now;

    dispatch_queue_t queue = dispatch_queue_create("vcam.watchdog.external", DISPATCH_QUEUE_SERIAL);
    gVCamWatchdogTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
    if (!gVCamWatchdogTimer) return;

    dispatch_source_set_timer(gVCamWatchdogTimer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(NSEC_PER_SEC / 4)),
                              (uint64_t)(NSEC_PER_SEC / 4),
                              (uint64_t)(NSEC_PER_SEC / 16));
    dispatch_source_set_event_handler(gVCamWatchdogTimer, ^{
        @autoreleasepool {
            VCamWatchdogTick();
        }
    });
    dispatch_resume(gVCamWatchdogTimer);
    NSLog(@"[vcam-watchdog] 外部看门狗已启动（源码未修改）");
}

__attribute__((constructor))
static void VCamWatchdogInit(void)
{
    // 等 VCamImpl 的接收线程和控制器都起来之后再开始监控
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        @autoreleasepool {
            VCamWatchdogStart();
        }
    });
}
