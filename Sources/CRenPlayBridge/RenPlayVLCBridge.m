// SPDX-FileCopyrightText: 2026 RenPlay Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

#include "RenPlayBridge.h"

#if defined(__APPLE__)
#include <TargetConditionals.h>
#endif

#if defined(TARGET_OS_IOS) && TARGET_OS_IOS
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <objc/message.h>

// Minimal runtime protocols mirroring MobileVLCKit 3.x headers so RenPlay has no
// link-time dependency and keeps libvlc symbols isolated via RTLD_LOCAL.
@protocol _RPVLCTime <NSObject>
@property (nonatomic, readonly, nullable) NSNumber *value;
@end

@protocol _RPVLCMedia <NSObject>
+ (instancetype)mediaWithURL:(NSURL *)anURL;
@property (nonatomic, readonly, nullable) id<_RPVLCTime> length;
- (void)addOptions:(NSDictionary *)options;
@end

@protocol _RPVLCMediaPlayerDelegate <NSObject>
@optional
- (void)mediaPlayerStateChanged:(NSNotification *)aNotification;
- (void)mediaPlayerTimeChanged:(NSNotification *)aNotification;
@end

@protocol _RPVLCMediaPlayer <NSObject>
@property (nonatomic, weak, nullable) id<_RPVLCMediaPlayerDelegate> delegate;
@property (nonatomic, strong, nullable) id drawable;
@property (nonatomic, strong, nullable) id<_RPVLCMedia> media;
@property (nonatomic, strong, nullable) id<_RPVLCTime> time;
@property (nonatomic, readonly) float position;
- (void)setPosition:(float)position;
@property (nonatomic, readonly) CGSize videoSize;
@property (nonatomic, readonly) NSInteger state;
@property (nonatomic, readonly) BOOL isPlaying;
- (void)play;
- (void)pause;
- (void)stop;
@end

@protocol _RPVLCMediaThumbnailerDelegate <NSObject>
- (void)mediaThumbnailerDidTimeOut:(id)mediaThumbnailer;
- (void)mediaThumbnailer:(id)mediaThumbnailer didFinishThumbnail:(CGImageRef)thumbnail;
@end

@protocol _RPVLCMediaThumbnailer <NSObject>
+ (instancetype)thumbnailerWithMedia:(id<_RPVLCMedia>)media andDelegate:(id<_RPVLCMediaThumbnailerDelegate>)delegate;
@property (nonatomic, assign) CGFloat thumbnailWidth;
@property (nonatomic, assign) CGFloat thumbnailHeight;
@property (nonatomic, assign) float snapshotPosition;
- (void)fetchThumbnail;
@end

static BOOL renplay_load_vlckit(void) {
    static BOOL sLoaded = NO;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSBundle *mainBundle = [NSBundle mainBundle];
        NSArray<NSString *> *candidates = @[
            [mainBundle.privateFrameworksPath stringByAppendingPathComponent:@"MobileVLCKit.framework/MobileVLCKit"] ?: @"",
            [mainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/MobileVLCKit.framework/MobileVLCKit"] ?: @"",
        ];
        for (NSString *path in candidates) {
            if (path.length == 0 || ![[NSFileManager defaultManager] fileExistsAtPath:path]) {
                continue;
            }
            void *handle = dlopen([path fileSystemRepresentation], RTLD_NOW | RTLD_LOCAL);
            if (handle != NULL) {
                sLoaded = (NSClassFromString(@"VLCMediaPlayer") != Nil &&
                           NSClassFromString(@"VLCMedia") != Nil);
                if (sLoaded) {
                    return;
                }
            } else {
                const char *err = dlerror();
                NSLog(@"[RenPlay] MobileVLCKit dlopen failed: %s", err ? err : "unknown error");
            }
        }
    });
    return sLoaded;
}

static dispatch_queue_t renplay_vlc_stop_queue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        q = dispatch_queue_create("com.catling.renplay.vlc.stop", DISPATCH_QUEUE_SERIAL);
    });
    return q;
}

