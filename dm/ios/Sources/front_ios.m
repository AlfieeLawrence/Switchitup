// iOS front end (the iOS implementation of front.h): a Metal view of the picture's shape (16:9, or what the game presents: front_picture_shape) + a full-screen virtual gamepad layer (DmGamepad.m). Where they go is DmLayout.h's: in landscape the picture
// is centered (black bars) and the controls are drawn over it; in portrait, or on an iPhone Duo half folded, the picture sits above the controls. With a TV connected the Metal view
// is on the TV and the phone shows the pad (DmTVSceneDelegate).
// The host runs on the big-stack thread started by main.m; front_run runs the guest directly on the calling thread.
#import <UIKit/UIKit.h>
#import <UserNotifications/UserNotifications.h>
#import <Photos/Photos.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <QuartzCore/CAMetalLayer.h>
#import <Metal/Metal.h>
#import <AVFAudio/AVFAudio.h>
#import <GameController/GameController.h>
#include <errno.h>
#include <stdatomic.h>
#include <mach/mach.h>   // g_screen_hz: read on the main thread, used from the render thread (front_screen_max_fps)
#include <unistd.h>
#include "front.h"
#include "session_events.h"
#import "front_hdr_apple.h"
#include "hle.h"
#include "dm.h"
#include "haptics_apple.h"
#include "save_sync.h"
#include "account_users.h"
#include "dm_lan_peers.h"
#import "CloudSaves.h"

void dm_gamepad_active(void);
void sw_gamepad_reattach_listeners(void);
void dm_audio_pause(int on);
void dm_audren_pause(int on);
void dm_gfx_suspend_memtrim(void);
void dm_gfx_refresh_ram_limit(void);
void dm_gamepad_inactive(void);
void dm_gamepad_cancel_prompt(void);
#import "DmLayout.h"
#import "DmGameMenu.h"
#import "SwitchitupRuntime.h"
void sw_set_game_suspended(int on);
#import "DmRotation.h"
#include "ios_audio_channels.h"
#ifdef SWITCHITUP_DIAGNOSTIC
#include "switch_perf_sample.h"
#endif

void front_ios_boot(void);
int front_ios_boot_ok(void);
const char *front_ios_boot_message(void);   // main.m: why a build that keeps the game files off the IPA found none usable (NULL = the generic hint)
const char *front_ios_device_check(void);   // main.m: why this device cannot run the games (its GPU has no BC textures; NULL = supported)
bool front_ios_hud_enabled_from_saved_choice(void);   // main.m: the saved choice enabled Metal's HUD at launch
bool dm_show_launcher(void *view_controller, void (*done)(void));   // Launcher.swift: false = no launcher (no dm/launcher.json, or DM_LAUNCHER=0)
void dm_prewarm_upload_schedule(void);

static CAMetalLayer *g_layer;
static void front_ios_notify_setup(void);
static void front_ios_notify_ask(void);
static void front_ios_power_watch(void);
static void screen_refresh(void);
static void front_ios_audio_watch(void);
static void front_ios_audio_mute_changed(void);
static UILabel *front_ios_fps_label(void);
static UIView *g_bg_bar_box;
static void front_bg_bar_start(void);
#ifdef SWITCHITUP_DIAGNOSTIC
static void switch_perf_start(void);
static void switch_perf_reset(void);
#endif

@interface DmGameView : UIView
@property (nonatomic) CGFloat maxPixelWidth;   // 0: the screen's own pixels; a TV caps the drawable at 1920 across (tv_attach)
@end
@implementation DmGameView
+ (Class)layerClass { return CAMetalLayer.class; }
- (instancetype)initWithFrame:(CGRect)f {
    if ((self = [super initWithFrame:f])) {
        [self registerForTraitChanges:@[UITraitDisplayScale.class] withHandler:^(id<UITraitEnvironment> environment, UITraitCollection *previous) {
            [(UIView *)environment setNeedsLayout];
        }];
        CAMetalLayer *l = (CAMetalLayer *)self.layer;
        l.device = MTLCreateSystemDefaultDevice();
        front_hdr_layer_apply(l, 0);   // the game's sRGB bytes, labelled as such (HDR output, below)
        l.contentsScale = MAX(self.traitCollection.displayScale, 1); l.framebufferOnly = NO; l.opaque = YES;
        self.backgroundColor = UIColor.blackColor;
    }
    return self;
}
- (void)didMoveToWindow { [super didMoveToWindow]; [self setNeedsLayout]; screen_refresh(); }   // the phone's screen or a TV's (DmTVSceneDelegate)
- (void)layoutSubviews {   // render at the pixels of the screen the view is on (an iPad window can move to another), at most maxPixelWidth across
    [super layoutSubviews];
    CAMetalLayer *l = (CAMetalLayer *)self.layer;
    UIScreen *screen = self.window.windowScene.screen;
    CGFloat scale = screen ? screen.nativeScale : MAX(self.traitCollection.displayScale, 1);
    if (self.maxPixelWidth > 0) scale = MIN(scale, self.maxPixelWidth / MAX(self.bounds.size.width, 1));
    l.contentsScale = scale;
    screen_refresh();   // an iPad window moved to another display lays out again (the display scale trait above)
    CGSize px = CGSizeMake(self.bounds.size.width * l.contentsScale, self.bounds.size.height * l.contentsScale);
    if (!CGSizeEqualToSize(l.drawableSize, px)) { l.drawableSize = px; dm_fstep_settle(); }
}
@end
static void tv_attach(void);

@interface DmRootView : UIView
@end
@implementation DmRootView
static UILabel *g_metrics;
+ (BOOL)requiresConstraintBasedLayout { return YES; }
- (void)updateConstraints {
#if __has_include(<UIKit/UIHingeInteraction.h>)
    if (@available(iOS 27.1, *)) {
        // Reading here registers UIKit's automatic reserved-region invalidation.
        [self reservedRegionsOfKind:UIViewReservedRegionKind.divisionRegionKind options:UIViewReservedRegionQueryOptionsIncludeInactive];
        [self setNeedsLayout];
    }
#endif
    [super updateConstraints];
}
@end

@interface DmRootVC : UIViewController
@property (nonatomic, strong) DmGameView *game;
@property (nonatomic, strong) UIView *pad;
@property (nonatomic, strong) UILabel *fps;
@property (nonatomic) BOOL launched;
@property (nonatomic, strong) id tv;   // the TV scene accessory's registration (iOS 27)
@property (nonatomic) BOOL customPicture;   // DM_VIEWPORT_CUSTOM: custom landscape viewport (DmLayout.h dm_layout_custom_picture)
@property (nonatomic) CGFloat pictureScale, pictureX, pictureY;
@property (nonatomic) BOOL partiallyOpen;   // an iPhone Duo's hinge half open (UIHingeInteraction, iOS 27.1)
@property (nonatomic) NSInteger hingeStatus;
@property (nonatomic, copy) NSString *layoutLog;   // the last layout line logged
#if __has_include(<UIKit/UIHingeInteraction.h>)
- (void)hingeChanged:(UIHinge *)hinge API_AVAILABLE(ios(27.1));
#endif
- (void)startGame;
- (void)showFPS:(BOOL)on;
@end
static DmRootVC *g_root;
static CGFloat picture_number(const char *value, CGFloat fallback) {
    if (!value || !*value) return fallback;
    char *end;
    double n = strtod(value, &end);
    return end != value && !*end && isfinite(n) ? n : fallback;
}
static CGFloat g_picture_aspect = DM_PICTURE_16_9;   // the presented picture's width / height (front_picture_shape); main thread
static void launcher_done(void) { [g_root startGame]; }
@implementation DmRootVC
- (void)loadView { self.view = [DmRootView new]; }
- (void)showHint:(NSString *)text {   // why the game cannot start, centered over the black screen
    UILabel *lb = [[UILabel alloc] initWithFrame:CGRectInset(self.view.bounds, 40, 40)];
    lb.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    lb.numberOfLines = 0; lb.textAlignment = NSTextAlignmentCenter; lb.textColor = UIColor.whiteColor;
    lb.text = text; [self.view addSubview:lb];
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.blackColor;
#if __has_include(<UIKit/UIHingeInteraction.h>)
    if (@available(iOS 27.1, *)) {
        __weak DmRootVC *weakSelf = self;
        [self.view addInteraction:[[UIHingeInteraction alloc] initWithUpdateHandler:^(UIHingeInteraction *interaction, UIHingeInteractionUpdate *update) {
            [weakSelf hingeChanged:update.hinge];
        }]];
    }
#endif
    front_ios_power_watch();
    front_ios_notify_setup();
    if (!front_ios_boot_ok()) {   // No game files: show a hint and do not start the host
        const char *why = front_ios_boot_message();
        [self showHint:why ? [NSString stringWithFormat:@"Game files unusable.\n%s", why] : @"Game files not found.\nPut the RomFS folder into this App's Documents as \"romfs\" (Files app), then restart."]; return;
    }
    front_ios_audio_watch();
#if defined(__IPHONE_27_0)   // compiled only with an SDK that has the scene accessory API
    if (@available(iOS 27.0, *)) {   // iOS 27 offers a TV scene only to a registered scene accessory, no longer from the Info.plist entry alone (that path stays for iOS 26)
        UISceneConfiguration *c = [[UISceneConfiguration alloc] initWithName:@"TV" sessionRole:UIWindowSceneSessionRoleExternalDisplayNonInteractive];
        c.delegateClass = NSClassFromString(@"DmTVSceneDelegate");
        self.tv = [self registerSceneAccessory:[UISceneAccessory externalNonInteractiveSceneAccessoryWithConfiguration:c]];
    }
#endif
}
#if __has_include(<UIKit/UIHingeInteraction.h>)
- (void)hingeChanged:(UIHinge *)hinge API_AVAILABLE(ios(27.1)) {
    NSInteger status = hinge ? hinge.status : UIHingeStatusUnknown;
    if (self.hingeStatus != status) {
        self.hingeStatus = status;
        LOG("front end: Duo hinge status %ld, angle %.3f", (long)status, hinge.angle);
    }
    self.partiallyOpen = status == UIHingeStatusPartiallyOpen;
    [self.view setNeedsUpdateConstraints];
    [self.view setNeedsLayout];
}
#endif
// The game view, the pad and the frame-rate counter are made once the launcher has set the switches they read (DM_SHOW_FPS, DM_METAL_HUD); the host's loading began at app launch (main.m)
- (void)startGame {
    if (self.game) return;
    const char *net = getenv("DM_NETWORK");
    if (net && !strcmp(net, "lan")) {
        dm_lan_apply_saved_peers();
        dm_lan_discovery_start();   // A prompt still on screen does not hold the game or clear the player's choice.
    }
    dm_cloud_saves_env();   // DM_SAVE_SYNC from the launcher's Cloud saves pick, before the game's first save mount reads it (CloudSaves.m, save_sync.h)
    if (!getenv("DM_USER")) {   // saved account.user applies on DM_LAUNCHER=0 / multi-program launches too
        NSString *saved = [NSUserDefaults.standardUserDefaults stringForKey:@"account.user"];
        unsigned mask = dm_account_users_reload();
        int slot = saved ? dm_account_parse_user_env(saved.UTF8String) : -1;
        if (slot > 0 && (mask & (1u << slot))) {
            char num[4]; snprintf(num, sizeof num, "%d", slot + 1);
            setenv("DM_USER", num, 0);
        }
    }
    front_hud_env();   // apply the Play selection before the device check and game view (GitHub issue #840)
    const char *dev = front_ios_device_check();
    if (dev) { dm_session_events_end_boot_failed(); [self showHint:[NSString stringWithFormat:@"This device is not supported.\n%s", dev]]; return; }   // the host does not start
    dm_rotation_set(NULL);   // the launcher's pick (Play put it in the environment), a saved one with DM_LAUNCHER=0, or an env file's
    const char *custom = getenv("DM_VIEWPORT_CUSTOM");
    self.customPicture = custom && atoi(custom) != 0;
    self.pictureScale = picture_number(getenv("DM_VIEWPORT_SCALE"), 1);
    self.pictureX = picture_number(getenv("DM_VIEWPORT_X"), 0);
    self.pictureY = picture_number(getenv("DM_VIEWPORT_Y"), 0);
    self.view.window.traitOverrides.preferredContentSizeCategory = UIContentSizeCategorySmall;   // UIKit draws the in-game menu (GameMenu.swift) in this window: it keeps one compact text size over the game, whatever the system's text size
    self.game = [[DmGameView alloc] initWithFrame:self.view.bounds];
    dm_prewarm_upload_schedule();
    [self.view addSubview:self.game];
    g_layer = (CAMetalLayer *)self.game.layer;
    if (getenv("DM_METAL_HUD") && atoi(getenv("DM_METAL_HUD"))) { g_layer.developerHUDProperties = @{@"mode": @"default"}; LOG("front end: Metal performance HUD on (DM_METAL_HUD)"); }   // Apple's HUD over the game: frame rate, frame and GPU time, memory
    else if (front_ios_hud_enabled_from_saved_choice()) g_layer.developerHUDProperties = @{@"mode": @"disabled"};   // the launcher switched off a HUD enabled by the saved choice
    dm_haptics_apple_init();
    self.pad = dm_gamepad_view(self.view.bounds);
    self.pad.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:self.pad];
    const char *fps = getenv("DM_SHOW_FPS");
    [self showFPS:fps ? atoi(fps) != 0 : [[NSBundle.mainBundle objectForInfoDictionaryKey:@"DMShowFPS"] boolValue]];
    front_ios_metrics_refresh();
    front_bg_bar_start();
#ifdef SWITCHITUP_DIAGNOSTIC
    switch_perf_start();
#endif
    [self.view setNeedsLayout]; [self.view layoutIfNeeded];
    UIApplication.sharedApplication.idleTimerDisabled = YES;
    tv_attach();   // a TV connected while the launcher showed
    const char *mute = getenv("DM_AUDIO_MUTE");
    if (mute) dm_audio_mute_set(atoi(mute) != 0);
    front_ios_boot();
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect b = self.view.bounds; if (!self.game) return;
    CGRect division = CGRectNull;   // an iPhone Duo's fold, as UIKit reports it (iOS 27.1)
    NSMutableArray<NSString *> *regionLog = [NSMutableArray array];
