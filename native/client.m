// The Mac in front of you: shows the remote screen and sends mouse and keys.
#import <Cocoa/Cocoa.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <VideoToolbox/VideoToolbox.h>
#import <ApplicationServices/ApplicationServices.h>
#import <IOKit/ps/IOPowerSources.h>
#import <Security/Security.h>
#import <os/lock.h>
#import <IOKit/ps/IOPSKeys.h>
#include "rd.h"

static rd_input_cb g_send;
static NSWindow *g_window;
static AVSampleBufferDisplayLayer *g_layer;
static CMVideoFormatDescriptionRef g_fmt;   // only touched on the network thread
static CGSize g_video = {1280, 800};
static BOOL g_capture = YES;                // keys, ⌘Tab included, go to the remote Mac
static int64_t g_swallow = -1;              // the key of a ⌃⌥⌘ shortcut of ours: its release stays here too
static NSString *g_progress = @"";          // a file transfer, in the title
static BOOL g_offline = YES;                // the note over the picture is about the connection
static BOOL g_paste_waits;                  // ⌘V held back until our copied files are over there
static BOOL g_remote_files;                 // files copied on the remote Mac, not fetched yet
static void (*g_paste)(void);               // asks the Rust side to send the files copied here
extern int32_t rd_clip_has_files(void);
static void hint(NSString *s);
static void set_note(NSString *text);
static volatile int g_want_key;
static NSString *g_status = @"Подключение…";
static VTDecompressionSessionRef g_dec;     // network thread
static NSString *g_decoder = @"";
static NSCursor *g_cursor;                  // the remote Mac's pointer shape
static CALayer *g_dim;                      // over the picture while there is no connection
static CATextLayer *g_note;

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
    NSString *p = g_progress.length ? [@" · " stringByAppendingString:g_progress] : @"";
    g_window.title = [NSString stringWithFormat:@"Remote Desk: %@%@%@ · %@ (⌃⌥⌘R)", g_status, g_decoder, p, keys];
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
    // ⌃⌥⌘R: keys to this Mac or the remote one. ⌃⌥⌘F: full screen.
    if (type == kCGEventKeyDown && (code == 15 || code == 3) && (fl & hot) == hot) {
        g_swallow = code;
        if (code == 15) set_capture(!g_capture);
        else if (!repeat) [g_window toggleFullScreen:nil];
        return YES;
    }
    if (type == kCGEventKeyUp && code == g_swallow) {
        g_swallow = -1;
        return YES;
    }
    if (!g_capture) return NO;

    // ⌘V with files copied here: send them first, then press ⌘V over there (rd_client_files_ready).
    if (type == kCGEventKeyDown && code == 9 && (fl & kCGEventFlagMaskCommand) && !repeat &&
        !g_paste_waits && g_paste && rd_clip_has_files()) {
        g_paste_waits = YES;
        g_swallow = 9;
        set_note(@"Передаю скопированные файлы…\nВставлю, как только они дойдут.");
        g_paste();
        return YES;
    }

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

// Every key reaches this app while the system shortcuts are off (update_hotkeys), so a local
// monitor sees them all, ⌘Tab and ⌃Space included, before menus do. No permission needed.
static void watch_keys(void) {
    NSEventMask mask = NSEventMaskKeyDown | NSEventMaskKeyUp | NSEventMaskFlagsChanged;
    [NSEvent addLocalMonitorForEventsMatchingMask:mask handler:^NSEvent *(NSEvent *e) {
        if (e.window != g_window || !ours()) return e;
        CGEventType t = e.type == NSEventTypeKeyDown ? kCGEventKeyDown
                      : e.type == NSEventTypeKeyUp ? kCGEventKeyUp : kCGEventFlagsChanged;
        BOOL repeat = e.type == NSEventTypeKeyDown && e.isARepeat;
        CGEventFlags fl = e.CGEvent ? CGEventGetFlags(e.CGEvent) : (CGEventFlags)e.modifierFlags;
        return forward_key(t, e.keyCode, fl, repeat) ? nil : e;
    }];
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

static void layout_note(void) {
    if (!g_dim) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    CGRect b = g_layer.bounds;
    g_dim.frame = b;
    CGFloat w = MIN(b.size.width - 40, 520), h = 150;
    g_note.frame = CGRectMake((b.size.width - w) / 2, (b.size.height - h) / 2, w, h);
    g_note.contentsScale = g_window.backingScaleFactor ?: 2;
    [CATransaction commit];
}

static void set_note(NSString *text) {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    g_dim.hidden = text == nil;
    if (text) g_note.string = [@"\n" stringByAppendingString:text];
    [CATransaction commit];
    layout_note();
}

void rd_client_offline(const char *msg) {
    NSString *s = [NSString stringWithUTF8String:msg];
    dispatch_async(dispatch_get_main_queue(), ^{
        g_offline = YES;
        set_note(s);
    });
}

// A hint over the picture for a moment, unless the connection's note is up.
static void hint(NSString *s) {
    if (g_offline) return;
    set_note(s);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (!g_offline) set_note(nil);
    });
}