static void renplay_vlc_configure_media(id<_RPVLCMedia> media, BOOL isNetwork) {
    if (!media || ![media respondsToSelector:@selector(addOptions:)]) {
        return;
    }
    NSMutableDictionary *opts = [@{
        @"avcodec-hw": @"any",
        @"videotoolbox": @(1),
        @"network-caching": isNetwork ? @(1500) : @(300),
        @"file-caching": @(300),
        @"clock-jitter": @(0),
        @"drop-late-frames": @(1),
        @"skip-frames": @(1),
    } mutableCopy];
    if (isNetwork) {
        opts[@"http-reconnect"] = @(1);
    }
    [media addOptions:opts];
}

static int renplay_map_vlc_state(NSInteger rawState) {
    // VLCMediaPlayerState in MobileVLCKit 3.x:
    // 0 Stopped, 1 Opening, 2 Buffering, 3 Ended, 4 Error, 5 Playing, 6 Paused, 7 ESAdded
    switch (rawState) {
        case 0: return 0; // Stopped
        case 1: return 1; // Opening
        case 2: return 2; // Buffering
        case 3: return 5; // Ended
        case 4: return 6; // Error
        case 5: return 3; // Playing
        case 6: return 4; // Paused
        case 7: return 3; // ESAdded -> Playing
        default: return 0;
    }
}

@interface _RPVLCPlayerWrapper : NSObject <_RPVLCMediaPlayerDelegate>
@property (nonatomic, strong, nullable) id<_RPVLCMediaPlayer> player;
@property (nonatomic, strong, nullable) Class timeClass;
@property (nonatomic, assign) void *callbackContext;
@property (nonatomic, assign) renplay_vlc_state_cb stateCb;
@property (nonatomic, assign) renplay_vlc_time_cb timeCb;
@end

@implementation _RPVLCPlayerWrapper

- (nullable instancetype)initWithDrawable:(UIView * _Nullable)drawable {
    if (!renplay_load_vlckit()) {
        return nil;
    }
    self = [super init];
    if (!self) {
        return nil;
    }
    Class playerCls = NSClassFromString(@"VLCMediaPlayer");
    if (!playerCls) {
        return nil;
    }
    id<_RPVLCMediaPlayer> p = [[playerCls alloc] init];
    if (!p) {
        return nil;
    }
    p.delegate = self;
    if (drawable) {
        p.drawable = drawable;
    }
    _player = p;
    _timeClass = NSClassFromString(@"VLCTime");
    return self;
}

- (void)dealloc {
    [self teardown];
}

- (void)teardown {
    _callbackContext = NULL;
    _stateCb = NULL;
    _timeCb = NULL;
    id<_RPVLCMediaPlayer> p = _player;
    _player = nil;
    if (p) {
        p.delegate = nil;
        p.drawable = nil;
        dispatch_async(renplay_vlc_stop_queue(), ^{
            [p stop];
            p.media = nil;
        });
    }
}

- (double)currentTimeSeconds {
    NSNumber *ms = _player.time.value;
    if (!ms) return 0.0;
    double val = ms.doubleValue / 1000.0;
    return (isfinite(val) && val > 0.0) ? val : 0.0;
}

- (double)durationSeconds {
    NSNumber *ms = _player.media.length.value;
    if (!ms) return 0.0;
    double val = ms.doubleValue / 1000.0;
    return (isfinite(val) && val > 0.0) ? val : 0.0;
}

- (void)mediaPlayerStateChanged:(NSNotification *)aNotification {
    (void)aNotification;
    id<_RPVLCMediaPlayer> p = _player;
    if (!p) return;
    int mapped = renplay_map_vlc_state(p.state);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self->_player || !self->_stateCb) return;
        const char *err = (mapped == 6) ? "MobileVLCKit could not decode this media file." : NULL;
        self->_stateCb(self->_callbackContext, mapped, err);
    });
}

- (void)mediaPlayerTimeChanged:(NSNotification *)aNotification {
    (void)aNotification;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self->_player || !self->_timeCb) return;
        self->_timeCb(self->_callbackContext, [self currentTimeSeconds], [self durationSeconds]);
    });
}

@end

@interface _RPVLCThumbnailRequest : NSObject <_RPVLCMediaThumbnailerDelegate>
@property (nonatomic, strong, nullable) id<_RPVLCMediaThumbnailer> thumbnailer;
@property (nonatomic, strong, nullable) id<_RPVLCMedia> media;
@property (nonatomic, assign) void *context;
@property (nonatomic, assign) renplay_vlc_thumb_cb callback;
@property (nonatomic, assign) BOOL finished;
@end

