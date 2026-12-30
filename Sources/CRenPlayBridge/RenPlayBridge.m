// SPDX-FileCopyrightText: 2026 RenPlay Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

#include "RenPlayBridge.h"
#include "CSMB2.h"

#ifdef __APPLE__

#define GLES_SILENCE_DEPRECATION 1

@import UIKit;
@import Foundation;
@import AVFoundation;
@import Photos;
@import StoreKit;

#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <execinfo.h>
#include <fcntl.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

extern const unsigned char *glGetString(unsigned int name);

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
// Keep a file-scope reference into MetalANGLE so the linker cannot strip it as unused.
const void * volatile renplay_ma_symbol_anchor = (const void *)&glGetString;
#pragma clang diagnostic pop

static void *g_active_handle = NULL;
static int g_active_sdl_version = 2;
static char g_log_file_path[2048] = {0};
static char g_loaded_framework[2048] = {0};
static __weak UIWindowScene *g_target_window_scene = nil;
static atomic_int g_quit_in_progress = 0;
static atomic_int g_engine_ready = 0;

#define RENPLAY_CMD_RING_CAP 16
static pthread_mutex_t g_cmd_lock = PTHREAD_MUTEX_INITIALIZER;
static int g_cmd_ring[RENPLAY_CMD_RING_CAP];
static int g_cmd_head = 0;
static int g_cmd_tail = 0;

static atomic_int g_pending_hud_toggle = 0;
static atomic_int g_safe_mode_active = 0;
static atomic_int g_gestures_enabled = 1;
static atomic_int g_gesture_two_tap = RENPLAY_CMD_SAVE_MENU;
static atomic_int g_gesture_three_tap = RENPLAY_CMD_HIDE_UI;
static atomic_int g_gesture_swipe_left = RENPLAY_CMD_ROLLBACK;
static atomic_int g_gesture_swipe_right = RENPLAY_CMD_TOGGLE_SKIP;
static atomic_int g_gesture_swipe_up = RENPLAY_CMD_HISTORY_MENU;
static atomic_int g_gesture_swipe_down = RENPLAY_CMD_GAME_MENU;
static atomic_int g_multitouch_active = 0;
static atomic_int_least64_t g_multitouch_suppress_until_ms = 0;
static atomic_int_least64_t g_last_gesture_fire_ms = 0;
static char kRenPlayGesturesInstalledKey;

static atomic_int g_kbd_visible = 0;
static atomic_int g_engine_wants_text_input = 0;
static atomic_int g_kbd_user_hidden = 0;
static atomic_int g_kbd_manual_open = 0;
static int g_programmatic_hide = 0;
static atomic_int g_preferred_orientation = 0;
static atomic_int g_screenshot_dest_mode = 0;
static atomic_int g_dialogue_seen = 0;
static atomic_int g_dialogue_total = 0;

static pthread_mutex_t g_key_queue_lock = PTHREAD_MUTEX_INITIALIZER;
static NSMutableArray<NSString *> *g_key_queue = nil;

typedef struct {
    float normX;
    float normY;
    int button;
    int eventType;
} RenPlayMouseEvent;

#define RENPLAY_MOUSE_RING_CAP 64
static pthread_mutex_t g_mouse_lock = PTHREAD_MUTEX_INITIALIZER;
static RenPlayMouseEvent g_mouse_ring[RENPLAY_MOUSE_RING_CAP];
static int g_mouse_head = 0;
static int g_mouse_tail = 0;

static pthread_mutex_t g_rpc_lock = PTHREAD_MUTEX_INITIALIZER;
static NSMutableArray<NSString *> *g_rpc_requests = nil;
static NSMutableArray<NSString *> *g_rpc_replies = nil;

static void renplay_set_keyboard_visible(BOOL show, BOOL userInitiated);

static void renplay_enqueue_key_event(NSString *eventStr) {
    if (!eventStr) return;
    pthread_mutex_lock(&g_key_queue_lock);
    if (!g_key_queue) {
        g_key_queue = [[NSMutableArray alloc] init];
    }
    if (g_key_queue.count < 256) {
        [g_key_queue addObject:eventStr];
    }
    pthread_mutex_unlock(&g_key_queue_lock);
}

static UIWindowScene *renplay_find_foreground_scene(void) {
    UISceneActivationState states[] = {
        UISceneActivationStateForegroundActive,
        UISceneActivationStateForegroundInactive,
    };
    for (NSUInteger i = 0; i < sizeof(states) / sizeof(states[0]); ++i) {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if ([scene isKindOfClass:UIWindowScene.class] && scene.activationState == states[i]) {
                return (UIWindowScene *)scene;
            }
        }
    }
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:UIWindowScene.class]) {
            return (UIWindowScene *)scene;
        }
    }
    return nil;
}

static UIWindowScene *renplay_resolve_target_scene(void) {
    UIWindowScene *captured = g_target_window_scene;
    if (captured != nil) {
        return captured;
    }
    return renplay_find_foreground_scene();
}

void renplay_capture_window_scene(void) {
    g_target_window_scene = renplay_find_foreground_scene();
}

static BOOL renplay_is_sdl_window_object(UIWindow *window) {
    if (!window) {
        return NO;
    }
    Class sdlWinCls = NSClassFromString(@"SDL_uikitwindow");
    if (sdlWinCls != Nil && [window isKindOfClass:sdlWinCls]) {
        return YES;
    }
    if (window.windowLevel != UIWindowLevelNormal) {
        return NO;
    }
    Class sdlVcCls = NSClassFromString(@"SDL_uikitviewcontroller");
    if (sdlVcCls != Nil && window.rootViewController != nil &&
        [window.rootViewController isKindOfClass:sdlVcCls]) {
        return YES;
    }
    return NO;
}

static UIWindow *renplay_find_game_window(void) {
    UIWindowScene *scene = renplay_resolve_target_scene();
    if (!scene) {
        return nil;
    }
    UIWindow *sdlMatch = nil;
    UIWindow *fallback = nil;
    for (UIWindow *window in scene.windows) {
        if (window.hidden || window.alpha == 0 || window.windowLevel != UIWindowLevelNormal || !window.rootViewController) {
            continue;
        }
        BOOL isSDL = renplay_is_sdl_window_object(window);
        if (isSDL && window.isKeyWindow) {
            return window;
        }
        if (isSDL && !sdlMatch) {
            sdlMatch = window;
        } else if (window.isKeyWindow && !fallback) {
            fallback = window;
        } else if (!fallback) {
            fallback = window;
        }
    }
    return sdlMatch ?: fallback;
}

static UIViewController *renplay_find_presenter(UIWindow *window) {
    UIViewController *controller = window.rootViewController;
    while (controller) {
        if (controller.presentedViewController) {
            controller = controller.presentedViewController;
        } else if ([controller isKindOfClass:UINavigationController.class] &&
                   ((UINavigationController *)controller).visibleViewController) {
            controller = ((UINavigationController *)controller).visibleViewController;
        } else if ([controller isKindOfClass:UITabBarController.class] &&
                   ((UITabBarController *)controller).selectedViewController) {
            controller = ((UITabBarController *)controller).selectedViewController;
        } else {
            return controller;
        }
    }
    return nil;
}

static int64_t renplay_monotonic_ms(void) {
    return (int64_t)(CACurrentMediaTime() * 1000.0);
}

@interface RenPlayGestureTarget : NSObject <UIGestureRecognizerDelegate>
+ (instancetype)shared;
- (void)handleTwoFingerTap:(UITapGestureRecognizer *)gr;
- (void)handleThreeFingerTap:(UITapGestureRecognizer *)gr;
- (void)handleTwoFingerSwipeLeft:(UISwipeGestureRecognizer *)gr;
- (void)handleTwoFingerSwipeRight:(UISwipeGestureRecognizer *)gr;
- (void)handleTwoFingerSwipeUp:(UISwipeGestureRecognizer *)gr;
- (void)handleTwoFingerSwipeDown:(UISwipeGestureRecognizer *)gr;
@end

@implementation RenPlayGestureTarget

+ (instancetype)shared {
    static RenPlayGestureTarget *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[RenPlayGestureTarget alloc] init];
    });
    return inst;
}

- (void)dispatchCommand:(int)cmd {
    if (cmd == RENPLAY_CMD_NONE || atomic_load(&g_safe_mode_active) != 0 || atomic_load(&g_gestures_enabled) == 0) {
        return;
    }
    int64_t now = renplay_monotonic_ms();
    int64_t prev = atomic_load(&g_last_gesture_fire_ms);
    if (now - prev < 180) {
        return;
    }
    atomic_store(&g_last_gesture_fire_ms, now);
    UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [haptic impactOccurred];
    renplay_request_command(cmd);
}

- (void)handleTwoFingerTap:(UITapGestureRecognizer *)gr {
    if (gr.state == UIGestureRecognizerStateRecognized) {
        [self dispatchCommand:atomic_load(&g_gesture_two_tap)];
    }
}

- (void)handleThreeFingerTap:(UITapGestureRecognizer *)gr {
    if (gr.state == UIGestureRecognizerStateRecognized) {
        [self dispatchCommand:atomic_load(&g_gesture_three_tap)];
    }
}

- (void)handleTwoFingerSwipeLeft:(UISwipeGestureRecognizer *)gr {
    if (gr.state == UIGestureRecognizerStateRecognized) {
        [self dispatchCommand:atomic_load(&g_gesture_swipe_left)];
    }
}

- (void)handleTwoFingerSwipeRight:(UISwipeGestureRecognizer *)gr {
    if (gr.state == UIGestureRecognizerStateRecognized) {
        [self dispatchCommand:atomic_load(&g_gesture_swipe_right)];
    }
}

- (void)handleTwoFingerSwipeUp:(UISwipeGestureRecognizer *)gr {
    if (gr.state == UIGestureRecognizerStateRecognized) {
        [self dispatchCommand:atomic_load(&g_gesture_swipe_up)];
    }
}