void rd_client_progress(const char *msg) {
    NSString *s = [NSString stringWithUTF8String:msg];
    dispatch_async(dispatch_get_main_queue(), ^{
        g_progress = s;
        update_title();
    });
}

// Files dropped on the window go to the remote Mac's Downloads.
static void (*g_drop)(const char *zip);
extern NSString *rd_zip_files(NSArray<NSURL *> *urls);

void rd_client_on_drop(void (*cb)(const char *zip)) {
    g_drop = cb;
}

void rd_client_on_paste(void (*cb)(void)) {
    g_paste = cb;
}

// The files are on the remote Mac's clipboard: the ⌘V held back goes now.
void rd_client_files_ready(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_paste_waits) return;
        g_paste_waits = NO;
        if (!g_offline) set_note(nil);
        rd_event ev = {0};
        ev.type = RD_EV_KEY;
        ev.keycode = 9;
        ev.flags = kCGEventFlagMaskCommand;
        ev.down = 1;
        send_ev(&ev);
        ev.down = 0;
        send_ev(&ev);
    });
}

// Files were copied on the remote Mac; they come over when the person leaves this window to
// paste them here. Anything else copied there since means there's nothing to fetch.
void rd_client_remote_files(int32_t copied) {
    dispatch_async(dispatch_get_main_queue(), ^{ g_remote_files = copied != 0; });
}

static void fetch_remote_files(void) {
    if (!g_remote_files) return;
    g_remote_files = NO;
    send_type(RD_EV_FETCH_FILES);
}

static void send_sound_state(void);

void rd_client_online(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        g_offline = NO;
        set_note(nil);
        send_sound_state();
    });
}

@implementation RDView {
    NSTrackingArea *_area;
}

- (void)setFrameSize:(NSSize)size {
    [super setFrameSize:size];
    layout_note();
}

- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }

- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)info {
    return g_offline ? NSDragOperationNone : NSDragOperationCopy;
}

- (BOOL)performDragOperation:(id<NSDraggingInfo>)info {
    NSArray<NSURL *> *urls = [info.draggingPasteboard readObjectsForClasses:@[NSURL.class]
                                                                    options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    if (!urls.count || !g_drop) return NO;
    hint(@"Отправляю файлы в «Загрузки» удалённого Mac…");
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *zip = rd_zip_files(urls);
        if (zip) g_drop(zip.fileSystemRepresentation);
    });
    return YES;
}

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