static NSMutableSet<_RPVLCThumbnailRequest *> *renplay_active_thumb_requests(void) {
    static NSMutableSet<_RPVLCThumbnailRequest *> *set;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        set = [NSMutableSet set];
    });
    return set;
}

@implementation _RPVLCThumbnailRequest

- (void)finishWithImage:(UIImage * _Nullable)image {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.finished) return;
        self.finished = YES;
        double durationSec = 0.0;
        NSNumber *msVal = self.media.length.value;
        if (msVal != nil) {
            double ms = msVal.doubleValue;
            if (ms > 0.0 && isfinite(ms)) {
                durationSec = ms / 1000.0;
            }
        }
        int w = image.CGImage ? (int)CGImageGetWidth(image.CGImage) : 0;
        int h = image.CGImage ? (int)CGImageGetHeight(image.CGImage) : 0;
        NSData *jpegData = image ? UIImageJPEGRepresentation(image, 0.80) : nil;
        renplay_vlc_thumb_cb cb = self.callback;
        void *ctx = self.context;
        self.callback = NULL;
        self.context = NULL;
        self.thumbnailer = nil;
        self.media = nil;
        [renplay_active_thumb_requests() removeObject:self];
        if (cb) {
            cb(ctx, (const uint8_t *)jpegData.bytes, jpegData.length, durationSec, w, h);
        }
    });
}

- (void)mediaThumbnailerDidTimeOut:(id)mediaThumbnailer {
    (void)mediaThumbnailer;
    [self finishWithImage:nil];
}

- (void)mediaThumbnailer:(id)mediaThumbnailer didFinishThumbnail:(CGImageRef)thumbnail {
    (void)mediaThumbnailer;
    UIImage *image = thumbnail ? [UIImage imageWithCGImage:thumbnail] : nil;
    [self finishWithImage:image];
}

@end

int renplay_vlc_is_available(void) {
    return renplay_load_vlckit() ? 1 : 0;
}

void *renplay_vlc_create(void *drawableView) {
    UIView *view = drawableView ? (__bridge UIView *)drawableView : nil;
    _RPVLCPlayerWrapper *wrapper = [[_RPVLCPlayerWrapper alloc] initWithDrawable:view];
    if (!wrapper) return NULL;
    return (__bridge_retained void *)wrapper;
}

void renplay_vlc_set_callbacks(void *handle, void *context, renplay_vlc_state_cb stateCb, renplay_vlc_time_cb timeCb) {
    if (!handle) return;
    _RPVLCPlayerWrapper *wrapper = (__bridge _RPVLCPlayerWrapper *)handle;
    wrapper.callbackContext = context;
    wrapper.stateCb = stateCb;
    wrapper.timeCb = timeCb;
}

void renplay_vlc_load_file(void *handle, const char *filePath) {
    if (!handle || !filePath || filePath[0] == '\0') return;
    _RPVLCPlayerWrapper *wrapper = (__bridge _RPVLCPlayerWrapper *)handle;
    if (!wrapper.player) return;
    Class mediaCls = NSClassFromString(@"VLCMedia");
    if (!mediaCls) return;
    NSURL *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:filePath]];
    if (!url) return;
    id<_RPVLCMedia> media = [(id)mediaCls mediaWithURL:url];
    if (media) {
        renplay_vlc_configure_media(media, NO);
        wrapper.player.media = media;
    }
}

void renplay_vlc_load_url(void *handle, const char *urlString) {
    if (!handle || !urlString || urlString[0] == '\0') return;
    _RPVLCPlayerWrapper *wrapper = (__bridge _RPVLCPlayerWrapper *)handle;
    if (!wrapper.player) return;
    Class mediaCls = NSClassFromString(@"VLCMedia");
    if (!mediaCls) return;
    NSString *str = [NSString stringWithUTF8String:urlString];
    if (!str || str.length == 0) return;
    NSURL *url = nil;
    if ([str hasPrefix:@"http://"] || [str hasPrefix:@"https://"] || [str hasPrefix:@"file://"]) {
        url = [NSURL URLWithString:str];
    } else {
        url = [NSURL fileURLWithPath:str];
    }
    if (!url) return;
    id<_RPVLCMedia> media = [(id)mediaCls mediaWithURL:url];
    if (media) {
        renplay_vlc_configure_media(media, !url.isFileURL);
        wrapper.player.media = media;
    }
}