#if __has_include(<UIKit/UIHingeInteraction.h>)
    if (@available(iOS 27.1, *)) {
        for (UIViewReservedRegion *region in [self.view reservedRegionsOfKind:UIViewReservedRegionKind.divisionRegionKind options:UIViewReservedRegionQueryOptionsIncludeInactive]) {
            [regionLog addObject:[NSString stringWithFormat:@"%@ active=%d", NSStringFromCGRect(region.frame), region.isActive]];
            CGRect candidate = dm_horizontal_division(b, region.frame);
            if (CGRectIsNull(division) && !CGRectIsNull(candidate)) division = candidate;
        }
    }
#endif
    BOOL duoPortrait = b.size.height > b.size.width && (self.hingeStatus != 0 || !CGRectIsNull(division));
    UIEdgeInsets gameInsets = dm_game_safe_insets(b, self.view.safeAreaInsets, duoPortrait);
    BOOL onTV = self.game.superview != self.view;   // the TV's view lays the picture out; the phone is all pad
    DmLayout layout = onTV ? dm_layout_pad_only(b) : dm_layout(b, gameInsets, self.partiallyOpen, division, g_picture_aspect);
    if (!onTV && self.customPicture)
        layout = dm_layout_custom_picture(layout, b, self.pictureScale, self.pictureX, self.pictureY);
    if (!onTV) self.game.frame = layout.game;
    layout.topSafeOnly = duoPortrait;
    NSString *line = [NSString stringWithFormat:@"%@, hinge %ld%s, divisions %@, picture %@, controls %@", onTV ? @"pad only (picture on the TV)" : layout.separated ? @"split" : layout.customPicture ? @"overlay, Custom" : @"overlay",
                      (long)self.hingeStatus, self.partiallyOpen ? " (half open)" : "", regionLog, NSStringFromCGRect(layout.game), NSStringFromCGRect(layout.controls)];
    if (![line isEqualToString:self.layoutLog]) { self.layoutLog = line; LOG("front end: layout %s", line.UTF8String); }
    self.pad.frame = b;
    dm_gamepad_arrange(self.pad, layout);
    CGRect hudSafe = CGRectIntersection(layout.controls, UIEdgeInsetsInsetRect(b, gameInsets));
    CGFloat hudU = layout.separated ? MIN(MIN(hudSafe.size.height / 430.0, hudSafe.size.width / 700.0), 1.3) : MIN(b.size.height / 430.0, 1.3);
    CGFloat hudTopY = floor(CGRectGetMinY(hudSafe) + 22 * hudU - 12);
    if (self.fps) {   // top-left-of-centre free stretch: right of L3 (102 + 17 u), well left of −
        self.fps.frame = CGRectMake(floor(CGRectGetMinX(hudSafe) + 130 * hudU), hudTopY, 66, 24);
        [self.view bringSubviewToFront:self.fps];
    }
    if (g_metrics && !g_metrics.hidden) {   // mirror top-right-of-centre free stretch: right of +, left of R3 (102 + 17 u)
        [g_metrics sizeToFit];
        CGFloat leftBound = floor(CGRectGetMidX(hudSafe) + 92 * hudU);
        CGFloat rightBound = floor(CGRectGetMaxX(hudSafe) - 130 * hudU);
        CGFloat availW = MAX(96, rightBound - leftBound);
        CGFloat mw = MIN(availW, MAX(76, ceil(g_metrics.bounds.size.width) + 18));
        g_metrics.frame = CGRectMake(floor(rightBound - mw), hudTopY, mw, 24);
        [self.view bringSubviewToFront:g_metrics];
    }
    if (g_bg_bar_box && !g_bg_bar_box.hidden) {   // bottom-centre free zone: clear of D-pad (left), A/B/X/Y (right), and top controls
        CGFloat bw = MIN(310, MAX(220, b.size.width - 40));
        CGFloat bh = g_bg_bar_box.bounds.size.height > 0 ? g_bg_bar_box.bounds.size.height : 44;
        CGFloat by = b.size.height - self.view.safeAreaInsets.bottom - 12 - bh;
        g_bg_bar_box.frame = CGRectMake(floor((b.size.width - bw) / 2), floor(by), bw, bh);
        [self.view bringSubviewToFront:g_bg_bar_box];
    }
}
- (void)showFPS:(BOOL)on {   // the frame-rate counter: DM_SHOW_FPS at Play, then the in-game menu
    if (on && !self.fps) { self.fps = front_ios_fps_label(); [self.view addSubview:self.fps]; [self.view setNeedsLayout]; }   // above the pad, which hides while a controller is connected
    self.fps.hidden = !on;
}
- (void)viewDidAppear:(BOOL)a {
    [super viewDidAppear:a];
    if (!front_ios_boot_ok() && front_ios_boot_message() && !self.presentedViewController) {   // a slim build whose game file image is missing or another version (main.m)
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Game files" message:@(front_ios_boot_message()) preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:a animated:YES completion:nil];
    }
    if (self.launched || !front_ios_boot_ok()) return;
    self.launched = YES; g_root = self;
    screen_refresh();   // detect 120 Hz ProMotion before the Home / Settings UI renders offered frame rates
    if (!dm_show_launcher((__bridge void *)self, launcher_done)) [self startGame];   // the settings screen first (Launcher.swift), when the app has one
    front_ios_notify_ask();
}
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
- (UIRectEdge)preferredScreenEdgesDeferringSystemGestures { return UIRectEdgeAll; }   // Edge gestures need two swipes, to avoid accidental exits
- (BOOL)prefersStatusBarHidden { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return dm_rotation_vc_mask(); }
@end
UIViewController *front_ios_root(void) { return [DmRootVC new]; }

// Rotation (DM_ROTATION; DmRotation.h, DmLayout.h dm_rotation_mask). The phone's Info.plist lists only the two landscapes (the Duo's inner display follows its bounds) and the iPad's
// all four; the app delegate (main.m) answers with this, which replaces that list, so portrait can be chosen on a phone too while auto keeps each device's list
UIInterfaceOrientationMask dm_rotation_vc_mask(void) { return dm_rotation_mask(getenv("DM_ROTATION"), UIInterfaceOrientationMaskAll); }
static UIInterfaceOrientationMask plist_orientations(void) {
    NSArray *list = nil;
    if (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad) list = [NSBundle.mainBundle objectForInfoDictionaryKey:@"UISupportedInterfaceOrientations~ipad"];
    if (![list isKindOfClass:NSArray.class]) list = [NSBundle.mainBundle objectForInfoDictionaryKey:@"UISupportedInterfaceOrientations"];
    UIInterfaceOrientationMask m = 0;
    if ([list isKindOfClass:NSArray.class]) for (id o in list) {
        if ([o isEqual:@"UIInterfaceOrientationPortrait"]) m |= UIInterfaceOrientationMaskPortrait;
        else if ([o isEqual:@"UIInterfaceOrientationPortraitUpsideDown"]) m |= UIInterfaceOrientationMaskPortraitUpsideDown;
        else if ([o isEqual:@"UIInterfaceOrientationLandscapeLeft"]) m |= UIInterfaceOrientationMaskLandscapeLeft;
        else if ([o isEqual:@"UIInterfaceOrientationLandscapeRight"]) m |= UIInterfaceOrientationMaskLandscapeRight;
    }
    return m ? m : UIInterfaceOrientationMaskAll;
}
UIInterfaceOrientationMask front_ios_app_orientations(void) { return dm_rotation_mask(getenv("DM_ROTATION"), plist_orientations()); }
void dm_rotation_set(const char *value) {
    if (value) setenv("DM_ROTATION", value, 1);
    const char *now = getenv("DM_ROTATION"); if (!now || !*now) now = "auto";
    static char was[16]; if (strcmp(was, now)) { snprintf(was, sizeof was, "%s", now); LOG("front end: rotation %s (DM_ROTATION)", now); }
    UIInterfaceOrientationMask m = front_ios_app_orientations() & dm_rotation_vc_mask();
    for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
        if (![sc isKindOfClass:UIWindowScene.class] || ![sc.session.role isEqualToString:UIWindowSceneSessionRoleApplication]) continue;   // not a TV's
        UIWindowScene *ws = (UIWindowScene *)sc;
        for (UIWindow *w in ws.windows) for (UIViewController *vc = w.rootViewController; vc; vc = vc.presentedViewController) [vc setNeedsUpdateOfSupportedInterfaceOrientations];
        // UIKit turns a window whose orientation the new mask leaves out only when asked: a lock chosen while upright turns the screen at once
        if (m && !(m & (1u << ws.effectiveGeometry.interfaceOrientation)))
            [ws requestGeometryUpdateWithPreferences:[[UIWindowSceneGeometryPreferencesIOS alloc] initWithInterfaceOrientations:m] errorHandler:^(NSError *e) {
                LOG("front end: rotation %s: the window did not turn (%s)", now, e.localizedDescription.UTF8String); }];
    }
}

// A TV (cable or AirPlay): iOS gives the app the TV as a scene of its own instead of mirroring the phone. The game's view moves there, 16:9 fills the TV, and the game is
// docked as a Switch on its dock (1080p, the operation mode change notification); the phone keeps the pad. Unplugging puts the view back and the mode the game had before
@interface DmTVVC : UIViewController
@end
@implementation DmTVVC
- (void)viewDidLoad { [super viewDidLoad]; self.view.backgroundColor = UIColor.blackColor; }
- (void)viewDidLayoutSubviews { [super viewDidLayoutSubviews]; for (UIView *v in self.view.subviews) v.frame = dm_aspect_fit(self.view.bounds, g_picture_aspect); }
@end
static UIWindow *g_tv; static int g_tv_mode_was = -1;
static void tv_attach(void) {
    DmGameView *v = g_root.game; if (!g_tv || !v || v.superview == g_tv.rootViewController.view) return;
    // at most 1080p: the game renders 1080p docked, and a 4K drawable only adds an upscale and a 4K stream (an AirPlay TV showed black, the GPU went from 15 to 60 ms a frame).
    // Taken from the picture, not the screen, so a display of another shape still gets the full 1920 pixels across the picture (DmGameView layoutSubviews applies it)
    v.maxPixelWidth = 1920;
    [g_tv.rootViewController.view addSubview:v]; [g_tv.rootViewController.view setNeedsLayout]; [g_root.view setNeedsLayout];   // the phone's pad takes the whole screen
    CGRect f = dm_aspect_fit(g_tv.bounds, g_picture_aspect); CGFloat scale = MIN(g_tv.windowScene.screen.nativeScale, 1920.0 / MAX(f.size.width, 1));
    if (g_tv_mode_was < 0) g_tv_mode_was = dm_opmode();
    dm_set_opmode(1); dm_gamepad_opmode_changed();
    LOG("front end: TV connected (%.0fx%.0f points), the picture moves there at %.0fx%.0f, console mode", g_tv.bounds.size.width, g_tv.bounds.size.height, f.size.width * scale, f.size.height * scale);
}
static void tv_detach(void) {
    DmGameView *v = g_root.game; g_tv = nil; v.maxPixelWidth = 0;
    if (v && v.superview != g_root.view) { [g_root.view insertSubview:v atIndex:0]; [g_root.view setNeedsLayout]; }
    if (g_tv_mode_was >= 0) { dm_set_opmode(g_tv_mode_was); g_tv_mode_was = -1; dm_gamepad_opmode_changed(); }
    LOG("front end: TV disconnected, the picture is back on the phone");
}
void front_picture_shape(int w, int h) {   // front.h: the views take the presented picture's shape (a sized vi::CreateLayer's) instead of 16:9
    if (w <= 0 || h <= 0) return;
    CGFloat a = (CGFloat)w / h;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (a == g_picture_aspect) return;
        g_picture_aspect = a; LOG("front end: picture shape %dx%d, the game's view follows it", w, h);
        [g_root.view setNeedsLayout]; if (g_tv) [g_tv.rootViewController.view setNeedsLayout];
    });
}

// The settings the in-game menu offers (GameMenu.swift, from the gamepad's menu button), each taking effect while the game runs; the launcher's other settings need the next start.
// value NULL: only whether env is one of them; otherwise apply it (GameMenu.swift has saved it and put it in the environment). Console mode changes as on a Switch put in or taken out of its
// dock (the operation mode change notification); while a TV shows the picture the game stays docked, and the choice applies when the TV is unplugged
bool dm_setting_live(const char *env, const char *value) {
    if (!env || !g_root.game) return false;
    if (!strcmp(env, "DM_VIEWPORT_CUSTOM")) {
        if (value) { g_root.customPicture = atoi(value) != 0; [g_root.view setNeedsLayout]; }
        return true;
    }
    if (!strcmp(env, "DM_VIEWPORT_SCALE")) {
        if (value) { g_root.pictureScale = picture_number(value, 1); [g_root.view setNeedsLayout]; }
        return true;
    }
    if (!strcmp(env, "DM_VIEWPORT_X")) {
        if (value) { g_root.pictureX = picture_number(value, 0); [g_root.view setNeedsLayout]; }
        return true;
    }
    if (!strcmp(env, "DM_VIEWPORT_Y")) {
        if (value) { g_root.pictureY = picture_number(value, 0); [g_root.view setNeedsLayout]; }
        return true;
    }
    if (!strcmp(env, "DM_OPMODE")) {
        if (!value) return true;
        int m = atoi(value) ? 1 : 0;
        if (g_tv_mode_was >= 0) { g_tv_mode_was = m; LOG("front end: console mode %s once the TV is unplugged (in-game menu)", m ? "docked" : "handheld"); return true; }
        dm_set_opmode(m); dm_gamepad_opmode_changed(); LOG("front end: console mode %s (in-game menu)", m ? "docked" : "handheld");
        return true;
    }
    if (!strcmp(env, "DM_ROTATION")) { if (value) dm_rotation_set(value); return true; }
    if (!strcmp(env, "DM_SHOW_FPS")) { if (value) [g_root showFPS:atoi(value) != 0]; return true; }
    if (!strcmp(env, "DM_TOUCH_HAPTICS")) { if (value) dm_gamepad_touch_feedback(atoi(value) != 0); return true; }
    if (!strcmp(env, "DM_TOUCH_CONTROLS")) { if (value) { int m = (!strcmp(value, "on") || !strcmp(value, "1")) ? 1 : ((!strcmp(value, "off") || !strcmp(value, "2")) ? 2 : 0); dm_gamepad_touch_controls_mode(m); } return true; }
    if (!strcmp(env, "DM_RAM_LIMIT_MB")) { dm_gfx_refresh_ram_limit(); return true; }
    if (!strcmp(env, "DM_RUMBLE")) { if (value) { dm_haptics_set_enabled(atoi(value) != 0); LOG("front end: game rumble %s (in-game menu)", atoi(value) ? "on" : "off"); } return true; }
    if (!strcmp(env, "DM_FPS_HOLD")) {
        if (value) {
            int on = strcmp(value, "off") != 0 && strcmp(value, "0") != 0;
            dm_nvn_set_fps_hold(on);
            LOG("front end: hold frames when late %s (live)", on ? "on" : "off");
        }
        return true;
    }
    if (!strcmp(env, "DM_THERMAL_CAP")) {
        if (value) LOG("front end: thermal 30 fps cap %s (live)", atoi(value) ? "on" : "off");
        return true;
    }
    if (!strcmp(env, "DM_AUDIO_MUTE")) {
        if (value) {
            int m = atoi(value) != 0;
            dm_audio_mute_set(m);
            LOG("front end: sound %s (in-game menu)", m ? "muted" : "unmuted");
            front_ios_audio_mute_changed();
        }
        return true;
    }
    return false;
}
@interface DmTVSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (strong, nonatomic) UIWindow *window;
@end
@implementation DmTVSceneDelegate
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)o {
    UIWindowScene *ws = (UIWindowScene *)scene;
    ws.screen.overscanCompensation = UIScreenOverscanCompensationNone;   // fill 16:9 HDMI monitors/TVs edge-to-edge instead of UIKit's default overscan downscale
    self.window = [[UIWindow alloc] initWithWindowScene:ws];
    self.window.rootViewController = [DmTVVC new];
    self.window.hidden = NO;   // without a window iOS goes on mirroring the phone; not key, so the phone's window keeps the keyboard
    g_tv = self.window; tv_attach();
}
- (void)sceneDidDisconnect:(UIScene *)s { if (g_tv == self.window) tv_detach(); self.window = nil; }
@end