- (void)handleTwoFingerSwipeDown:(UISwipeGestureRecognizer *)gr {
    if (gr.state == UIGestureRecognizerStateRecognized) {
        [self dispatchCommand:atomic_load(&g_gesture_swipe_down)];
    }
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    if (atomic_load(&g_safe_mode_active) != 0 || atomic_load(&g_gestures_enabled) == 0) {
        return NO;
    }
    if (touch.view != nil && [touch.view isKindOfClass:[UITextField class]]) {
        return NO;
    }
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    return otherGestureRecognizer.delegate != self;
}

@end

static void renplay_attach_gestures_to_window(UIWindow *window) {
    if (!window || atomic_load(&g_safe_mode_active) != 0 ||
        objc_getAssociatedObject(window, &kRenPlayGesturesInstalledKey) != nil) {
        return;
    }
    RenPlayGestureTarget *target = [RenPlayGestureTarget shared];

    UITapGestureRecognizer *twoTap = [[UITapGestureRecognizer alloc] initWithTarget:target action:@selector(handleTwoFingerTap:)];
    twoTap.numberOfTouchesRequired = 2;
    twoTap.numberOfTapsRequired = 1;
    twoTap.delaysTouchesBegan = NO;
    twoTap.cancelsTouchesInView = YES;
    twoTap.delegate = target;

    UITapGestureRecognizer *threeTap = [[UITapGestureRecognizer alloc] initWithTarget:target action:@selector(handleThreeFingerTap:)];
    threeTap.numberOfTouchesRequired = 3;
    threeTap.numberOfTapsRequired = 1;
    threeTap.delaysTouchesBegan = NO;
    threeTap.cancelsTouchesInView = YES;
    threeTap.delegate = target;

    NSArray<NSArray *> *swipeSpecs = @[
        @[ @(UISwipeGestureRecognizerDirectionLeft), NSStringFromSelector(@selector(handleTwoFingerSwipeLeft:)) ],
        @[ @(UISwipeGestureRecognizerDirectionRight), NSStringFromSelector(@selector(handleTwoFingerSwipeRight:)) ],
        @[ @(UISwipeGestureRecognizerDirectionUp), NSStringFromSelector(@selector(handleTwoFingerSwipeUp:)) ],
        @[ @(UISwipeGestureRecognizerDirectionDown), NSStringFromSelector(@selector(handleTwoFingerSwipeDown:)) ],
    ];

    NSMutableArray<UIGestureRecognizer *> *recognizers = [NSMutableArray arrayWithObjects:twoTap, threeTap, nil];
    for (NSArray *spec in swipeSpecs) {
        UISwipeGestureRecognizer *swipe = [[UISwipeGestureRecognizer alloc] initWithTarget:target action:NSSelectorFromString(spec[1])];
        swipe.direction = (UISwipeGestureRecognizerDirection)[spec[0] unsignedIntegerValue];
        swipe.numberOfTouchesRequired = 2;
        swipe.delaysTouchesBegan = NO;
        swipe.cancelsTouchesInView = YES;
        swipe.delegate = target;
        [twoTap requireGestureRecognizerToFail:swipe];
        [recognizers addObject:swipe];
    }
    [twoTap requireGestureRecognizerToFail:threeTap];

    BOOL enabled = (atomic_load(&g_gestures_enabled) != 0);
    for (UIGestureRecognizer *gr in recognizers) {
        gr.enabled = enabled;
        [window addGestureRecognizer:gr];
    }
    objc_setAssociatedObject(window, &kRenPlayGesturesInstalledKey, [recognizers copy], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void renplay_sync_window_gesture_recognizers(BOOL enabled) {
    UIWindow *window = renplay_find_game_window();
    if (!window || !renplay_is_sdl_window_object(window)) {
        return;
    }
    BOOL effectiveEnabled = enabled && (atomic_load(&g_safe_mode_active) == 0);
    if (effectiveEnabled) {
        renplay_attach_gestures_to_window(window);
    }
    NSArray<UIGestureRecognizer *> *recognizers = objc_getAssociatedObject(window, &kRenPlayGesturesInstalledKey);
    for (UIGestureRecognizer *gr in recognizers) {
        gr.enabled = effectiveEnabled;
    }
}

@implementation UIWindow (RenPlaySDLScene)

- (void)renplay_makeKeyAndVisible {
    if (self.windowScene == nil && renplay_is_sdl_window_object(self)) {
        UIWindowScene *scene = renplay_resolve_target_scene();
        if (scene != nil) {
            self.windowScene = scene;
        }
    }
    [self renplay_makeKeyAndVisible];
    if (renplay_is_sdl_window_object(self) &&
        atomic_load(&g_safe_mode_active) == 0 &&
        atomic_load(&g_gestures_enabled) != 0) {
        renplay_attach_gestures_to_window(self);
    }
}

- (void)renplay_setHidden:(BOOL)hidden {
    if (!hidden && self.windowScene == nil && renplay_is_sdl_window_object(self)) {
        UIWindowScene *scene = renplay_resolve_target_scene();
        if (scene != nil) {
            self.windowScene = scene;
        }
    }
    [self renplay_setHidden:hidden];
    if (!hidden &&
        renplay_is_sdl_window_object(self) &&
        atomic_load(&g_safe_mode_active) == 0 &&
        atomic_load(&g_gestures_enabled) != 0) {
        renplay_attach_gestures_to_window(self);
    }
}

- (void)renplay_setRootViewController:(UIViewController *)rootViewController {
    [self renplay_setRootViewController:rootViewController];
    if (rootViewController != nil && self.windowScene == nil && renplay_is_sdl_window_object(self)) {
        UIWindowScene *scene = renplay_resolve_target_scene();
        if (scene != nil) {
            self.windowScene = scene;
        }
    }
}

- (void)renplay_sendEvent:(UIEvent *)event {
    if (event.type == UIEventTypeTouches &&
        renplay_is_sdl_window_object(self) &&
        atomic_load(&g_safe_mode_active) == 0 &&
        atomic_load(&g_gestures_enabled) != 0) {
        renplay_attach_gestures_to_window(self);
        NSSet<UITouch *> *touches = [event touchesForWindow:self];
        NSInteger activeCount = 0;
        for (UITouch *touch in touches) {
            if (touch.phase != UITouchPhaseEnded && touch.phase != UITouchPhaseCancelled) {
                activeCount++;
            }
        }
        if (touches.count >= 2 || atomic_load(&g_multitouch_active) != 0) {
            atomic_store(&g_multitouch_suppress_until_ms, renplay_monotonic_ms() + 220);
            atomic_store(&g_multitouch_active, activeCount > 0 ? 1 : 0);
        }
    }
    [self renplay_sendEvent:event];
}

@end

// Objective-C classes expected by Ren'Py's iossupport / pyobjus bridge.
@interface Log : NSObject
+ (void)log:(char *)s;
@end

@implementation Log
+ (void)log:(char *)s {
    if (s != NULL) {
        NSLog(@"[RenPy] %s", s);
        if (g_log_file_path[0] != '\0') {
            FILE *fp = fopen(g_log_file_path, "a");
            if (fp != NULL) {
                fprintf(fp, "[RenPy] %s\n", s);
                fclose(fp);
            }
        }
    }
}
@end

@interface RenPlayVideoView : UIView
@property (nonatomic) AVPlayer *player;
@end

@implementation RenPlayVideoView
+ (Class)layerClass {
    return [AVPlayerLayer class];
}
- (AVPlayer *)player {
    return [(AVPlayerLayer *)self.layer player];
}
- (void)setPlayer:(AVPlayer *)player {
    [(AVPlayerLayer *)self.layer setPlayer:player];
}
@end

@interface VideoPlayer : NSObject {
    UIView *_hostView;
    AVPlayer *_player;
    RenPlayVideoView *_vpv;
    BOOL _playing;
    BOOL _paused;
}
- (id)initWithFile:(char *)fn;
- (int)isPlaying;
- (void)stop;
- (void)pause;
- (void)unpause;
- (void)periodic;
@end

@implementation VideoPlayer

- (id)initWithFile:(char *)fn {
    self = [super init];
    if (!self || fn == NULL) {
        return nil;
    }

    UIWindow *window = renplay_find_game_window();
    _hostView = window.rootViewController.view;
    if (!_hostView) {
        return self;
    }

    NSString *path = [NSString stringWithUTF8String:fn];
    NSURL *url = [NSURL fileURLWithPath:path];
    _player = [AVPlayer playerWithURL:url];

    _vpv = [[RenPlayVideoView alloc] initWithFrame:_hostView.bounds];
    _vpv.player = _player;
    _vpv.opaque = YES;
    _vpv.backgroundColor = [UIColor blackColor];
    _vpv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [_hostView addSubview:_vpv];

    [_player play];
    _playing = YES;
    _paused = NO;
    return self;
}

- (int)isPlaying {
    return _playing ? 1 : 0;
}

- (void)periodic {
    if (!_playing || _paused) {
        return;
    }
    if (_player.rate == 0.0f || _player.error != nil) {
        [self stop];
    }
}

- (void)stop {
    [_player pause];
    [_vpv removeFromSuperview];
    _playing = NO;
    _paused = NO;
}

- (void)pause {
    [_player pause];
    _paused = YES;
}

- (void)unpause {
    if (!_playing) {
        return;
    }
    [_player play];
    _paused = NO;
}

@end

@interface IAPHelper : NSObject <SKProductsRequestDelegate, SKPaymentTransactionObserver>
@property NSArray *productIdentifiers;
@property NSMutableDictionary *products;
@property int initialized_queue;
@property int validated;
@property int finished;
@property NSMutableSet *purchased;
@property NSMutableSet *deferred;
@property NSString *dialogTitle;
- (id)init;
- (void)initQueue;
- (BOOL)canMakePayments;
- (void)validateProductIdentifiersInBackground;
- (void)validateProductIdentifiers;
- (void)beginPurchase:(NSString *)identifier;
- (void)restorePurchases;
- (BOOL)hasPurchased:(NSString *)identifier;
- (BOOL)hasPurchasedConsumable:(NSString *)identifier;
- (BOOL)isDeferred:(NSString *)identifier;
- (NSString *)formatPrice:(NSString *)identifier;
- (void)requestReview;
- (BOOL)showDialog;
@end

@implementation IAPHelper {
    UIAlertController *_alert;
}

- (id)init {
    self = [super init];
    if (!self) return nil;
    _products = [[NSMutableDictionary alloc] init];
    _purchased = [[NSMutableSet alloc] init];
    _deferred = [[NSMutableSet alloc] init];
    _validated = 0;
    _finished = 1;
    _initialized_queue = 0;
    _dialogTitle = @"Contacting App Store\nPlease Wait...";
    return self;
}

- (void)initQueue {
    if (self.initialized_queue) return;
    [[SKPaymentQueue defaultQueue] addTransactionObserver:self];
    self.initialized_queue = 1;
}

- (BOOL)canMakePayments {
    [self initQueue];
    return [SKPaymentQueue canMakePayments];
}

- (void)validateProductIdentifiers {
    if (self.validated || ![self showDialog]) {
        self.finished = 1;
        return;
    }
    SKProductsRequest *req = [[SKProductsRequest alloc]
        initWithProductIdentifiers:[NSSet setWithArray:self.productIdentifiers ?: @[]]];
    self.finished = 0;
    req.delegate = self;
    [req start];
}

- (void)validateProductIdentifiersInBackground {
    SKProductsRequest *req = [[SKProductsRequest alloc]
        initWithProductIdentifiers:[NSSet setWithArray:self.productIdentifiers ?: @[]]];
    self.validated = 0;
    req.delegate = self;
    [req start];
}

- (void)productsRequest:(SKProductsRequest *)request didReceiveResponse:(SKProductsResponse *)response {
    for (SKProduct *prod in response.products) {
        [self.products setObject:prod forKey:prod.productIdentifier];
    }
    [self hideDialog];
    self.validated = 1;
    self.finished = 1;
}

- (BOOL)showDialog {
    if (_alert != nil) return YES;
    UIViewController *presenter = renplay_find_presenter(renplay_find_game_window());
    if (!presenter || !presenter.view.window || presenter.isBeingDismissed) {
        return NO;
    }
    _alert = [UIAlertController alertControllerWithTitle:self.dialogTitle
                                                 message:nil
                                          preferredStyle:UIAlertControllerStyleAlert];
    [presenter presentViewController:_alert animated:YES completion:nil];
    return YES;
}

- (void)hideDialog {
    if (_alert != nil) {
        [_alert dismissViewControllerAnimated:YES completion:nil];
        _alert = nil;
    }
}

- (void)beginPurchase:(NSString *)identifier {
    [self initQueue];
    SKProduct *product = [self.products objectForKey:identifier];
    if (!product || ![self showDialog]) {
        self.finished = 1;
        return;
    }
    self.finished = 0;
    SKMutablePayment *payment = [SKMutablePayment paymentWithProduct:product];
    payment.quantity = 1;
    [[SKPaymentQueue defaultQueue] addPayment:payment];
}

- (void)restorePurchases {
    if (![self showDialog]) {
        self.finished = 1;
        return;
    }
    [self initQueue];
    self.finished = 0;
    [[SKPaymentQueue defaultQueue] restoreCompletedTransactions];
}

- (void)paymentQueue:(SKPaymentQueue *)queue updatedTransactions:(NSArray *)transactions {
    for (SKPaymentTransaction *t in transactions) {
        NSString *identifier = t.payment.productIdentifier;
        switch (t.transactionState) {
            case SKPaymentTransactionStatePurchased:
                [self.deferred removeObject:identifier];
                [self.purchased addObject:identifier];
                [[SKPaymentQueue defaultQueue] finishTransaction:t];
                [self hideDialog];
                self.finished = 1;
                break;
            case SKPaymentTransactionStateFailed:
                [[SKPaymentQueue defaultQueue] finishTransaction:t];
                [self hideDialog];
                self.finished = 1;
                break;
            case SKPaymentTransactionStateRestored:
                [self.deferred removeObject:identifier];
                [self.purchased addObject:identifier];
                [[SKPaymentQueue defaultQueue] finishTransaction:t];
                break;
            case SKPaymentTransactionStatePurchasing:
                break;
            case SKPaymentTransactionStateDeferred:
                [self.deferred addObject:identifier];
                [self hideDialog];
                self.finished = 1;
                break;
        }
    }
}

- (void)paymentQueue:(SKPaymentQueue *)queue restoreCompletedTransactionsFailedWithError:(NSError *)error {
    [self hideDialog];
    self.finished = 1;
}

- (void)paymentQueueRestoreCompletedTransactionsFinished:(SKPaymentQueue *)queue {
    [self hideDialog];
    self.finished = 1;
}

- (BOOL)hasPurchased:(NSString *)identifier {
    return [self.purchased member:identifier] != nil;
}

- (BOOL)hasPurchasedConsumable:(NSString *)identifier {
    BOOL res = [self.purchased member:identifier] != nil;
    [self.purchased removeObject:identifier];
    return res;
}

- (BOOL)isDeferred:(NSString *)identifier {
    return [self.deferred member:identifier] != nil;
}

- (NSString *)formatPrice:(NSString *)identifier {
    SKProduct *product = [self.products objectForKey:identifier];
    if (!product) return nil;
    NSNumberFormatter *fmt = [[NSNumberFormatter alloc] init];
    [fmt setFormatterBehavior:NSNumberFormatterBehavior10_4];
    [fmt setNumberStyle:NSNumberFormatterCurrencyStyle];
    [fmt setLocale:product.priceLocale];
    return [fmt stringFromNumber:product.price];
}

- (void)requestReview {
    UIWindow *window = renplay_find_game_window();
    if (window.windowScene) {
        [SKStoreReviewController requestReviewInScene:window.windowScene];
    }
}

@end

@interface Age : NSObject
+ (BOOL)requested;
+ (BOOL)inProgress;
+ (BOOL)valid;
+ (NSInteger)ageLower;
+ (NSInteger)ageUpper;
+ (void)requestAgeRange;
@end

@implementation Age
+ (BOOL)requested { return NO; }
+ (BOOL)inProgress { return NO; }
+ (BOOL)valid { return NO; }
+ (NSInteger)ageLower { return -1; }
+ (NSInteger)ageUpper { return 150; }
+ (void)requestAgeRange {}
@end

@interface RenPlayKeyboardField : UITextField <UITextFieldDelegate>
@property (nonatomic, assign) BOOL ctrlLatched;
@property (nonatomic, assign) BOOL altLatched;
@property (nonatomic, strong) UIButton *ctrlBtn;
@property (nonatomic, strong) UIButton *altBtn;
- (void)resetToSentinel;
@end

static NSString * const kRenPlaySentinel = @"\u200B";
static RenPlayKeyboardField *g_kbd_field = nil;
static id g_kbd_show_obs = nil;
static id g_kbd_hide_obs = nil;

static UIButton *renplay_make_kbd_pill(NSString *title, void (^handler)(UIButton *btn)) {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *cfg = [UIButtonConfiguration filledButtonConfiguration];
    cfg.title = title;
    cfg.baseBackgroundColor = [UIColor colorWithWhite:0.16 alpha:0.92];
    cfg.baseForegroundColor = [UIColor whiteColor];
    cfg.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    cfg.background.strokeColor = [[UIColor whiteColor] colorWithAlphaComponent:0.22];
    cfg.background.strokeWidth = 0.5;
    cfg.contentInsets = NSDirectionalEdgeInsetsMake(6, 12, 6, 12);
    cfg.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *incoming) {
        NSMutableDictionary *copy = [incoming mutableCopy];
        copy[NSFontAttributeName] = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        return copy;
    };
    btn.configuration = cfg;
    btn.translatesAutoresizingMaskIntoConstraints = NO;
    __weak UIButton *weakBtn = btn;
    [btn addAction:[UIAction actionWithHandler:^(__kindof UIAction *action) {
        (void)action;
        if (weakBtn) {
            handler(weakBtn);
        }
    }] forControlEvents:UIControlEventTouchUpInside];
    return btn;
}

@implementation RenPlayKeyboardField

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;

    self.autocorrectionType = UITextAutocorrectionTypeNo;
    self.autocapitalizationType = UITextAutocapitalizationTypeNone;
    self.spellCheckingType = UITextSpellCheckingTypeNo;
    self.smartQuotesType = UITextSmartQuotesTypeNo;
    self.smartDashesType = UITextSmartDashesTypeNo;
    self.smartInsertDeleteType = UITextSmartInsertDeleteTypeNo;
    self.returnKeyType = UIReturnKeyDone;
    self.enablesReturnKeyAutomatically = NO;
    self.delegate = self;
    self.hidden = NO;
    self.alpha = 0.01;
    self.textColor = [UIColor clearColor];
    self.tintColor = [UIColor clearColor];
    self.backgroundColor = [UIColor clearColor];

    UIView *accessory = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 46)];
    accessory.backgroundColor = [UIColor clearColor];
    accessory.autoresizingMask = UIViewAutoresizingFlexibleWidth;

    UIButton *escBtn = renplay_make_kbd_pill(@"Esc", ^(UIButton *b) {
        (void)b;
        renplay_enqueue_key_event(@"K:ESCAPE");
    });

    __weak typeof(self) weakSelf = self;
    self.ctrlBtn = renplay_make_kbd_pill(@"Ctrl", ^(UIButton *b) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf.ctrlLatched = !strongSelf.ctrlLatched;
        [strongSelf updateModifierButton:b active:strongSelf.ctrlLatched];
        renplay_enqueue_key_event(strongSelf.ctrlLatched ? @"M:CTRL:1" : @"M:CTRL:0");
    });
    self.altBtn = renplay_make_kbd_pill(@"Alt", ^(UIButton *b) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf.altLatched = !strongSelf.altLatched;
        [strongSelf updateModifierButton:b active:strongSelf.altLatched];
        renplay_enqueue_key_event(strongSelf.altLatched ? @"M:ALT:1" : @"M:ALT:0");
    });

    UIButton *enterBtn = renplay_make_kbd_pill(@"Enter", ^(UIButton *b) {
        (void)b;
        renplay_enqueue_key_event(@"K:RETURN");
    });

    UIButton *closeBtn = renplay_make_kbd_pill(@"Close", ^(UIButton *b) {
        (void)b;
        renplay_set_keyboard_visible(NO, YES);
    });

    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[
        escBtn, self.ctrlBtn, self.altBtn, enterBtn, closeBtn
    ]];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.distribution = UIStackViewDistributionEqualSpacing;
    row.alignment = UIStackViewAlignmentCenter;
    row.translatesAutoresizingMaskIntoConstraints = NO;

    [accessory addSubview:row];
    [NSLayoutConstraint activateConstraints:@[
        [row.leadingAnchor constraintEqualToAnchor:accessory.safeAreaLayoutGuide.leadingAnchor constant:14],
        [row.trailingAnchor constraintEqualToAnchor:accessory.safeAreaLayoutGuide.trailingAnchor constant:-14],
        [row.centerYAnchor constraintEqualToAnchor:accessory.centerYAnchor],
    ]];
    self.inputAccessoryView = accessory;

    [self addTarget:self action:@selector(handleEditingChanged) forControlEvents:UIControlEventEditingChanged];
    [self resetToSentinel];
    return self;
}

