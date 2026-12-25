// ziptv2 fork: Picture in Picture for iOS.
//
// mdk renders to a Metal texture owned by Flutter, which has no AVPlayerLayer, and Flutter
// stops calling copyPixelBuffer in background. So we tap the decoded frames with
// Player::onFrame<VideoFrame>(), convert them to BGRA on the CPU, wrap them in CMSampleBuffers
// and enqueue them on an AVSampleBufferDisplayLayer that feeds an AVPictureInPictureController.
//
// Channel `fvp/pip` (standard method codec)
//  Dart -> native: configure {enabled, playing, aspectW, aspectH, live, playLabel, pauseLabel}
//                  videoRect {x, y, w, h, windowW, windowH} in points, where Flutter draws the video
//                  (null: nowhere). Target of the restore animation, the full window without it.
//  native -> Dart: modeChanged {active}, action {kind: play|pause}, stopped {restored}

#import "FvpPip.h"

#if TARGET_OS_IOS

#include "mdk/Player.h"
#import <AVFoundation/AVFoundation.h>
#import <AVKit/AVKit.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <UIKit/UIKit.h>
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstring>
#include <functional>
#include <mutex>

namespace {
// ~2 fps while PiP is merely armed, enough to keep the layer populated for auto start
constexpr double kIdleInterval = 0.5;
// cap while the PiP window is up
constexpr double kActiveInterval = 1.0 / 30.0;
// the PiP window is small, no need for full resolution CPU conversion
constexpr int kMaxSide = 960;
// the host view must be on screen and not hidden, otherwise PiP can't start
constexpr CGFloat kHostHeight = 4.0;
constexpr CGFloat kHostMinWidth = 2.0;
constexpr CGFloat kHostMaxWidth = 16.0;

void RunOnMain(dispatch_block_t block) {
    if ([NSThread isMainThread])
        block();
    else
        dispatch_async(dispatch_get_main_queue(), block);
}
} // namespace

API_AVAILABLE(ios(15.0))
@interface FvpPip () <AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate> {
    FlutterMethodChannel* channel_;
    UIView* hostView_;
    AVSampleBufferDisplayLayer* layer_;
    AVPictureInPictureController* pip_;
    CMTimebaseRef timebase_;

    std::mutex playerMtx_; // protects player_, token_, tapInstalled_
    mdk::Player* player_;
    int64_t token_;
    bool tapInstalled_;

    std::atomic<bool> enabled_;
    std::atomic<bool> active_;
    std::atomic<bool> playing_;
    std::atomic<bool> live_;
    std::atomic<double> lastEnqueue_;
    BOOL restoredRequested_; // main thread only
    CGFloat aspect_;         // main thread only, width / height of the host view
    BOOL hasVideoRect_;      // main thread only, the three below come from `videoRect`
    CGRect videoRect_;
    CGSize videoWindow_; // window size videoRect_ was measured in
    id backgroundObserver_;
    id lockObserver_; // screen locked while in PiP: pause, like Android

    std::mutex tapMtx_; // serializes frame conversion, protects pool_
    CVPixelBufferPoolRef pool_;
    int poolWidth_;
    int poolHeight_;
    int tapFrames_;
    int tapCalls_; // only touched by the decoder thread (and reset under playerMtx_ at tap install)
}
@end

@implementation FvpPip