// Thermal state and screen brightness for the power and present rows every 300 frames (hle_nvn.c; its weak defaults return -1 on the Mac). thermalState: 0 nominal, 1 fair, 2 serious, 3 critical.
// Brightness is read on the main thread at start and on each change; every change of the thermal state and of Low Power Mode (which lowers the CPU clock) is logged with the time since launch
static _Atomic double g_brightness = -1;
int dm_thermal_now(void) { return (int)NSProcessInfo.processInfo.thermalState; }
int dm_low_power_now(void) { return NSProcessInfo.processInfo.lowPowerModeEnabled; }   // the frame step does not probe in it (hle_nvn.c fstep_cpu_slowed)
double dm_brightness_now(void) { return g_brightness; }
static void front_ios_power_watch(void) {
    g_brightness = UIScreen.mainScreen.brightness;
    [NSNotificationCenter.defaultCenter addObserverForName:UIScreenBrightnessDidChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) { (void)n; g_brightness = UIScreen.mainScreen.brightness; }];
    [NSNotificationCenter.defaultCenter addObserverForName:NSProcessInfoThermalStateDidChangeNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        (void)n; LOG("front end: thermal state → %d (%.0f s after launch)", dm_thermal_now(), (now_ns() - g_t0_ns) / 1e9); }];
    [NSNotificationCenter.defaultCenter addObserverForName:NSProcessInfoPowerStateDidChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        (void)n; LOG("front end: Low Power Mode → %s (%.0f s after launch)", dm_low_power_now() ? "on" : "off", (now_ns() - g_t0_ns) / 1e9); screen_refresh(); }];
    [NSNotificationCenter.defaultCenter addObserverForName:UIScreenModeDidChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) { (void)n; screen_refresh(); }];
    screen_refresh();
    LOG("front end: thermal state %d, brightness %.2f, Low Power Mode %s, screen %d Hz", dm_thermal_now(), g_brightness, dm_low_power_now() ? "on" : "off", front_screen_max_fps());
}

// Frame-rate counter: the frames put on screen in the last second (nvn_mtl.m counts them for NVN and for the Vulkan layer alike; frames the display link merged away are not counted).
// On when the IPA was built with it (the NSP script's SHOW_FPS / --show-fps → DMShowFPS in Info.plist); DM_SHOW_FPS=0 / 1 (the launcher, Documents/env.txt) overrides that without a rebuild,
// and the in-game menu turns it on and off ([DmRootVC showFPS:])
uint64_t mtl_present_count(void);
static UILabel *front_ios_fps_label(void) {
    UILabel *l = [UILabel new];
    l.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightSemibold]; l.textColor = UIColor.whiteColor; l.textAlignment = NSTextAlignmentCenter;
    l.backgroundColor = [UIColor colorWithRed:0.06 green:0.07 blue:0.09 alpha:0.68]; l.layer.cornerRadius = 11; l.layer.masksToBounds = YES;
    l.layer.borderWidth = 1.0; l.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.14].CGColor; l.userInteractionEnabled = NO;
    l.text = @"-- fps";
    __block uint64_t n0 = mtl_present_count(); __block double t0 = CACurrentMediaTime();
    [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *t) {
        (void)t; uint64_t n = mtl_present_count(); double now = CACurrentMediaTime();
        if (now - t0 < 1.5) l.text = [NSString stringWithFormat:@"%.0f fps", (n - n0) / (now - t0)];   // a longer span is the time in the background: no reading
        n0 = n; t0 = now;
    }];
    LOG("front end: frame-rate counter on");
    return l;
}


// Optional top metrics beside the frame-rate counter: RAM (phys_footprint), CPU (this process, share of the device),
// and the system thermal state. iPadOS does not give apps a temperature in degrees, so the thermal state is labelled as such.
static UILabel *g_metrics;
static NSTimer *g_metrics_timer;

static double front_ios_cpu_percent(void) {
    thread_array_t threads = NULL;
    mach_msg_type_number_t count = 0;
    if (task_threads(mach_task_self(), &threads, &count) != KERN_SUCCESS) return -1;
    double total = 0;
    for (mach_msg_type_number_t i = 0; i < count; i++) {
        thread_basic_info_data_t info;
        mach_msg_type_number_t ic = THREAD_BASIC_INFO_COUNT;
        if (thread_info(threads[i], THREAD_BASIC_INFO, (thread_info_t)&info, &ic) == KERN_SUCCESS && !(info.flags & TH_FLAGS_IDLE))
            total += (double)info.cpu_usage / (double)TH_USAGE_SCALE;
        mach_port_deallocate(mach_task_self(), threads[i]);
    }
    vm_deallocate(mach_task_self(), (vm_address_t)threads, count * sizeof(thread_t));
    NSInteger cores = NSProcessInfo.processInfo.activeProcessorCount;
    if (cores < 1) cores = 1;
    return total * 100.0 / (double)cores;
}

static NSString *front_ios_thermal_name(void) {
    switch (NSProcessInfo.processInfo.thermalState) {
        case NSProcessInfoThermalStateNominal: return @"Nominal";
        case NSProcessInfoThermalStateFair: return @"Fair";
        case NSProcessInfoThermalStateSerious: return @"Serious";
        case NSProcessInfoThermalStateCritical: return @"Critical";
    }
    return @"Unknown";
}

#ifdef SWITCHITUP_DIAGNOSTIC
static switch_perf_clock g_perf_clock;
static NSTimer *g_perf_timer;
static atomic_bool g_perf_busy;

static void switch_perf_reset(void) {
    g_perf_clock.valid = false;
}

static void switch_perf_start(void) {
    if (g_perf_timer) return;
    const double started = CACurrentMediaTime();
    LOG("[DEBUG-perf] enabled: 15-second samples; negative values mean unavailable");
    g_perf_timer = [NSTimer timerWithTimeInterval:15 repeats:YES block:^(NSTimer *timer) {
        (void)timer;
        double now = CACurrentMediaTime();
        bool active = UIApplication.sharedApplication.applicationState == UIApplicationStateActive &&
            g_root && g_root.game && !g_root.game.hidden && !sw_game_is_suspended();
        double fps = switch_perf_fps(&g_perf_clock, mtl_present_count(), now, active);
        if (!active || atomic_exchange(&g_perf_busy, true)) return;
        const char *limit = getenv("DM_RAM_LIMIT_MB");
        long long budget = limit && *limit ? strtoll(limit, NULL, 10) : 0;
        NSString *thermal = front_ios_thermal_name();
        BOOL lowPower = NSProcessInfo.processInfo.lowPowerModeEnabled;
        double metal = g_layer.device ? g_layer.device.currentAllocatedSize / 1048576.0 : -1;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            uint64_t used = 0, available = 0;
            sw_memory_stats(&used, &available);
            double cpu = front_ios_cpu_percent();
            LOG("[DEBUG-perf] wall_s=%.0f fps_avg=%.2f cpu_device_instant_pct=%.1f footprint_mib=%.1f os_headroom_mib=%.1f ram_budget_mib=%lld thermal=%s low_power=%d metal_alloc_mib=%.1f",
                now - started, fps, cpu, used ? used / 1048576.0 : -1, available / 1048576.0,
                budget, thermal.UTF8String, lowPower, metal);
            atomic_store(&g_perf_busy, false);
        });
    }];
    [[NSRunLoop mainRunLoop] addTimer:g_perf_timer forMode:NSRunLoopCommonModes];
}
#endif

static void front_ios_metrics_tick(void) {
    if (!g_metrics) return;
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if ([d boolForKey:@"sw.hud.ram"]) {
        uint64_t used = 0, avail = 0;
        sw_memory_stats(&used, &avail);
        double mb = used / 1048576.0;
        if (mb >= 1024.0) [parts addObject:[NSString stringWithFormat:@"RAM %.2f GB", mb / 1024.0]];
        else [parts addObject:[NSString stringWithFormat:@"RAM %.0f MB", mb]];
    }
    if ([d boolForKey:@"sw.hud.cpu"]) {
        double cpu = front_ios_cpu_percent();
        if (cpu >= 0) [parts addObject:[NSString stringWithFormat:@"CPU %.0f%%", cpu]];
        else [parts addObject:@"CPU --"];
    }
    if ([d boolForKey:@"sw.hud.thermal"]) [parts addObject:front_ios_thermal_name()];
    g_metrics.text = [parts componentsJoinedByString:@"  •  "];
    g_metrics.hidden = (parts.count == 0) || sw_game_is_suspended();
    [g_root.view setNeedsLayout];
}

void front_ios_metrics_refresh(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
        BOOL any = [d boolForKey:@"sw.hud.ram"] || [d boolForKey:@"sw.hud.cpu"] || [d boolForKey:@"sw.hud.thermal"];
        if (any && !g_metrics && g_root.view) {
            g_metrics = [UILabel new];
            g_metrics.font = [UIFont monospacedDigitSystemFontOfSize:11.5 weight:UIFontWeightSemibold];
            g_metrics.textColor = UIColor.whiteColor;
            g_metrics.textAlignment = NSTextAlignmentCenter;
            g_metrics.lineBreakMode = NSLineBreakByTruncatingTail;
            g_metrics.backgroundColor = [UIColor colorWithRed:0.06 green:0.07 blue:0.09 alpha:0.68];
            g_metrics.layer.cornerRadius = 11;
            g_metrics.layer.masksToBounds = YES;
            g_metrics.layer.borderWidth = 1.0;
            g_metrics.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.14].CGColor;
            g_metrics.userInteractionEnabled = NO;
            [g_root.view addSubview:g_metrics];
        }
        if (any && !g_metrics_timer) {
            g_metrics_timer = [NSTimer timerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *t) { (void)t; front_ios_metrics_tick(); }];
            [[NSRunLoop mainRunLoop] addTimer:g_metrics_timer forMode:NSRunLoopCommonModes];
        }
        if (!any) {
            [g_metrics_timer invalidate]; g_metrics_timer = nil;
            g_metrics.hidden = YES;
        }
        front_ios_metrics_tick();
        [g_root.view setNeedsLayout];
    });
}

// Progress screen of the prepare step (front.h front_progress): offers Wait (Recommended) or Play Now
// (build cache gently in background) with both touch and controller support. Detaches its controller timer
// immediately when dismissed so gameplay has zero overhead.
static UIView *g_prog; static UILabel *g_prog_count; static UIProgressView *g_prog_bar; static UILabel *g_prog_title;
static UILabel *g_prog_hint; static UIButton *g_prog_wait_btn; static UIButton *g_prog_play_btn;
static int g_prog_focus = 0;   // 0 = Wait (Recommended), 1 = Play Now
static NSTimer *g_prog_pad_timer = nil;
static BOOL g_prog_prev_left = NO, g_prog_prev_right = NO, g_prog_prev_a = NO, g_prog_prev_x = NO;

static void front_progress_style_buttons(void) {
    if (!g_prog_wait_btn || !g_prog_play_btn) return;
    UIColor *cyan = [UIColor colorWithRed:0.0 green:0.76 blue:0.89 alpha:1.0];
    g_prog_wait_btn.backgroundColor = (g_prog_focus == 0) ? cyan : [UIColor colorWithWhite:0.18 alpha:1.0];
    g_prog_wait_btn.layer.borderWidth = (g_prog_focus == 0) ? 2.5 : 1.0;
    g_prog_wait_btn.layer.borderColor = ((g_prog_focus == 0) ? UIColor.whiteColor : [UIColor colorWithWhite:0.35 alpha:1.0]).CGColor;
    g_prog_play_btn.backgroundColor = (g_prog_focus == 1) ? cyan : [UIColor colorWithWhite:0.18 alpha:1.0];
    g_prog_play_btn.layer.borderWidth = (g_prog_focus == 1) ? 2.5 : 1.0;
    g_prog_play_btn.layer.borderColor = ((g_prog_focus == 1) ? UIColor.whiteColor : [UIColor colorWithWhite:0.35 alpha:1.0]).CGColor;
}

static BOOL g_prog_blocked = NO;
static void front_progress_dismiss(void) {
    [g_prog_pad_timer invalidate]; g_prog_pad_timer = nil;
    if (g_prog_blocked) { sw_overlay_input_pop(); g_prog_blocked = NO; }
    [g_prog removeFromSuperview];
    g_prog = nil; g_prog_count = nil; g_prog_bar = nil; g_prog_title = nil;
    g_prog_hint = nil; g_prog_wait_btn = nil; g_prog_play_btn = nil;
}