- (void)updateModifierButton:(UIButton *)btn active:(BOOL)active {
    UIButtonConfiguration *cfg = btn.configuration;
    cfg.baseBackgroundColor = active ? [UIColor systemBlueColor] : [UIColor colorWithWhite:0.16 alpha:0.92];
    btn.configuration = cfg;
}

- (void)resetToSentinel {
    self.text = kRenPlaySentinel;
    UITextPosition *endPos = self.endOfDocument;
    if (endPos) {
        self.selectedTextRange = [self textRangeFromPosition:endPos toPosition:endPos];
    }
}

- (void)deleteBackward {
    if (self.markedTextRange != nil) {
        [super deleteBackward];
        return;
    }
    NSString *current = self.text ?: @"";
    if (current.length == 0 || [current isEqualToString:kRenPlaySentinel]) {
        renplay_enqueue_key_event(@"K:BACKSPACE");
        [self resetToSentinel];
        return;
    }
    [super deleteBackward];
}

- (void)handleEditingChanged {
    if (self.markedTextRange != nil) {
        return;
    }
    NSString *current = self.text ?: @"";
    if ([current isEqualToString:kRenPlaySentinel]) {
        return;
    }
    if (current.length == 0) {
        renplay_enqueue_key_event(@"K:BACKSPACE");
        [self resetToSentinel];
        return;
    }
    NSString *cleaned = [current stringByReplacingOccurrencesOfString:kRenPlaySentinel withString:@""];
    if (cleaned.length > 0) {
        renplay_enqueue_key_event([@"T:" stringByAppendingString:cleaned]);
    } else {
        renplay_enqueue_key_event(@"K:BACKSPACE");
    }
    [self resetToSentinel];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    (void)textField;
    renplay_enqueue_key_event(@"K:RETURN");
    return NO;
}