void renplay_vlc_set_drawable(void *handle, void *drawableView) {
    if (!handle) return;
    _RPVLCPlayerWrapper *wrapper = (__bridge _RPVLCPlayerWrapper *)handle;
    if (!wrapper.player) return;
    UIView *view = drawableView ? (__bridge UIView *)drawableView : nil;
    wrapper.player.drawable = view;
}

void renplay_vlc_play(void *handle) {
    if (!handle) return;
    _RPVLCPlayerWrapper *wrapper = (__bridge _RPVLCPlayerWrapper *)handle;
    [wrapper.player play];
}

void renplay_vlc_pause(void *handle) {
    if (!handle) return;
    _RPVLCPlayerWrapper *wrapper = (__bridge _RPVLCPlayerWrapper *)handle;
    [wrapper.player pause];
}

void renplay_vlc_stop(void *handle) {
    if (!handle) return;
    _RPVLCPlayerWrapper *wrapper = (__bridge _RPVLCPlayerWrapper *)handle;
    [wrapper teardown];
}

void renplay_vlc_destroy(void *handle) {
    if (!handle) return;
    _RPVLCPlayerWrapper *wrapper = (__bridge_transfer _RPVLCPlayerWrapper *)handle;
    [wrapper teardown];
}

void renplay_vlc_seek_seconds(void *handle, double seconds) {
    if (!handle || !isfinite(seconds)) return;
    _RPVLCPlayerWrapper *wrapper = (__bridge _RPVLCPlayerWrapper *)handle;
    if (!wrapper.player) return;
    double clamped = MAX(0.0, seconds);
    double dur = [wrapper durationSeconds];
    if (dur > 0.0) {
        clamped = MIN(clamped, dur);
        [wrapper.player setPosition:(float)(clamped / dur)];
        return;
    }
    if (wrapper.timeClass && [wrapper.timeClass instancesRespondToSelector:@selector(initWithInt:)]) {
        id allocated = [wrapper.timeClass alloc];
        id (*msgSendInitInt)(id, SEL, int) = (id (*)(id, SEL, int))objc_msgSend;
        id t = msgSendInitInt(allocated, @selector(initWithInt:), (int)(clamped * 1000.0));
        if (t) {
            wrapper.player.time = t;
        }
    }
}

void renplay_vlc_set_position(void *handle, float fraction) {
    if (!handle || !isfinite(fraction)) return;
    _RPVLCPlayerWrapper *wrapper = (__bridge _RPVLCPlayerWrapper *)handle;
    if (!wrapper.player) return;
    [wrapper.player setPosition:MAX(0.0f, MIN(1.0f, fraction))];
}

int renplay_vlc_is_playing(void *handle) {
    if (!handle) return 0;
    _RPVLCPlayerWrapper *wrapper = (__bridge _RPVLCPlayerWrapper *)handle;
    return (wrapper.player && wrapper.player.isPlaying) ? 1 : 0;
}

double renplay_vlc_current_time(void *handle) {
    if (!handle) return 0.0;
    _RPVLCPlayerWrapper *wrapper = (__bridge _RPVLCPlayerWrapper *)handle;
    return [wrapper currentTimeSeconds];
}

double renplay_vlc_duration(void *handle) {
    if (!handle) return 0.0;
    _RPVLCPlayerWrapper *wrapper = (__bridge _RPVLCPlayerWrapper *)handle;
    return [wrapper durationSeconds];
}

void renplay_vlc_video_size(void *handle, int *widthOut, int *heightOut) {
    if (widthOut) *widthOut = 0;
    if (heightOut) *heightOut = 0;
    if (!handle) return;
    _RPVLCPlayerWrapper *wrapper = (__bridge _RPVLCPlayerWrapper *)handle;
    if (!wrapper.player) return;
    CGSize sz = wrapper.player.videoSize;
    if (widthOut) *widthOut = (int)llround(sz.width);
    if (heightOut) *heightOut = (int)llround(sz.height);
}