- (void)resetCursorRects {
    if (g_cursor) [self addCursorRect:self.bounds cursor:g_cursor];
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

- (void)keyDown:(NSEvent *)e {}   // keys go through watch_keys; no beep
@end

// ---- App ----

@interface RDApp : NSObject <NSApplicationDelegate, NSWindowDelegate>
- (void)toggleSharp:(NSMenuItem *)sender;
- (void)toggleSound:(NSMenuItem *)sender;
@end

@implementation RDApp
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)app { return YES; }
- (void)applicationDidResignActive:(NSNotification *)n { send_type(RD_EV_RELEASE_ALL); update_hotkeys(); fetch_remote_files(); }
- (void)applicationDidBecomeActive:(NSNotification *)n { update_hotkeys(); }
- (void)applicationWillTerminate:(NSNotification *)n { g_capture = NO; update_hotkeys(); }
- (void)windowDidResignKey:(NSNotification *)n { send_type(RD_EV_RELEASE_ALL); update_hotkeys(); }
- (void)windowDidBecomeKey:(NSNotification *)n { update_hotkeys(); }
// Full screen without this Mac's menu bar and Dock: the remote Mac's own are at the edges.
- (NSApplicationPresentationOptions)window:(NSWindow *)w willUseFullScreenPresentationOptions:(NSApplicationPresentationOptions)o {
    return NSApplicationPresentationFullScreen | NSApplicationPresentationHideDock | NSApplicationPresentationHideMenuBar;
}
- (void)windowDidEnterFullScreen:(NSNotification *)n { hint(@"⌃⌥⌘F — выйти из полноэкранного режима"); }
- (void)toggleCapture:(id)sender { set_capture(!g_capture); }
@end

static RDApp *g_app;

static NSMenuItem *item(NSString *title, SEL action, NSString *key) {
    return [[NSMenuItem alloc] initWithTitle:title action:action keyEquivalent:key];
}