- (void)textFieldDidEndEditing:(UITextField *)textField {
    (void)textField;
    atomic_store(&g_kbd_visible, 0);
    if (!g_programmatic_hide && atomic_load(&g_engine_wants_text_input) != 0) {
        atomic_store(&g_kbd_user_hidden, 1);
    }
}

@end

static void renplay_install_keyboard_observers(void) {
    if (g_kbd_show_obs != nil) return;
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    g_kbd_show_obs = [nc addObserverForName:UIKeyboardWillShowNotification
                                     object:nil
                                      queue:[NSOperationQueue mainQueue]
                                 usingBlock:^(NSNotification *note) {
        (void)note;
        if (g_kbd_field && g_kbd_field.isFirstResponder) {
            atomic_store(&g_kbd_visible, 1);
        }
    }];
    g_kbd_hide_obs = [nc addObserverForName:UIKeyboardWillHideNotification
                                     object:nil
                                      queue:[NSOperationQueue mainQueue]
                                 usingBlock:^(NSNotification *note) {
        (void)note;
        atomic_store(&g_kbd_visible, 0);
        if (!g_programmatic_hide && atomic_load(&g_engine_wants_text_input) != 0) {
            atomic_store(&g_kbd_user_hidden, 1);
        }
    }];
}

static void renplay_log_line(const char *fmt, ...) {
    va_list ap;
    char buf[1024];
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    NSLog(@"[RenPlay] %s", buf);
    if (g_log_file_path[0] != '\0') {
        FILE *fp = fopen(g_log_file_path, "a");
        if (fp != NULL) {
            fprintf(fp, "[RenPlay] %s\n", buf);
            fclose(fp);
        }
    }
}

static void renplay_enable_sdl_text_events(void) {
    if (!g_active_handle) {
        return;
    }
    if (g_active_sdl_version >= 3) {
        typedef void (*SDL3SetEventEnabledFn)(uint32_t type, bool enabled);
        SDL3SetEventEnabledFn setEnabled = (SDL3SetEventEnabledFn)dlsym(g_active_handle, "SDL_SetEventEnabled");
        if (setEnabled) {
            setEnabled(0x302u, true);
            setEnabled(0x303u, true);
        }
    } else {
        typedef uint8_t (*SDL2EventStateFn)(uint32_t type, int state);
        SDL2EventStateFn eventState = (SDL2EventStateFn)dlsym(g_active_handle, "SDL_EventState");
        if (eventState) {
            eventState(0x302u, 1);
            eventState(0x303u, 1);
        }
    }
}

static void renplay_attempt_focus_keyboard_field(UIWindow *gameWin) {
    if (!g_kbd_field || !gameWin) {
        return;
    }
    if (gameWin.isHidden) {
        gameWin.hidden = NO;
    }
    if (!gameWin.isKeyWindow) {
        [gameWin makeKeyAndVisible];
    }
    if (gameWin.rootViewController && [gameWin.rootViewController respondsToSelector:@selector(textField)]) {
        id sdlField = ((id (*)(id, SEL))objc_msgSend)(gameWin.rootViewController, @selector(textField));
        if ([sdlField isKindOfClass:[UIResponder class]] && [(UIResponder *)sdlField isFirstResponder]) {
            [(UIResponder *)sdlField resignFirstResponder];
        }
    }
    if (![g_kbd_field isFirstResponder]) {
        (void)[g_kbd_field becomeFirstResponder];
    }
    if ([g_kbd_field isFirstResponder]) {
        atomic_store(&g_kbd_visible, 1);
    }
}

static void renplay_set_keyboard_visible_on_main(BOOL show, BOOL userInitiated) {
    renplay_install_keyboard_observers();
    if (show) {
        if (userInitiated) {
            atomic_store(&g_kbd_user_hidden, 0);
            if (atomic_load(&g_engine_wants_text_input) == 0) {
                atomic_store(&g_kbd_manual_open, 1);
            }
        }
        UIWindow *gameWin = renplay_find_game_window();
        UIView *hostView = gameWin.rootViewController.view;
        if (!gameWin || !hostView) {
            renplay_log_line("Keyboard show aborted: gameWin=%p hostView=%p", gameWin, hostView);
            atomic_store(&g_kbd_visible, 0);
            return;
        }
        hostView.userInteractionEnabled = YES;
        if (!g_kbd_field) {
            g_kbd_field = [[RenPlayKeyboardField alloc] initWithFrame:CGRectMake(0, 0, 1, 1)];
        }
        if (g_kbd_field.superview != hostView) {
            [g_kbd_field removeFromSuperview];
            g_kbd_field.frame = CGRectMake(0, 0, 1, 1);
            [hostView addSubview:g_kbd_field];
        }
        renplay_enable_sdl_text_events();
        [g_kbd_field resetToSentinel];
        renplay_attempt_focus_keyboard_field(gameWin);

        if (![g_kbd_field isFirstResponder]) {
            atomic_store(&g_kbd_visible, 0);
            // Retry on the next RunLoop turn when triggered mid-touch in GameOverlayWindow.
            CFRunLoopTimerRef retryTimer = CFRunLoopTimerCreateWithHandler(
                kCFAllocatorDefault,
                CFAbsoluteTimeGetCurrent() + 0.03,
                0,
                0,
                0,
                ^(CFRunLoopTimerRef timer) {
                    (void)timer;
                    if (!g_kbd_field || atomic_load(&g_kbd_user_hidden) != 0) {
                        return;
                    }
                    UIWindow *win = renplay_find_game_window();
                    renplay_attempt_focus_keyboard_field(win);
                    if (![g_kbd_field isFirstResponder]) {
                        renplay_log_line(
                            "Keyboard focus deferred failure: keyWin=%d canBecomeFirst=%d",
                            win ? win.isKeyWindow : 0,
                            [g_kbd_field canBecomeFirstResponder] ? 1 : 0
                        );
                    }
                }
            );
            if (retryTimer != NULL) {
                CFRunLoopAddTimer(CFRunLoopGetMain(), retryTimer, kCFRunLoopCommonModes);
                CFRelease(retryTimer);
            }
        }
    } else {
        g_programmatic_hide = 1;
        if (userInitiated && atomic_load(&g_engine_wants_text_input) != 0) {
            atomic_store(&g_kbd_user_hidden, 1);
        }
        atomic_store(&g_kbd_manual_open, 0);
        if (g_kbd_field != nil && [g_kbd_field isFirstResponder]) {
            [g_kbd_field resignFirstResponder];
        }
        atomic_store(&g_kbd_visible, 0);
        g_programmatic_hide = 0;
    }
}

static void renplay_set_keyboard_visible(BOOL show, BOOL userInitiated) {
    if ([NSThread isMainThread]) {
        renplay_set_keyboard_visible_on_main(show, userInitiated);
    } else {
        CFRunLoopRef mainLoop = CFRunLoopGetMain();
        CFRunLoopPerformBlock(mainLoop, kCFRunLoopCommonModes, ^{
            renplay_set_keyboard_visible_on_main(show, userInitiated);
        });
        CFRunLoopWakeUp(mainLoop);
    }
}

@interface RenPlayRuntimeBridge : NSObject
+ (int)consumeCommand;
+ (void)startTextInput;
+ (void)stopTextInput;
+ (int)isScreenKeyboardShown;
+ (void)reopenIfEngineTextInputActive;
+ (int)hasPendingKeyEvent;
+ (NSString *)consumeKeyEvent;
+ (unsigned long long)smbPreadSymbolAddress;
@end

@implementation RenPlayRuntimeBridge
+ (int)consumeCommand {
    return renplay_bridge_consume_command();
}