static UIView *g_bg_bar_box;
static UIProgressView *g_bg_bar;
static UILabel *g_bg_bar_label;
static UILabel *g_bg_bar_pct;
static NSTimer *g_bg_bar_timer;
static int g_bg_bar_terminal_ticks;

static void front_bg_bar_hide(void) {
    [g_bg_bar_timer invalidate]; g_bg_bar_timer = nil;
    g_bg_bar_terminal_ticks = 0;
    [g_bg_bar_box removeFromSuperview];
    g_bg_bar_box = nil; g_bg_bar = nil; g_bg_bar_label = nil; g_bg_bar_pct = nil;
}

static void front_bg_bar_tick(void) {
    if (sw_game_is_suspended() || !g_root || !g_root.game || g_root.game.hidden) {
        if (g_bg_bar_box) g_bg_bar_box.hidden = YES;
        return;
    }
    long done = 0, total = 0; int phase = 0;
    char qtid[32] = "", qname[160] = "", qerr[384] = "";
    long qdone = 0, qtotal = 0; int qstate = 0;
    int queue = sw_shader_queue_status(qtid, sizeof qtid, qname, sizeof qname, qerr, sizeof qerr, &qdone, &qtotal, &qstate);
    int playnow = dm_pso_playnow_progress(&done, &total, &phase);
    if (!playnow && !queue && qstate != 3 && qstate != 4) { front_bg_bar_hide(); return; }
    if (!playnow && !queue && (qstate == 3 || qstate == 4)) {
        // Show completion/error briefly (3 s for done, 6 s for error), then hide.
        int limit = (qstate == 4) ? 12 : 6;
        if (++g_bg_bar_terminal_ticks > limit) { front_bg_bar_hide(); return; }
    } else {
        g_bg_bar_terminal_ticks = 0;
    }
    if (!g_bg_bar_box) {
        UIView *root = g_root.view; if (!root) return;
        CGFloat w = MIN(310, MAX(220, root.bounds.size.width - 40)), h = 44;
        CGFloat y = root.bounds.size.height - root.safeAreaInsets.bottom - 12 - h;
        g_bg_bar_box = [[UIView alloc] initWithFrame:CGRectMake(floor((root.bounds.size.width - w) / 2), floor(y), w, h)];
        g_bg_bar_box.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleTopMargin;
        g_bg_bar_box.backgroundColor = [UIColor colorWithRed:0.08 green:0.09 blue:0.11 alpha:0.90];
        g_bg_bar_box.layer.cornerRadius = 14;
        g_bg_bar_box.layer.borderWidth = 1.0;
        g_bg_bar_box.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.14].CGColor;
        g_bg_bar_box.userInteractionEnabled = NO;

        g_bg_bar_label = [[UILabel alloc] initWithFrame:CGRectMake(14, 7, w - 62, 16)];
        g_bg_bar_label.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        g_bg_bar_label.font = [UIFont monospacedDigitSystemFontOfSize:11.5 weight:UIFontWeightSemibold];
        g_bg_bar_label.textColor = UIColor.whiteColor;
        g_bg_bar_label.lineBreakMode = NSLineBreakByTruncatingTail;

        g_bg_bar_pct = [[UILabel alloc] initWithFrame:CGRectMake(w - 48, 7, 34, 16)];
        g_bg_bar_pct.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
        g_bg_bar_pct.font = [UIFont monospacedDigitSystemFontOfSize:11 weight:UIFontWeightBold];
        g_bg_bar_pct.textColor = [UIColor colorWithWhite:1 alpha:0.82];
        g_bg_bar_pct.textAlignment = NSTextAlignmentRight;

        g_bg_bar = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
        g_bg_bar.frame = CGRectMake(14, 29, w - 28, 5);
        g_bg_bar.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        g_bg_bar.trackTintColor = [UIColor colorWithWhite:1 alpha:0.18];
        g_bg_bar.layer.cornerRadius = 2.5;
        g_bg_bar.clipsToBounds = YES;

        [g_bg_bar_box addSubview:g_bg_bar_label];
        [g_bg_bar_box addSubview:g_bg_bar_pct];
        [g_bg_bar_box addSubview:g_bg_bar];
        [root addSubview:g_bg_bar_box];
        [root setNeedsLayout];
    }
    g_bg_bar_box.hidden = NO;
    UIColor *green = [UIColor colorWithRed:0.06 green:0.72 blue:0.42 alpha:1];
    UIColor *amber = [UIColor colorWithRed:0.96 green:0.65 blue:0.14 alpha:1];
    UIColor *coral = [UIColor colorWithRed:0.95 green:0.35 blue:0.35 alpha:1];
    if (playnow) {
        NSString *kind = phase == 2 ? @"Pipelines" : @"Shaders";
        g_bg_bar.progressTintColor = green;
        if (total <= 0) {
            g_bg_bar_label.text = [NSString stringWithFormat:@"%@ installing…", kind];
            g_bg_bar_pct.text = @"";
            g_bg_bar.progress = 0;
        } else {
            float frac = MIN(1.0f, MAX(0.0f, (float)done / (float)total));
            g_bg_bar_label.text = [NSString stringWithFormat:@"%@ • %ld / %ld", kind, done, total];
            g_bg_bar_pct.text = [NSString stringWithFormat:@"%d%%", (int)(frac * 100.0f)];
            g_bg_bar.progress = frac;
        }
    } else {
        NSString *displayName = qname[0] ? @(qname) : (qtid[0] ? @(qtid) : @"Other game");
        if (qstate == 4) {
            g_bg_bar.progressTintColor = coral;
            g_bg_bar_label.text = [NSString stringWithFormat:@"Failed (%@): %s", displayName, qerr[0] ? qerr : "error"];
            g_bg_bar_pct.text = @"!";
            g_bg_bar.progress = 1.0f;
        } else if (qstate == 3) {
            g_bg_bar.progressTintColor = green;
            g_bg_bar_label.text = [NSString stringWithFormat:@"%@ • Shaders ready", displayName];
            g_bg_bar_pct.text = @"100%";
            g_bg_bar.progress = 1.0f;
        } else if (qstate == 2) {
            float frac = qtotal > 0 ? MIN(1.0f, MAX(0.0f, (float)qdone / (float)qtotal)) : 0;
            g_bg_bar.progressTintColor = amber;
            g_bg_bar_label.text = qtotal > 0
                ? [NSString stringWithFormat:@"%@ • Paused (low RAM) %ld/%ld", displayName, qdone, qtotal]
                : [NSString stringWithFormat:@"%@ • Paused (low RAM)", displayName];
            g_bg_bar_pct.text = qtotal > 0 ? [NSString stringWithFormat:@"%d%%", (int)(frac * 100.0f)] : @"";
            g_bg_bar.progress = frac;
        } else if (qstate == 5) {
            g_bg_bar.progressTintColor = green;
            g_bg_bar_label.text = [NSString stringWithFormat:@"Scanning %@…", displayName];
            g_bg_bar_pct.text = @"";
            g_bg_bar.progress = 0;
        } else if (qstate == 6) {
            float frac = qtotal > 0 ? MIN(1.0f, MAX(0.0f, (float)qdone / (float)qtotal)) : 0;
            g_bg_bar.progressTintColor = green;
            g_bg_bar_label.text = [NSString stringWithFormat:@"Saving %@ • %ld / %ld", displayName, qdone, qtotal];
            g_bg_bar_pct.text = qtotal > 0 ? [NSString stringWithFormat:@"%d%%", (int)(frac * 100.0f)] : @"";
            g_bg_bar.progress = frac;
        } else {
            float frac = qtotal > 0 ? MIN(1.0f, MAX(0.0f, (float)qdone / (float)qtotal)) : 0;
            g_bg_bar.progressTintColor = green;
            g_bg_bar_label.text = qtotal > 0
                ? [NSString stringWithFormat:@"%@ • %ld / %ld", displayName, qdone, qtotal]
                : [NSString stringWithFormat:@"Scanning %@…", displayName];
            g_bg_bar_pct.text = qtotal > 0 ? [NSString stringWithFormat:@"%d%%", (int)(frac * 100.0f)] : @"";
            g_bg_bar.progress = frac;
        }
    }
}

static void front_bg_bar_start(void) {
    if (g_bg_bar_timer) { front_bg_bar_tick(); return; }
    front_bg_bar_tick();
    g_bg_bar_timer = [NSTimer timerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *t) { (void)t; front_bg_bar_tick(); }];
    [[NSRunLoop mainRunLoop] addTimer:g_bg_bar_timer forMode:NSRunLoopCommonModes];
}

void front_ios_bg_bar_refresh(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        long done = 0, total = 0; int phase = 0;
        long qdone = 0, qtotal = 0; int qstate = 0;
        int queue = sw_shader_queue_status(NULL, 0, NULL, 0, NULL, 0, &qdone, &qtotal, &qstate);
        int playnow = dm_pso_playnow_progress(&done, &total, &phase);
        if ((playnow || queue || qstate == 3 || qstate == 4) && !sw_game_is_suspended() && g_root && g_root.game && !g_root.game.hidden) {
            front_bg_bar_start();
        } else {
            front_bg_bar_tick();
        }
    });
}

static void front_progress_trigger_play_now(void) {
    dm_pso_prepare_defer_to_bg();
    front_progress_dismiss();
    dispatch_async(dispatch_get_main_queue(), ^{ front_bg_bar_start(); });
}

@interface SwitchitupProgActions : NSObject
+ (void)onWait:(id)sender;
+ (void)onPlayNow:(id)sender;
@end
@implementation SwitchitupProgActions
+ (void)onWait:(id)sender {
    (void)sender;
    g_prog_focus = 0;
    front_progress_style_buttons();
    if (g_prog_hint) g_prog_hint.text = @"Waiting for preparation to finish for smoothest gameplay…";
}
+ (void)onPlayNow:(id)sender {
    (void)sender;
    front_progress_trigger_play_now();
}
@end

static void front_progress_poll_controllers(void) {
    // Use the same logical mapping as gameplay and the menus, including Xbox defaults (A/B and X/Y swapped)
    // and any saved per-controller remap. The old poll treated Xbox by position only, so the bottom A did not confirm.
    float lx = 0, ly = 0;
    uint64_t st = sw_ui_pad_state(&lx, &ly);
    BOOL left = (st & (1ull << 12)) != 0;
    BOOL right = (st & (1ull << 14)) != 0;
    BOOL confirm = (st & (1ull << 0)) != 0;
    BOOL playShortcut = (st & (1ull << 2)) != 0;
    if (left && !g_prog_prev_left) { g_prog_focus = 0; front_progress_style_buttons(); }
    if (right && !g_prog_prev_right) { g_prog_focus = 1; front_progress_style_buttons(); }
    if (playShortcut && !g_prog_prev_x) { front_progress_trigger_play_now(); return; }
    if (confirm && !g_prog_prev_a) {
        if (g_prog_focus == 1) { front_progress_trigger_play_now(); return; }
        else if (g_prog_hint) g_prog_hint.text = @"Waiting for preparation to finish for smoothest gameplay…";
    }
    g_prog_prev_left = left; g_prog_prev_right = right; g_prog_prev_a = confirm; g_prog_prev_x = playShortcut;
}

