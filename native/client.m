// The Mac in front of you: shows the remote screen and sends mouse and keys.
#import <Cocoa/Cocoa.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <ApplicationServices/ApplicationServices.h>
#include "rd.h"

static rd_input_cb g_send;
static NSWindow *g_window;
static AVSampleBufferDisplayLayer *g_layer;
static CMVideoFormatDescriptionRef g_fmt;   // only touched on the network thread
static CGSize g_video = {1280, 800};
static CFMachPortRef g_tap;
static BOOL g_capture = YES;                // keys, ⌘Tab included, go to the remote Mac
static BOOL g_swallow_r;                    // the R of ⌃⌥⌘R
static volatile int g_want_key;
static NSString *g_status = @"Подключение…";

static void send_ev(rd_event *ev) {
    if (g_send) g_send((const uint8_t *)ev);
}

static void send_type(uint8_t type) {
    rd_event ev = {0};
    ev.type = type;
    send_ev(&ev);
}

static void update_title(void) {
    NSString *keys = g_capture ? @"клавиатура у удалённого Mac" : @"клавиатура у этого Mac";
    g_window.title = [NSString stringWithFormat:@"Remote Desk: %@ · %@ (⌃⌥⌘R)", g_status, keys];
}

// Private, but what remote desktop apps use: without it this Mac acts on ⌘Tab, ⌃Space and other
// system shortcuts itself before the event tap sees them. The setting dies with the process.
extern int CGSMainConnectionID(void);
extern CGError CGSSetGlobalHotKeyOperatingMode(int conn, int mode);   // 0 on, 1 off

static void update_hotkeys(void) {
    static int mode = -1;
    int want = (g_capture && [NSApp isActive] && g_window.isKeyWindow) ? 1 : 0;
    if (want == mode) return;
    mode = want;
    CGSSetGlobalHotKeyOperatingMode(CGSMainConnectionID(), want);
}

static void set_capture(BOOL on) {
    if (g_capture == on) return;
    g_capture = on;
    if (!on) send_type(RD_EV_RELEASE_ALL);
    update_hotkeys();
    update_title();
}

// ---- Keyboard: an event tap, so system shortcuts reach the remote Mac too ----

static uint64_t mod_mask(int64_t code) {
    switch (code) {
    case 55: return 0x08;     // left command (device-dependent bits)
    case 54: return 0x10;     // right command
    case 56: return 0x02;     // left shift
    case 60: return 0x04;     // right shift
    case 58: return 0x20;     // left option
    case 61: return 0x40;     // right option
    case 59: return 0x01;     // left control
    case 62: return 0x2000;   // right control
    case 63: return kCGEventFlagMaskSecondaryFn;
    }
    return 0;
}

static BOOL ours(void) {
    return [NSApp isActive] && g_window.isKeyWindow;
}

static BOOL forward_key(CGEventType type, int64_t code, CGEventFlags fl, BOOL repeat) {
    const CGEventFlags hot = kCGEventFlagMaskControl | kCGEventFlagMaskAlternate | kCGEventFlagMaskCommand;
    if (type == kCGEventKeyDown && code == 15 && (fl & hot) == hot) {
        g_swallow_r = YES;
        set_capture(!g_capture);
        return YES;
    }
    if (type == kCGEventKeyUp && code == 15 && g_swallow_r) {
        g_swallow_r = NO;
        return YES;
    }
    if (!g_capture) return NO;

    rd_event ev = {0};
    ev.type = RD_EV_KEY;
    ev.keycode = (uint16_t)code;
    ev.flags = fl;
    if (type == kCGEventKeyDown) {
        ev.down = 1;
        ev.clicks = repeat ? 1 : 0;
    } else if (type == kCGEventFlagsChanged) {
        if (code == 57) {   // caps lock toggles: press and release
            ev.down = 1;
            send_ev(&ev);
            ev.down = 0;
            send_ev(&ev);
            return YES;
        }
        uint64_t m = mod_mask(code);
        if (!m) return YES;
        ev.down = (fl & m) != 0;
    }
    send_ev(&ev);
    return YES;
}

static CGEventRef tap_cb(CGEventTapProxy proxy, CGEventType type, CGEventRef e, void *ref) {
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        if (g_tap) CGEventTapEnable(g_tap, true);
        return e;
    }
    if (!ours()) return e;
    int64_t code = CGEventGetIntegerValueField(e, kCGKeyboardEventKeycode);
    BOOL repeat = CGEventGetIntegerValueField(e, kCGKeyboardEventAutorepeat) != 0;
    return forward_key(type, code, CGEventGetFlags(e), repeat) ? NULL : e;
}