- (instancetype)initWithMessenger:(NSObject<FlutterBinaryMessenger>*)messenger {
    self = [super init];
    if (!self)
        return nil;
    player_ = nullptr;
    token_ = 0;
    tapInstalled_ = false;
    enabled_ = false;
    active_ = false;
    playing_ = false;
    live_ = false;
    lastEnqueue_ = 0.0;
    restoredRequested_ = NO;
    aspect_ = 1.0;
    hasVideoRect_ = NO;
    videoRect_ = CGRectZero;
    videoWindow_ = CGSizeZero;
    pool_ = NULL;
    poolWidth_ = 0;
    poolHeight_ = 0;
    tapFrames_ = 0;
    tapCalls_ = 0;
    timebase_ = NULL;

    layer_ = [[AVSampleBufferDisplayLayer alloc] init];
    layer_.videoGravity = AVLayerVideoGravityResizeAspect;
    CMTimebaseRef tb = NULL;
    if (CMTimebaseCreateWithSourceClock(kCFAllocatorDefault, CMClockGetHostTimeClock(), &tb) == noErr && tb) {
        CMTimebaseSetTime(tb, kCMTimeZero);
        CMTimebaseSetRate(tb, 0.0);
        layer_.controlTimebase = tb; // the layer retains it
        timebase_ = tb;              // we keep our +1 to update it from the decoder thread
    }

    // diagnostics: does PiP's willStart beat the app's backgrounding?
    __weak FvpPip* observerSelf = self;
    backgroundObserver_ = [[NSNotificationCenter defaultCenter]
        addObserverForName:UIApplicationDidEnterBackgroundNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification* note) {
                    FvpPip* strongSelf = observerSelf;
                    if (strongSelf)
                        NSLog(@"[fvp-pip] app did enter background, pip active=%d enabled=%d", strongSelf->active_.load(),
                              strongSelf->enabled_.load());
                }];

    // iOS gives no lifecycle change when the device locks during PiP (the app is already in background).
    // Protected data going away is the only public lock signal: it needs a passcode and lags the lock
    // by a few seconds, but it is App Store safe.
    lockObserver_ = [[NSNotificationCenter defaultCenter]
        addObserverForName:UIApplicationProtectedDataWillBecomeUnavailable
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification* note) {
                    FvpPip* strongSelf = observerSelf;
                    if (strongSelf)
                        [strongSelf pauseForLock];
                }];

    channel_ = [FlutterMethodChannel methodChannelWithName:@"fvp/pip" binaryMessenger:messenger];
    __weak FvpPip* weakSelf = self;
    [channel_ setMethodCallHandler:^(FlutterMethodCall* call, FlutterResult result) {
        FvpPip* strongSelf = weakSelf;
        if (!strongSelf) {
            result(nil);
            return;
        }
        [strongSelf handleCall:call result:result];
    }];
    return self;
}

- (void)dealloc {
    if (backgroundObserver_)
        [[NSNotificationCenter defaultCenter] removeObserver:backgroundObserver_];
    if (lockObserver_)
        [[NSNotificationCenter defaultCenter] removeObserver:lockObserver_];
    [self unbindAll];
    if (pool_)
        CVPixelBufferPoolRelease(pool_);
    if (timebase_)
        CFRelease(timebase_);
    [channel_ setMethodCallHandler:nil];
}

#pragma mark - Channel

- (void)handleCall:(FlutterMethodCall*)call result:(FlutterResult)result {
    if ([call.method isEqualToString:@"configure"]) {
        NSDictionary* args = [call.arguments isKindOfClass:[NSDictionary class]] ? (NSDictionary*)call.arguments : @{};
        [self applyEnabled:[(NSNumber*)args[@"enabled"] boolValue]
                   playing:[(NSNumber*)args[@"playing"] boolValue]
                      live:[(NSNumber*)args[@"live"] boolValue]
                   aspectW:[(NSNumber*)args[@"aspectW"] doubleValue]
                   aspectH:[(NSNumber*)args[@"aspectH"] doubleValue]];
        result(nil);
    } else if ([call.method isEqualToString:@"videoRect"]) {
        [self applyVideoRect:call.arguments];
        result(nil);
    } else {
        result(FlutterMethodNotImplemented);
    }
}

- (void)send:(NSString*)method arguments:(id)arguments {
    RunOnMain(^{
        [self->channel_ invokeMethod:method arguments:arguments];
    });
}

#pragma mark - Configuration (main thread)

