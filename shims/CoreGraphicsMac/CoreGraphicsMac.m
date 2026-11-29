// macOS CGDisplay* APIs the Forge window code uses to enumerate monitors and modes.
// iOS has one display: the UIScreen, at its native pixel size and max refresh rate.
#import <UIKit/UIKit.h>
#import <Metal/Metal.h>
#import <dlfcn.h>
#include "../common/shimlog.h"

typedef uint32_t CGDirectDisplayID;
typedef struct CGDisplayMode { size_t w, h; double hz; } *CGDisplayModeRef;
const CFStringRef kCGDisplayShowDuplicateLowResolutionModes = CFSTR("kCGDisplayShowDuplicateLowResolutionModes");

static CGSize NativeSize(void)
{
    // The game's display mode is the lit screen's game area (safe area taken out) at the render scale, the same
    // size the AppKit shim writes into the game's settings. Looked up at run time: AppKit is another framework.
    CGSize (*area)(void) = dlsym(RTLD_DEFAULT, "HadesCachedGameArea");
    CGFloat (*scale)(void) = dlsym(RTLD_DEFAULT, "HadesBackingScale");
    if (area && scale) {
        CGSize a = area();
        CGFloat k = scale();
        if (a.width > 0 && a.height > 0) return CGSizeMake(round(a.width * k), round(a.height * k));
    }
    __block CGSize s;
    void (^get)(void) = ^{
        CGRect b = UIScreen.mainScreen.nativeBounds;   // portrait pixels
        s = CGSizeMake(MAX(b.size.width, b.size.height), MIN(b.size.width, b.size.height));
    };
    if (NSThread.isMainThread) get(); else dispatch_sync(dispatch_get_main_queue(), get);
    return s;
}

static CGDisplayModeRef NewModeOfSize(CGSize s)
{
    CGDisplayModeRef m = calloc(1, sizeof *m);
    m->w = (size_t)s.width; m->h = (size_t)s.height;
    m->hz = UIScreen.mainScreen.maximumFramesPerSecond;
    return m;
}

static CGDisplayModeRef NewMode(void) { return NewModeOfSize(NativeSize()); }

CGDirectDisplayID CGMainDisplayID(void) { return 1; }

CGError CGGetOnlineDisplayList(uint32_t max, CGDirectDisplayID *displays, uint32_t *count)
{
    if (displays && max) displays[0] = 1;
    if (count) *count = 1;
    return 0;
}

CGDisplayModeRef CGDisplayCopyDisplayMode(CGDirectDisplayID d) { return NewMode(); }

CFArrayRef CGDisplayCopyAllDisplayModes(CGDirectDisplayID d, CFDictionaryRef opts)
{
    // The game builds its Resolution list once, before UIKit is up, when a foldable shows only its outer screen.
    // List every screen's game size seen so far (the AppKit shim saves one per screen), at the render scale, so the
    // lit screen's size is always there to pick, largest first. Callers never free the modes; a one-off query.
    NSMutableArray<NSValue *> *sizes = [NSMutableArray arrayWithObject:[NSValue valueWithCGSize:NativeSize()]];
    CGFloat (*scale)(void) = dlsym(RTLD_DEFAULT, "HadesBackingScale");
    NSDictionary *prefs = NSUserDefaults.standardUserDefaults.dictionaryRepresentation;
    for (NSString *key in prefs) {
        if (![key hasPrefix:@"HadesGameAreaPt "] || ![prefs[key] isKindOfClass:NSString.class] || !scale) continue;
        CGSize a = CGSizeFromString(prefs[key]);
        CGSize px = CGSizeMake(round(a.width * scale()), round(a.height * scale()));
        if (px.width > 0 && ![sizes containsObject:[NSValue valueWithCGSize:px]]) [sizes addObject:[NSValue valueWithCGSize:px]];
    }
    [sizes sortUsingComparator:^NSComparisonResult(NSValue *a, NSValue *b) {
        return [@(b.CGSizeValue.width * b.CGSizeValue.height) compare:@(a.CGSizeValue.width * a.CGSizeValue.height)];
    }];
    const void *vals[8];
    CFIndex n = 0;
    for (NSValue *v in sizes) if (n < 8) vals[n++] = NewModeOfSize(v.CGSizeValue);
    return CFArrayCreate(NULL, vals, n, NULL);
}

size_t CGDisplayModeGetPixelWidth(CGDisplayModeRef m) { return m ? m->w : 0; }
size_t CGDisplayModeGetPixelHeight(CGDisplayModeRef m) { return m ? m->h : 0; }
double CGDisplayModeGetRefreshRate(CGDisplayModeRef m) { return m ? m->hz : 60; }
void CGDisplayModeRelease(CGDisplayModeRef m) { free(m); }

CGSize CGDisplayScreenSize(CGDirectDisplayID d)
{
    return CGSizeMake(163, 75);   // physical mm, approximate for a 6.9" phone; only used for DPI hints
}

CGError CGWarpMouseCursorPosition(CGPoint p) { SHIM_STUB(); return 0; }

id<MTLDevice> CGDirectDisplayCopyCurrentMetalDevice(CGDirectDisplayID d)
{
    return MTLCreateSystemDefaultDevice();
}