static void make_tap(void) {
    if (g_tap) return;
    if (!AXIsProcessTrusted()) {
        // Ask once, then wait for the person to allow it in System Settings.
        static BOOL asked;
        if (!asked) {
            asked = YES;
            NSDictionary *o = @{(__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES};
            AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)o);
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ make_tap(); });
        return;
    }
    CGEventMask mask = CGEventMaskBit(kCGEventKeyDown) | CGEventMaskBit(kCGEventKeyUp) |
                       CGEventMaskBit(kCGEventFlagsChanged);
    g_tap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault, mask, tap_cb, NULL);
    if (!g_tap) return;
    CFRunLoopSourceRef src = CFMachPortCreateRunLoopSource(NULL, g_tap, 0);
    CFRunLoopAddSource(CFRunLoopGetMain(), src, kCFRunLoopCommonModes);
    CFRelease(src);
    CGEventTapEnable(g_tap, true);
}

// ---- The view ----

static uint8_t cg_phase(NSEventPhase p) {
    if (p & NSEventPhaseMayBegin) return 128;
    if (p & NSEventPhaseBegan) return 1;
    if (p & NSEventPhaseChanged) return 2;
    if (p & NSEventPhaseEnded) return 4;
    if (p & NSEventPhaseCancelled) return 8;
    return 0;
}

static uint8_t cg_momentum(NSEventPhase p) {
    if (p & NSEventPhaseBegan) return 1;
    if (p & NSEventPhaseChanged) return 2;
    if (p & (NSEventPhaseEnded | NSEventPhaseCancelled)) return 3;
    return 0;
}

@interface RDView : NSView
@end

@implementation RDView {
    NSTrackingArea *_area;
}

- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }

- (void)updateTrackingAreas {
    if (_area) [self removeTrackingArea:_area];
    _area = [[NSTrackingArea alloc] initWithRect:NSZeroRect
                                         options:NSTrackingMouseMoved | NSTrackingActiveInKeyWindow |
                                                 NSTrackingInVisibleRect
                                           owner:self
                                        userInfo:nil];
    [self addTrackingArea:_area];
    [super updateTrackingAreas];
}

// Where the picture is inside the view (aspect fit), and the event's place in it, 0..1 from the top left.
- (NSPoint)norm:(NSEvent *)e {
    NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
    NSRect b = self.bounds;
    CGFloat s = MIN(b.size.width / g_video.width, b.size.height / g_video.height);
    CGFloat w = g_video.width * s, h = g_video.height * s;
    CGFloat x0 = (b.size.width - w) / 2, y0 = (b.size.height - h) / 2;
    return NSMakePoint((p.x - x0) / w, 1 - (p.y - y0) / h);
}

static void held(rd_event *ev) {
    ev->keycode = (uint16_t)[NSEvent pressedMouseButtons];
    ev->flags = (uint64_t)[NSEvent modifierFlags] & NSEventModifierFlagDeviceIndependentFlagsMask;
}

- (void)move:(NSEvent *)e {
    NSPoint p = [self norm:e];
    rd_event ev = {0};
    ev.type = RD_EV_MOVE;
    held(&ev);
    ev.x = p.x;
    ev.y = p.y;
    send_ev(&ev);
}

- (void)button:(NSEvent *)e down:(int)down {
    NSPoint p = [self norm:e];
    rd_event ev = {0};
    ev.type = RD_EV_BUTTON;
    held(&ev);
    ev.x = p.x;
    ev.y = p.y;
    ev.button = (uint8_t)MIN(e.buttonNumber, 31);
    ev.down = (uint8_t)down;
    ev.clicks = (uint8_t)MIN(e.clickCount, 255);
    send_ev(&ev);
}

- (void)mouseMoved:(NSEvent *)e { [self move:e]; }
- (void)mouseDragged:(NSEvent *)e { [self move:e]; }
- (void)rightMouseDragged:(NSEvent *)e { [self move:e]; }
- (void)otherMouseDragged:(NSEvent *)e { [self move:e]; }
- (void)mouseDown:(NSEvent *)e { [self button:e down:1]; }
- (void)mouseUp:(NSEvent *)e { [self button:e down:0]; }
- (void)rightMouseDown:(NSEvent *)e { [self button:e down:1]; }
- (void)rightMouseUp:(NSEvent *)e { [self button:e down:0]; }
- (void)otherMouseDown:(NSEvent *)e { [self button:e down:1]; }
- (void)otherMouseUp:(NSEvent *)e { [self button:e down:0]; }