void (*front_progress_hook)(const char *title, long done, long total);
void front_progress(const char *title, long done, long total) {
    if (!g_layer) return;
    NSString *tt = title ? @(title) : nil;
    void (*hook)(const char *, long, long) = front_progress_hook;
    if (hook) { dispatch_async(dispatch_get_main_queue(), ^{ hook(tt.UTF8String, done, total); }); return; }   // the host app draws it (front.h)
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!tt) { front_progress_dismiss(); return; }
        if (!g_prog) {
            UIView *root = g_root.view; if (!root) return;
            g_prog_focus = 0;
            g_prog_prev_left = g_prog_prev_right = g_prog_prev_a = g_prog_prev_x = NO;
            g_prog = [[UIView alloc] initWithFrame:root.bounds]; g_prog.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            g_prog.backgroundColor = [UIColor colorWithWhite:0.06 alpha:0.95];
            CGFloat bw = MIN(460.0, root.bounds.size.width - 40.0), bh = 212.0;
            UIView *box = [[UIView alloc] initWithFrame:CGRectMake(floor((root.bounds.size.width - bw) / 2), floor((root.bounds.size.height - bh) / 2), bw, bh)];
            box.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
            box.backgroundColor = [UIColor colorWithWhite:0.11 alpha:0.98];
            box.layer.cornerRadius = 22;
            box.layer.borderWidth = 1;
            box.layer.borderColor = [UIColor colorWithWhite:0.25 alpha:1.0].CGColor;
            g_prog_title = [[UILabel alloc] initWithFrame:CGRectMake(20, 18, bw - 40, 28)]; g_prog_title.textAlignment = NSTextAlignmentCenter; g_prog_title.textColor = UIColor.whiteColor;
            g_prog_title.font = [UIFont systemFontOfSize:20 weight:UIFontWeightBold];
            g_prog_bar = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault]; g_prog_bar.frame = CGRectMake(28, 58, bw - 56, 6);
            g_prog_bar.tintColor = [UIColor colorWithRed:0.0 green:0.76 blue:0.89 alpha:1.0];
            g_prog_count = [[UILabel alloc] initWithFrame:CGRectMake(20, 72, bw - 40, 20)]; g_prog_count.textAlignment = NSTextAlignmentCenter;
            g_prog_count.textColor = [UIColor colorWithWhite:0.78 alpha:1]; g_prog_count.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightMedium];
            g_prog_hint = [[UILabel alloc] initWithFrame:CGRectMake(20, 98, bw - 40, 38)]; g_prog_hint.textAlignment = NSTextAlignmentCenter;
            g_prog_hint.numberOfLines = 2; g_prog_hint.textColor = [UIColor colorWithWhite:0.72 alpha:1]; g_prog_hint.font = [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
            g_prog_hint.text = @"First launch only. Wait for smoothest play, or play now while the cache builds gently in the background.";
            CGFloat btnW = floor((bw - 56) / 2.0);
            g_prog_wait_btn = [UIButton buttonWithType:UIButtonTypeSystem];
            g_prog_wait_btn.frame = CGRectMake(20, 148, btnW, 44);
            g_prog_wait_btn.layer.cornerRadius = 14;
            [g_prog_wait_btn setTitle:@"Wait (Recommended)" forState:UIControlStateNormal];
            [g_prog_wait_btn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
            g_prog_wait_btn.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightBold];
            [g_prog_wait_btn addTarget:SwitchitupProgActions.class action:@selector(onWait:) forControlEvents:UIControlEventTouchUpInside];
            g_prog_play_btn = [UIButton buttonWithType:UIButtonTypeSystem];
            g_prog_play_btn.frame = CGRectMake(36 + btnW, 148, btnW, 44);
            g_prog_play_btn.layer.cornerRadius = 14;
            [g_prog_play_btn setTitle:@"Play Now (X)" forState:UIControlStateNormal];
            [g_prog_play_btn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
            g_prog_play_btn.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightBold];
            [g_prog_play_btn addTarget:SwitchitupProgActions.class action:@selector(onPlayNow:) forControlEvents:UIControlEventTouchUpInside];
            front_progress_style_buttons();
            [box addSubview:g_prog_title]; [box addSubview:g_prog_bar]; [box addSubview:g_prog_count];
            [box addSubview:g_prog_hint]; [box addSubview:g_prog_wait_btn]; [box addSubview:g_prog_play_btn];
            [g_prog addSubview:box];
            [root addSubview:g_prog];
            if (!g_prog_blocked) { sw_overlay_input_push(); g_prog_blocked = YES; }
            g_prog_pad_timer = [NSTimer timerWithTimeInterval:0.05 repeats:YES block:^(NSTimer *t) {
                (void)t;
                front_progress_poll_controllers();
            }];
            [[NSRunLoop mainRunLoop] addTimer:g_prog_pad_timer forMode:NSRunLoopCommonModes];
        }
        g_prog_title.text = tt; g_prog_bar.progress = total > 0 ? (float)done / (float)total : 0;
        g_prog_count.text = [NSString stringWithFormat:@"%@ of %@", [NSNumberFormatter localizedStringFromNumber:@(done) numberStyle:NSNumberFormatterDecimalStyle],
                             [NSNumberFormatter localizedStringFromNumber:@(total) numberStyle:NSNumberFormatterDecimalStyle]];
    });
}
void *front_metal_layer(void) { return (__bridge void *)g_layer; }
int front_display_pixels(int *w, int *h) {   // the screen in pixels, landscape (nativeBounds is portrait); UIScreen's sizes may be read from any thread
    CGRect b = UIScreen.mainScreen.nativeBounds; int a = (int)b.size.width, c = (int)b.size.height;
    if (a <= 0 || c <= 0) return 0;
    *w = a > c ? a : c; *h = a > c ? c : a; return 1;
}
// The highest frame rate of the screen the game is shown on (front.h), which the 120 fps path needs at 120: hle_nvn.c high_cap_tick caps at 60 on a screen below 120 Hz,
// and the display link follows it (nvn_mtl.m link_range, link_sync). Read on the main thread, as the Mac front end does (front_mac.m screen_refresh), whenever it can change:
// at launch, when the game view moves to a window (the phone's, or a TV's: its own rate, as the picture is there) or lays out (an iPad window moved to another display),
// when the screen's mode changes and when Low Power Mode is turned on or off. Low Power Mode holds a ProMotion screen at 60 Hz, so the rate is 60 then, whatever
// maximumFramesPerSecond says. Before the game view has a window: the app's own scene (UIScreen.mainScreen is deprecated in iOS 26). 0 until read
static _Atomic int g_screen_hz;
int front_screen_max_fps(void) { return atomic_load_explicit(&g_screen_hz, memory_order_relaxed); }
static void hdr_screen_for(UIScreen *s);
static void screen_refresh(void) {
    UIWindowScene *ws = (g_root.game ?: g_root.view).window.windowScene;
    if (!ws) for (UIScene *s in UIApplication.sharedApplication.connectedScenes)
        if ([s isKindOfClass:UIWindowScene.class] && [s.session.role isEqualToString:UIWindowSceneSessionRoleApplication]) { ws = (UIWindowScene *)s; break; }
    if (ws) hdr_screen_for(ws.screen);
    int hz = ws ? (int)ws.screen.maximumFramesPerSecond : 0, lpm = dm_low_power_now();
    if (hz <= 0) return;   // no screen yet: keep what was read
    if (lpm && hz > 60) hz = 60;
    int was = atomic_exchange_explicit(&g_screen_hz, hz, memory_order_relaxed);
    if (was && was != hz) LOG("front end: screen %d Hz → %d Hz%s", was, hz, lpm ? " (Low Power Mode)" : "");
}
// HDR output (front.h front_layer_hdr, front_edr_poll; nvn_mtl.m, HDR output). The layer the present asks for, applied on the main thread: as in front_mac.m, each layer labelled with the
// colours its values are in, never left to the system's default: SDR is BGRA8Unorm in kCGColorSpaceSRGB (DmGameView sets it); HDR is RGBA16Float with extended range content and
// no EDR metadata in kCGColorSpaceExtendedLinearSRGB, for both HDR routes (the present writes linear BT.709 values for a PQ window too, and its colours outside BT.709 as negative
// values); leaving HDR sets kCGColorSpaceSRGB again, never NULL. The headroom of the screen the game view is on (the phone's, or a TV's) goes to the present on screen refresh (including before boot,
// so a game querying HDR once at startup sees EDR) and every 32 presents while HDR is on: UIScreen's potentialEDRHeadroom and currentEDRHeadroom (iOS 16), which UIKit reads on the main thread and posts no notification for
void mtl_present_edr(float potential, float live);   // nvn_mtl.h
static _Atomic int g_hdr_want;   // the mode the present asked for (front.h): 0 SDR, 1 HDR
static int g_hdr_mode;   // main thread: the mode the layer has
static void hdr_screen_for(UIScreen *s) {   // main thread: the screen's headroom to the present
    if (s) mtl_present_edr((float)s.potentialEDRHeadroom, (float)s.currentEDRHeadroom);
}
static void hdr_screen(void) { hdr_screen_for((g_root.game ?: g_root.view).window.windowScene.screen); }
void front_layer_hdr(int mode) {
    if (atomic_exchange(&g_hdr_want, mode) == mode) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        int m = g_hdr_want;
        if (m == g_hdr_mode || !g_layer) return;
        g_hdr_mode = m;
        front_hdr_layer_apply(g_layer, m);
        char b[96];
        LOG("front end: %s, in %s", m ? "HDR layer (RGBA16Float, extended linear)" : "SDR layer (BGRA8Unorm)", front_hdr_space_name(g_layer.colorspace, b, sizeof b));
        hdr_screen();
    });
}
void front_edr_poll(void) {
    static _Atomic int pending; if (atomic_exchange(&pending, 1)) return;
    dispatch_async(dispatch_get_main_queue(), ^{ atomic_store(&pending, 0); hdr_screen(); });
}
// Offline HTML pages (web_apple.m): the page's view goes over the game view and under the gamepad, which lets touches on no control through to it while the page is
// shown (DmGamepad.m hitTest); the page takes them as a click on what they land on, and the gamepad and controllers drive it as on the Switch
void front_web_attach(UIView *box) {
    UIView *v = g_root.view; box.frame = v.bounds;
    if (g_root.game) [v insertSubview:box aboveSubview:g_root.game]; else [v addSubview:box];
}
void front_web_detach(UIView *box) { (void)box; }
// An app of several programs (main.m: dm/programs.txt; DM_EXEC_OUT is set only there). iOS cannot start the app's process again, so oe::ExecuteProgram records the next program and the
// app ends (hle_oe.c); the next start runs it. To spare the player a silent quit, the app names the program on screen for 1.5 s, then schedules a local notification 1 s ahead that
// opens the app again ("Tap to start …"), then ends. Notifications are asked for at the first start of such an app; a player who refuses is asked on screen to open the app again.
// An app of one program that asks to start again (oe::RequestToRelaunchApplication: Super Smash Bros. Ultimate after a language change) cannot either: it asks the player on screen to
// open it again, for 3 s, then ends. No notification there: such an app never asked for them, and a prompt now would come as the app ends
static int multi_program(void) { const char *e = getenv("DM_EXEC_OUT"); return e && *e; }
@interface DmNotifyDelegate : NSObject <UNUserNotificationCenterDelegate>
@end
@implementation DmNotifyDelegate
// The notification can come due before the graceful exit has ended the process: show it anyway, so it waits in the notification centre once the app is gone
- (void)userNotificationCenter:(UNUserNotificationCenter *)c willPresentNotification:(UNNotification *)n withCompletionHandler:(void (^)(UNNotificationPresentationOptions))done {
    (void)c; (void)n; done(UNNotificationPresentationOptionBanner | UNNotificationPresentationOptionList);
}
@end
static DmNotifyDelegate *g_notify_delegate;
static void front_ios_notify_setup(void) {   // at each start: the delegate, and no notification left from an earlier hand-off (the app is open now)
    if (!multi_program()) return;
    UNUserNotificationCenter *c = UNUserNotificationCenter.currentNotificationCenter;
    g_notify_delegate = [DmNotifyDelegate new]; c.delegate = g_notify_delegate;
    [c removeAllPendingNotificationRequests]; [c removeAllDeliveredNotifications];
}
static void front_ios_notify_ask(void) {   // iOS asks the player only while the choice is not made, so this shows a prompt at the first start alone
    if (!multi_program()) return;
    [UNUserNotificationCenter.currentNotificationCenter requestAuthorizationWithOptions:UNAuthorizationOptionAlert | UNAuthorizationOptionSound completionHandler:^(BOOL granted, NSError *e) {
        LOG("front end: notifications %s%s%s", granted ? "allowed" : "not allowed", e ? ": " : "", e ? e.localizedDescription.UTF8String : ""); }];
}
static int notify_allowed(void) {
    __block UNAuthorizationStatus st = UNAuthorizationStatusNotDetermined; dispatch_semaphore_t got = dispatch_semaphore_create(0);
    [UNUserNotificationCenter.currentNotificationCenter getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings *t) { st = t.authorizationStatus; dispatch_semaphore_signal(got); }];
    if (dispatch_semaphore_wait(got, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC))) return 0;
    return st == UNAuthorizationStatusAuthorized || st == UNAuthorizationStatusProvisional || st == UNAuthorizationStatusEphemeral;
}
static void handoff_notice(NSString *text) {   // the game is ending: no sound, and a line on a dark screen in its place
    dm_audio_suspend(1);
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *w = g_root.view.window; if (!w) return;
        UIView *o = [[UIView alloc] initWithFrame:w.bounds]; o.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        o.backgroundColor = [UIColor colorWithWhite:0 alpha:0.85];
        UILabel *lb = [[UILabel alloc] initWithFrame:CGRectInset(o.bounds, 40, 0)]; lb.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        lb.numberOfLines = 0; lb.textAlignment = NSTextAlignmentCenter; lb.textColor = UIColor.whiteColor;
        lb.font = [UIFont systemFontOfSize:22 weight:UIFontWeightSemibold]; lb.text = text;
        [o addSubview:lb]; [w addSubview:o];
    });
}
void front_program_handoff(int index, const char *name) {   // front.h; on the guest thread that called oe::ExecuteProgram or oe::RequestToRelaunchApplication, before the graceful exit
    if (!multi_program()) {
        handoff_notice(@"The game restarts.\nOpen the app again to continue.");
        LOG("front end: the app ends to start again; the player is asked to open it again");
        usleep(3000 * 1000); return;
    }
    NSString *nm = name && *name ? @(name) : [NSString stringWithFormat:@"program %d", index];
    if (!notify_allowed()) {
        handoff_notice([NSString stringWithFormat:@"Open the app again to start %@.", nm]);
        LOG("front end: program %d starts at the next start of the app (notifications not allowed)", index);
        usleep(3000 * 1000); return;
    }
    handoff_notice([NSString stringWithFormat:@"Starting %@\u2026", nm]);
    usleep(1500 * 1000);
    UNMutableNotificationContent *c = [UNMutableNotificationContent new]; c.body = [NSString stringWithFormat:@"Tap to start %@", nm];
    UNNotificationRequest *r = [UNNotificationRequest requestWithIdentifier:@"dm.program" content:c trigger:[UNTimeIntervalNotificationTrigger triggerWithTimeInterval:1.0 repeats:NO]];
    __block NSError *err = nil; dispatch_semaphore_t added = dispatch_semaphore_create(0);
    [UNUserNotificationCenter.currentNotificationCenter addNotificationRequest:r withCompletionHandler:^(NSError *e) { err = e; dispatch_semaphore_signal(added); }];
    if (dispatch_semaphore_wait(added, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC))) LOG("[RED] front end: the notification for program %d was not scheduled within 2 s", index);
    else if (err) LOG("[RED] front end: the notification for program %d could not be scheduled: %s", index, err.localizedDescription.UTF8String);
    else LOG("front end: \"Starting %s\" shown, notification for program %d scheduled", nm.UTF8String, index);
}
void front_run(void (*guest)(void)) { guest(); }   // Already on main.m's big-stack thread

// Topmost presented view controller of the key window (nil if there is no key window).
static UIViewController *front_ios_top_vc(void) {
    UIViewController *vc = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes)
        if ([s isKindOfClass:UIWindowScene.class])
            for (UIWindow *w in ((UIWindowScene *)s).windows)
                if (w.isKeyWindow) vc = w.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    return vc;
}

// Present a modal alert over whatever is up on the key window, on the main thread.
// If the top controller is mid-presentation or mid-dismissal (e.g. an animated "Save failed" notice
// appearing or closing), wait for its transition to finish and re-query the top controller so the
// dialog still opens cleanly instead of silently cancelling or being refused by UIKit.
// Calls on_refused if no presenter exists or UIKit refuses presentation, so blocking callers never deadlock.
static void front_ios_present_alert_try(int retries, bool reset_pad, UIAlertController *(^build)(void), void (^on_refused)(void)) {
    UIViewController *vc = front_ios_top_vc();
    if (!vc) { if (on_refused) on_refused(); return; }
    if (vc.isBeingPresented || vc.isBeingDismissed) {
        if (retries <= 0) { if (on_refused) on_refused(); return; }
        id<UIViewControllerTransitionCoordinator> tc = vc.transitionCoordinator ?: vc.presentingViewController.transitionCoordinator;
        void (^again)(void) = ^{
            dispatch_async(dispatch_get_main_queue(), ^{
                front_ios_present_alert_try(retries - 1, reset_pad, build, on_refused);
            });
        };
        if (tc) [tc animateAlongsideTransition:nil completion:^(id<UIViewControllerTransitionCoordinatorContext> ctx) { (void)ctx; again(); }];
        else dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            front_ios_present_alert_try(retries - 1, reset_pad, build, on_refused);
        });
        return;
    }
    UIAlertController *ac = build();
    if (reset_pad) dm_gamepad_reset();
    [vc presentViewController:ac animated:YES completion:nil];
    if (!ac.presentingViewController) { if (on_refused) on_refused(); }
}