- (void)applyEnabled:(BOOL)enabled playing:(BOOL)playing live:(BOOL)live aspectW:(double)aspectW aspectH:(double)aspectH {
    if (aspectW > 0 && aspectH > 0)
        aspect_ = (CGFloat)(aspectW / aspectH);
    enabled_ = enabled;
    playing_ = playing;
    live_ = live;
    if (enabled) {
        [self ensureHostAttached];
        [self updateHostFrame];
        [self ensureController];
    }
    if (pip_) {
        // disabling must not tear anything down: an active PiP window is left to Dart to decide
        pip_.canStartPictureInPictureAutomaticallyFromInline = enabled ? YES : NO;
    }
    if (timebase_)
        CMTimebaseSetRate(timebase_, playing ? 1.0 : 0.0);
    [self updateTap];
    [pip_ invalidatePlaybackState];
    NSLog(@"[fvp-pip] configure enabled=%d playing=%d live=%d controller=%d host=%d", enabled, playing, live,
          pip_ != nil, hostView_.superview != nil);
}

// Anything but a dictionary of finite numbers with a positive size clears the stored rect.
// Only the restore animation reads it: the host view stays tiny until then.
- (void)applyVideoRect:(id)arguments {
    hasVideoRect_ = NO;
    if ([arguments isKindOfClass:[NSDictionary class]]) {
        NSDictionary* args = (NSDictionary*)arguments;
        NSArray<NSString*>* keys = @[ @"x", @"y", @"w", @"h", @"windowW", @"windowH" ];
        double v[6] = {};
        bool valid = true;
        for (NSUInteger i = 0; valid && i < 6; ++i) {
            id value = args[keys[i]];
            valid = [value isKindOfClass:[NSNumber class]];
            if (valid) {
                v[i] = [(NSNumber*)value doubleValue];
                valid = std::isfinite(v[i]);
            }
        }
        if (valid && v[2] > 0 && v[3] > 0) {
            videoRect_ = CGRectMake(v[0], v[1], v[2], v[3]);
            videoWindow_ = CGSizeMake(v[4], v[5]);
            hasVideoRect_ = YES;
        }
    }
    // e.g. the device rotated during PiP and Dart measured again while restoring. A cleared rect
    // is skipped: Dart clears and measures again when it remounts the video, the target must not jump.
    if (restoredRequested_ && hasVideoRect_)
        [self expandHostForRestore];
}

- (UIWindow*)findKeyWindow {
    UIApplication* app = [UIApplication sharedApplication];
    UIWindow* fallback = nil;
    for (UIScene* scene in app.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]])
            continue;
        UIWindowScene* windowScene = (UIWindowScene*)scene;
        if (windowScene.activationState == UISceneActivationStateBackground ||
            windowScene.activationState == UISceneActivationStateUnattached)
            continue;
        for (UIWindow* window in windowScene.windows) {
            if (window.isKeyWindow)
                return window;
        }
        if (!fallback)
            fallback = windowScene.windows.firstObject;
    }
    if (fallback)
        return fallback;
    id<UIApplicationDelegate> delegate = app.delegate;
    if ([delegate respondsToSelector:@selector(window)])
        return [delegate window];
    return nil;
}

- (void)ensureHostAttached {
    if (hostView_.superview)
        return;
    UIWindow* window = [self findKeyWindow];
    if (!window) {
        NSLog(@"[fvp-pip] no key window yet");
        return;
    }
    if (!hostView_) {
        hostView_ = [[UIView alloc] initWithFrame:CGRectMake(0, 0, kHostHeight, kHostHeight)];
        hostView_.userInteractionEnabled = NO;
        hostView_.isAccessibilityElement = NO;
        hostView_.backgroundColor = [UIColor clearColor];
        hostView_.alpha = 0.01; // not hidden: hidden layers can't start PiP
        [hostView_.layer addSublayer:layer_];
    }
    [window addSubview:hostView_];
}

// A tiny view shaped like the video, in case AVKit derives the window aspect from the layer bounds.
- (void)updateHostFrame {
    if (!hostView_)
        return;
    const CGFloat width = std::min(std::max(kHostHeight * aspect_, kHostMinWidth), kHostMaxWidth);
    hostView_.frame = CGRectMake(0, 0, width, kHostHeight);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    layer_.frame = hostView_.bounds;
    [CATransaction commit];
}