void rd_client_init(rd_input_cb cb) {
    g_send = cb;
    [NSApplication sharedApplication];
    // One mouse event per display frame is the default; the trackpad gives more, and each one
    // sent makes dragging and hovering on the remote Mac smoother.
    [NSEvent setMouseCoalescingEnabled:NO];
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
    NSMenuItem *sharp = item(@"Максимальная чёткость на зарядке", @selector(toggleSharp:), @"");
    sharp.target = g_app;
    sharp.state = [[NSUserDefaults standardUserDefaults] boolForKey:@"sharpOnPower"] ? NSControlStateValueOn : NSControlStateValueOff;
    sharp.toolTip = @"От сети: полное разрешение, его декодирует процессор. От батареи: столько, сколько тянет видеочип.";
    [appMenu addItem:sharp];
    NSMenuItem *sound = item(@"Звук с удалённого Mac", @selector(toggleSound:), @"");
    sound.target = g_app;
    sound.state = [[NSUserDefaults standardUserDefaults] boolForKey:@"soundOff"] ? NSControlStateValueOff : NSControlStateValueOn;
    [appMenu addItem:sound];
    NSMenuItem *full = item(@"Во весь экран", @selector(toggleFullScreen:), @"f");
    full.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagCommand;
    [appMenu addItem:full];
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

static volatile int g_reconnect;   // 1: the GPU refused this size, 2: the sharpness setting changed

static BOOL on_power(void) {
    CFTypeRef info = IOPSCopyPowerSourcesInfo();
    if (!info) return YES;   // a Mac without a battery
    CFStringRef type = IOPSGetProvidingPowerSourceType(info);
    BOOL ac = !type || CFStringCompare(type, CFSTR(kIOPMACPowerKey), 0) == kCFCompareEqualTo;
    CFRelease(info);
    return ac;
}

// Full resolution decoded by the CPU, when asked for and plugged in; else what the GPU decodes.
static BOOL sharp_now(void) {
    return [[NSUserDefaults standardUserDefaults] boolForKey:@"sharpOnPower"] && on_power();
}

static void recheck_sharp(void) {
    static int was = -1;
    int now = sharp_now();
    if (was >= 0 && now != was) g_reconnect = 2;
    was = now;
}

static void power_changed(void *ctx) {
    recheck_sharp();
}

@implementation RDApp (Sharp)
- (void)toggleSharp:(NSMenuItem *)sender {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    BOOL on = ![d boolForKey:@"sharpOnPower"];
    [d setBool:on forKey:@"sharpOnPower"];
    sender.state = on ? NSControlStateValueOn : NSControlStateValueOff;
    recheck_sharp();
}
@end

// The widest picture worth sending: this Mac's screen in pixels (Retina counts double). More
// than that only costs decoding and looks no sharper.
uint32_t rd_client_screen_width(void) {
    __block CGFloat w = 0;
    __block BOOL sharp = NO;
    dispatch_sync(dispatch_get_main_queue(), ^{
        for (NSScreen *s in NSScreen.screens) w = MAX(w, s.frame.size.width * s.backingScaleFactor);
        sharp = sharp_now();
    });
    return (uint32_t)w;
}

// The most pixels the GPU decoded (0: no limit known), unless full sharpness is on now.
uint32_t rd_client_max_pixels(void) {
    __block BOOL sharp = NO;
    dispatch_sync(dispatch_get_main_queue(), ^{ sharp = sharp_now(); });
    return sharp ? 0 : (uint32_t)[[NSUserDefaults standardUserDefaults] integerForKey:@"hwMaxPixels"];
}

// This Mac's screen in points: the size of the display the server makes when it has no monitor.
void rd_client_screen_points(uint32_t *w, uint32_t *h) {
    __block NSSize s = NSZeroSize;
    dispatch_sync(dispatch_get_main_queue(), ^{ s = NSScreen.mainScreen.frame.size; });
    *w = (uint32_t)s.width;
    *h = (uint32_t)s.height;
}

int32_t rd_client_wants_reconnect(void) {
    int r = g_reconnect;
    g_reconnect = 0;
    return r;
}

// ---- Sound: a small buffer against network jitter, played by AVAudioEngine ----

enum { RATE = 48000, RING = RATE, TARGET = RATE * 40 / 1000, TOO_MUCH = RATE * 150 / 1000 };
static int16_t g_ring[RING * 2];   // interleaved stereo
static size_t g_head, g_count;     // read position, frames held
static BOOL g_filling = YES;       // after a gap: wait for TARGET before playing again
static os_unfair_lock g_alock = OS_UNFAIR_LOCK_INIT;
static AVAudioEngine *g_engine;
static AVAudioSourceNode *g_source;

static void send_sound_state(void) {
    rd_event ev = {0};
    ev.type = RD_EV_AUDIO;
    ev.down = ![[NSUserDefaults standardUserDefaults] boolForKey:@"soundOff"];
    send_ev(&ev);
}

static void start_sound(void) {
    if (g_engine.isRunning) return;
    NSError *e = nil;
    if (![g_engine startAndReturnError:&e]) NSLog(@"remote-desk: no sound output: %@", e);
}

static void setup_sound(void) {
    AVAudioFormat *fmt = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:RATE channels:2];
    g_engine = [AVAudioEngine new];
    g_source = [[AVAudioSourceNode alloc] initWithFormat:fmt renderBlock:
        ^OSStatus(BOOL *silent, const AudioTimeStamp *ts, AVAudioFrameCount n, AudioBufferList *out) {
            float *l = out->mBuffers[0].mData, *r = out->mNumberBuffers > 1 ? out->mBuffers[1].mData : l;
            os_unfair_lock_lock(&g_alock);
            if (g_count > TOO_MUCH) {   // behind: skip ahead rather than lag the picture
                size_t drop = g_count - TARGET;
                g_head = (g_head + drop) % RING;
                g_count -= drop;
            }
            if (g_filling && g_count >= TARGET) g_filling = NO;
            if (!g_filling && g_count < n) g_filling = YES;
            if (g_filling) {
                os_unfair_lock_unlock(&g_alock);
                memset(l, 0, n * sizeof(float));
                if (r != l) memset(r, 0, n * sizeof(float));
                *silent = YES;
                return noErr;
            }
            for (AVAudioFrameCount i = 0; i < n; i++) {
                size_t at = (g_head + i) % RING;
                l[i] = g_ring[at * 2] / 32768.0f;
                if (r != l) r[i] = g_ring[at * 2 + 1] / 32768.0f;
            }
            g_head = (g_head + n) % RING;
            g_count -= n;
            os_unfair_lock_unlock(&g_alock);
            return noErr;
        }];
    [g_engine attachNode:g_source];
    [g_engine connect:g_source to:g_engine.mainMixerNode format:fmt];
    // Headphones in or out stop the engine.
    [NSNotificationCenter.defaultCenter addObserverForName:AVAudioEngineConfigurationChangeNotification
                                                    object:g_engine queue:NSOperationQueue.mainQueue
                                                usingBlock:^(NSNotification *n) { start_sound(); }];
    start_sound();
}