- (void)scrollWheel:(NSEvent *)e {
    rd_event ev = {0};
    ev.type = RD_EV_SCROLL;
    ev.precise = e.hasPreciseScrollingDeltas;
    ev.x = e.scrollingDeltaX;
    ev.y = e.scrollingDeltaY;
    ev.phase = cg_phase(e.phase);
    ev.momentum = cg_momentum(e.momentumPhase);
    send_ev(&ev);
}

// Without the tap (no Accessibility permission yet), keys come here; system shortcuts stay local.
- (void)keyDown:(NSEvent *)e {
    if (!g_tap) forward_key(kCGEventKeyDown, e.keyCode, (CGEventFlags)e.modifierFlags, e.isARepeat);
}
- (void)keyUp:(NSEvent *)e {
    if (!g_tap) forward_key(kCGEventKeyUp, e.keyCode, (CGEventFlags)e.modifierFlags, NO);
}
- (void)flagsChanged:(NSEvent *)e {
    if (!g_tap) forward_key(kCGEventFlagsChanged, e.keyCode, (CGEventFlags)e.modifierFlags, NO);
}
- (BOOL)performKeyEquivalent:(NSEvent *)e {
    // While keys go to the remote Mac, ⌘-shortcuts are not this app's menu commands.
    return g_capture && !g_tap;
}
@end

// ---- App ----

@interface RDApp : NSObject <NSApplicationDelegate, NSWindowDelegate>
@end

@implementation RDApp
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)app { return YES; }
- (void)applicationDidResignActive:(NSNotification *)n { send_type(RD_EV_RELEASE_ALL); update_hotkeys(); }
- (void)applicationDidBecomeActive:(NSNotification *)n { update_hotkeys(); }
- (void)applicationWillTerminate:(NSNotification *)n { g_capture = NO; update_hotkeys(); }
- (void)windowDidResignKey:(NSNotification *)n { send_type(RD_EV_RELEASE_ALL); update_hotkeys(); }
- (void)windowDidBecomeKey:(NSNotification *)n { update_hotkeys(); }
- (void)toggleCapture:(id)sender { set_capture(!g_capture); }
@end

static RDApp *g_app;

static NSMenuItem *item(NSString *title, SEL action, NSString *key) {
    return [[NSMenuItem alloc] initWithTitle:title action:action keyEquivalent:key];
}

void rd_client_init(rd_input_cb cb) {
    g_send = cb;
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    g_app = [RDApp new];
    NSApp.delegate = g_app;

    NSMenu *bar = [NSMenu new];
    NSMenuItem *appItem = [NSMenuItem new];
    NSMenu *appMenu = [NSMenu new];
    NSMenuItem *toggle = item(@"Клавиатура: удалённый Mac / этот Mac", @selector(toggleCapture:), @"r");
    toggle.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagCommand;
    toggle.target = g_app;
    [appMenu addItem:toggle];
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItem:item(@"Выйти из Remote Desk", @selector(terminate:), @"q")];
    appItem.submenu = appMenu;
    [bar addItem:appItem];

    NSMenuItem *editItem = [NSMenuItem new];
    NSMenu *edit = [[NSMenu alloc] initWithTitle:@"Правка"];
    [edit addItem:item(@"Вырезать", @selector(cut:), @"x")];
    [edit addItem:item(@"Копировать", @selector(copy:), @"c")];
    [edit addItem:item(@"Вставить", @selector(paste:), @"v")];
    [edit addItem:item(@"Выделить всё", @selector(selectAll:), @"a")];
    editItem.submenu = edit;
    [bar addItem:editItem];
    NSApp.mainMenu = bar;
}