+ (void)startTextInput {
    renplay_bridge_start_text_input();
}

+ (void)stopTextInput {
    renplay_bridge_stop_text_input();
}

+ (int)isScreenKeyboardShown {
    return renplay_bridge_is_keyboard_shown();
}

+ (void)reopenIfEngineTextInputActive {
    renplay_bridge_reopen_if_active();
}

+ (int)hasPendingKeyEvent {
    pthread_mutex_lock(&g_key_queue_lock);
    int has = (g_key_queue != nil && g_key_queue.count > 0) ? 1 : 0;
    pthread_mutex_unlock(&g_key_queue_lock);
    return has;
}

+ (NSString *)consumeKeyEvent {
    pthread_mutex_lock(&g_key_queue_lock);
    NSString *first = nil;
    if (g_key_queue != nil && g_key_queue.count > 0) {
        first = [g_key_queue objectAtIndex:0];
        [g_key_queue removeObjectAtIndex:0];
    }
    pthread_mutex_unlock(&g_key_queue_lock);
    return first;
}

+ (unsigned long long)smbPreadSymbolAddress {
    return (unsigned long long)(uintptr_t)&renplay_smb_pread;
}
@end

static void renplay_uncaught_exception_handler(NSException *exception) {
    NSLog(@"[RenPlay-CRASH] Uncaught ObjC exception: %@: %@\n%@",
          exception.name, exception.reason, exception.callStackSymbols);
    if (g_log_file_path[0] != '\0') {
        FILE *fp = fopen(g_log_file_path, "a");
        if (fp != NULL) {
            fprintf(fp, "[RenPlay-CRASH] Uncaught ObjC exception: %s: %s\n%s\n",
                    exception.name.UTF8String ?: "",
                    exception.reason.UTF8String ?: "",
                    exception.callStackSymbols.description.UTF8String ?: "");
            fclose(fp);
        }
    }
}

static void renplay_signal_handler(int sig, siginfo_t *info, void *uap) {
    (void)uap;
    char msg[160];
    int len = snprintf(msg, sizeof(msg),
                       "\n[RenPlay-CRASH] Signal %d (%s) at addr=%p\n",
                       sig, strsignal(sig) ?: "unknown",
                       info ? info->si_addr : NULL);
    if (len > 0) {
        (void)write(STDERR_FILENO, msg, (size_t)len);
    }
    void *frames[64];
    int n = backtrace(frames, 64);
    backtrace_symbols_fd(frames, n, STDERR_FILENO);
    raise(sig);
}

static void renplay_install_crash_handlers(void) {
    NSSetUncaughtExceptionHandler(&renplay_uncaught_exception_handler);
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = &renplay_signal_handler;
    sa.sa_flags = SA_SIGINFO | SA_RESETHAND;
    sigemptyset(&sa.sa_mask);
    int signals[] = { SIGSEGV, SIGBUS, SIGABRT, SIGILL, SIGFPE };
    for (size_t i = 0; i < sizeof(signals) / sizeof(signals[0]); ++i) {
        sigaction(signals[i], &sa, NULL);
    }
}

static const void * volatile g_renplay_symbol_anchors[] = {
    (const void *)&renplay_smb_pread,
    (const void *)&renplay_bridge_consume_command,
    (const void *)&renplay_bridge_start_text_input,
    (const void *)&renplay_bridge_stop_text_input,
    (const void *)&renplay_bridge_is_keyboard_shown,
    (const void *)&renplay_bridge_reopen_if_active,
    (const void *)&renplay_bridge_consume_key_event,
    (const void *)&renplay_bridge_report_stats,
    (const void *)&renplay_bridge_consume_mouse_event,
    (const void *)&renplay_bridge_consume_rpc,
    (const void *)&renplay_bridge_post_rpc_reply,
    (const void *)&renplay_bridge_get_screenshot_mode,
    (const void *)&renplay_bridge_on_screenshot_saved,
    (const void *)&renplay_bridge_should_suppress_touch_mouse,
    (const void *)&renplay_bridge_notify_engine_ready,
};

void renplay_install_sdl_scene_bridge(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        (void)renplay_ma_symbol_anchor;
        (void)g_renplay_symbol_anchors[0];
        renplay_install_crash_handlers();
        Class cls = [UIWindow class];
        Method m1 = class_getInstanceMethod(cls, @selector(makeKeyAndVisible));
        Method m2 = class_getInstanceMethod(cls, @selector(renplay_makeKeyAndVisible));
        if (m1 && m2) {
            method_exchangeImplementations(m1, m2);
        }
        Method h1 = class_getInstanceMethod(cls, @selector(setHidden:));
        Method h2 = class_getInstanceMethod(cls, @selector(renplay_setHidden:));
        if (h1 && h2) {
            method_exchangeImplementations(h1, h2);
        }
        Method r1 = class_getInstanceMethod(cls, @selector(setRootViewController:));
        Method r2 = class_getInstanceMethod(cls, @selector(renplay_setRootViewController:));
        if (r1 && r2) {
            method_exchangeImplementations(r1, r2);
        }
        Method s1 = class_getInstanceMethod(cls, @selector(sendEvent:));
        Method s2 = class_getInstanceMethod(cls, @selector(renplay_sendEvent:));
        if (s1 && s2) {
            method_exchangeImplementations(s1, s2);
        }
    });
}

int renplay_has_sdl_window(void) {
    UIWindowScene *scene = renplay_resolve_target_scene();
    if (!scene) {
        return 0;
    }
    for (UIWindow *win in scene.windows) {
        if (!win.hidden && renplay_is_sdl_window_object(win)) {
            return 1;
        }
    }
    return 0;
}

static void renplay_redirect_stdio(const char *logDir) {
    if (!logDir || logDir[0] == '\0') {
        return;
    }
    snprintf(g_log_file_path, sizeof(g_log_file_path), "%s/renplay_session.log", logDir);
    int fd = open(g_log_file_path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd >= 0) {
        dup2(fd, STDOUT_FILENO);
        dup2(fd, STDERR_FILENO);
        close(fd);
        setvbuf(stdout, NULL, _IOLBF, 0);
        setvbuf(stderr, NULL, _IONBF, 0);
    }
}

const char *renplay_get_log_file_path(void) {
    return g_log_file_path[0] != '\0' ? g_log_file_path : NULL;
}