static void front_ios_present_alert(bool reset_pad, UIAlertController *(^build)(void), void (^on_refused)(void)) {
    dispatch_async(dispatch_get_main_queue(), ^{
        front_ios_present_alert_try(4, reset_pad, build, on_refused);
    });
}

extern void sw_present_in_game_user_selector(uint32_t eligible, uint32_t opened,
                                             int allow_create, int allow_skip,
                                             void *ctx, void (*done)(void *, int));
typedef struct { dispatch_semaphore_t sem; int result; } sw_user_select_wait;
static void sw_user_select_done(void *ctx, int result) {
    sw_user_select_wait *wait = ctx;
    wait->result = result;
    dispatch_semaphore_signal(wait->sem);
}

// The host supplies the eligible accounts and whether the game permits skipping.
int front_user_select(const front_user *users, int count, int allow_create, int allow_skip) {
    if (!g_layer) return FRONT_USER_CANCEL;
    uint32_t eligible = 0, opened = 0;
    for (int i = 0; i < count; i++) if (users[i].slot >= 0 && users[i].slot < DM_USERS) {
        eligible |= 1u << users[i].slot;
        if (users[i].open) opened |= 1u << users[i].slot;
    }
    sw_user_select_wait wait = { dispatch_semaphore_create(0), FRONT_USER_CANCEL };
    sw_present_in_game_user_selector(eligible, opened, allow_create, allow_skip, &wait, sw_user_select_done);
    dispatch_semaphore_wait(wait.sem, DISPATCH_TIME_FOREVER);
    return wait.result;
}

extern void sw_present_in_game_keyboard(
    const char *title, const char *sub, const char *guide, const char *initial,
    int max_chars, char *out, int out_cap, void *ctx, void (*done_cb)(void *ctx, int ok));

typedef struct {
    dispatch_semaphore_t sem;
    int ok;
} sw_kbd_wait_t;

static void sw_kbd_done_cb(void *ctx, int ok) {
    sw_kbd_wait_t *w = (sw_kbd_wait_t *)ctx;
    if (!w) return;
    w->ok = ok;
    dispatch_semaphore_signal(w->sem);
}

// Software keyboard: present Switchitup's lightweight controller + touch on-screen keyboard on the main thread
// while the calling guest thread waits for the result. Never forces the iPadOS system keyboard.
int front_text_input(const char *title, const char *sub, const char *guide, const char *initial, int max_chars, char *out, int out_cap) {
    if (!g_layer || !out || out_cap <= 0) return -1;
    out[0] = '\0';
    sw_kbd_wait_t wait = { .sem = dispatch_semaphore_create(0), .ok = 0 };
    dm_gamepad_reset();
    sw_present_in_game_keyboard(
        title ? title : "",
        sub ? sub : "",
        guide ? guide : "",
        initial ? initial : "",
        max_chars,
        out,
        out_cap,
        &wait,
        sw_kbd_done_cb
    );
    // The guest clock keeps running meanwhile, as on the Switch (hle_swkbd.c).
    dispatch_semaphore_wait(wait.sem, DISPATCH_TIME_FOREVER);
    return wait.ok ? 1 : 0;
}

// Error applet dialog (front.h): a UIAlertController on the main thread while the guest thread waits until dismissed. OK only: an iOS app does not terminate itself, and the
// player can leave a game repeating an error from the app switcher. Resets gamepad/touch inputs and guards presentation transitions/refusals via front_ios_present_alert so it never deadlocks.
int front_message(const char *title, const char *text) {
    if (!g_layer) return -1;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    // stringWithUTF8String: both texts are UTF-8 (hle_err.c validates guest text) and taken as literal data; nil only on invalid UTF-8, shown empty.
    NSString *t = (title ? [NSString stringWithUTF8String:title] : nil) ?: @"", *m = (text ? [NSString stringWithUTF8String:text] : nil) ?: @"";
    __block int shown = 0;
    front_ios_present_alert(true, ^UIAlertController *{
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:t message:m preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) { (void)x; dispatch_semaphore_signal(done); }]];
        shown = 1;
        return ac;
    }, ^{
        shown = 0;
        dispatch_semaphore_signal(done);
    });
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    return shown ? 1 : -1;
}

// Screenshots: the in-game menu's Take Screenshot, or a controller's Capture / Share button, captures the next presented frame asynchronously at the game's cropped presented
// resolution (before screen scaling and without touch/menu overlays; SDR games skip the inverse tone map and PQ HDR games decode to SDR through present_route into BGRA8Unorm).
// Saves directly to the Photos library (add-only permission requested on first use), falling back to DM_ALBUM_DIR (Documents/album/, visible in Files) if Photos is unavailable or denied.
static UIView *g_shot_toast;
static uint64_t g_shot_seq;
static NSString *shot_fallback_dir(void) {
    const char *env = getenv("DM_ALBUM_DIR");
    if (env && *env) return @(env);
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    return docs.length ? [docs stringByAppendingPathComponent:@"album"] : nil;
}
static void shot_flash(void) {
    UIView *host = g_root.view; if (!host) return;
    UIView *f = [[UIView alloc] initWithFrame:host.bounds];
    f.backgroundColor = UIColor.whiteColor; f.alpha = 0.55f; f.userInteractionEnabled = NO;
    f.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [host addSubview:f];
    [UIView animateWithDuration:0.35 animations:^{ f.alpha = 0.0f; } completion:^(BOOL done) { (void)done; [f removeFromSuperview]; }];
}
static void status_toast(NSString *text, NSString *symbol, int flash, int autohide) {
    UIView *host = g_root.view; if (!host) return;
    if (flash) shot_flash();
    [g_shot_toast removeFromSuperview];
    UILabel *label = [UILabel new]; label.text = text; label.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold]; label.textColor = UIColor.whiteColor;
    UIImageView *icon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:symbol]]; icon.tintColor = UIColor.whiteColor;
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[icon, label]]; row.spacing = 8; row.alignment = UIStackViewAlignmentCenter;
    row.translatesAutoresizingMaskIntoConstraints = NO;
    UIView *pill = [UIView new]; pill.backgroundColor = [UIColor colorWithWhite:0 alpha:0.7]; pill.layer.cornerRadius = 20;
    pill.userInteractionEnabled = NO; pill.translatesAutoresizingMaskIntoConstraints = NO;
    [pill addSubview:row]; [host addSubview:pill];
    UILayoutGuide *safe = host.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [row.leadingAnchor constraintEqualToAnchor:pill.leadingAnchor constant:16], [row.trailingAnchor constraintEqualToAnchor:pill.trailingAnchor constant:-16],
        [row.centerYAnchor constraintEqualToAnchor:pill.centerYAnchor], [pill.heightAnchor constraintEqualToConstant:40],
        [pill.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16], [pill.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-16]]];
    g_shot_toast = pill; pill.alpha = 0.0f;
    [UIView animateWithDuration:0.2 animations:^{ pill.alpha = 1.0f; }];
    if (!autohide) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (g_shot_toast != pill) return;
        [UIView animateWithDuration:0.3 animations:^{ pill.alpha = 0.0f; } completion:^(BOOL done) { (void)done; if (g_shot_toast == pill) { [pill removeFromSuperview]; g_shot_toast = nil; } }];
    });
}
static void shot_toast(NSString *text, int flash) { status_toast(text, @"camera.fill", flash, 1); }
static void shot_toast_main(NSString *text, int flash) {
    if ([NSThread isMainThread]) { shot_toast(text, flash); return; }
    dispatch_async(dispatch_get_main_queue(), ^{ shot_toast(text, flash); });
}
static NSString *shot_save_fallback(NSString *tmp) {
    NSFileManager *fm = [NSFileManager new];
    NSString *dir = shot_fallback_dir();
    if (!dir.length || ![fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil]) {
        unlink(tmp.fileSystemRepresentation);
        return nil;
    }
    NSDateFormatter *df = [NSDateFormatter new];
    df.dateFormat = @"yyyy-MM-dd 'at' HH.mm.ss";
    df.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    NSString *stamp = [df stringFromDate:NSDate.date];
    const char *src = tmp.fileSystemRepresentation;
    for (int n = 1; n <= 999; n++) {
        NSString *name = n == 1 ? [NSString stringWithFormat:@"%@.png", stamp] : [NSString stringWithFormat:@"%@-%d.png", stamp, n];
        NSString *dst = [dir stringByAppendingPathComponent:name];
        if (link(src, dst.fileSystemRepresentation) == 0) { unlink(src); return dst; }
        if (errno == EEXIST) continue;
        if (errno == EXDEV) {
            if ([fm copyItemAtPath:tmp toPath:dst error:nil]) { unlink(src); return dst; }
            if ([fm fileExistsAtPath:dst]) continue;
        }
        break;
    }
    unlink(src);
    return nil;
}
static void shot_finish_fallback(NSString *tmp, const char *why, int is_error) {
    NSString *saved = shot_save_fallback(tmp);
    if (saved) LOG("%sfront end: screenshot saved to Files (%s): %s", is_error ? "[RED] " : "", why, saved.fileSystemRepresentation);
    else LOG("[RED] front end: screenshot not saved (%s; fallback write failed)", why);
    shot_toast_main(saved ? @"Screenshot saved to Files" : @"Screenshot not saved", 0);
}
static void shot_import_photos(CGImageRef img) {
    size_t w = CGImageGetWidth(img), h = CGImageGetHeight(img);
    NSString *tmp = [NSTemporaryDirectory() stringByAppendingFormat:@"dm-screenshot-%@.png", NSUUID.UUID.UUIDString];
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)tmp.fileSystemRepresentation, (CFIndex)strlen(tmp.fileSystemRepresentation), false);
    CGImageDestinationRef dst = url ? CGImageDestinationCreateWithURL(url, (__bridge CFStringRef)UTTypePNG.identifier, 1, NULL) : NULL;
    if (dst) CGImageDestinationAddImage(dst, img, NULL);
    BOOL wrote = dst && CGImageDestinationFinalize(dst);
    if (dst) CFRelease(dst); if (url) CFRelease(url);
    if (!wrote) {
        unlink(tmp.fileSystemRepresentation);
        LOG("[RED] front end: screenshot PNG encode failed (%zux%zu)", w, h);
        shot_toast_main(@"Screenshot not saved", 0);
        return;
    }
    // Guard against TCC SIGABRT in custom front ends or harnesses that omit NSPhotoLibraryAddUsageDescription
    id usage = [NSBundle.mainBundle objectForInfoDictionaryKey:@"NSPhotoLibraryAddUsageDescription"];
    if (![usage isKindOfClass:NSString.class] || ![usage length]) {
        shot_finish_fallback(tmp, "NSPhotoLibraryAddUsageDescription missing from Info.plist", 0);
        return;
    }
    void (^commit)(PHAuthorizationStatus) = ^(PHAuthorizationStatus st) {
        if (st != PHAuthorizationStatusAuthorized && st != PHAuthorizationStatusLimited) {
            shot_finish_fallback(tmp, "Photos add permission not granted", 0);
            return;
        }
        [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
            [PHAssetChangeRequest creationRequestForAssetFromImageAtFileURL:[NSURL fileURLWithPath:tmp]];
        } completionHandler:^(BOOL success, NSError *error) {
            if (success) {
                unlink(tmp.fileSystemRepresentation);
                LOG("front end: screenshot saved to Photos (%zux%zu)", w, h);
                shot_toast_main(@"Screenshot saved to Photos", 0);
            } else {
                shot_finish_fallback(tmp, error.localizedDescription.UTF8String ?: "Photos import failed", 1);
            }
        }];
    };
    PHAuthorizationStatus st = [PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelAddOnly];
    if (st == PHAuthorizationStatusNotDetermined) [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelAddOnly handler:commit];
    else commit(st);
}
static void shot_capture_cb(void *cgimage, void *ctx) {
    uint64_t seq = (uint64_t)(uintptr_t)ctx;
    if (!cgimage) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (seq == g_shot_seq) shot_toast(@"Screenshot not saved", 0);
        });
        return;
    }
    CGImageRef img = CGImageRetain((CGImageRef)cgimage);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        shot_import_photos(img);
        CGImageRelease(img);
    });
}
void front_screenshot_take(void) {
    if (![NSThread isMainThread]) { dispatch_async(dispatch_get_main_queue(), ^{ front_screenshot_take(); }); return; }
    if (!g_root || !g_layer || UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    uint64_t seq = ++g_shot_seq;
    shot_toast(@"Saving screenshot…", 1);
    uint64_t cap = dm_gfx_capture_next(shot_capture_cb, (void *)(uintptr_t)seq);
    // Cancel only if no frame presents within 3 s; once grab_capture pops the callback, cancel is a no-op and never races with the Photos permission alert.
    if (cap) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        dm_gfx_capture_cancel(cap);
    });
}

// Clean in-game quit (GameMenu.swift): when a game holds Horizon's exit lock (nn::oe::EnterExitRequestHandlingSection),
// deliver AppletMessage 4 (ExitRequest) and wait up to Horizon's 15 s timeout for LeaveExitRequestHandlingSection so
// buffered saves are written and committed (The Wolf Among Us Remastered, GitHub issue #4317; KINGDOM HEARTS II FINAL MIX, #4008).
// Then flush any newly committed cloud saves and run dm_host_shutdown() for a clean pipeline archive, session event and exit.
// ---- FlekDeck / LiveContainer supported guest self-restart ----
// In single-app mode inside FlekDeck / LiveContainer, LCSharedUtils is loaded in-process and exposes
// +[LCSharedUtils launchToGuestAppWithURL:], which writes selected/selectedContainer and uses
// LSApplicationWorkspace to cold-relaunch FlekDeck straight back into Switchitup's Home Screen as this
// process exits. In multitask window mode (NSUserDefaults.isLiveProcess == YES), lcMainBundle is the
// LiveProcess .appex extension rather than the host app, so we fall back to a clean exit.
static NSString *sw_autolaunch_marker_path(void) {
    NSArray<NSString *> *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    NSString *dir = docs.firstObject;
    return dir.length ? [dir stringByAppendingPathComponent:@".sw_autolaunch.txt"] : nil;
}