// Restore animation target: where Flutter draws the video, else the full window.
// finishPictureInPicture shrinks it back.
- (void)expandHostForRestore {
    UIView* superview = hostView_.superview;
    if (!superview)
        return;
    const CGRect bounds = superview.bounds;
    // a rect measured in another window size is stale; 1 pt of tolerance for rounding
    const bool useVideoRect = hasVideoRect_ && std::fabs(videoWindow_.width - bounds.size.width) <= 1.0 &&
                              std::fabs(videoWindow_.height - bounds.size.height) <= 1.0 &&
                              CGRectContainsRect(CGRectInset(bounds, -1.0, -1.0), videoRect_);
    const CGRect target = useVideoRect ? videoRect_ : bounds;
    NSLog(@"[fvp-pip] restore target %.1f,%.1f %.1fx%.1f in window %.1fx%.1f (%s)", (double)target.origin.x,
          (double)target.origin.y, (double)target.size.width, (double)target.size.height, (double)bounds.size.width,
          (double)bounds.size.height, useVideoRect ? "video rect" : "full window fallback");
    hostView_.frame = target;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    layer_.frame = hostView_.bounds;
    [CATransaction commit];
}

- (void)ensureController {
    if (pip_ || !hostView_.superview)
        return;
    if (![AVPictureInPictureController isPictureInPictureSupported]) {
        NSLog(@"[fvp-pip] PiP not supported on this device");
        return;
    }
    AVPictureInPictureControllerContentSource* source =
        [[AVPictureInPictureControllerContentSource alloc] initWithSampleBufferDisplayLayer:layer_ playbackDelegate:self];
    pip_ = [[AVPictureInPictureController alloc] initWithContentSource:source];
    pip_.delegate = self;
    pip_.requiresLinearPlayback = YES;
}

#pragma mark - Player binding

// playerMtx_ must be held
- (void)clearTapLocked {
    if (player_ && tapInstalled_) {
        // waits for an in-flight callback; the callback never takes playerMtx_ nor waits for main
        player_->onFrame<mdk::VideoFrame>(std::function<int(mdk::VideoFrame&, int)>{});
    }
    tapInstalled_ = false;
}

- (void)bindPlayer:(void*)player token:(int64_t)token {
    {
        std::lock_guard<std::mutex> lock(playerMtx_);
        [self clearTapLocked];
        player_ = static_cast<mdk::Player*>(player);
        token_ = token;
    }
    [layer_ flushAndRemoveImage];
    lastEnqueue_ = 0.0;
    NSLog(@"[fvp-pip] bound player token=%lld", (long long)token);
    [self updateTap];
}

- (void)unbindPlayerWithToken:(int64_t)token {
    {
        std::lock_guard<std::mutex> lock(playerMtx_);
        if (!player_ || token_ != token)
            return;
        [self clearTapLocked];
        player_ = nullptr;
        token_ = 0;
    }
    [layer_ flushAndRemoveImage];
    NSLog(@"[fvp-pip] unbound player token=%lld", (long long)token);
}

- (void)unbindAll {
    std::lock_guard<std::mutex> lock(playerMtx_);
    [self clearTapLocked];
    player_ = nullptr;
    token_ = 0;
}

- (void)updateTap {
    std::lock_guard<std::mutex> lock(playerMtx_);
    if (!player_)
        return;
    // while the window is up the tap must keep running even if Dart disabled PiP
    const bool wanted = enabled_.load() || active_.load();
    if (wanted == tapInstalled_)
        return;
    if (wanted) {
        __unsafe_unretained FvpPip* me = self;
        player_->onFrame<mdk::VideoFrame>([me](mdk::VideoFrame& frame, int track) -> int {
            return [me handleFrame:frame track:track];
        });
        tapInstalled_ = true;
        tapFrames_ = 0;
        tapCalls_ = 0;
    } else {
        [self clearTapLocked];
    }
}

