// The Mac being controlled: ScreenCaptureKit -> VideoToolbox H.264, and CGEvent input.
#import <AppKit/AppKit.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <VideoToolbox/VideoToolbox.h>
#import <CoreMedia/CoreMedia.h>
#import <ApplicationServices/ApplicationServices.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import <Accelerate/Accelerate.h>
#include "rd.h"

static rd_frame_cb g_cb;
static dispatch_queue_t g_queue;
static dispatch_queue_t g_audio_queue;
static rd_audio_cb g_audio_cb;
static VTCompressionSessionRef g_enc;
static SCStream *g_stream;
static id g_output;
static CVPixelBufferRef g_last;   // re-encoded when a keyframe is needed and the screen is still
static CVPixelBufferRef g_raw;    // the same frame as captured, before fewer colors
static volatile int g_force_key;
static CGRect g_bounds;           // the captured display, in global points
static IOPMAssertionID g_awake;
static CGDirectDisplayID g_display;
static CGRect g_start_bounds;     // at the start of the session: a change restarts it at the new size
static uint32_t g_bitrate;        // what the rate control in rd-server asked for
static uint64_t g_gen;            // bumped by every new frame: a refine runs only on a still screen
static id g_virtual;              // a display of our own when the Mac has none

// ---- Encoding ----

static void enc_done(void *ref, void *frameRef, OSStatus status, VTEncodeInfoFlags flags, CMSampleBufferRef sb) {
    rd_frame_cb cb = g_cb;
    if (status != noErr || !sb || !cb || !CMSampleBufferDataIsReady(sb)) return;
    int key = 1;
    CFArrayRef atts = CMSampleBufferGetSampleAttachmentsArray(sb, false);
    if (atts && CFArrayGetCount(atts) > 0) {
        CFDictionaryRef a = CFArrayGetValueAtIndex(atts, 0);
        CFBooleanRef notSync;
        if (CFDictionaryGetValueIfPresent(a, kCMSampleAttachmentKey_NotSync, (const void **)&notSync) &&
            CFBooleanGetValue(notSync)) key = 0;
    }
    const uint8_t *sps = NULL, *pps = NULL;
    size_t spsLen = 0, ppsLen = 0;
    if (key) {
        CMFormatDescriptionRef fd = CMSampleBufferGetFormatDescription(sb);
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, 0, &sps, &spsLen, NULL, NULL);
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, 1, &pps, &ppsLen, NULL, NULL);
    }
    CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sb);
    size_t len = CMBlockBufferGetDataLength(bb);
    char *ptr = NULL;
    if (CMBlockBufferIsRangeContiguous(bb, 0, len) &&
        CMBlockBufferGetDataPointer(bb, 0, NULL, NULL, &ptr) == kCMBlockBufferNoErr) {
        cb((const uint8_t *)ptr, len, key, sps, spsLen, pps, ppsLen);
    } else {
        uint8_t *copy = malloc(len);
        CMBlockBufferCopyDataBytes(bb, 0, len, copy);
        cb(copy, len, key, sps, spsLen, pps, ppsLen);
        free(copy);
    }
}

static void set_prop(CFStringRef key, CFTypeRef value) {
    VTSessionSetProperty(g_enc, key, value);
}

