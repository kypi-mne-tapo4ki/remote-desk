// The clipboard, the same on both Macs: text, or an image as PNG.
#import <AppKit/AppKit.h>
#include "rd.h"

enum { CLIP_TEXT = 1, CLIP_PNG = 2 };

static NSInteger g_seen = -1;   // the change count already sent or written by us

static void on_main(dispatch_block_t b) {
    if ([NSThread isMainThread]) b(); else dispatch_sync(dispatch_get_main_queue(), b);
}

// 1 with a malloc'd copy (freed by rd_clip_free) when the clipboard changed since the last call.
// The first call only notes where it is: what was copied before connecting stays where it was.
int32_t rd_clip_poll(uint8_t **data, size_t *len, int32_t *kind) {
    __block int32_t r = 0;
    on_main(^{
        NSPasteboard *pb = NSPasteboard.generalPasteboard;
        NSInteger count = pb.changeCount;   // reading the count alone asks no permission
        if (g_seen < 0 || count == g_seen) { g_seen = count; return; }
        g_seen = count;
        NSData *d = nil;
        NSString *type = [pb availableTypeFromArray:@[NSPasteboardTypeString, NSPasteboardTypePNG, NSPasteboardTypeTIFF]];
        if ([type isEqualToString:NSPasteboardTypeString]) {
            d = [[pb stringForType:NSPasteboardTypeString] dataUsingEncoding:NSUTF8StringEncoding];
            *kind = CLIP_TEXT;
        } else if ([type isEqualToString:NSPasteboardTypePNG]) {
            d = [pb dataForType:NSPasteboardTypePNG];
            *kind = CLIP_PNG;
        } else if (type) {
            NSBitmapImageRep *rep = [NSBitmapImageRep imageRepWithData:[pb dataForType:NSPasteboardTypeTIFF]];
            d = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
            *kind = CLIP_PNG;
        }
        if (!d.length || d.length > 32 << 20) return;
        *len = d.length;
        *data = malloc(d.length);
        memcpy(*data, d.bytes, d.length);
        r = 1;
    });
    return r;
}

void rd_clip_free(uint8_t *data) {
    free(data);
}

void rd_clip_set(const uint8_t *data, size_t len, int32_t kind) {
    NSData *d = [NSData dataWithBytes:data length:len];
    on_main(^{
        NSPasteboard *pb = NSPasteboard.generalPasteboard;
        [pb clearContents];
        if (kind == CLIP_TEXT) {
            NSString *s = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
            if (s) [pb setString:s forType:NSPasteboardTypeString];
        } else if (kind == CLIP_PNG) {
            [pb setData:d forType:NSPasteboardTypePNG];
            // Many apps paste only TIFF.
            NSBitmapImageRep *rep = [NSBitmapImageRep imageRepWithData:d];
            NSData *tiff = rep.TIFFRepresentation;
            if (tiff) [pb setData:tiff forType:NSPasteboardTypeTIFF];
        }
        g_seen = pb.changeCount;   // not to send it straight back
    });
}