#pragma mark - Frame tap (decoder thread)

- (CVPixelBufferRef)newPixelBufferWidth:(int)width height:(int)height {
    if (!pool_ || width != poolWidth_ || height != poolHeight_) {
        if (pool_) {
            CVPixelBufferPoolRelease(pool_);
            pool_ = NULL;
        }
        NSDictionary* attrs = @{
            (id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA),
            (id)kCVPixelBufferWidthKey : @(width),
            (id)kCVPixelBufferHeightKey : @(height),
            (id)kCVPixelBufferIOSurfacePropertiesKey : @{},
        };
        if (CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL, (__bridge CFDictionaryRef)attrs, &pool_) != kCVReturnSuccess) {
            pool_ = NULL;
            return NULL;
        }
        poolWidth_ = width;
        poolHeight_ = height;
    }
    CVPixelBufferRef pixelBuffer = NULL;
    if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool_, &pixelBuffer) != kCVReturnSuccess)
        return NULL;
    return pixelBuffer;
}

// Called by mdk on its video thread with the player's video_mtx_ held: never wait for main here.
// Must not modify `frame`: the caller detaches it afterwards. Always returns 0 (no pending frames).
- (int)handleFrame:(mdk::VideoFrame&)frame track:(int)track {
    @autoreleasepool {
        return [self handleFrameInPool:frame track:track];
    }
}