static int make_encoder(int w, int h, int fps, int bitrate) {
    NSDictionary *spec = @{(__bridge NSString *)kVTVideoEncoderSpecification_EnableLowLatencyRateControl: @YES};
    OSStatus st = VTCompressionSessionCreate(NULL, w, h, kCMVideoCodecType_H264, (__bridge CFDictionaryRef)spec,
                                             NULL, NULL, enc_done, NULL, &g_enc);
    if (st != noErr) {
        NSLog(@"remote-desk: no low-latency encoder (%d), using the regular one", (int)st);
        st = VTCompressionSessionCreate(NULL, w, h, kCMVideoCodecType_H264, NULL, NULL, NULL, enc_done, NULL, &g_enc);
    }
    if (st != noErr) return (int)st;
    set_prop(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
    set_prop(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_ConstrainedHigh_AutoLevel);
    set_prop(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
    set_prop(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, (__bridge CFNumberRef)@60);
    set_prop(kVTCompressionPropertyKey_ExpectedFrameRate, (__bridge CFNumberRef)@(fps));
    set_prop(kVTCompressionPropertyKey_AverageBitRate, (__bridge CFNumberRef)@(bitrate));
    // Text must stay readable: rather than blur a frame past this, the encoder drops frames.
    // (H.264 QP runs 0 to 51; small text starts to smear in the mid 30s.)
    set_prop(kVTCompressionPropertyKey_MaxAllowedFrameQP, (__bridge CFNumberRef)@32);
    g_bitrate = (uint32_t)bitrate;
    VTCompressionSessionPrepareToEncodeFrames(g_enc);
    return 0;
}

// Frames per second the link takes now (rd-server lowers it on a slow link): a frame sooner
// than that waits, and the newest one goes out at the next slot.
static volatile uint32_t g_fps_cap = 60;
static double g_last_sent;   // host seconds
static BOOL g_catch_up;      // a frame waits for its slot

static double now_s(void) {
    return CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock()));
}

static void encode(CVPixelBufferRef pb);

// Encodes this frame now, or the newest frame at the next slot the frame rate allows.
static void encode_paced(CVPixelBufferRef pb) {
    double gap = 1.0 / (g_fps_cap ?: 60), wait = g_last_sent + gap - now_s();
    if (wait <= 0.002) {
        g_last_sent = now_s();
        encode(pb);
        return;
    }
    if (g_catch_up) return;
    g_catch_up = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_SEC)), g_queue, ^{
        g_catch_up = NO;
        if (!g_last) return;
        g_last_sent = now_s();
        encode(g_last);
    });
}

void rd_server_set_fps(uint32_t fps) {
    g_fps_cap = fps;
}

static void encode(CVPixelBufferRef pb) {
    if (!g_enc) return;
    NSDictionary *opts = nil;
    if (g_force_key) {
        g_force_key = 0;
        opts = @{(__bridge NSString *)kVTEncodeFrameOptionKey_ForceKeyFrame: @YES};
    }
    CMTime pts = CMClockGetTime(CMClockGetHostTimeClock());
    VTCompressionSessionEncodeFrame(g_enc, pb, pts, kCMTimeInvalid, (__bridge CFDictionaryRef)opts, NULL, NULL);
}

// Low-latency rate control keeps each frame small, so text right after a change comes out soft.
// Once the screen has been still for a moment, send the same picture again at a high bitrate.
static void refine_later(void) {
    uint64_t gen = ++g_gen;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), g_queue, ^{
        if (gen != g_gen || !g_enc || !g_last) return;
        uint32_t boost = MAX(g_bitrate * 4, 40000000u);
        set_prop(kVTCompressionPropertyKey_AverageBitRate, (__bridge CFNumberRef)@(boost));
        encode(g_last);
        encode(g_last);
        VTCompressionSessionCompleteFrames(g_enc, kCMTimeInvalid);
        set_prop(kVTCompressionPropertyKey_AverageBitRate, (__bridge CFNumberRef)@(g_bitrate));
    });
}

// ---- Capture ----

// ---- Sound ----

void rd_server_set_audio(rd_audio_cb cb) {
    g_audio_cb = cb;
}

