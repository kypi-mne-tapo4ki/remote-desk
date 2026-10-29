// The clipboard, the same on both Macs: text, an image as PNG, or files.
#import <AppKit/AppKit.h>
#include "rd.h"

enum { CLIP_TEXT = 1, CLIP_PNG = 2, CLIP_FILES = 5 };
enum { FILES_COPIED = 1, FILES_DROPPED = 2 };

// Files copied here and not sent yet: they go only when the other Mac pastes.
static NSArray<NSURL *> *g_pending;

static NSInteger g_seen = -1;   // the change count already sent or written by us

static void on_main(dispatch_block_t b) {
    if ([NSThread isMainThread]) b(); else dispatch_sync(dispatch_get_main_queue(), b);
}

static int run(NSString *tool, NSArray *args) {
    NSTask *t = [NSTask new];
    t.executableURL = [NSURL fileURLWithPath:tool];
    t.arguments = args;
    if (![t launchAndReturnError:nil]) return -1;
    [t waitUntilExit];
    return t.terminationStatus;
}

// Zips the items (files and folders) into one archive in the temporary folder: its path, or nil.
// Clones first (instant on APFS), so ditto lays them side by side at the archive's root.
NSString *rd_zip_files(NSArray<NSURL *> *urls) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *tag = [NSString stringWithFormat:@"remote-desk-out-%d-%u", getpid(), arc4random()];
    NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:tag];
    NSString *zip = [dir stringByAppendingString:@".zip"];
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    BOOL ok = urls.count > 0;
    for (NSURL *u in urls) {
        NSString *to = [dir stringByAppendingPathComponent:u.lastPathComponent];
        if (run(@"/bin/cp", @[@"-cR", u.path, to]) != 0) ok = NO;
    }
    if (ok) ok = run(@"/usr/bin/ditto", @[@"-c", @"-k", @"--sequesterRsrc", dir, zip]) == 0;
    [fm removeItemAtPath:dir error:nil];
    return ok ? zip : nil;
}

// Files from the other Mac: into Downloads/Remote Desk/<when>; copied ones go on the clipboard
// (⌘V in the Finder pastes them), dropped ones are shown in the Finder.
void rd_files_received(const char *zipPath, int32_t why) {
    NSString *zip = [NSString stringWithUTF8String:zipPath];
    NSDateFormatter *f = [NSDateFormatter new];
    f.dateFormat = @"yyyy-MM-dd HH.mm.ss";
    NSURL *downloads = [NSFileManager.defaultManager URLsForDirectory:NSDownloadsDirectory inDomains:NSUserDomainMask].firstObject;
    NSURL *dest = [[downloads URLByAppendingPathComponent:@"Remote Desk"] URLByAppendingPathComponent:[f stringFromDate:NSDate.date]];
    [NSFileManager.defaultManager createDirectoryAtURL:dest withIntermediateDirectories:YES attributes:nil error:nil];
    if (run(@"/usr/bin/ditto", @[@"-x", @"-k", zip, dest.path]) != 0) return;
    NSArray<NSURL *> *items = [NSFileManager.defaultManager contentsOfDirectoryAtURL:dest includingPropertiesForKeys:nil
                                                                            options:NSDirectoryEnumerationSkipsHiddenFiles error:nil];
    if (!items.count) return;
    on_main(^{
        if (why == FILES_COPIED) {
            NSPasteboard *pb = NSPasteboard.generalPasteboard;
            [pb clearContents];
            [pb writeObjects:items];
            g_seen = pb.changeCount;
        } else {
            [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:items];
        }
    });
}

int32_t rd_clip_has_files(void) {
    __block BOOL has = NO;
    on_main(^{ has = g_pending.count > 0; });
    return has;
}

// The files copied here, zipped, for the other Mac that pastes them (freed by rd_clip_free).
char *rd_clip_take_files(void) {
    __block NSArray<NSURL *> *files = nil;
    on_main(^{
        files = g_pending;
        g_pending = nil;
    });
    NSString *zip = files.count ? rd_zip_files(files) : nil;
    return zip ? strdup(zip.fileSystemRepresentation) : NULL;
}

// 1 with a malloc'd copy (freed by rd_clip_free) when the clipboard changed since the last call;
// for files (kind 5) nothing is copied, they're only noted for rd_clip_take_files.
// The first call only notes where it is: what was copied before connecting stays where it was.
int32_t rd_clip_poll(uint8_t **data, size_t *len, int32_t *kind) {
    __block int32_t r = 0;
    on_main(^{
        NSPasteboard *pb = NSPasteboard.generalPasteboard;
        NSInteger count = pb.changeCount;   // reading the count alone asks no permission
        if (g_seen < 0 || count == g_seen) { g_seen = count; return; }
        g_seen = count;
        NSData *d = nil;
        // Files copied in the Finder (they also come with their names as text and an icon).
        NSArray<NSURL *> *files = [pb readObjectsForClasses:@[NSURL.class]
                                                   options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
        g_pending = files.count ? files : nil;
        if (files.count) {
            *kind = CLIP_FILES;
            *data = NULL;
            *len = 0;
            r = 1;
            return;
        }
        NSString *type = files.count ? nil : [pb availableTypeFromArray:@[NSPasteboardTypeString, NSPasteboardTypePNG, NSPasteboardTypeTIFF]];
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