int renplay_launch_engine(
    const char *frameworkPath,
    const char *engineBaseDir,
    const char *gameDir,
    const char *saveDir,
    const char *logDir,
    const char *multipersistentDir,
    const char *variant,
    const char *autoloadSaveSlot,
    const char *screenshotDir,
    int screenshotDestMode,
    int sdlVersionHint,
    int allowNetwork,
    int devMode,
    int enableConsole,
    int forceRollback,
    int forceSkip,
    int forceUnseenSkip,
    int lessMemory,
    int lessUpdates,
    int transparentTextboxes,
    int compatPatches,
    int safeMode,
    double masterVolume,
    char *errorBuf,
    size_t errorBufSize
) {
    renplay_install_sdl_scene_bridge();
    renplay_redirect_stdio(logDir);
    atomic_store(&g_engine_ready, 0);

    if (frameworkPath == NULL || engineBaseDir == NULL || gameDir == NULL) {
        if (errorBuf && errorBufSize > 0) {
            snprintf(errorBuf, errorBufSize, "Missing required launch path.");
        }
        return -1;
    }

    setenv("RENPY_GAME_DIRECTORY", gameDir, 1);
    if (saveDir) setenv("RENPY_SAVE_DIRECTORY", saveDir, 1);
    if (logDir) setenv("RENPY_LOG_DIRECTORY", logDir, 1);
    if (multipersistentDir && multipersistentDir[0] != '\0') {
        setenv("RENPY_MULTIPERSISTENT", multipersistentDir, 1);
    } else {
        unsetenv("RENPY_MULTIPERSISTENT");
    }
    if (variant && variant[0] != '\0') {
        setenv("RENPY_VARIANT", variant, 1);
    } else {
        unsetenv("RENPY_VARIANT");
    }
    if (autoloadSaveSlot && autoloadSaveSlot[0] != '\0') {
        setenv("RENPY_AUTO_LOAD", autoloadSaveSlot, 1);
    } else {
        unsetenv("RENPY_AUTO_LOAD");
    }
    atomic_store(&g_screenshot_dest_mode, screenshotDestMode);
    if (screenshotDir && screenshotDir[0] != '\0') {
        NSString *rawDir = [NSString stringWithUTF8String:screenshotDir];
        NSString *escaped = [rawDir stringByReplacingOccurrencesOfString:@"%" withString:@"%%"];
        NSString *pattern = [escaped stringByAppendingPathComponent:@"screenshot%04d.png"];
        setenv("RENPY_SCREENSHOT_PATTERN", pattern.UTF8String, 1);
    } else {
        unsetenv("RENPY_SCREENSHOT_PATTERN");
    }
    setenv("RENPY_PLATFORM", "ios-arm64", 1);
    setenv("RENPY_ALLOW_NETWORK", allowNetwork ? "1" : "0", 1);
    setenv("RENPY_DEV_MODE", devMode ? "1" : "0", 1);
    setenv("RENPY_ENABLE_CONSOLE", enableConsole ? "1" : "0", 1);
    setenv("RENPY_FORCE_ROLLBACK", forceRollback ? "1" : "0", 1);
    setenv("RENPY_FORCE_SKIP", forceSkip ? "1" : "0", 1);
    setenv("RENPY_FORCE_UNSEEN_SKIP", forceUnseenSkip ? "1" : "0", 1);
    // Ren'Py checks key membership ("RENPY_LESS_MEMORY" in os.environ), not "1" vs "0".
    if (lessMemory) setenv("RENPY_LESS_MEMORY", "1", 1);
    else unsetenv("RENPY_LESS_MEMORY");
    if (lessUpdates) setenv("RENPY_LESS_UPDATES", "1", 1);
    else unsetenv("RENPY_LESS_UPDATES");
    setenv("RENPY_TRANSPARENT_TEXTBOX", transparentTextboxes ? "1" : "0", 1);
    setenv("RENPY_COMPAT_PATCHES", compatPatches ? "1" : "0", 1);
    setenv("RENPY_SAFE_MODE", safeMode ? "1" : "0", 1);
    atomic_store(&g_safe_mode_active, safeMode ? 1 : 0);
    if (safeMode) {
        atomic_store(&g_gestures_enabled, 0);
    }
    char volBuf[32];
    double clampedVol = masterVolume < 0.0 ? 0.0 : (masterVolume > 1.0 ? 1.0 : masterVolume);
    snprintf(volBuf, sizeof(volBuf), "%.2f", clampedVol);
    setenv("RENPY_MASTER_VOLUME", volBuf, 1);

    if (g_loaded_framework[0] != '\0') {
        if (errorBuf && errorBufSize > 0) {
            snprintf(
                errorBuf,
                errorBufSize,
                "An engine runtime was already loaded in this session. Close and reopen RenPlay to launch another game or engine version."
            );
        }
        return -4;
    }

    // Preload MetalANGLE with RTLD_GLOBAL so SDL_GL_GetProcAddress (dlsym(RTLD_DEFAULT, ...)) resolves GLES symbols.
    const char *fwDirMarker = strstr(frameworkPath, "/Frameworks/");
    if (fwDirMarker != NULL) {
        size_t prefixLen = (size_t)(fwDirMarker - frameworkPath) + strlen("/Frameworks/");
        char metalAnglePath[2048];
        if (prefixLen + strlen("MetalANGLE.framework/MetalANGLE") < sizeof(metalAnglePath)) {
            memcpy(metalAnglePath, frameworkPath, prefixLen);
            strcpy(metalAnglePath + prefixLen, "MetalANGLE.framework/MetalANGLE");
            void *maHandle = dlopen(metalAnglePath, RTLD_NOW | RTLD_GLOBAL);
            if (maHandle == NULL) {
                const char *err = dlerror();
                if (errorBuf && errorBufSize > 0) {
                    snprintf(errorBuf, errorBufSize, "MetalANGLE dlopen failed: %s", err ? err : "unknown error");
                }
                return -2;
            }
        }
    }

    void *handle = dlopen(frameworkPath, RTLD_NOW | RTLD_GLOBAL);
    if (handle == NULL) {
        const char *err = dlerror();
        if (errorBuf && errorBufSize > 0) {
            snprintf(errorBuf, errorBufSize, "dlopen failed: %s", err ? err : "unknown error");
        }
        return -2;
    }
    snprintf(g_loaded_framework, sizeof(g_loaded_framework), "%s", frameworkPath);

    typedef int (*SDLSetHintFn)(const char *name, const char *value);
    SDLSetHintFn setHint = (SDLSetHintFn)dlsym(handle, "SDL_SetHint");
    if (setHint != NULL) {
        setHint("SDL_IOS_HIDE_HOME_INDICATOR", "1");
        setHint("SDL_IOS_IDLE_TIMER_DISABLED", "1");
        setHint("SDL_ENABLE_SCREEN_KEYBOARD", "1");
    }

    typedef int (*EntryFn)(int, char **);
    EntryFn entry = (EntryFn)dlsym(handle, "renplay_launch");
    if (entry == NULL) {
        entry = (EntryFn)dlsym(handle, "launcher_main");
    }
    if (entry == NULL) {
        const char *err = dlerror();
        if (errorBuf && errorBufSize > 0) {
            snprintf(errorBuf, errorBufSize, "Entry symbol not found: %s", err ? err : "renplay_launch");
        }
        dlclose(handle);
        return -3;
    }

    g_active_handle = handle;
    g_active_sdl_version = sdlVersionHint;
    pthread_mutex_lock(&g_cmd_lock);
    g_cmd_head = 0;
    g_cmd_tail = 0;
    pthread_mutex_unlock(&g_cmd_lock);
    atomic_store(&g_pending_hud_toggle, 0);
    atomic_store(&g_multitouch_active, 0);
    atomic_store(&g_multitouch_suppress_until_ms, 0);
    atomic_store(&g_last_gesture_fire_ms, 0);
    atomic_store(&g_quit_in_progress, 0);
    atomic_store(&g_kbd_visible, 0);
    atomic_store(&g_engine_wants_text_input, 0);
    atomic_store(&g_kbd_user_hidden, 0);
    atomic_store(&g_kbd_manual_open, 0);
    atomic_store(&g_dialogue_seen, 0);
    atomic_store(&g_dialogue_total, 0);
    pthread_mutex_lock(&g_key_queue_lock);
    [g_key_queue removeAllObjects];
    pthread_mutex_unlock(&g_key_queue_lock);
    pthread_mutex_lock(&g_mouse_lock);
    g_mouse_head = 0;
    g_mouse_tail = 0;
    pthread_mutex_unlock(&g_mouse_lock);
    pthread_mutex_lock(&g_rpc_lock);
    [g_rpc_requests removeAllObjects];
    [g_rpc_replies removeAllObjects];
    pthread_mutex_unlock(&g_rpc_lock);

    // librenpython resolves <dirname(argv[0])>/base/main.py and /base/lib/pythonX.Y.
    char argv0[2048];
    snprintf(argv0, sizeof(argv0), "%s/RenPlay", engineBaseDir);
    char *argv[] = { argv0, (char *)gameDir, NULL };

    void *glSym = dlsym(RTLD_DEFAULT, "glGetString");
    Dl_info glInfo;
    if (glSym != NULL && dladdr(glSym, &glInfo) != 0 && glInfo.dli_fname != NULL) {
        NSLog(@"[RenPlay] glGetString image: %s", glInfo.dli_fname);
        if (g_log_file_path[0] != '\0') {
            FILE *fp = fopen(g_log_file_path, "a");
            if (fp != NULL) {
                fprintf(fp, "[RenPlay] glGetString image: %s\n", glInfo.dli_fname);
                fclose(fp);
            }
        }
    }

    int rc = entry(2, argv);
    g_active_handle = NULL;
    return rc;
}

static void *renplay_quit_watchdog(void *arg) {
    (void)arg;
    usleep(300000);
    fflush(NULL);
    _exit(0);
    return NULL;
}

static void renplay_enqueue_command_fifo(int command) {
    pthread_mutex_lock(&g_cmd_lock);
    int nextTail = (g_cmd_tail + 1) % RENPLAY_CMD_RING_CAP;
    if (nextTail == g_cmd_head) {
        g_cmd_head = (g_cmd_head + 1) % RENPLAY_CMD_RING_CAP;
    }
    g_cmd_ring[g_cmd_tail] = command;
    g_cmd_tail = nextTail;
    pthread_mutex_unlock(&g_cmd_lock);
}

void renplay_request_command(int command) {
    if (command == RENPLAY_CMD_NONE) {
        return;
    }
    if (command == RENPLAY_CMD_TOGGLE_KEYBOARD) {
        BOOL shouldShow = (atomic_load(&g_kbd_visible) == 0);
        renplay_set_keyboard_visible(shouldShow, YES);
        return;
    }
    if (command == RENPLAY_CMD_TOGGLE_HUD) {
        atomic_store(&g_pending_hud_toggle, 1);
        return;
    }
    if (command == RENPLAY_CMD_QUIT) {
        renplay_enqueue_command_fifo(RENPLAY_CMD_QUIT);
        if (atomic_exchange(&g_quit_in_progress, 1) == 0) {
            pthread_t thread;
            pthread_attr_t attr;
            if (pthread_attr_init(&attr) == 0) {
                pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
                if (pthread_create(&thread, &attr, renplay_quit_watchdog, NULL) != 0) {
                    fflush(NULL);
                    _exit(0);
                }
                pthread_attr_destroy(&attr);
            } else {
                fflush(NULL);
                _exit(0);
            }
        }
        return;
    }
    renplay_enqueue_command_fifo(command);
}

typedef int (*SDL2PushEventFn)(void *event);
typedef int (*SDL3PushEventFn)(void *event);

void renplay_send_sdl_quit(void) {
    renplay_request_command(RENPLAY_CMD_QUIT);
}

void renplay_send_key_press(int sdlKeycode, int sdlScancode) {
    if (!g_active_handle) return;
    SDL2PushEventFn pushFn = (SDL2PushEventFn)dlsym(g_active_handle, "SDL_PushEvent");
    if (!pushFn) return;

    uint8_t ev[128];
    if (g_active_sdl_version >= 3) {
        uint32_t downType = 0x300;
        uint32_t upType = 0x301;
        uint32_t sc = (uint32_t)sdlScancode;
        uint32_t kc = (uint32_t)sdlKeycode;

        memset(ev, 0, sizeof(ev));
        memcpy(ev + 0, &downType, 4);
        memcpy(ev + 24, &sc, 4);
        memcpy(ev + 28, &kc, 4);
        ev[36] = 1;
        pushFn(ev);

        memset(ev, 0, sizeof(ev));
        memcpy(ev + 0, &upType, 4);
        memcpy(ev + 24, &sc, 4);
        memcpy(ev + 28, &kc, 4);
        ev[36] = 0;
        pushFn(ev);
    } else {
        uint32_t downType = 0x300;
        uint32_t upType = 0x301;
        uint32_t sc = (uint32_t)sdlScancode;
        int32_t sym = (int32_t)sdlKeycode;

        memset(ev, 0, sizeof(ev));
        memcpy(ev + 0, &downType, 4);
        ev[12] = 1;
        memcpy(ev + 16, &sc, 4);
        memcpy(ev + 20, &sym, 4);
        pushFn(ev);

        memset(ev, 0, sizeof(ev));
        memcpy(ev + 0, &upType, 4);
        ev[12] = 0;
        memcpy(ev + 16, &sc, 4);
        memcpy(ev + 20, &sym, 4);
        pushFn(ev);
    }
}

void renplay_toggle_text_input(void) {
    renplay_request_command(RENPLAY_CMD_TOGGLE_KEYBOARD);
}

int renplay_is_keyboard_visible(void) {
    return atomic_load(&g_kbd_visible) != 0 ? 1 : 0;
}

int renplay_should_show_keyboard_pill(void) {
    return (atomic_load(&g_engine_wants_text_input) != 0 &&
            atomic_load(&g_kbd_visible) == 0 &&
            atomic_load(&g_kbd_user_hidden) != 0) ? 1 : 0;
}