// ScreenCaptureKit hands over Float32, usually one buffer per channel: make it 16-bit stereo.
static void audio_out(CMSampleBufferRef sb) {
    rd_audio_cb cb = g_audio_cb;
    if (!cb) return;
    const AudioStreamBasicDescription *a =
        CMAudioFormatDescriptionGetStreamBasicDescription(CMSampleBufferGetFormatDescription(sb));
    if (!a || !(a->mFormatFlags & kAudioFormatFlagIsFloat) || a->mBitsPerChannel != 32 || a->mSampleRate != 48000) {
        static BOOL told;
        if (!told) { told = YES; NSLog(@"remote-desk: sound in a format not handled (%.0f Hz)", a ? a->mSampleRate : 0); }
        return;
    }
    size_t need = 0;
    CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sb, &need, NULL, 0, NULL, NULL, 0, NULL);
    AudioBufferList *abl = malloc(need);
    CMBlockBufferRef bb = NULL;
    if (CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sb, NULL, abl, need, NULL, NULL,
            kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, &bb) != noErr) {
        free(abl);
        return;
    }
    size_t frames = (size_t)CMSampleBufferGetNumSamples(sb);
    UInt32 ch = a->mChannelsPerFrame ?: 1;
    BOOL planar = (a->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
    int16_t *out = malloc(frames * 2 * sizeof(int16_t));
    for (size_t i = 0; i < frames; i++) {
        for (UInt32 c = 0; c < 2; c++) {
            UInt32 src = c < ch ? c : ch - 1;
            float v = planar ? ((float *)abl->mBuffers[src].mData)[i] : ((float *)abl->mBuffers[0].mData)[i * ch + src];
            v = v > 1 ? 1 : v < -1 ? -1 : v;
            out[i * 2 + c] = (int16_t)(v * 32767);
        }
    }
    cb(out, frames);
    free(out);
    free(abl);
    CFRelease(bb);
}

@interface RDOutput : NSObject <SCStreamOutput, SCStreamDelegate>
@end

// ---- Fewer colors on a slow link ----
// Near shades become one: gradients turn to steps, but the edges between colors, letters among
// them, stay sharp, and flat areas cost the encoder next to nothing. No dithering: noise is what
// costs the most to send.

static volatile int g_colors;           // 0: all, 1: fewer, 2: few
static uint8_t g_luma[3][256], g_chroma[3][256];
static CVPixelBufferPoolRef g_pool;

static void make_tables(void) {
    static const int lumaLevels[3] = {0, 32, 16}, chromaLevels[3] = {0, 16, 8};
    for (int lv = 0; lv < 3; lv++)
        for (int v = 0; v < 256; v++) {
            if (!lv) { g_luma[lv][v] = g_chroma[lv][v] = (uint8_t)v; continue; }
            // Video range: luma 16-235 (black and white stay exact), chroma 16-240 around 128 (greys stay grey).
            double steps = lumaLevels[lv] - 1, y = v < 16 ? 16 : v > 235 ? 235 : v;
            g_luma[lv][v] = (uint8_t)lround(16 + round((y - 16) * steps / 219) * 219 / steps);
            double step = 224.0 / (chromaLevels[lv] - 1), c = v < 16 ? 16 : v > 240 ? 240 : v;
            double q = 128 + round((c - 128) / step) * step;
            g_chroma[lv][v] = (uint8_t)(q < 16 ? 16 : q > 240 ? 240 : q);
        }
}

static void plane_lookup(CVPixelBufferRef src, CVPixelBufferRef dst, size_t p, const uint8_t *table) {
    vImage_Buffer s = {CVPixelBufferGetBaseAddressOfPlane(src, p), CVPixelBufferGetHeightOfPlane(src, p),
                       CVPixelBufferGetWidthOfPlane(src, p) * (p ? 2 : 1), CVPixelBufferGetBytesPerRowOfPlane(src, p)};
    vImage_Buffer d = {CVPixelBufferGetBaseAddressOfPlane(dst, p), s.height, s.width, CVPixelBufferGetBytesPerRowOfPlane(dst, p)};
    vImageTableLookUp_Planar8(&s, &d, table, kvImageNoFlags);
}