// One datagram: u32 sequence, then 16-bit stereo frames.
void rd_client_audio(const uint8_t *d, size_t len) {
    if (len <= 4) return;
    size_t frames = (len - 4) / 4;
    const int16_t *pcm = (const int16_t *)(d + 4);
    os_unfair_lock_lock(&g_alock);
    for (size_t i = 0; i < frames && g_count < RING; i++) {
        size_t at = (g_head + g_count) % RING;
        g_ring[at * 2] = pcm[i * 2];
        g_ring[at * 2 + 1] = pcm[i * 2 + 1];
        g_count++;
    }
    os_unfair_lock_unlock(&g_alock);
}

@implementation RDApp (Sound)
- (void)toggleSound:(NSMenuItem *)sender {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    BOOL off = ![d boolForKey:@"soundOff"];
    [d setBool:off forKey:@"soundOff"];
    sender.state = off ? NSControlStateValueOff : NSControlStateValueOn;
    send_sound_state();
}
@end

// ---- Updates: the server hands over a newer build of this app ----

uint32_t rd_client_build(void) {
    NSBundle *b = NSBundle.mainBundle;
    if (![b.bundlePath hasSuffix:@".app"]) return 0;   // run as a bare binary: nothing to replace
    return (uint32_t)[b.infoDictionary[@"CFBundleVersion"] longLongValue];
}

// The app's own designated requirement: an update must be signed by the same certificate.
static NSString *own_requirement(void) {
    SecCodeRef me = NULL;
    SecRequirementRef req = NULL;
    CFStringRef s = NULL;
    if (SecCodeCopySelf(kSecCSDefaultFlags, &me) != errSecSuccess) return nil;
    OSStatus st = SecCodeCopyDesignatedRequirement((SecStaticCodeRef)me, kSecCSDefaultFlags, &req);
    CFRelease(me);
    if (st != errSecSuccess) return nil;
    SecRequirementCopyString(req, kSecCSDefaultFlags, &s);
    CFRelease(req);
    return CFBridgingRelease(s);
}

static BOOL signed_like_us(NSString *path) {
    NSString *r = own_requirement();
    // Ad-hoc signed, the requirement is this very build: no update could meet it.
    if (![r containsString:@"certificate"]) return NO;
    SecRequirementRef req = NULL;
    SecStaticCodeRef code = NULL;
    if (SecRequirementCreateWithString((__bridge CFStringRef)r, kSecCSDefaultFlags, &req) != errSecSuccess) return NO;
    OSStatus st = SecStaticCodeCreateWithPath((__bridge CFURLRef)[NSURL fileURLWithPath:path], kSecCSDefaultFlags, &code);
    if (st == errSecSuccess) {
        st = SecStaticCodeCheckValidity(code, kSecCSCheckAllArchitectures | kSecCSStrictValidate, req);
        CFRelease(code);
    }
    CFRelease(req);
    if (st != errSecSuccess) NSLog(@"remote-desk: update refused, signature check %d", (int)st);
    return st == errSecSuccess;
}

static int run(NSString *tool, NSArray *args) {
    NSTask *t = [NSTask new];
    t.executableURL = [NSURL fileURLWithPath:tool];
    t.arguments = args;
    if (![t launchAndReturnError:nil]) return -1;
    [t waitUntilExit];
    return t.terminationStatus;
}