// Asks for the server's address and key, remembering the last ones. 0 if cancelled.
int32_t rd_client_ask(char *host, size_t hostCap, char *token, size_t tokenCap) {
    [NSApp activateIgnoringOtherApps:YES];
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    NSAlert *a = [NSAlert new];
    a.messageText = @"Подключиться к Mac";
    a.informativeText = @"Имя или адрес Mac в Tailscale и ключ, который показал сервер.";
    [a addButtonWithTitle:@"Подключиться"];
    [a addButtonWithTitle:@"Отмена"];

    NSView *box = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 300, 56)];
    NSTextField *h = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 32, 300, 24)];
    h.placeholderString = @"mac-mini или 100.x.y.z";
    h.stringValue = [d stringForKey:@"host"] ?: @"";
    NSSecureTextField *t = [[NSSecureTextField alloc] initWithFrame:NSMakeRect(0, 0, 300, 24)];
    t.placeholderString = @"ключ";
    t.stringValue = [d stringForKey:@"token"] ?: @"";
    [box addSubview:h];
    [box addSubview:t];
    a.accessoryView = box;
    a.window.initialFirstResponder = h;
    h.nextKeyView = t;

    if ([a runModal] != NSAlertFirstButtonReturn) return 0;
    NSString *hs = [h.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    NSString *ts = [t.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    [d setObject:hs forKey:@"host"];
    [d setObject:ts forKey:@"token"];
    strlcpy(host, hs.UTF8String, hostCap);
    strlcpy(token, ts.UTF8String, tokenCap);
    return 1;
}

void rd_client_status(const char *msg) {
    NSString *s = [NSString stringWithUTF8String:msg];
    dispatch_async(dispatch_get_main_queue(), ^{
        g_status = s;
        update_title();
    });
}

void rd_client_set_size(uint32_t w, uint32_t h) {
    dispatch_async(dispatch_get_main_queue(), ^{
        g_video = CGSizeMake(w, h);
        [g_layer flush];
        NSRect vf = g_window.screen.visibleFrame;
        CGFloat s = MIN(vf.size.width * 0.95 / w, (vf.size.height - 28) * 0.95 / h);
        g_window.contentAspectRatio = NSMakeSize(w, h);
        if (!(g_window.styleMask & NSWindowStyleMaskFullScreen)) {
            [g_window setContentSize:NSMakeSize(floor(w * s), floor(h * s))];
            [g_window center];
        }
    });
}

// Called on the network thread for every frame (AVCC, 4-byte lengths).
void rd_client_frame(const uint8_t *data, size_t len, int32_t key,
                     const uint8_t *sps, size_t spsLen, const uint8_t *pps, size_t ppsLen) {
    if (key && spsLen && ppsLen) {
        const uint8_t *sets[2] = {sps, pps};
        size_t sizes[2] = {spsLen, ppsLen};
        CMVideoFormatDescriptionRef f = NULL;
        if (CMVideoFormatDescriptionCreateFromH264ParameterSets(NULL, 2, sets, sizes, 4, &f) == noErr) {
            if (g_fmt) CFRelease(g_fmt);
            g_fmt = f;
        }
        g_want_key = 0;
    }
    if (!g_fmt || !len) return;

    CMBlockBufferRef bb = NULL;
    if (CMBlockBufferCreateWithMemoryBlock(NULL, NULL, len, NULL, NULL, 0, len,
                                           kCMBlockBufferAssureMemoryNowFlag, &bb) != noErr) return;
    CMBlockBufferReplaceDataBytes(data, bb, 0, len);
    CMSampleBufferRef sb = NULL;
    size_t sampleSize = len;
    OSStatus st = CMSampleBufferCreateReady(NULL, bb, g_fmt, 1, 0, NULL, 1, &sampleSize, &sb);
    CFRelease(bb);
    if (st != noErr) return;
    CFArrayRef atts = CMSampleBufferGetSampleAttachmentsArray(sb, true);
    CFMutableDictionaryRef a = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(atts, 0);
    CFDictionarySetValue(a, kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);

    BOOL isKey = key != 0;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_layer.status == AVQueuedSampleBufferRenderingStatusFailed || g_layer.requiresFlushToResumeDecoding) {
            [g_layer flush];
            if (!isKey) {
                if (!g_want_key) { g_want_key = 1; send_type(RD_EV_KEYFRAME); }
                CFRelease(sb);
                return;
            }
        }
        [g_layer enqueueSampleBuffer:sb];
        CFRelease(sb);
    });
}

void rd_client_run(void) {
    NSRect r = NSMakeRect(0, 0, 1280, 800);
    g_window = [[NSWindow alloc] initWithContentRect:r
                                           styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                                     NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
                                             backing:NSBackingStoreBuffered
                                               defer:NO];
    g_window.collectionBehavior = NSWindowCollectionBehaviorFullScreenPrimary;
    g_window.delegate = g_app;
    g_window.backgroundColor = NSColor.blackColor;

    RDView *v = [[RDView alloc] initWithFrame:r];
    g_layer = [AVSampleBufferDisplayLayer layer];
    g_layer.videoGravity = AVLayerVideoGravityResizeAspect;
    g_layer.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
    v.layer = g_layer;
    v.wantsLayer = YES;
    g_window.contentView = v;
    [g_window makeFirstResponder:v];
    [g_window center];
    update_title();
    [g_window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    make_tap();
    [NSApp run];
}