// The frame to encode: as captured, or with fewer colors (a new buffer the caller releases).
static CVPixelBufferRef with_colors(CVPixelBufferRef src) {
    int lv = g_colors;
    if (!lv || CVPixelBufferGetPlaneCount(src) != 2) return CVPixelBufferRetain(src);
    if (!g_pool) {
        static dispatch_once_t once;
        dispatch_once(&once, ^{ make_tables(); });
        NSDictionary *attrs = @{
            (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(CVPixelBufferGetPixelFormatType(src)),
            (__bridge NSString *)kCVPixelBufferWidthKey: @(CVPixelBufferGetWidth(src)),
            (__bridge NSString *)kCVPixelBufferHeightKey: @(CVPixelBufferGetHeight(src)),
            (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
        };
        CVPixelBufferPoolCreate(NULL, NULL, (__bridge CFDictionaryRef)attrs, &g_pool);
    }
    CVPixelBufferRef dst = NULL;
    if (!g_pool || CVPixelBufferPoolCreatePixelBuffer(NULL, g_pool, &dst) != kCVReturnSuccess) return CVPixelBufferRetain(src);
    CVPixelBufferLockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferLockBaseAddress(dst, 0);
    plane_lookup(src, dst, 0, g_luma[lv]);
    plane_lookup(src, dst, 1, g_chroma[lv]);
    CVPixelBufferUnlockBaseAddress(dst, 0);
    CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
    CVBufferPropagateAttachments(src, dst);
    return dst;
}

// A captured frame becomes the one to send (and to send again when the screen is still).
static void take_frame(CVPixelBufferRef raw) {
    CVPixelBufferRetain(raw);
    if (g_raw) CVPixelBufferRelease(g_raw);
    g_raw = raw;
    CVPixelBufferRef pb = with_colors(raw);
    if (g_last) CVPixelBufferRelease(g_last);
    g_last = pb;
}

void rd_server_set_colors(int32_t level) {
    if (level < 0 || level > 2 || level == g_colors) return;
    g_colors = level;
    // A still screen would keep the old colors: redo its frame now.
    if (g_queue) dispatch_async(g_queue, ^{
        if (!g_raw) return;
        take_frame(g_raw);
        encode(g_last);
        refine_later();
    });
}

@implementation RDOutput
- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sb ofType:(SCStreamOutputType)type {
    if (type == SCStreamOutputTypeAudio) { audio_out(sb); return; }
    if (type != SCStreamOutputTypeScreen) return;
    CFArrayRef atts = CMSampleBufferGetSampleAttachmentsArray(sb, false);
    if (!atts || CFArrayGetCount(atts) == 0) return;
    NSDictionary *info = (__bridge NSDictionary *)CFArrayGetValueAtIndex(atts, 0);
    NSNumber *status = info[SCStreamFrameInfoStatus];
    if (!status || status.integerValue != SCFrameStatusComplete) return;   // idle: the screen didn't change
    CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sb);
    if (!pb) return;
    take_frame(pb);
    encode_paced(g_last);
    refine_later();
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
    NSLog(@"remote-desk: capture stopped: %@", error);
}
@end

// ---- A display of our own, for a Mac without a monitor ----
// CGVirtualDisplay is private (macOS 11+), the same that DeskPad and BetterDisplay use.

// Declared only for their types: the classes come from NSClassFromString, so nothing links to them.
@interface CGVirtualDisplayDescriptor : NSObject
- (void)setDispatchQueue:(dispatch_queue_t)q;
@property (retain) NSString *name;
@property unsigned int maxPixelsWide, maxPixelsHigh;
@property CGSize sizeInMillimeters;
@property unsigned int productID, vendorID, serialNum;
@end

@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(NSUInteger)w height:(NSUInteger)h refreshRate:(double)r;
@end

@interface CGVirtualDisplaySettings : NSObject
@property unsigned int hiDPI;
@property (retain) NSArray *modes;
@end

@interface CGVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)d;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)s;
@property (readonly) CGDirectDisplayID displayID;
@end

static CGDirectDisplayID make_virtual(uint32_t w, uint32_t h) {
    Class D = NSClassFromString(@"CGVirtualDisplayDescriptor"), V = NSClassFromString(@"CGVirtualDisplay"),
          S = NSClassFromString(@"CGVirtualDisplaySettings"), M = NSClassFromString(@"CGVirtualDisplayMode");
    if (!D || !V || !S || !M) return 0;
    if (w < 800 || h < 600) { w = 1920; h = 1080; }
    if (w > 2560) { h = h * 2560 / w; w = 2560; }
    CGVirtualDisplayDescriptor *desc = [D new];
    [desc setDispatchQueue:dispatch_get_main_queue()];
    desc.name = @"Remote Desk";
    desc.maxPixelsWide = w;
    desc.maxPixelsHigh = h;
    desc.sizeInMillimeters = CGSizeMake(w * 0.2646, h * 0.2646);   // 96 dpi
    desc.productID = 0x5244;
    desc.vendorID = 0x3456;
    desc.serialNum = 1;
    CGVirtualDisplay *display = [(CGVirtualDisplay *)[V alloc] initWithDescriptor:desc];
    if (!display) return 0;
    CGVirtualDisplaySettings *settings = [S new];
    settings.hiDPI = 0;
    settings.modes = @[[(CGVirtualDisplayMode *)[M alloc] initWithWidth:w height:h refreshRate:60]];
    if (![display applySettings:settings]) return 0;
    g_virtual = display;
    NSLog(@"remote-desk: no monitor, made a %u×%u display", w, h);
    return display.displayID;
}