void sw_set_pending_autolaunch_title_id(const char *title_id) {
    NSString *path = sw_autolaunch_marker_path();
    if (!path) return;
    if (!title_id || !title_id[0]) {
        [NSFileManager.defaultManager removeItemAtPath:path error:nil];
        return;
    }
    NSString *body = [NSString stringWithFormat:@"%s\n%.0f\n", title_id, [NSDate date].timeIntervalSince1970];
    [body writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

int sw_consume_pending_autolaunch_title_id(char *out, size_t cap) {
    if (out && cap) out[0] = '\0';
    NSString *path = sw_autolaunch_marker_path();
    if (!path || ![NSFileManager.defaultManager fileExistsAtPath:path]) return 0;
    NSString *body = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    // Always remove immediately so a failed launch can never loop.
    [NSFileManager.defaultManager removeItemAtPath:path error:nil];
    if (!body.length) return 0;
    NSArray<NSString *> *lines = [body componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet];
    if (lines.count < 2) return 0;
    NSString *tid = [lines[0] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    double ts = [lines[1] doubleValue];
    double age = [NSDate date].timeIntervalSince1970 - ts;
    // Shutdown can spend up to ~10 s writing the pipeline archive, and FlekDeck's cold relaunch adds more,
    // so allow two minutes. The marker is deleted on the first read either way.
    if (!tid.length || age < -5.0 || age > 120.0) return 0;
    if (out && cap) strlcpy(out, tid.UTF8String, cap);
    return 1;
}

static NSURL *sw_flekdeck_relaunch_url(NSString **outBundleName, NSString **outContainerName) {
    Class lcShared = NSClassFromString(@"LCSharedUtils");
    if (!lcShared) return nil;
    SEL launchURLSel = NSSelectorFromString(@"launchToGuestAppWithURL:");
    SEL findBundleSel = NSSelectorFromString(@"findBundleWithBundleId:isSharedAppOut:");
    if (![lcShared respondsToSelector:launchURLSel] || ![lcShared respondsToSelector:findBundleSel]) return nil;

    // Multitask LiveProcess windows cannot self-relaunch via LSApplicationWorkspace (lcMainBundle is .appex).
    SEL isLiveSel = NSSelectorFromString(@"isLiveProcess");
    if ([NSUserDefaults respondsToSelector:isLiveSel]) {
        bool (*isLiveFn)(id, SEL) = (bool (*)(id, SEL))[NSUserDefaults methodForSelector:isLiveSel];
        if (isLiveFn(NSUserDefaults.class, isLiveSel)) return nil;
    }

    SEL mainBundleSel = NSSelectorFromString(@"lcMainBundle");
    if (![NSUserDefaults respondsToSelector:mainBundleSel]) return nil;
    NSBundle *(*mainBundleFn)(id, SEL) = (NSBundle *(*)(id, SEL))[NSUserDefaults methodForSelector:mainBundleSel];
    NSBundle *hostBundle = mainBundleFn(NSUserDefaults.class, mainBundleSel);
    if (!hostBundle.bundleIdentifier.length) return nil;

    NSString *bundleName = NSBundle.mainBundle.bundlePath.lastPathComponent;
    if (!bundleName.length) return nil;

    bool isShared = false;
    NSBundle *(*findBundleFn)(id, SEL, NSString *, bool *) =
        (NSBundle *(*)(id, SEL, NSString *, bool *))[lcShared methodForSelector:findBundleSel];
    if (!findBundleFn(lcShared, findBundleSel, bundleName, &isShared)) return nil;

    // FlekDeck identifies the running guest's container as the last component of HOME
    // (TweakLoader/UIKit+GuestHooks.m: getenv("HOME").lastPathComponent), for private, shared and
    // bookmarked containers alike. Always pass it: without container-folder-name, FlekDeck falls back
    // to the app's default container, which may not be the one this session is using.
    // If the container cannot be identified, do not relaunch rather than open a different container.
    NSString *containerName = nil;
    const char *homeEnv = getenv("HOME");
    if (homeEnv && homeEnv[0]) {
        NSString *homePath = [@(homeEnv) stringByStandardizingPath];
        containerName = homePath.lastPathComponent;
    }
    if (!containerName.length || [containerName isEqualToString:@"/"]) return nil;

    NSString *scheme = @"flekdeck";
    SEL schemeSel = NSSelectorFromString(@"lcAppUrlScheme");
    if ([NSUserDefaults respondsToSelector:schemeSel]) {
        NSString *(*schemeFn)(id, SEL) = (NSString *(*)(id, SEL))[NSUserDefaults methodForSelector:schemeSel];
        NSString *resolved = schemeFn(NSUserDefaults.class, schemeSel);
        if (resolved.length) scheme = resolved;
    }

    NSURLComponents *comps = [NSURLComponents new];
    comps.scheme = scheme;
    comps.host = @"livecontainer-launch";
    NSMutableArray<NSURLQueryItem *> *items = [NSMutableArray arrayWithObject:
        [NSURLQueryItem queryItemWithName:@"bundle-name" value:bundleName]];
    if (containerName.length) {
        [items addObject:[NSURLQueryItem queryItemWithName:@"container-folder-name" value:containerName]];
    }
    comps.queryItems = items;
    if (!comps.URL) return nil;
    if (outBundleName) *outBundleName = bundleName;
    if (outContainerName) *outContainerName = containerName;
    return comps.URL;
}

bool sw_can_relaunch_app(void) {
    return sw_flekdeck_relaunch_url(NULL, NULL) != nil;
}

static void sw_relaunch_then_exit(void *arg) {
    (void)arg;
    [NSUserDefaults.standardUserDefaults synchronize];
    NSString *bundleName = nil;
    NSString *containerName = nil;
    NSURL *url = sw_flekdeck_relaunch_url(&bundleName, &containerName);
    if (!url) {
        sw_set_pending_autolaunch_title_id(NULL);
        return;
    }
    __block BOOL launched = NO;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_main_queue(), ^{
        // Persist selected/selectedContainer via cfprefsd before LSApplicationWorkspace sends SIGKILL.
        SEL lcDefaultsSel = NSSelectorFromString(@"lcUserDefaults");
        if ([NSUserDefaults respondsToSelector:lcDefaultsSel]) {
            NSUserDefaults *(*defaultsFn)(id, SEL) = (NSUserDefaults *(*)(id, SEL))[NSUserDefaults methodForSelector:lcDefaultsSel];
            NSUserDefaults *lcDefaults = defaultsFn(NSUserDefaults.class, lcDefaultsSel);
            if (lcDefaults && bundleName.length) {
                [lcDefaults setObject:bundleName forKey:@"selected"];
                if (containerName.length) [lcDefaults setObject:containerName forKey:@"selectedContainer"];
                [lcDefaults synchronize];
            }
        }
        Class lcShared = NSClassFromString(@"LCSharedUtils");
        SEL launchURLSel = NSSelectorFromString(@"launchToGuestAppWithURL:");
        if (lcShared && [lcShared respondsToSelector:launchURLSel]) {
            BOOL (*launchFn)(id, SEL, NSURL *) = (BOOL (*)(id, SEL, NSURL *))[lcShared methodForSelector:launchURLSel];
            launched = launchFn(lcShared, launchURLSel, url);
        }
        if (!launched) {
            [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
            launched = YES;
        }
        LOG("front end: FlekDeck relaunch requested (%s) -> %d", url.absoluteString.UTF8String, (int)launched);
        dispatch_semaphore_signal(sem);
    });
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8ull * NSEC_PER_SEC))))
        LOG("front end: FlekDeck relaunch request did not run on the main queue within 8 s");
    if (launched) {
        // Give FlekDeck/SpringBoard up to 6 s to reopen and terminate this process cleanly.
        for (int i = 0; i < 120; i++) usleep(50 * 1000);
        LOG("front end: FlekDeck relaunch did not end this process within 6 s; exiting cleanly");
    }
    sw_set_pending_autolaunch_title_id(NULL);
}

static _Atomic int g_quit_started;
static _Atomic int g_quit_finishing;
static _Atomic int g_quit_relaunch;
static _Atomic uint64_t g_quit_gen;
static _Atomic uint64_t g_quit_timeout_ns = 15ull * NSEC_PER_SEC;
static void ios_quit_finish(uint64_t gen) {
    if (atomic_load(&g_quit_gen) != gen || atomic_exchange(&g_quit_finishing, 1)) return;
    int do_relaunch = atomic_load(&g_quit_relaunch);
    dm_audren_pause(1);
    dm_audio_pause(1);
    guest_clock_freeze_for(1, 1);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        if (!save_sync_flush(4000))
            LOG("front end: the save did not reach the cloud before quitting; it goes at the next start");
        if (do_relaunch) {
            dm_host_shutdown_then("close software", sw_relaunch_then_exit, NULL);
        } else {
            dm_host_shutdown("in-game quit");
        }
    });
}
// Called on the guest thread from LeaveExitRequestHandlingSection once depth returns to 0 after message 4.
// Never returns to the guest: matches front_mac.m quit_after_unlock so the guest cannot start a second teardown
// while the background queue flushes cloud saves and shuts the host down.
static _Noreturn void ios_quit_after_unlock(void) {
    ios_quit_finish(atomic_load(&g_quit_gen));
    for (;;) pause();
}
void front_ios_quit_reset_for_test(uint64_t timeout_ns) {
    atomic_fetch_add(&g_quit_gen, 1);
    atomic_store(&g_quit_started, 0);
    atomic_store(&g_quit_finishing, 0);
    atomic_store(&g_quit_relaunch, 0);
    atomic_store(&g_quit_timeout_ns, timeout_ns ? timeout_ns : 15ull * NSEC_PER_SEC);
}
static void front_ios_quit_impl(bool relaunch) {
    if (![NSThread isMainThread]) { dispatch_async(dispatch_get_main_queue(), ^{ front_ios_quit_impl(relaunch); }); return; }
    if (!g_layer) return;
    if (atomic_exchange(&g_quit_started, 1)) return;
    atomic_store(&g_quit_relaunch, (relaunch && sw_can_relaunch_app()) ? 1 : 0);
    uint64_t gen = atomic_load(&g_quit_gen);
    dm_gamepad_cancel_prompt();
    dm_gamepad_reset();
    if (!dm_oe_request_exit(ios_quit_after_unlock)) {
        status_toast(relaunch ? @"Closing software…" : @"Quitting…", @"rectangle.portrait.and.arrow.right", 0, 0);
        ios_quit_finish(gen);
        return;
    }
    status_toast(relaunch ? @"Saving and closing software…" : @"Saving and quitting…", @"rectangle.portrait.and.arrow.right", 0, 0);
    uint64_t wait_ns = atomic_load(&g_quit_timeout_ns);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)wait_ns),
                   dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        if (atomic_load(&g_quit_gen) != gen || atomic_load(&g_quit_finishing)) return;
        LOG("[RED] oe: the game did not leave the exit request handling section within %.1f s of message 4: quitting anyway, as Horizon ends it",
            wait_ns / 1e9);
        ios_quit_finish(gen);
    });
}
void front_ios_quit(void) {
    front_ios_quit_impl(false);
}
void front_ios_close_game(void) {
    front_ios_quit_impl(true);
}

// Cleanly close the active (running or suspended) game and automatically return to the Switchitup
// Home Screen via FlekDeck self-restart when available (falling back to a clean exit otherwise).
void sw_close_active_game(void) {
    if (![NSThread isMainThread]) { dispatch_async(dispatch_get_main_queue(), ^{ sw_close_active_game(); }); return; }
    [NSUserDefaults.standardUserDefaults synchronize];
    if (!g_layer) return;
    if (!sw_game_is_suspended()) {
        front_ios_close_game();
        return;
    }
    if (atomic_exchange(&g_quit_started, 1)) return;
    dm_gamepad_reset();
    dm_gamepad_inactive();
    dm_audren_pause(1);
    dm_audio_pause(1);
    dm_audio_suspend(1);
    guest_clock_freeze_for(1, 1);
    bool relaunch = sw_can_relaunch_app();
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        save_sync_flush(3000);
        if (relaunch) {
            dm_host_shutdown_then("close suspended software", sw_relaunch_then_exit, NULL);
        } else {
            dm_host_shutdown("close suspended software");
        }
        _exit(0);
    });
}

// Cleanly flush saves and terminate Switchitup, working from both Home Menu (no game loaded)
// and while a game is suspended or running (including inside FlekDeck / LiveContainer).
void sw_shutdown_app(void) {
    if (![NSThread isMainThread]) { dispatch_async(dispatch_get_main_queue(), ^{ sw_shutdown_app(); }); return; }
    [NSUserDefaults.standardUserDefaults synchronize];
    sw_set_pending_autolaunch_title_id(NULL);
    if (g_layer && !sw_game_is_suspended()) {
        front_ios_quit();
        return;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        save_sync_flush(3000);
        if (g_layer) {
            dm_host_shutdown("power menu shutdown");
        } else {
            dm_session_events_end_quit();
        }
        _exit(0);
    });
}

// Cleanly suspend the running game, flush cloud saves, and return to the Switchitup Home Menu without crashing.
// Unlike front_ios_quit() (which calls _exit(0)), this keeps the process alive and safe inside FlekDeck/LiveContainer.
static int g_audio_bg, g_audio_intr;
void front_ios_audio_session(void);
static void front_ios_audio_apply(void);