- (int)handleFrameInPool:(mdk::VideoFrame&)frame track:(int)track {
    if (tapCalls_ == 0) {
        // first callback, unconditionally: tells whether mdk delivers anything at all
        NSLog(@"[fvp-pip] first tap callback track=%d valid=%d planes=%d %dx%d fmt=%d ts=%.3f", track, frame.isValid(),
              frame.isValid() ? frame.planeCount() : -1, frame.isValid() ? frame.width() : 0,
              frame.isValid() ? frame.height() : 0, frame.isValid() ? (int)frame.format() : -1,
              frame.isValid() ? frame.timestamp() : -1.0);
    }
    tapCalls_++;
    if (!frame.isValid() || frame.planeCount() <= 0) {
        if (tapCalls_ % 100 == 1)
            NSLog(@"[fvp-pip] tap callback without data (calls=%d, track=%d, valid=%d)", tapCalls_, track, frame.isValid());
        return 0;
    }
    const double now = CACurrentMediaTime();
    const double interval = active_.load() ? kActiveInterval : kIdleInterval;
    if (now - lastEnqueue_.load() < interval)
        return 0;

    std::lock_guard<std::mutex> lock(tapMtx_);
    tapFrames_++;

    if (!layer_.readyForMoreMediaData)
        return 0; // drop, the layer is behind
    lastEnqueue_ = now;

    const int width = frame.width();
    const int height = frame.height();
    if (width <= 0 || height <= 0)
        return 0;
    int targetWidth = width;
    int targetHeight = height;
    const int longSide = std::max(width, height);
    if (longSide > kMaxSide) {
        const double scale = (double)kMaxSide / (double)longSide;
        targetWidth = (int)(width * scale);
        targetHeight = (int)(height * scale);
    }
    targetWidth &= ~1;
    targetHeight &= ~1;
    if (targetWidth < 2 || targetHeight < 2)
        return 0;

    mdk::VideoFrame bgra = frame.to(mdk::PixelFormat::BGRA, targetWidth, targetHeight);
    const uint8_t* src = bgra.isValid() ? bgra.bufferData(0) : nullptr;
    if (!src) {
        if (tapFrames_ % 50 == 1)
            NSLog(@"[fvp-pip] VideoFrame::to(BGRA) failed (source fmt=%d)", (int)frame.format());
        return 0;
    }
    const int outWidth = bgra.width();
    const int outHeight = bgra.height();
    const size_t srcStride = (size_t)bgra.bytesPerLine(0);

    CVPixelBufferRef pixelBuffer = [self newPixelBufferWidth:outWidth height:outHeight];
    if (!pixelBuffer) {
        if (tapFrames_ % 50 == 1)
            NSLog(@"[fvp-pip] pixel buffer allocation failed");
        return 0;
    }
    CVPixelBufferLockBaseAddress(pixelBuffer, 0);
    uint8_t* dst = (uint8_t*)CVPixelBufferGetBaseAddress(pixelBuffer);
    const size_t dstStride = CVPixelBufferGetBytesPerRow(pixelBuffer);
    const size_t rowBytes = std::min({(size_t)outWidth * 4, srcStride, dstStride});
    if (dst) {
        for (int y = 0; y < outHeight; ++y)
            memcpy(dst + (size_t)y * dstStride, src + (size_t)y * srcStride, rowBytes);
    }
    CVPixelBufferUnlockBaseAddress(pixelBuffer, 0);
    if (!dst) {
        CVPixelBufferRelease(pixelBuffer);
        return 0;
    }

    CMVideoFormatDescriptionRef formatDesc = NULL;
    if (CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, pixelBuffer, &formatDesc) != noErr || !formatDesc) {
        CVPixelBufferRelease(pixelBuffer);
        return 0;
    }
    const double seconds = frame.timestamp();
    const CMTime pts = seconds >= 0 ? CMTimeMakeWithSeconds(seconds, 1000) : CMClockGetTime(CMClockGetHostTimeClock());
    CMSampleTimingInfo timing = {kCMTimeInvalid, pts, kCMTimeInvalid};
    CMSampleBufferRef sampleBuffer = NULL;
    const OSStatus status =
        CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault, pixelBuffer, formatDesc, &timing, &sampleBuffer);
    CFRelease(formatDesc);
    CVPixelBufferRelease(pixelBuffer);
    if (status != noErr || !sampleBuffer) {
        if (tapFrames_ % 50 == 1)
            NSLog(@"[fvp-pip] CMSampleBufferCreateReadyWithImageBuffer failed: %d", (int)status);
        return 0;
    }
    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, YES);
    if (attachments && CFArrayGetCount(attachments) > 0) {
        CFMutableDictionaryRef attachment = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
        CFDictionarySetValue(attachment, kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);
    }
    if (timebase_)
        CMTimebaseSetTime(timebase_, pts);

    if (layer_.status == AVQueuedSampleBufferRenderingStatusFailed || layer_.requiresFlushToResumeDecoding) {
        NSLog(@"[fvp-pip] layer needs flush, status=%ld error=%@", (long)layer_.status, layer_.error);
        [layer_ flush];
    }
    [layer_ enqueueSampleBuffer:sampleBuffer];
    CFRelease(sampleBuffer);
    if (tapFrames_ % 100 == 1)
        NSLog(@"[fvp-pip] enqueued frame #%d active=%d pts=%.2f", tapFrames_, active_.load(), seconds);
    return 0;
}

#pragma mark - Lock

- (void)pauseForLock {
    NSLog(@"[fvp-pip] device locking, pip active=%d playing=%d", active_.load(), playing_.load());
    if (!active_.load() || !playing_.load())
        return;
    playing_ = false; // Dart confirms through configure
    if (timebase_)
        CMTimebaseSetRate(timebase_, 0.0);
    [self send:@"action" arguments:@{@"kind" : @"pause"}];
    [pip_ invalidatePlaybackState];
}

#pragma mark - AVPictureInPictureSampleBufferPlaybackDelegate

- (void)pictureInPictureController:(AVPictureInPictureController*)pictureInPictureController setPlaying:(BOOL)playing {
    playing_ = playing; // optimistic, Dart confirms through configure
    if (timebase_)
        CMTimebaseSetRate(timebase_, playing ? 1.0 : 0.0);
    [self send:@"action" arguments:@{@"kind" : playing ? @"play" : @"pause"}];
    RunOnMain(^{
        [self->pip_ invalidatePlaybackState];
    });
}