static BOOL pixel_size(CGDirectDisplayID d, size_t *w, size_t *h) {
    CGDisplayModeRef mode = CGDisplayCopyDisplayMode(d);
    if (!mode) return NO;
    *w = CGDisplayModeGetPixelWidth(mode);
    *h = CGDisplayModeGetPixelHeight(mode);
    CGDisplayModeRelease(mode);
    return *w >= 64 && *h >= 64;
}

static SCDisplay *find_display(CGDirectDisplayID want) {
    __block SCDisplay *display = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [SCShareableContent getShareableContentWithCompletionHandler:^(SCShareableContent *content, NSError *err) {
        if (err) NSLog(@"remote-desk: %@", err);
        for (SCDisplay *d in content.displays)
            if (d.displayID == want) display = d;
        if (!display && !want) display = content.displays.firstObject;
        dispatch_semaphore_signal(sem);
    }];
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    return display;
}

int32_t rd_server_start(uint32_t maxWidth, uint32_t maxPixels, uint32_t fps, uint32_t bitrate, uint32_t vw, uint32_t vh,
                        rd_frame_cb cb, uint32_t *outW, uint32_t *outH) {
    if (!CGPreflightScreenCaptureAccess()) {
        CGRequestScreenCaptureAccess();
        return -1;
    }
    if (!g_queue) g_queue = dispatch_queue_create("remote-desk.capture", DISPATCH_QUEUE_SERIAL);

    uint32_t online = 0;
    CGGetOnlineDisplayList(0, NULL, &online);
    SCDisplay *display = online ? find_display(CGMainDisplayID()) : nil;
    if (!display && online) display = find_display(0);
    // A monitor switched off can stay listed with no mode at all: nothing to capture there.
    size_t w = 0, h = 0;
    if (display && !pixel_size(display.displayID, &w, &h)) display = nil;
    if (!display) {
        // No monitor, or none that shows anything: show a display the client's size.
        CGDirectDisplayID v = make_virtual(vw, vh);
        for (int i = 0; v && !display && i < 20; i++) {   // it takes a moment to show up
            usleep(150 * 1000);
            display = find_display(v);
        }
    }
    if (!display) return -2;
    // Ours has no CGDisplayMode, only the size ScreenCaptureKit reports (points, 1× here).
    if (!pixel_size(display.displayID, &w, &h)) {
        if (!g_virtual) return -2;
        w = (size_t)display.width;
        h = (size_t)display.height;
    }
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);

    CGDirectDisplayID did = display.displayID;
    g_display = did;
    g_bounds = g_start_bounds = CGDisplayBounds(did);
    if (w > maxWidth) { h = h * maxWidth / w; w = maxWidth; }
    if (maxPixels && w * h > maxPixels) {   // what the client's GPU decodes
        double s = sqrt((double)maxPixels / (double)(w * h));
        w = (size_t)(w * s);
        h = (size_t)(h * s);
    }
    w &= ~(size_t)1; h &= ~(size_t)1;

    __block int rc = 0;
    dispatch_sync(g_queue, ^{ rc = make_encoder((int)w, (int)h, (int)fps, (int)bitrate); });
    if (rc) return -3;

    SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:display excludingWindows:@[]];
    SCStreamConfiguration *cfg = [SCStreamConfiguration new];
    cfg.width = w;
    cfg.height = h;
    cfg.minimumFrameInterval = CMTimeMake(1, (int32_t)fps);
    cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    cfg.showsCursor = NO;   // the client draws its own cursor, without the round trip
    cfg.queueDepth = 5;
    // Sound capture came with macOS 13: before it, the picture only. (Not @available: it needs a
    // compiler runtime Rust's linker doesn't bring.)
    BOOL sound = [cfg respondsToSelector:@selector(setCapturesAudio:)];
    if (sound) {
        cfg.capturesAudio = YES;   // the whole Mac's sound, but not ours
        cfg.excludesCurrentProcessAudio = YES;
        cfg.sampleRate = 48000;
        cfg.channelCount = 2;
    }

    g_cb = cb;
    g_force_key = 1;
    g_output = [RDOutput new];
    g_stream = [[SCStream alloc] initWithFilter:filter configuration:cfg delegate:g_output];
    NSError *err = nil;
    if (!g_audio_queue) g_audio_queue = dispatch_queue_create("remote-desk.audio", DISPATCH_QUEUE_SERIAL);
    if (sound) {
        if (![g_stream addStreamOutput:g_output type:SCStreamOutputTypeAudio sampleHandlerQueue:g_audio_queue error:&err])
            NSLog(@"remote-desk: no sound: %@", err);
    }
    if (![g_stream addStreamOutput:g_output type:SCStreamOutputTypeScreen sampleHandlerQueue:g_queue error:&err]) {
        NSLog(@"remote-desk: %@", err);
        return -4;
    }
    [g_stream startCaptureWithCompletionHandler:^(NSError *e) {
        if (e) { NSLog(@"remote-desk: %@", e); rc = -5; }
        dispatch_semaphore_signal(sem);
    }];
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    if (rc) return rc;

    // Keep the display awake while someone is connected: a sleeping display sends no frames.
    IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep, kIOPMAssertionLevelOn,
                                CFSTR("Remote Desk session"), &g_awake);
    *outW = (uint32_t)w;
    *outH = (uint32_t)h;
    return 0;
}