// Unpacks the zipped app, checks it is ours, puts it in this one's place and starts it.
void rd_client_update(const uint8_t *zip, size_t len) {
    NSData *d = [NSData dataWithBytes:zip length:len];
    dispatch_async(dispatch_get_main_queue(), ^{ set_note(@"Обновляю Remote Desk…"); });
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *app = NSBundle.mainBundle.bundlePath;
        NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:
                         [NSString stringWithFormat:@"remote-desk-update-%d", getpid()]];
        [fm removeItemAtPath:tmp error:nil];
        [fm createDirectoryAtPath:tmp withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *z = [tmp stringByAppendingPathComponent:@"RemoteDesk.zip"];
        NSString *fresh = [tmp stringByAppendingPathComponent:@"RemoteDesk.app"];
        NSString *old = [app stringByAppendingString:@".old"];
        NSError *e = nil;
        BOOL ok = [d writeToFile:z atomically:NO] && run(@"/usr/bin/ditto", @[@"-x", @"-k", z, tmp]) == 0 &&
                  signed_like_us(fresh);
        if (ok) {
            [fm removeItemAtPath:old error:nil];
            ok = [fm moveItemAtPath:app toPath:old error:&e];
            if (ok && ![fm moveItemAtPath:fresh toPath:app error:&e]) {
                [fm moveItemAtPath:old toPath:app error:nil];
                ok = NO;
            }
            [fm removeItemAtPath:old error:nil];
        }
        [fm removeItemAtPath:tmp error:nil];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!ok) {
                NSLog(@"remote-desk: update failed %@", e);
                set_note(nil);
                return;
            }
            // Start the new one once this one is gone.
            NSTask *t = [NSTask new];
            t.executableURL = [NSURL fileURLWithPath:@"/bin/sh"];
            t.arguments = @[@"-c", @"sleep 1; /usr/bin/open \"$0\"", app];
            [t launchAndReturnError:nil];
            [NSApp terminate:nil];
        });
    });
}

// The remote Mac's pointer changed shape (resize arrows, the screenshot crosshair, a text beam).
void rd_client_cursor(const uint8_t *png, size_t len, float hx, float hy, float w, float h) {
    NSData *d = [NSData dataWithBytes:png length:len];
    dispatch_async(dispatch_get_main_queue(), ^{
        NSImage *img = [[NSImage alloc] initWithData:d];
        if (!img || w < 1 || h < 1) return;
        img.size = NSMakeSize(w, h);
        g_cursor = [[NSCursor alloc] initWithImage:img hotSpot:NSMakePoint(hx, hy)];
        NSView *v = g_window.contentView;
        [g_window invalidateCursorRectsForView:v];
        NSPoint p = [v convertPoint:g_window.mouseLocationOutsideOfEventStream fromView:nil];
        if (g_window.isKeyWindow && NSPointInRect(p, v.bounds)) [g_cursor set];
    });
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

// ---- Decoding: VideoToolbox, on the GPU when it takes the stream ----

static void show(CVImageBufferRef img) {
    CMVideoFormatDescriptionRef fd = NULL;
    if (CMVideoFormatDescriptionCreateForImageBuffer(NULL, img, &fd) != noErr) return;
    CMSampleTimingInfo t = {kCMTimeInvalid, kCMTimeInvalid, kCMTimeInvalid};
    CMSampleBufferRef sb = NULL;
    OSStatus st = CMSampleBufferCreateReadyWithImageBuffer(NULL, img, fd, &t, &sb);
    CFRelease(fd);
    if (st != noErr) return;
    CFArrayRef atts = CMSampleBufferGetSampleAttachmentsArray(sb, true);
    CFDictionarySetValue((CFMutableDictionaryRef)CFArrayGetValueAtIndex(atts, 0),
                         kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_layer.status == AVQueuedSampleBufferRenderingStatusFailed) [g_layer flush];
        [g_layer enqueueSampleBuffer:sb];
        CFRelease(sb);
    });
}

static void decoded(void *ref, void *frameRef, OSStatus status, VTDecodeInfoFlags flags,
                    CVImageBufferRef img, CMTime pts, CMTime dur) {
    if (status != noErr || !img) {
        if (!g_want_key) { g_want_key = 1; send_type(RD_EV_KEYFRAME); }
        return;
    }
    show(img);
}

static void set_decoder(NSString *s) {
    dispatch_async(dispatch_get_main_queue(), ^{ g_decoder = s; update_title(); });
}