void renplay_show_keyboard_from_ui(void) {
    renplay_set_keyboard_visible(YES, YES);
}

__attribute__((visibility("default"), used))
int renplay_bridge_consume_command(void) {
    pthread_mutex_lock(&g_cmd_lock);
    if (g_cmd_head == g_cmd_tail) {
        pthread_mutex_unlock(&g_cmd_lock);
        return RENPLAY_CMD_NONE;
    }
    int cmd = g_cmd_ring[g_cmd_head];
    g_cmd_head = (g_cmd_head + 1) % RENPLAY_CMD_RING_CAP;
    pthread_mutex_unlock(&g_cmd_lock);
    return cmd;
}

void renplay_configure_gestures(
    int enabled,
    int twoFingerTapCmd,
    int threeFingerTapCmd,
    int twoFingerSwipeLeftCmd,
    int twoFingerSwipeRightCmd,
    int twoFingerSwipeUpCmd,
    int twoFingerSwipeDownCmd
) {
    int effectiveEnabled = (enabled && atomic_load(&g_safe_mode_active) == 0) ? 1 : 0;
    atomic_store(&g_gestures_enabled, effectiveEnabled);
    atomic_store(&g_gesture_two_tap, twoFingerTapCmd);
    atomic_store(&g_gesture_three_tap, threeFingerTapCmd);
    atomic_store(&g_gesture_swipe_left, twoFingerSwipeLeftCmd);
    atomic_store(&g_gesture_swipe_right, twoFingerSwipeRightCmd);
    atomic_store(&g_gesture_swipe_up, twoFingerSwipeUpCmd);
    atomic_store(&g_gesture_swipe_down, twoFingerSwipeDownCmd);
    if (!effectiveEnabled) {
        atomic_store(&g_multitouch_active, 0);
        atomic_store(&g_multitouch_suppress_until_ms, 0);
    }
    if ([NSThread isMainThread]) {
        renplay_sync_window_gesture_recognizers(effectiveEnabled != 0);
    } else {
        CFRunLoopRef mainLoop = CFRunLoopGetMain();
        CFRunLoopPerformBlock(mainLoop, kCFRunLoopCommonModes, ^{
            renplay_sync_window_gesture_recognizers(effectiveEnabled != 0);
        });
        CFRunLoopWakeUp(mainLoop);
    }
}

int renplay_consume_hud_toggle_request(void) {
    return atomic_exchange(&g_pending_hud_toggle, 0);
}

int renplay_is_engine_ready(void) {
    return atomic_load(&g_engine_ready);
}

__attribute__((visibility("default"), used))
void renplay_bridge_notify_engine_ready(void) {
    atomic_store(&g_engine_ready, 1);
}

__attribute__((visibility("default"), used))
int renplay_bridge_should_suppress_touch_mouse(void) {
    if (atomic_load(&g_safe_mode_active) != 0 || atomic_load(&g_gestures_enabled) == 0) {
        return 0;
    }
    if (atomic_load(&g_multitouch_active) != 0) {
        return 1;
    }
    return renplay_monotonic_ms() < atomic_load(&g_multitouch_suppress_until_ms) ? 1 : 0;
}

__attribute__((visibility("default"), used))
void renplay_bridge_start_text_input(void) {
    atomic_store(&g_engine_wants_text_input, 1);
    if (atomic_load(&g_kbd_user_hidden) == 0) {
        renplay_set_keyboard_visible(YES, NO);
    }
}

__attribute__((visibility("default"), used))
void renplay_bridge_stop_text_input(void) {
    atomic_store(&g_engine_wants_text_input, 0);
    atomic_store(&g_kbd_user_hidden, 0);
    if (atomic_exchange(&g_kbd_manual_open, 0) == 0) {
        renplay_set_keyboard_visible(NO, NO);
    }
}

__attribute__((visibility("default"), used))
int renplay_bridge_is_keyboard_shown(void) {
    return (atomic_load(&g_kbd_visible) != 0 || atomic_load(&g_kbd_user_hidden) != 0) ? 1 : 0;
}

__attribute__((visibility("default"), used))
void renplay_bridge_reopen_if_active(void) {
    if (atomic_load(&g_engine_wants_text_input) != 0) {
        atomic_store(&g_kbd_user_hidden, 0);
        renplay_set_keyboard_visible(YES, YES);
    }
}

__attribute__((visibility("default"), used))
int renplay_bridge_consume_key_event(char *buf, size_t bufSize) {
    if (!buf || bufSize == 0) {
        return 0;
    }
    NSString *first = nil;
    pthread_mutex_lock(&g_key_queue_lock);
    if (g_key_queue != nil && g_key_queue.count > 0) {
        first = [g_key_queue objectAtIndex:0];
        [g_key_queue removeObjectAtIndex:0];
    }
    pthread_mutex_unlock(&g_key_queue_lock);
    if (!first) {
        buf[0] = '\0';
        return 0;
    }
    const char *utf8 = first.UTF8String;
    if (!utf8) {
        buf[0] = '\0';
        return 0;
    }
    size_t len = strlen(utf8);
    if (len >= bufSize) {
        len = bufSize - 1;
    }
    memcpy(buf, utf8, len);
    buf[len] = '\0';
    return (int)len;
}

void renplay_set_preferred_orientation(int mode) {
    atomic_store(&g_preferred_orientation, mode);
    dispatch_block_t applyBlock = ^{
        UIWindowScene *scene = renplay_resolve_target_scene();
        if (!scene) return;
        UIInterfaceOrientationMask mask;
        switch (mode) {
            case 1: mask = UIInterfaceOrientationMaskLandscapeLeft; break;
            case 2: mask = UIInterfaceOrientationMaskLandscapeRight; break;
            case 3: mask = UIInterfaceOrientationMaskPortrait | UIInterfaceOrientationMaskPortraitUpsideDown; break;
            case 4: mask = UIInterfaceOrientationMaskLandscape; break;
            default: mask = UIInterfaceOrientationMaskAllButUpsideDown; break;
        }
        for (UIWindow *win in scene.windows) {
            if (win.rootViewController) {
                if (@available(iOS 16.0, *)) {
                    [win.rootViewController setNeedsUpdateOfSupportedInterfaceOrientations];
                }
            }
        }
        if (@available(iOS 16.0, *)) {
            UIWindowSceneGeometryPreferencesIOS *prefs =
                [[UIWindowSceneGeometryPreferencesIOS alloc] initWithInterfaceOrientations:mask];
            [scene requestGeometryUpdateWithPreferences:prefs errorHandler:^(NSError *error) {
                if (error) {
                    NSLog(@"[RenPlay] Orientation request note: %@", error.localizedDescription);
                }
            }];
        }
    };
    if ([NSThread isMainThread]) {
        applyBlock();
    } else {
        CFRunLoopRef mainLoop = CFRunLoopGetMain();
        CFRunLoopPerformBlock(mainLoop, kCFRunLoopCommonModes, applyBlock);
        CFRunLoopWakeUp(mainLoop);
    }
}

int renplay_get_preferred_orientation(void) {
    return atomic_load(&g_preferred_orientation);
}

__attribute__((visibility("default"), used))
void renplay_bridge_report_stats(int seenBlocks, int totalBlocks) {
    atomic_store(&g_dialogue_seen, seenBlocks);
    atomic_store(&g_dialogue_total, totalBlocks);
}

void renplay_get_dialogue_stats(int *seenOut, int *totalOut) {
    if (seenOut) *seenOut = atomic_load(&g_dialogue_seen);
    if (totalOut) *totalOut = atomic_load(&g_dialogue_total);
}

void renplay_send_virtual_mouse(float normX, float normY, int button, int eventType) {
    pthread_mutex_lock(&g_mouse_lock);
    // Coalesce consecutive move events so Python never drains a backlog of stale cursor positions.
    if (eventType == 0 && g_mouse_head != g_mouse_tail) {
        int lastIdx = (g_mouse_tail - 1 + RENPLAY_MOUSE_RING_CAP) % RENPLAY_MOUSE_RING_CAP;
        if (g_mouse_ring[lastIdx].eventType == 0) {
            g_mouse_ring[lastIdx].normX = normX;
            g_mouse_ring[lastIdx].normY = normY;
            pthread_mutex_unlock(&g_mouse_lock);
            return;
        }
    }
    int nextTail = (g_mouse_tail + 1) % RENPLAY_MOUSE_RING_CAP;
    if (nextTail == g_mouse_head) {
        g_mouse_head = (g_mouse_head + 1) % RENPLAY_MOUSE_RING_CAP;
    }
    g_mouse_ring[g_mouse_tail] = (RenPlayMouseEvent){
        .normX = normX,
        .normY = normY,
        .button = button,
        .eventType = eventType,
    };
    g_mouse_tail = nextTail;
    pthread_mutex_unlock(&g_mouse_lock);
}

__attribute__((visibility("default"), used))
int renplay_bridge_consume_mouse_event(float *normX, float *normY, int *button, int *eventType) {
    pthread_mutex_lock(&g_mouse_lock);
    if (g_mouse_head == g_mouse_tail) {
        pthread_mutex_unlock(&g_mouse_lock);
        return 0;
    }
    RenPlayMouseEvent ev = g_mouse_ring[g_mouse_head];
    g_mouse_head = (g_mouse_head + 1) % RENPLAY_MOUSE_RING_CAP;
    pthread_mutex_unlock(&g_mouse_lock);
    if (normX) *normX = ev.normX;
    if (normY) *normY = ev.normY;
    if (button) *button = ev.button;
    if (eventType) *eventType = ev.eventType;
    return 1;
}

static void renplay_copy_cstring(NSString *str, char *buf, size_t bufSize) {
    if (!buf || bufSize == 0) return;
    const char *utf8 = str.UTF8String;
    if (!utf8) {
        buf[0] = '\0';
        return;
    }
    size_t len = strlen(utf8);
    if (len >= bufSize) len = bufSize - 1;
    memcpy(buf, utf8, len);
    buf[len] = '\0';
}