void rd_server_stop(void) {
    g_cb = NULL;
    if (g_stream) {
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        [g_stream stopCaptureWithCompletionHandler:^(NSError *e) { dispatch_semaphore_signal(sem); }];
        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
        g_stream = nil;
        g_output = nil;
    }
    if (g_queue) dispatch_sync(g_queue, ^{
        if (g_enc) {
            VTCompressionSessionInvalidate(g_enc);
            CFRelease(g_enc);
            g_enc = NULL;
        }
        if (g_last) { CVPixelBufferRelease(g_last); g_last = NULL; }
        if (g_raw) { CVPixelBufferRelease(g_raw); g_raw = NULL; }
        if (g_pool) { CVPixelBufferPoolRelease(g_pool); g_pool = NULL; }   // the next session may be another size
    });
    if (g_awake) { IOPMAssertionRelease(g_awake); g_awake = 0; }
    g_virtual = nil;   // gone with its last reference
}

// Polled: a reconfiguration callback needs the main run loop to see the change, and doesn't always.
int32_t rd_server_changed(void) {
    return g_display && !CGRectEqualToRect(CGDisplayBounds(g_display), g_start_bounds);
}

void rd_server_keyframe(void) {
    g_force_key = 1;
    if (g_queue) dispatch_async(g_queue, ^{
        if (g_force_key && g_last) { encode(g_last); refine_later(); }
    });
}

void rd_server_set_bitrate(uint32_t bps) {
    if (g_queue) dispatch_async(g_queue, ^{
        g_bitrate = bps;
        if (g_enc) set_prop(kVTCompressionPropertyKey_AverageBitRate, (__bridge CFNumberRef)@(bps));
    });
}

// ---- Input ----

static CGEventSourceRef g_src;
static uint32_t g_buttons;        // bit per held button
static uint8_t g_keys[128];       // held keys, released when the client goes away
static CGPoint g_pos;
static uint64_t g_flags;          // modifiers the client last said were held
static double g_accX, g_accY;     // scroll remainders

static const struct { uint16_t code; uint64_t mask; } MODS[] = {
    {55, kCGEventFlagMaskCommand}, {54, kCGEventFlagMaskCommand},
    {56, kCGEventFlagMaskShift}, {60, kCGEventFlagMaskShift},
    {58, kCGEventFlagMaskAlternate}, {61, kCGEventFlagMaskAlternate},
    {59, kCGEventFlagMaskControl}, {62, kCGEventFlagMaskControl},
    {63, kCGEventFlagMaskSecondaryFn},
};