static BOOL make_decoder(CMVideoFormatDescriptionRef fmt) {
    if (g_dec) {
        if (VTDecompressionSessionCanAcceptFormatDescription(g_dec, fmt)) return YES;
        VTDecompressionSessionInvalidate(g_dec);
        CFRelease(g_dec);
        g_dec = NULL;
    }
    NSDictionary *out = @{
        (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
        (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
    };
    VTDecompressionOutputCallbackRecord cb = {decoded, NULL};
    NSDictionary *hw = @{(__bridge NSString *)kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: @YES};
    OSStatus st = VTDecompressionSessionCreate(NULL, fmt, (__bridge CFDictionaryRef)hw, (__bridge CFDictionaryRef)out, &cb, &g_dec);
    if (st == noErr) {
        set_decoder(@" · видеочип");
    } else {
        OSStatus hwErr = st;
        NSLog(@"remote-desk: no hardware decoder for this stream (%d)", (int)hwErr);
        st = VTDecompressionSessionCreate(NULL, fmt, NULL, (__bridge CFDictionaryRef)out, &cb, &g_dec);
        if (st != noErr) return NO;
        set_decoder([NSString stringWithFormat:@" · процессор (%d)", (int)hwErr]);
        // Older GPUs (a MacBook Pro 2015's) decode H.264 only up to 1920×1080 worth of pixels
        // (1920×1200 is already too many): software decoding costs a core and the battery, so
        // remember a smaller area and ask for it.
        CMVideoDimensions dim = CMVideoFormatDescriptionGetDimensions(fmt);
        uint32_t area = (uint32_t)dim.width * (uint32_t)dim.height;
        __block BOOL sharp = NO;
        dispatch_sync(dispatch_get_main_queue(), ^{ sharp = sharp_now(); });
        if (!sharp && area > 1280 * 720) {
            uint32_t limit = area > 1920 * 1080 ? 1920 * 1080 : area * 8 / 10;
            [[NSUserDefaults standardUserDefaults] setInteger:limit forKey:@"hwMaxPixels"];
            g_reconnect = 1;
        }
    }
    VTSessionSetProperty(g_dec, kVTDecompressionPropertyKey_RealTime, kCFBooleanTrue);
    return YES;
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
            if (!make_decoder(g_fmt)) return;
        }
        g_want_key = 0;
    }
    if (!g_fmt || !g_dec || !len || (g_want_key && !key)) return;

    CMBlockBufferRef bb = NULL;
    if (CMBlockBufferCreateWithMemoryBlock(NULL, NULL, len, NULL, NULL, 0, len,
                                           kCMBlockBufferAssureMemoryNowFlag, &bb) != noErr) return;
    CMBlockBufferReplaceDataBytes(data, bb, 0, len);
    CMSampleBufferRef sb = NULL;
    size_t sampleSize = len;
    OSStatus st = CMSampleBufferCreateReady(NULL, bb, g_fmt, 1, 0, NULL, 1, &sampleSize, &sb);
    CFRelease(bb);
    if (st != noErr) return;
    st = VTDecompressionSessionDecodeFrame(g_dec, sb, 0, NULL, NULL);
    CFRelease(sb);
    if (st != noErr && !g_want_key) { g_want_key = 1; send_type(RD_EV_KEYFRAME); }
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
    g_dim = [CALayer layer];
    g_dim.backgroundColor = CGColorCreateGenericGray(0, 0.55);
    g_dim.zPosition = 10;
    g_note = [CATextLayer layer];
    g_note.font = (__bridge CFTypeRef)[NSFont systemFontOfSize:18 weight:NSFontWeightMedium];
    g_note.fontSize = 18;
    g_note.foregroundColor = CGColorGetConstantColor(kCGColorWhite);
    g_note.backgroundColor = CGColorCreateGenericGray(0.12, 0.92);
    g_note.cornerRadius = 12;
    g_note.alignmentMode = kCAAlignmentCenter;
    g_note.wrapped = YES;
    [g_dim addSublayer:g_note];
    [g_layer addSublayer:g_dim];
    v.layer = g_layer;
    v.wantsLayer = YES;
    [v registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
    g_window.contentView = v;
    [g_window makeFirstResponder:v];
    [g_window center];
    update_title();
    [g_window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    watch_keys();
    update_hotkeys();
    recheck_sharp();
    setup_sound();
    CFRunLoopSourceRef power = IOPSNotificationCreateRunLoopSource(power_changed, NULL);
    if (power) CFRunLoopAddSource(CFRunLoopGetMain(), power, kCFRunLoopDefaultMode);
    [NSApp run];
}