void renplay_vlc_generate_thumbnail(const char *filePath, float maxPixelSize, void *context, renplay_vlc_thumb_cb cb) {
    if (!renplay_load_vlckit() || !filePath || filePath[0] == '\0') {
        if (cb) cb(context, NULL, 0, 0.0, 0, 0);
        return;
    }
    Class mediaCls = NSClassFromString(@"VLCMedia");
    Class thumbCls = NSClassFromString(@"VLCMediaThumbnailer");
    if (!mediaCls || !thumbCls) {
        if (cb) cb(context, NULL, 0, 0.0, 0, 0);
        return;
    }
    NSString *pathStr = [NSString stringWithUTF8String:filePath];
    dispatch_async(dispatch_get_main_queue(), ^{
        NSURL *url = nil;
        if (pathStr && ([pathStr hasPrefix:@"http://"] || [pathStr hasPrefix:@"https://"] || [pathStr hasPrefix:@"file://"])) {
            url = [NSURL URLWithString:pathStr];
        } else if (pathStr) {
            url = [NSURL fileURLWithPath:pathStr];
        }
        id<_RPVLCMedia> media = url ? [(id)mediaCls mediaWithURL:url] : nil;
        if (!media) {
            if (cb) cb(context, NULL, 0, 0.0, 0, 0);
            return;
        }
        BOOL isNetwork = !url.isFileURL;
        renplay_vlc_configure_media(media, isNetwork);
        _RPVLCThumbnailRequest *req = [[_RPVLCThumbnailRequest alloc] init];
        req.media = media;
        req.context = context;
        req.callback = cb;
        id<_RPVLCMediaThumbnailer> thumbnailer = [(id)thumbCls thumbnailerWithMedia:media andDelegate:req];
        if (!thumbnailer) {
            if (cb) cb(context, NULL, 0, 0.0, 0, 0);
            return;
        }
        CGFloat width = MAX(120.0, (CGFloat)maxPixelSize);
        thumbnailer.thumbnailWidth = width;
        thumbnailer.thumbnailHeight = round(width * 9.0 / 16.0);
        if ([thumbnailer respondsToSelector:@selector(setSnapshotPosition:)]) {
            thumbnailer.snapshotPosition = 0.15f;
        }
        req.thumbnailer = thumbnailer;
        [renplay_active_thumb_requests() addObject:req];
        [thumbnailer fetchThumbnail];

        int64_t timeoutSec = isNetwork ? 12 : 6;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, timeoutSec * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            if (!req.finished) {
                [req finishWithImage:nil];
            }
        });
    });
}

#else

int renplay_vlc_is_available(void) { return 0; }
void *renplay_vlc_create(void *drawableView) { (void)drawableView; return NULL; }
void renplay_vlc_set_callbacks(void *handle, void *context, renplay_vlc_state_cb stateCb, renplay_vlc_time_cb timeCb) {
    (void)handle; (void)context; (void)stateCb; (void)timeCb;
}
void renplay_vlc_load_file(void *handle, const char *filePath) { (void)handle; (void)filePath; }
void renplay_vlc_load_url(void *handle, const char *urlString) { (void)handle; (void)urlString; }
void renplay_vlc_set_drawable(void *handle, void *drawableView) { (void)handle; (void)drawableView; }
void renplay_vlc_play(void *handle) { (void)handle; }
void renplay_vlc_pause(void *handle) { (void)handle; }
void renplay_vlc_stop(void *handle) { (void)handle; }
void renplay_vlc_destroy(void *handle) { (void)handle; }
void renplay_vlc_seek_seconds(void *handle, double seconds) { (void)handle; (void)seconds; }
void renplay_vlc_set_position(void *handle, float fraction) { (void)handle; (void)fraction; }
int renplay_vlc_is_playing(void *handle) { (void)handle; return 0; }
double renplay_vlc_current_time(void *handle) { (void)handle; return 0.0; }
double renplay_vlc_duration(void *handle) { (void)handle; return 0.0; }
void renplay_vlc_video_size(void *handle, int *widthOut, int *heightOut) {
    (void)handle;
    if (widthOut) *widthOut = 0;
    if (heightOut) *heightOut = 0;
}
void renplay_vlc_generate_thumbnail(const char *filePath, float maxPixelSize, void *context, renplay_vlc_thumb_cb cb) {
    (void)filePath; (void)maxPixelSize;
    if (cb) cb(context, NULL, 0, 0.0, 0, 0);
}

#endif // defined(TARGET_OS_IOS) && TARGET_OS_IOS