static CGPoint to_point(float x, float y) {
    if (g_display) g_bounds = CGDisplayBounds(g_display);   // the resolution may have just changed
    x = x < 0 ? 0 : x > 0.9999f ? 0.9999f : x;
    y = y < 0 ? 0 : y > 0.9999f ? 0.9999f : y;
    return CGPointMake(g_bounds.origin.x + x * g_bounds.size.width, g_bounds.origin.y + y * g_bounds.size.height);
}

static void post(CGEventRef e) {
    if (!e) return;
    CGEventPost(kCGHIDEventTap, e);
    CFRelease(e);
}

static void mouse_button(int button, int down, int clicks) {
    CGEventType t;
    CGMouseButton b;
    if (button == 0) { t = down ? kCGEventLeftMouseDown : kCGEventLeftMouseUp; b = kCGMouseButtonLeft; }
    else if (button == 1) { t = down ? kCGEventRightMouseDown : kCGEventRightMouseUp; b = kCGMouseButtonRight; }
    else { t = down ? kCGEventOtherMouseDown : kCGEventOtherMouseUp; b = (CGMouseButton)button; }
    if (down) g_buttons |= 1u << button; else g_buttons &= ~(1u << button);
    CGEventRef e = CGEventCreateMouseEvent(g_src, t, g_pos, b);
    CGEventSetFlags(e, (CGEventFlags)g_flags);
    CGEventSetIntegerValueField(e, kCGMouseEventClickState, clicks > 0 ? clicks : 1);
    if (button >= 2) CGEventSetIntegerValueField(e, kCGMouseEventButtonNumber, button);
    post(e);
}

static void key(int code, int down, uint64_t flags, int repeat) {
    CGEventRef e = CGEventCreateKeyboardEvent(g_src, (CGKeyCode)code, down);
    // Arrows and other keys arrive marked Fn and NumericPad by the client's keyboard. Fn passed on
    // turns arrows into Home/End/PageUp/PageDown here: keep Fn only while the Fn key is held.
    const uint64_t marks = kCGEventFlagMaskSecondaryFn | kCGEventFlagMaskNumericPad;
    flags = (flags & ~marks) | (CGEventGetFlags(e) & kCGEventFlagMaskNumericPad);
    if (g_keys[63] || (code == 63 && down)) flags |= kCGEventFlagMaskSecondaryFn;
    CGEventSetFlags(e, (CGEventFlags)flags);
    if (repeat) CGEventSetIntegerValueField(e, kCGKeyboardEventAutorepeat, 1);
    post(e);
    if (code < 128) g_keys[code] = down;
}

// A release lost on the way (⌘Tab moving focus, a dropped window) would leave a modifier or a
// button held here: clicks would select instead of click. The client says what is really held.
static void let_go(uint64_t flags, int skipKey, int32_t buttons, int skipButton) {
    for (size_t i = 0; i < sizeof MODS / sizeof MODS[0]; i++) {
        uint16_t c = MODS[i].code;
        if (c != skipKey && g_keys[c] && !(flags & MODS[i].mask)) key(c, 0, flags, 0);
    }
    if (buttons < 0) return;
    for (int b = 0; b < 32; b++)
        if (b != skipButton && (g_buttons & (1u << b)) && !(buttons & (1 << b))) mouse_button(b, 0, 1);
}