void renplay_enqueue_rpc(const char *jsonUTF8) {
    if (!jsonUTF8) return;
    NSString *str = [NSString stringWithUTF8String:jsonUTF8];
    if (!str) return;
    pthread_mutex_lock(&g_rpc_lock);
    if (!g_rpc_requests) g_rpc_requests = [[NSMutableArray alloc] init];
    if (g_rpc_requests.count < 64) {
        [g_rpc_requests addObject:str];
    }
    pthread_mutex_unlock(&g_rpc_lock);
}

__attribute__((visibility("default"), used))
int renplay_bridge_consume_rpc(char *buf, size_t bufSize) {
    if (!buf || bufSize == 0) return 0;
    NSString *first = nil;
    pthread_mutex_lock(&g_rpc_lock);
    if (g_rpc_requests.count > 0) {
        first = [g_rpc_requests objectAtIndex:0];
        [g_rpc_requests removeObjectAtIndex:0];
    }
    pthread_mutex_unlock(&g_rpc_lock);
    if (!first) {
        buf[0] = '\0';
        return 0;
    }
    renplay_copy_cstring(first, buf, bufSize);
    return (int)strlen(buf);
}

__attribute__((visibility("default"), used))
void renplay_bridge_post_rpc_reply(const char *jsonUTF8) {
    if (!jsonUTF8) return;
    NSString *str = [NSString stringWithUTF8String:jsonUTF8];
    if (!str) return;
    pthread_mutex_lock(&g_rpc_lock);
    if (!g_rpc_replies) g_rpc_replies = [[NSMutableArray alloc] init];
    if (g_rpc_replies.count < 64) {
        [g_rpc_replies addObject:str];
    }
    pthread_mutex_unlock(&g_rpc_lock);
}

int renplay_poll_rpc_reply(char *buf, size_t bufSize) {
    if (!buf || bufSize == 0) return 0;
    NSString *first = nil;
    pthread_mutex_lock(&g_rpc_lock);
    if (g_rpc_replies.count > 0) {
        first = [g_rpc_replies objectAtIndex:0];
        [g_rpc_replies removeObjectAtIndex:0];
    }
    pthread_mutex_unlock(&g_rpc_lock);
    if (!first) {
        buf[0] = '\0';
        return 0;
    }
    renplay_copy_cstring(first, buf, bufSize);
    return (int)strlen(buf);
}

void renplay_set_screenshot_destination(int mode) {
    atomic_store(&g_screenshot_dest_mode, mode);
}

int renplay_get_screenshot_destination(void) {
    return atomic_load(&g_screenshot_dest_mode);
}

__attribute__((visibility("default"), used))
int renplay_bridge_get_screenshot_mode(void) {
    return atomic_load(&g_screenshot_dest_mode);
}

__attribute__((visibility("default"), used))
void renplay_bridge_on_screenshot_saved(const char *filePath, int deleteAfterSave) {
    if (!filePath || filePath[0] == '\0') return;
    NSString *nsPath = [NSString stringWithUTF8String:filePath];
    if (!nsPath) return;

    NSData *pngData = [NSData dataWithContentsOfFile:nsPath];
    if (deleteAfterSave != 0) {
        [[NSFileManager defaultManager] removeItemAtPath:nsPath error:nil];
        NSString *parentDir = [nsPath stringByDeletingLastPathComponent];
        NSArray<NSString *> *remaining = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:parentDir error:nil];
        if (remaining != nil && remaining.count == 0) {
            [[NSFileManager defaultManager] removeItemAtPath:parentDir error:nil];
        }
    }
    if (!pngData || pngData.length == 0) {
        renplay_log_line("Screenshot save to Photos skipped: could not read %s", filePath);
        return;
    }

    [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelAddOnly handler:^(PHAuthorizationStatus status) {
        if (status != PHAuthorizationStatusAuthorized && status != PHAuthorizationStatusLimited) {
            renplay_log_line("Photos save denied (authorization status=%ld)", (long)status);
            return;
        }
        [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
            PHAssetCreationRequest *req = [PHAssetCreationRequest creationRequestForAsset];
            [req addResourceWithType:PHAssetResourceTypePhoto data:pngData options:nil];
        } completionHandler:^(BOOL success, NSError * _Nullable error) {
            if (!success) {
                renplay_log_line("Failed saving screenshot to Photos: %s", error.localizedDescription.UTF8String ?: "unknown error");
            }
        }];
    }];
}

#else

void renplay_install_sdl_scene_bridge(void) {}
void renplay_capture_window_scene(void) {}
void renplay_request_command(int command) { (void)command; }

int renplay_launch_engine(
    const char *frameworkPath,
    const char *engineBaseDir,
    const char *gameDir,
    const char *saveDir,
    const char *logDir,
    const char *multipersistentDir,
    const char *variant,
    const char *autoloadSaveSlot,
    const char *screenshotDir,
    int screenshotDestMode,
    int sdlVersionHint,
    int allowNetwork,
    int devMode,
    int enableConsole,
    int forceRollback,
    int forceSkip,
    int forceUnseenSkip,
    int lessMemory,
    int lessUpdates,
    int transparentTextboxes,
    int compatPatches,
    int safeMode,
    double masterVolume,
    char *errorBuf,
    size_t errorBufSize
) {
    (void)frameworkPath;
    (void)engineBaseDir;
    (void)gameDir;
    (void)saveDir;
    (void)logDir;
    (void)multipersistentDir;
    (void)variant;
    (void)autoloadSaveSlot;
    (void)screenshotDir;
    (void)screenshotDestMode;
    (void)sdlVersionHint;
    (void)allowNetwork;
    (void)devMode;
    (void)enableConsole;
    (void)forceRollback;
    (void)forceSkip;
    (void)forceUnseenSkip;
    (void)lessMemory;
    (void)lessUpdates;
    (void)transparentTextboxes;
    (void)compatPatches;
    (void)safeMode;
    (void)masterVolume;
    (void)errorBuf;
    (void)errorBufSize;
    return -1;
}

void renplay_send_sdl_quit(void) {}
void renplay_send_key_press(int sdlKeycode, int sdlScancode) {
    (void)sdlKeycode;
    (void)sdlScancode;
}
void renplay_toggle_text_input(void) {}
int renplay_is_keyboard_visible(void) { return 0; }
int renplay_should_show_keyboard_pill(void) { return 0; }
void renplay_show_keyboard_from_ui(void) {}
const char *renplay_get_log_file_path(void) { return NULL; }
int renplay_has_sdl_window(void) { return 0; }
int renplay_is_engine_ready(void) { return 0; }
void renplay_set_preferred_orientation(int mode) { (void)mode; }
int renplay_get_preferred_orientation(void) { return 0; }
void renplay_get_dialogue_stats(int *seenOut, int *totalOut) {
    if (seenOut) *seenOut = 0;
    if (totalOut) *totalOut = 0;
}
void renplay_send_virtual_mouse(float normX, float normY, int button, int eventType) {
    (void)normX; (void)normY; (void)button; (void)eventType;
}
void renplay_enqueue_rpc(const char *jsonUTF8) { (void)jsonUTF8; }
int renplay_poll_rpc_reply(char *buf, size_t bufSize) {
    if (buf && bufSize > 0) buf[0] = '\0';
    return 0;
}
int renplay_bridge_consume_command(void) { return 0; }
void renplay_bridge_start_text_input(void) {}
void renplay_bridge_stop_text_input(void) {}
int renplay_bridge_is_keyboard_shown(void) { return 0; }
void renplay_bridge_reopen_if_active(void) {}
int renplay_bridge_consume_key_event(char *buf, size_t bufSize) {
    if (buf && bufSize > 0) buf[0] = '\0';
    return 0;
}
void renplay_bridge_report_stats(int seenBlocks, int totalBlocks) {
    (void)seenBlocks; (void)totalBlocks;
}
int renplay_bridge_consume_mouse_event(float *normX, float *normY, int *button, int *eventType) {
    (void)normX; (void)normY; (void)button; (void)eventType;
    return 0;
}
int renplay_bridge_consume_rpc(char *buf, size_t bufSize) {
    if (buf && bufSize > 0) buf[0] = '\0';
    return 0;
}
void renplay_bridge_post_rpc_reply(const char *jsonUTF8) { (void)jsonUTF8; }
void renplay_set_screenshot_destination(int mode) { (void)mode; }
int renplay_get_screenshot_destination(void) { return 0; }
int renplay_bridge_get_screenshot_mode(void) { return 0; }
void renplay_bridge_on_screenshot_saved(const char *filePath, int deleteAfterSave) {
    (void)filePath; (void)deleteAfterSave;
}
void renplay_configure_gestures(
    int enabled,
    int twoFingerTapCmd,
    int threeFingerTapCmd,
    int twoFingerSwipeLeftCmd,
    int twoFingerSwipeRightCmd,
    int twoFingerSwipeUpCmd,
    int twoFingerSwipeDownCmd
) {
    (void)enabled; (void)twoFingerTapCmd; (void)threeFingerTapCmd;
    (void)twoFingerSwipeLeftCmd; (void)twoFingerSwipeRightCmd;
    (void)twoFingerSwipeUpCmd; (void)twoFingerSwipeDownCmd;
}
int renplay_consume_hud_toggle_request(void) { return 0; }
int renplay_bridge_should_suppress_touch_mouse(void) { return 0; }
void renplay_bridge_notify_engine_ready(void) {}

#endif

int renplay_configure_smb_mount(
    const char *host,
    int port,
    const char *share,
    const char *baseRelPath,
    const char *username,
    const char *password,
    const char *domain,
    int isGuest,
    char *errorBuf,
    size_t errorBufSize
) {
#if TARGET_OS_IOS
    signal(SIGPIPE, SIG_IGN);
#endif
    csmb_credentials_t creds = {
        .host = host,
        .port = port,
        .username = username,
        .password = password,
        .domain = domain,
        .is_guest = isGuest,
    };
    return csmb_mount_configure(&creds, share, baseRelPath, errorBuf, errorBufSize);
}

void renplay_clear_smb_mount(void) {
    csmb_mount_clear();
}

int renplay_smb_is_active(void) {
    return csmb_mount_is_active();
}

__attribute__((visibility("default"), used))
ssize_t renplay_smb_pread(const char *gameRelPath, uint64_t offset, void *buf, size_t length) {
    return csmb_mount_pread(gameRelPath, offset, buf, length);
}