- (CMTimeRange)pictureInPictureControllerTimeRangeForPlayback:(AVPictureInPictureController*)pictureInPictureController {
    const CMTimeRange infinite = CMTimeRangeMake(kCMTimeNegativeInfinity, kCMTimePositiveInfinity);
    if (live_.load())
        return infinite;
    int64_t durationMs = 0;
    {
        std::lock_guard<std::mutex> lock(playerMtx_);
        if (player_)
            durationMs = player_->mediaInfo().duration;
    }
    if (durationMs <= 0)
        return infinite;
    return CMTimeRangeMake(kCMTimeZero, CMTimeMake(durationMs, 1000));
}

- (BOOL)pictureInPictureControllerIsPlaybackPaused:(AVPictureInPictureController*)pictureInPictureController {
    return !playing_.load();
}

- (void)pictureInPictureController:(AVPictureInPictureController*)pictureInPictureController
         didTransitionToRenderSize:(CMVideoDimensions)newRenderSize {
}

- (void)pictureInPictureController:(AVPictureInPictureController*)pictureInPictureController
                    skipByInterval:(CMTime)skipInterval
                 completionHandler:(void (^)(void))completionHandler {
    // requiresLinearPlayback: no skip buttons, but the handler must always be called
    completionHandler();
}

#pragma mark - AVPictureInPictureControllerDelegate

- (void)pictureInPictureControllerWillStartPictureInPicture:(AVPictureInPictureController*)pictureInPictureController {
    NSLog(@"[fvp-pip] will start (tap frames so far: %d)", tapFrames_);
    restoredRequested_ = NO;
    lastEnqueue_ = 0.0;
    active_ = true;
    [self updateTap];
    [self send:@"modeChanged" arguments:@{@"active" : @YES}];
}

- (void)pictureInPictureController:(AVPictureInPictureController*)pictureInPictureController
    failedToStartPictureInPictureWithError:(NSError*)error {
    NSLog(@"[fvp-pip] failed to start: %@", error);
    // willStart already told Dart the window was up, and AVKit gives no didStop after a failure
    [self finishPictureInPictureWithRestored:NO];
}

- (void)pictureInPictureController:(AVPictureInPictureController*)pictureInPictureController
    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler:(void (^)(BOOL restored))completionHandler {
    NSLog(@"[fvp-pip] restore user interface");
    restoredRequested_ = YES;
    [self send:@"stopped" arguments:@{@"restored" : @YES}];
    // AVKit animates the window back onto the source view: move and grow the tiny host view to
    // where the player draws the video, else the window flies into the top-left corner and vanishes.
    [self expandHostForRestore];
    completionHandler(YES);
}

- (void)pictureInPictureControllerDidStopPictureInPicture:(AVPictureInPictureController*)pictureInPictureController {
    const BOOL restored = restoredRequested_;
    restoredRequested_ = NO;
    [self finishPictureInPictureWithRestored:restored];
}

// Common end of a PiP session. `restored`: the restore callback already told Dart.
- (void)finishPictureInPictureWithRestored:(BOOL)restored {
    active_ = false;
    [self updateTap];
    [self updateHostFrame]; // back to the tiny shape after a restore animation
    [self send:@"modeChanged" arguments:@{@"active" : @NO}];
    // No restore callback: the window was closed by the user, unless the app is already in the
    // foreground (stopped because the app came back), which counts as a restore.
    const BOOL appInBackground = [UIApplication sharedApplication].applicationState == UIApplicationStateBackground;
    NSLog(@"[fvp-pip] stopped restored=%d appInBackground=%d", restored, appInBackground);
    if (restored)
        return;
    if (!appInBackground) {
        [self send:@"stopped" arguments:@{@"restored" : @YES}];
        return;
    }
    // Closed (or failed) window in background: pause natively too, so audio can't outlive the
    // window even if the Dart side is not scheduled right now. Dart also pauses on stopped(restored: false).
    {
        std::lock_guard<std::mutex> lock(playerMtx_);
        if (player_)
            player_->set(mdk::State::Paused);
    }
    [self send:@"stopped" arguments:@{@"restored" : @NO}];
}

@end

#endif // TARGET_OS_IOS