void rd_server_inject(const uint8_t *raw) {
    rd_event ev;
    memcpy(&ev, raw, sizeof ev);
    if (!g_src) g_src = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
    switch (ev.type) {
    case RD_EV_MOVE: {
        g_flags = ev.flags;
        let_go(ev.flags, -1, ev.keycode, -1);
        g_pos = to_point(ev.x, ev.y);
        CGEventType t = kCGEventMouseMoved;
        CGMouseButton b = kCGMouseButtonLeft;
        if (g_buttons & 1) t = kCGEventLeftMouseDragged;
        else if (g_buttons & 2) { t = kCGEventRightMouseDragged; b = kCGMouseButtonRight; }
        else if (g_buttons) { t = kCGEventOtherMouseDragged; b = kCGMouseButtonCenter; }
        CGEventRef e = CGEventCreateMouseEvent(g_src, t, g_pos, b);
        CGEventSetFlags(e, (CGEventFlags)g_flags);
        post(e);
        break;
    }
    case RD_EV_BUTTON:
        g_flags = ev.flags;
        let_go(ev.flags, -1, ev.keycode, ev.button);
        g_pos = to_point(ev.x, ev.y);
        if (ev.button < 32) mouse_button(ev.button, ev.down, ev.clicks);
        break;
    case RD_EV_SCROLL: {
        g_accX += ev.x;
        g_accY += ev.y;
        int32_t dx = (int32_t)g_accX, dy = (int32_t)g_accY;
        g_accX -= dx;
        g_accY -= dy;
        CGEventRef e = CGEventCreateScrollWheelEvent2(
            g_src, ev.precise ? kCGScrollEventUnitPixel : kCGScrollEventUnitLine, 2, dy, dx, 0);
        if (!e) break;
        CGEventSetLocation(e, g_pos);
        if (ev.precise) CGEventSetIntegerValueField(e, kCGScrollWheelEventIsContinuous, 1);
        if (ev.phase) CGEventSetIntegerValueField(e, kCGScrollWheelEventScrollPhase, ev.phase);
        if (ev.momentum) CGEventSetIntegerValueField(e, kCGScrollWheelEventMomentumPhase, ev.momentum);
        post(e);
        break;
    }
    case RD_EV_KEY:
        g_flags = ev.flags;
        let_go(ev.flags, ev.keycode, -1, -1);
        key(ev.keycode, ev.down, ev.flags, ev.clicks);
        break;
    case RD_EV_RELEASE_ALL:
        if (!g_src) break;
        for (int c = 0; c < 128; c++)
            if (g_keys[c]) key(c, 0, 0, 0);
        for (int b = 0; b < 32; b++)
            if (g_buttons & (1u << b)) mouse_button(b, 0, 1);
        break;
    }
}

// ---- Process ----

// 1: screen recording allowed, 2: accessibility (input) allowed. Asks for what's missing.
int32_t rd_server_check(void) {
    int r = 0;
    if (CGPreflightScreenCaptureAccess()) r |= 1; else CGRequestScreenCaptureAccess();
    NSDictionary *opts = @{(__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES};
    if (AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts)) r |= 2;
    return r;
}

void rd_server_main_loop(void) {
    NSApplicationLoad();
    CFRunLoopRun();
}

// ---- The pointer's shape, for the client to show: resize arrows, the screenshot crosshair ----

// 1 with a PNG (freed by rd_clip_free) when the system cursor changed since the last call.
int32_t rd_server_cursor(uint8_t **png, size_t *len, float *hx, float *hy, float *w, float *h) {
    __block int32_t r = 0;
    dispatch_sync(dispatch_get_main_queue(), ^{
        static uint64_t last;
        NSCursor *c = [NSCursor currentSystemCursor];
        NSImage *img = c.image;
        if (!img) return;
        CGImageRef cg = [img CGImageForProposedRect:NULL context:nil hints:nil];
        if (!cg) return;
        // A cheap fingerprint: the pixels and the hot spot.
        CFDataRef px = CGDataProviderCopyData(CGImageGetDataProvider(cg));
        uint64_t hash = 1469598103934665603ull;
        const uint8_t *p = CFDataGetBytePtr(px);
        for (CFIndex i = 0, n = CFDataGetLength(px); i < n; i++) hash = (hash ^ p[i]) * 1099511628211ull;
        CFRelease(px);
        hash ^= (uint64_t)(c.hotSpot.x * 1000) << 32 ^ (uint64_t)(c.hotSpot.y * 1000);
        if (hash == last) return;
        last = hash;
        NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:cg];
        NSData *d = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        if (!d.length) return;
        *len = d.length;
        *png = malloc(d.length);
        memcpy(*png, d.bytes, d.length);
        *hx = c.hotSpot.x;
        *hy = c.hotSpot.y;
        *w = img.size.width;
        *h = img.size.height;
        r = 1;
    });
    return r;
}