void front_ios_return_to_menu(void) {
    if (![NSThread isMainThread]) { dispatch_async(dispatch_get_main_queue(), ^{ front_ios_return_to_menu(); }); return; }
    if (!g_root || !g_root.game) return;
    if (sw_game_is_suspended()) return;
    dm_gamepad_cancel_prompt();
#ifdef SWITCHITUP_DIAGNOSTIC
    switch_perf_reset();
#endif
    sw_set_game_suspended(1);
    dm_gamepad_reset();
    dm_gamepad_inactive();
    dm_movie_active(0);
    dm_focus_set(2);
    dm_focus_set(3);
    // True console suspend: pause both audio renderer and audio output (no silent sink burning CPU, zero audio leak).
    dm_audren_pause(1);
    dm_audio_pause(1);
    g_audio_bg = 1;
    front_ios_audio_apply();
    [AVAudioSession.sharedInstance setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:nil];
    guest_clock_freeze_for(1, 1);
    // Drain GPU & park render threads first, then immediately trim reclaimable Metal caches/heaps/textures.
    dm_gfx_suspend(1);
    dm_gfx_suspend_memtrim();
    dm_guest_qos_suspend(1);   // guest threads still running until they block drop to utility QoS: the home UI keeps the fast cores
    g_root.game.hidden = YES;
    g_root.pad.hidden = YES;
    g_root.fps.hidden = YES;
    if (g_metrics) g_metrics.hidden = YES;
    if (g_bg_bar_box) g_bg_bar_box.hidden = YES;
    UIApplication.sharedApplication.idleTimerDisabled = NO;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        save_sync_flush(5000);
    });
    dm_show_launcher((__bridge void *)g_root, front_ios_resume_game);
}

// Resume a suspended game after the Switchitup UI has been completely dismissed & released (zero UI overhead during play).
void front_ios_resume_game(void) {
    if (![NSThread isMainThread]) { dispatch_async(dispatch_get_main_queue(), ^{ front_ios_resume_game(); }); return; }
    if (!g_root) return;
    if (!g_root.game) {
        [g_root startGame];
        return;
    }
    if (!sw_game_is_suspended()) return;
#ifdef SWITCHITUP_DIAGNOSTIC
    switch_perf_reset();
#endif
    sw_set_game_suspended(0);
    // Apply any live settings updated while on the Home/Settings screens
    const char *op = getenv("DM_OPMODE"); if (op) dm_setting_live("DM_OPMODE", op);
    const char *fh = getenv("DM_FPS_HOLD"); if (fh) dm_setting_live("DM_FPS_HOLD", fh);
    const char *tc = getenv("DM_THERMAL_CAP"); if (tc) dm_setting_live("DM_THERMAL_CAP", tc);
    const char *am = getenv("DM_AUDIO_MUTE"); if (am) dm_setting_live("DM_AUDIO_MUTE", am);
    const char *sf = getenv("DM_SHOW_FPS"); if (sf) dm_setting_live("DM_SHOW_FPS", sf);
    const char *rb = getenv("DM_RUMBLE"); if (rb) dm_setting_live("DM_RUMBLE", rb);
    const char *th = getenv("DM_TOUCH_HAPTICS"); if (th) dm_setting_live("DM_TOUCH_HAPTICS", th);
    const char *tcm = getenv("DM_TOUCH_CONTROLS"); if (tcm) dm_setting_live("DM_TOUCH_CONTROLS", tcm);
    const char *rl = getenv("DM_RAM_LIMIT_MB"); dm_setting_live("DM_RAM_LIMIT_MB", rl ? rl : "");
    const char *rt = getenv("DM_ROTATION"); if (rt) dm_setting_live("DM_ROTATION", rt);
    g_root.game.hidden = NO;
    g_root.pad.hidden = NO;
    dm_guest_qos_suspend(0);   // guest threads restore their usual QoS at their next SVC
    dm_gfx_suspend(0);
    guest_clock_freeze_for(1, 0);
    front_ios_audio_session();
    g_audio_bg = 0;
    front_ios_audio_apply();
    dm_audio_pause(0);
    dm_audren_pause(0);
    dm_focus_set(2);
    dm_focus_set(1);
    dm_movie_active(1);
    dm_gamepad_active();
    sw_gamepad_reattach_listeners();
    // Re-attach once more on the next main-queue turn in case SwiftUI's .onDisappear detached SwitchitupPadNavigator after resume.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!sw_game_is_suspended()) sw_gamepad_reattach_listeners();
    });
    front_ios_metrics_refresh();
    front_ios_bg_bar_refresh();
    UIApplication.sharedApplication.idleTimerDisabled = YES;
}

// Save write failed (most likely the phone's storage is full): show a notice on the main thread without blocking the game. hle_fs.c calls this when a save transaction is refused or a mount has to fall back to read-only;
// the iOS front end used not to implement it, so there was only a log line and the player never learned that progress was not being saved
void front_save_failed(int err) {
    LOG("front end: save data write failed errno=%d, telling the player", err);
    front_ios_present_alert(false, ^UIAlertController *{
        NSString *m = err == ENOSPC ? @"Storage is full, so progress was not saved. Free up space and save again."
                                    : [NSString stringWithFormat:@"Saving failed (errno %d); progress was not saved.", err];
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Save failed" message:m preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        return a;
    }, ^{
        LOG("[RED] front end: no window for the save-failure alert errno=%d", err);
    });
}

// Audio session: the frames RemoteIO asks for in each callback follow the I/O buffer duration, about 21 ms by default on iOS (1024 frames at 48 kHz). The game keeps only 4 blocks × 5 ms = 20 ms in flight,
// so every callback came up 1.3 ms short and was zero-filled, about 47 gaps per second (crackling; reproducible on the Mac by forcing 1024-frame callbacks: 1999 underruns in 2000 callbacks). Ask for 5 ms and the system picks the nearest it supports;
// the category is Playback, as a game's or media app's: the ring / silent switch does not mute it (the default SoloAmbient follows the switch, which silenced the game whenever the phone was on silent) and it still interrupts other apps' audio.
// Set once at boot and again on return to the foreground (the system may reset it after an interruption)
static int g_session_off;   // the last activation failed (another app or a call still held the session): tried again when the app becomes active
// Default to stereo (2 channels, clamped to the route's maximum on mono routes): unlike macOS, iOS has no HDMI speaker-layout setting or API
// (AVAudioSession.supportedOutputChannelLayouts is empty for HDMI), and many USB-C HDMI adapters and TVs advertise 6-8 channels in EDID while only playing 2-ch LPCM.
// Set DM_AUDIO_CHANNELS=6 (or 0 / auto) for 5.1 on routes with maximumOutputNumberOfChannels >= 6. Asked at activation and on each route change (front_ios_audio_watch),
// including an explicit 2-channel request when an HDMI route opens at 6 channels on its own (GitHub issue #3826)
static void front_ios_audio_channels(AVAudioSession *s) {
    NSError *e = nil;
    NSInteger most = s.maximumOutputNumberOfChannels;
    const char *env = getenv("DM_AUDIO_CHANNELS");
    dm_ios_audio_channel_plan plan = dm_ios_audio_channel_plan_for(most, s.outputNumberOfChannels, s.preferredOutputNumberOfChannels, env);
    if (plan.invalid_env)
        LOG("audio session: ignoring invalid DM_AUDIO_CHANNELS=\"%s\"; using stereo (expected 2, 6, 0, or auto)", env);
    if (plan.capped)
        LOG("audio session: output channels capped to 2 (%s)", plan.from_env ? "DM_AUDIO_CHANNELS" : "iOS default; set DM_AUDIO_CHANNELS=6 for 5.1");
    if (plan.set_preferred && ![s setPreferredOutputNumberOfChannels:plan.want error:&e])
        LOG("[RED] audio session: %ld output channels could not be set: %s", (long)plan.want, e.localizedDescription.UTF8String);
    LOG("audio session: route %s, output channels %ld (route maximum %ld)", s.currentRoute.outputs.firstObject.portType.UTF8String ?: "(none)", (long)s.outputNumberOfChannels, (long)most);
}
void front_ios_audio_session(void) {
    AVAudioSession *s = AVAudioSession.sharedInstance; NSError *e = nil;
    // Mix with other apps while muted so music or podcasts keep playing; otherwise keep exclusive Playback so the ring/silent switch does not mute the game.
    AVAudioSessionCategoryOptions opts = dm_audio_muted() ? AVAudioSessionCategoryOptionMixWithOthers : 0;
    if (![s setCategory:AVAudioSessionCategoryPlayback withOptions:opts error:&e]) LOG("[RED] audio session category could not be set: %s", e.localizedDescription.UTF8String);
    [s setPreferredSampleRate:48000 error:nil];
    if (![s setPreferredIOBufferDuration:0.005 error:&e]) LOG("[RED] audio session I/O buffer duration could not be set: %s", e.localizedDescription.UTF8String);
    g_session_off = ![s setActive:YES error:&e];
    if (g_session_off) LOG("[RED] audio session activation failed: %s", e.localizedDescription.UTF8String);
    LOG("audio session: sample rate %.0f Hz, I/O buffer %.2f ms (asked for 5 ms)", s.sampleRate, s.IOBufferDuration * 1000);
    front_ios_audio_channels(s);
}
// The channels the route takes now (hle_audio.c decides the output from it: six only when the session has six)
int dm_ios_output_channels(void) { return (int)AVAudioSession.sharedInstance.outputNumberOfChannels; }

// Real audio output is suspended (the silent sink paces the game) while the app is in the background or another audio session has interrupted ours (Siri, an alarm, a call).
// Without the interruption observer the AudioUnits stayed "started" while iOS no longer called them, and a game waiting for its buffers back lost its sound until restart.
// All of this runs on the main queue, like the scene callbacks
// g_audio_bg, g_audio_intr declared above
static void front_ios_audio_apply(void) { dm_audio_suspend(g_audio_bg || g_audio_intr); }
static void front_ios_audio_mute_changed(void) { if (!g_audio_bg && !g_audio_intr) front_ios_audio_session(); }
static BOOL front_ios_same_outputs(NSArray<AVAudioSessionPortDescription *> *previous, NSArray<AVAudioSessionPortDescription *> *current) {
    if (previous.count != current.count) return NO;
    for (NSUInteger i = 0; i < current.count; i++) {
        AVAudioSessionPortDescription *a = previous[i], *b = current[i];
        if (![a.UID isEqualToString:b.UID] || ![a.portType isEqualToString:b.portType]) return NO;
    }
    return YES;
}
static void front_ios_audio_watch(void) {
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserverForName:AVAudioSessionInterruptionNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        NSUInteger type = [n.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue], reason = [n.userInfo[AVAudioSessionInterruptionReasonKey] unsignedIntegerValue];
        if (type == AVAudioSessionInterruptionTypeBegan) { LOG("audio session: interrupted (reason %lu)", (unsigned long)reason); g_audio_intr = 1; }
        else {
            LOG("audio session: interruption ended"); g_audio_intr = 0;
            if (!g_audio_bg) front_ios_audio_session();
        }
        front_ios_audio_apply();
    }];
    // Reapply the channel preference first. A changed output can also interrupt callbacks at the same channel count.
    [nc addObserverForName:AVAudioSessionRouteChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        NSUInteger reason = [n.userInfo[AVAudioSessionRouteChangeReasonKey] unsignedIntegerValue];
        AVAudioSession *session = AVAudioSession.sharedInstance;
        AVAudioSessionRouteDescription *previous = n.userInfo[AVAudioSessionRouteChangePreviousRouteKey];
        BOOL moved = previous ? !front_ios_same_outputs(previous.outputs, session.currentRoute.outputs)
                              : reason != AVAudioSessionRouteChangeReasonCategoryChange;
        if (!moved && reason == AVAudioSessionRouteChangeReasonCategoryChange) return;
        int old_channels = dm_audio_route();
        front_ios_audio_channels(session);
        if (moved || (session.outputNumberOfChannels >= 6 ? 6 : 2) != old_channels) {
            LOG("audio session: output route changed (reason %lu)", (unsigned long)reason);
            dm_audio_route_changed();
        }
    }];
    [nc addObserverForName:AVAudioSessionMediaServicesWereResetNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        (void)n; LOG("audio session: the media services were reset; setting the session and the outputs up again");
        front_ios_audio_session(); dm_audio_reset();
    }];
}

// Scene lifecycle (called by SceneDelegate in main.m): 0 resign active, 1 enter background, 2 return to foreground, 3 become active.
// The screen stays on while the game is active: only touches reset the idle timer, so with a controller (or during a cutscene) the screen dimmed and locked mid-game
// Cloud saves (save_sync.h): what the game committed goes out before iOS suspends the app, without the sender's quiet wait. iOS gives a background task about half a minute
static void save_sync_background(void) {
    UIApplication *app = UIApplication.sharedApplication;
    __block UIBackgroundTaskIdentifier task = UIBackgroundTaskInvalid;
    void (^end)(void) = ^{ if (task != UIBackgroundTaskInvalid) { [app endBackgroundTask:task]; task = UIBackgroundTaskInvalid; } };   // on the main queue, as the expiry handler runs
    task = [app beginBackgroundTaskWithName:@"cloud save" expirationHandler:end];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        if (!save_sync_flush(20000)) LOG("front end: the save did not reach the cloud before the app was suspended; it goes after the next save or at the next start");
        dispatch_async(dispatch_get_main_queue(), end);
    });
}

void front_ios_focus_event(int ev) {
#ifdef SWITCHITUP_DIAGNOSTIC
    switch_perf_reset();
#endif
    if (!g_layer || sw_game_is_suspended()) return;
    switch (ev) {
        case 0: dm_movie_active(0); dm_gamepad_inactive(); dm_focus_set(2); break;
        case 1:
            UIApplication.sharedApplication.idleTimerDisabled = NO;
            dm_focus_set(3);
            g_audio_bg = 1;
            front_ios_audio_apply();
            guest_clock_freeze_for(1, 1);
            save_sync_background();
            dm_gfx_suspend(1);
            break;
        case 2: dm_gfx_suspend(0); guest_clock_freeze_for(1, 0); front_ios_audio_session(); g_audio_bg = 0; front_ios_audio_apply(); dm_focus_set(2); break;
        case 3:   // Becoming active again also ends an interruption whose "ended" never came (not every one sends it), and retries a session that would not activate on the way back
            UIApplication.sharedApplication.idleTimerDisabled = YES;
            if (g_audio_intr) { LOG("audio session: active again with no interruption-ended notice; resuming"); g_audio_intr = 0; g_session_off = 1; }
            if (g_session_off) front_ios_audio_session();
            front_ios_audio_apply(); dm_gamepad_active(); sw_gamepad_reattach_listeners(); dm_focus_set(1); dm_movie_active(1);
            dm_prewarm_upload_schedule();
            break;
    }
}
