// Frame rate, render resolution, MetalFX upscaling and battery mode, set in iPhone Settings > Hades II
// (app/Settings.bundle) and applied while the game runs.
//
// Frame rate: ProMotion only shows a new frame on a 120 Hz tick, so a game that misses 8.3 ms shows the
// frame at 16.7 ms and stutters. A fixed rate votes that rate to the display (CADisplayLink) and
// presents each frame no sooner than 1/rate after the last (presentDrawable:afterMinimumDuration:),
// which spaces frames evenly. "Variable" (0) lets the display run up to its maximum, as before.
//
// Resolution: the game sizes its drawable from the window's backing scale (HadesBackingScale), so a
// scale below the screen's renders fewer pixels. With MetalFX on, the game draws into its own texture
// at that size and MTLFXSpatialScaler upscales it into a full-size drawable just before it is presented;
// with it off, Core Animation stretches the smaller drawable.
//
// Battery mode: in Low Power Mode, or when iOS rates the device serious or critical, the frame rate
// drops to 60 (or stays lower if set lower) until the condition passes.
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <QuartzCore/QuartzCore.h>
#import <mach/mach.h>
#import <sys/resource.h>
#import <mach/mach_time.h>
#import <objc/runtime.h>
#import <stdatomic.h>
#import "AppKitShim.h"

#pragma mark - Settings

static NSUserDefaults *Defaults(void) { return NSUserDefaults.standardUserDefaults; }

/// The defaults the Settings page shows, for keys the player has not changed (Settings writes nothing until then).
/// Registered as the shim loads, since the game reads the render scale before Metal starts.
__attribute__((constructor)) static void RegisterDefaults(void)
{
    [Defaults() registerDefaults:@{
        @"HadesFrameRate": @60,          // 0 = variable, up to the display's maximum
        @"HadesRenderScale": @2.0,       // points-to-pixels; the screen's own scale (3.0 on iPhone) is native
        @"HadesUpscaler": @"metalfx",    // "metalfx" or "standard"
        @"HadesBatteryMode": @YES,
    }];
}

static NSInteger MaxRate(void) { return MAX(UIScreen.mainScreen.maximumFramesPerSecond, 60); }

/// The rate frames are paced at now; 0 means variable.
static NSInteger ComputeCap(void)
{
    NSInteger cap = [Defaults() integerForKey:@"HadesFrameRate"];
    if (cap <= 0 || cap >= MaxRate()) cap = cap <= 0 ? 0 : MaxRate();
    NSProcessInfo *info = NSProcessInfo.processInfo;
    // Critical, not serious: at 2x the phone holds about 110 fps for long stretches at "serious", and iOS itself
    // lowers the refresh rate at "critical", so this only steps in where iOS would anyway.
    BOOL saving = info.lowPowerModeEnabled || info.thermalState >= NSProcessInfoThermalStateCritical;
    if ([Defaults() boolForKey:@"HadesBatteryMode"] && saving && (cap == 0 || cap > 60)) cap = 60;
    return cap;
}

static _Atomic NSInteger gCap = -1;     // -1 until applied
static _Atomic BOOL gUpscale;           // MetalFX path on for this session (resolution is fixed at launch)
static CADisplayLink *gRateVote;
static NSString *gReason = @"";

NSInteger HadesDisplayCap(void) { return gCap; }
const char *HadesDisplayUpscaler(void) { return gUpscale ? "MetalFX" : "standard"; }

static void ApplyRate(void)
{
    NSInteger cap = ComputeCap();
    NSInteger max = MaxRate();
    if (gRateVote) {
        // A fixed rate holds the panel there; variable lets ProMotion pick, as before (80 keeps it off 60 Hz idle).
        gRateVote.preferredFrameRateRange = cap > 0 ? CAFrameRateRangeMake(cap, cap, cap)
                                                    : CAFrameRateRangeMake(MIN(max, 80), max, max);
    }
    NSInteger old = atomic_exchange(&gCap, cap);
    if (old != cap) {
        NSProcessInfo *info = NSProcessInfo.processInfo;
        gReason = info.lowPowerModeEnabled ? @" (Low Power Mode)" : info.thermalState >= NSProcessInfoThermalStateCritical ? @" (device very hot)" : @"";
        if (cap > 0) SHIM_LOG("display: %ld fps, paced%s", (long)cap, gReason.UTF8String);
        else SHIM_LOG("display: variable, up to %ld Hz", (long)max);
    }
}

@interface HadesRateVoteTarget : NSObject
@end
@implementation HadesRateVoteTarget
- (void)tick:(CADisplayLink *)link {}
@end

void HadesOverlayStart(void);

void HadesDisplayStart(void)
{
    HadesOverlayStart();
    UIDevice.currentDevice.batteryMonitoringEnabled = YES;   // battery level in the perf log
    static HadesRateVoteTarget *target;
    target = [HadesRateVoteTarget new];
    // An active display link with a preferred range is how a present-driven Metal app tells ProMotion its rate.
    gRateVote = [CADisplayLink displayLinkWithTarget:target selector:@selector(tick:)];
    [gRateVote addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    ApplyRate();
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    for (NSNotificationName name in @[NSProcessInfoPowerStateDidChangeNotification, NSProcessInfoThermalStateDidChangeNotification,
                                      NSUserDefaultsDidChangeNotification, UIApplicationDidBecomeActiveNotification])
        [nc addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) { ApplyRate(); }];
}

#pragma mark - MetalFX: the game draws into its own texture, upscaled into the real drawable

@interface HadesProxyDrawable : NSObject <CAMetalDrawable>
@property (nonatomic, strong) id<CAMetalDrawable> real;
@property (nonatomic, strong) id<MTLTexture> texture;
@property (nonatomic, weak) CAMetalLayer *layer;
@end

@implementation HadesProxyDrawable
- (void)present { [self.real present]; }   // the game presents through its command buffer, which upscales first
- (void)presentAtTime:(CFTimeInterval)t { [self.real presentAtTime:t]; }
- (void)presentAfterMinimumDuration:(CFTimeInterval)d { [self.real presentAfterMinimumDuration:d]; }
- (void)addPresentedHandler:(MTLDrawablePresentedHandler)block
{
    __weak HadesProxyDrawable *weakSelf = self;
    [self.real addPresentedHandler:^(id<MTLDrawable> d) { if (weakSelf) block(weakSelf); }];
}
- (CFTimeInterval)presentedTime { return self.real.presentedTime; }
- (NSUInteger)drawableID { return self.real.drawableID; }
- (id)forwardingTargetForSelector:(SEL)sel { return self.real; }
@end

static char kRequestedSize;

static CGSize RequestedSize(CAMetalLayer *layer)
{
    NSValue *v = objc_getAssociatedObject(layer, &kRequestedSize);
    return v ? v.CGSizeValue : CGSizeZero;
}

static IMP sSetDrawableSize, sDrawableSize, sSetFramebufferOnly, sNextDrawable, sPresent;

static CGSize gDrawSize;   // what the game last asked to draw at, for the performance readout

static void LayerSetDrawableSize(CAMetalLayer *self, SEL _cmd, CGSize size)
{
    gDrawSize = size;
    if (!gUpscale) { ((void (*)(id, SEL, CGSize))sSetDrawableSize)(self, _cmd, size); return; }
    // The real drawable is the screen's pixels for this layer; the game's size is what it draws at.
    CGFloat screen = UIScreen.mainScreen.scale, factor = screen / HadesBackingScale();
    CGSize bounds = self.bounds.size;
    CGSize full = bounds.width > 0 ? CGSizeMake(round(bounds.width * screen), round(bounds.height * screen))
                                   : CGSizeMake(round(size.width * factor), round(size.height * factor));
    if (size.width >= full.width * 0.98) {
        // Already the screen's size (or more): nothing to upscale.
        objc_setAssociatedObject(self, &kRequestedSize, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        ((void (*)(id, SEL, CGSize))sSetDrawableSize)(self, _cmd, size);
        SHIM_LOG("display: game draws %.0fx%.0f, the screen's size; no upscaling", size.width, size.height);
        return;
    }
    objc_setAssociatedObject(self, &kRequestedSize, [NSValue valueWithCGSize:size], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    ((void (*)(id, SEL, CGSize))sSetDrawableSize)(self, _cmd, full);
    SHIM_LOG("display: game draws %.0fx%.0f, MetalFX upscales to %.0fx%.0f", size.width, size.height, full.width, full.height);
}

static CGSize LayerDrawableSize(CAMetalLayer *self, SEL _cmd)
{
    CGSize requested = gUpscale ? RequestedSize(self) : CGSizeZero;
    return requested.width > 0 ? requested : ((CGSize (*)(id, SEL))sDrawableSize)(self, _cmd);
}

static void LayerSetFramebufferOnly(CAMetalLayer *self, SEL _cmd, BOOL only)
{
    // The upscaler writes the drawable from a compute pass, which a framebuffer-only texture forbids.
    ((void (*)(id, SEL, BOOL))sSetFramebufferOnly)(self, _cmd, gUpscale ? NO : only);
}

// Proxies are returned at +0, as nextDrawable returns, without an autorelease pool (the game's render
// thread has none): a short ring keeps each alive well past the frames in flight.
static HadesProxyDrawable *gRing[8];
static unsigned gRingNext;
static id<MTLTexture> gCanvas;

static _Atomic uint64_t gOverlayFrames, gOverlayWorst, gOverlayLast, gOverlayGPUSum, gOverlayGPUCount;

static void *LayerNextDrawable(CAMetalLayer *self, SEL _cmd)
{
    uint64_t now = mach_absolute_time(), last = atomic_exchange(&gOverlayLast, now);
    if (last && now - last > gOverlayWorst) gOverlayWorst = now - last;
    gOverlayFrames++;
    void *raw = ((void *(*)(id, SEL))sNextDrawable)(self, _cmd);
    CGSize requested = gUpscale ? RequestedSize(self) : CGSizeZero;
    if (!raw || requested.width <= 0) return raw;
    id<CAMetalDrawable> real = (__bridge id<CAMetalDrawable>)raw;
    if (!gCanvas || gCanvas.width != (NSUInteger)requested.width || gCanvas.height != (NSUInteger)requested.height
        || gCanvas.pixelFormat != real.texture.pixelFormat) {
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:real.texture.pixelFormat
                                                                                     width:(NSUInteger)requested.width
                                                                                    height:(NSUInteger)requested.height mipmapped:NO];
        d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        d.storageMode = MTLStorageModePrivate;
        gCanvas = [self.device newTextureWithDescriptor:d];
    }
    HadesProxyDrawable *proxy = [HadesProxyDrawable new];
    proxy.real = real;
    proxy.texture = gCanvas;
    proxy.layer = self;
    gRing[gRingNext++ % 8] = proxy;
    return (__bridge void *)proxy;
}

static id<MTLFXSpatialScaler> gScaler;

static BOOL EncodeUpscale(id<MTLCommandBuffer> cb, HadesProxyDrawable *p)
{
    id<MTLTexture> in = p.texture, out = p.real.texture;
    if (!gScaler || gScaler.inputWidth != in.width || gScaler.inputHeight != in.height
        || gScaler.outputWidth != out.width || gScaler.outputHeight != out.height) {
        MTLFXSpatialScalerDescriptor *d = [MTLFXSpatialScalerDescriptor new];
        d.inputWidth = in.width; d.inputHeight = in.height;
        d.outputWidth = out.width; d.outputHeight = out.height;
        d.colorTextureFormat = in.pixelFormat;
        d.outputTextureFormat = out.pixelFormat;
        d.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;   // the game's final, tone-mapped image
        gScaler = [d newSpatialScalerWithDevice:cb.device];
        if (!gScaler) { SHIM_LOG("display: MetalFX scaler unavailable for %lux%lu -> %lux%lu", (unsigned long)in.width,
                                 (unsigned long)in.height, (unsigned long)out.width, (unsigned long)out.height); return NO; }
        if ((out.usage & gScaler.outputTextureUsage) != gScaler.outputTextureUsage) {
            SHIM_LOG("display: drawable usage 0x%lx lacks MetalFX's 0x%lx", (unsigned long)out.usage, (unsigned long)gScaler.outputTextureUsage);
            gScaler = nil;
            return NO;
        }
    }
    gScaler.colorTexture = in;
    gScaler.outputTexture = out;
    gScaler.inputContentWidth = in.width;
    gScaler.inputContentHeight = in.height;
    [gScaler encodeToCommandBuffer:cb];
    return YES;
}

static _Thread_local BOOL tPresenting;

static void CommandBufferPresent(id<MTLCommandBuffer> self, SEL _cmd, id<MTLDrawable> drawable)
{
    id<MTLDrawable> real = drawable;
    if ([(id)drawable isKindOfClass:HadesProxyDrawable.class]) {
        HadesProxyDrawable *p = (HadesProxyDrawable *)drawable;
        real = p.real;
        if (!EncodeUpscale(self, p)) {
            // Without an upscaler the drawable would show nothing the game drew: go back to standard scaling,
            // with the drawable at the size the game draws.
            gUpscale = NO;
            CAMetalLayer *layer = p.layer;
            CGSize requested = RequestedSize(layer);
            if (layer && requested.width > 0) ((void (*)(id, SEL, CGSize))sSetDrawableSize)(layer, @selector(setDrawableSize:), requested);
            SHIM_LOG("display: MetalFX off for this session; Core Animation scales the picture");
        }
    }
    // The GPU time of the command buffer that presents, for the performance overlay (most of a frame's work).
    [self addCompletedHandler:^(id<MTLCommandBuffer> cb) {
        CFTimeInterval gpu = cb.GPUEndTime - cb.GPUStartTime;
        if (gpu > 0 && gpu < 1) { gOverlayGPUSum += (uint64_t)(gpu * 1e6); gOverlayGPUCount++; }
    }];
    NSInteger cap = gCap;
    if (cap > 0 && !tPresenting) {
        tPresenting = YES;
        [self presentDrawable:real afterMinimumDuration:1.0 / cap];
        tPresenting = NO;
        return;
    }
    ((void (*)(id, SEL, id))sPresent)(self, _cmd, real);
}

/// Swizzles before the game creates its layer and first command buffer (called from PatchMetal).
void HadesDisplayPatchMetal(id<MTLDevice> device)
{
    RegisterDefaults();   // PatchMetal runs from another file's constructor, possibly before this file's
    BOOL wantFX = [[Defaults() stringForKey:@"HadesUpscaler"] isEqualToString:@"metalfx"];
    BOOL belowNative = HadesBackingScale() < UIScreen.mainScreen.scale - 0.01;
    gUpscale = wantFX && belowNative && [MTLFXSpatialScalerDescriptor supportsDevice:device];
    SHIM_LOG("display: render scale %.2f of %.1f, upscaler %s", HadesBackingScale(), UIScreen.mainScreen.scale,
             gUpscale ? "MetalFX" : belowNative ? "standard (Core Animation)" : "none (native)");

    Class lc = CAMetalLayer.class;
    sSetDrawableSize = method_setImplementation(class_getInstanceMethod(lc, @selector(setDrawableSize:)), (IMP)LayerSetDrawableSize);
    sDrawableSize = method_setImplementation(class_getInstanceMethod(lc, @selector(drawableSize)), (IMP)LayerDrawableSize);
    sSetFramebufferOnly = method_setImplementation(class_getInstanceMethod(lc, @selector(setFramebufferOnly:)), (IMP)LayerSetFramebufferOnly);
    sNextDrawable = method_setImplementation(class_getInstanceMethod(lc, @selector(nextDrawable)), (IMP)LayerNextDrawable);

    id<MTLCommandQueue> queue = [device newCommandQueue];
    Class cbc = object_getClass([queue commandBuffer]);
    Method present = class_getInstanceMethod(cbc, @selector(presentDrawable:));
    sPresent = method_setImplementation(present, (IMP)CommandBufferPresent);
}

#pragma mark - Performance overlay (Settings > Show Performance)

static UILabel *gOverlay;
static uint64_t gLastEnergy, gLastSample;

/// The energy iOS has billed to the game so far, in nanojoules (rusage v6); 0 when unavailable. It covers the CPU
/// cores the game ran on, not the GPU, the screen or the radios.
extern int proc_pid_rusage(int pid, int flavor, rusage_info_t *buffer);   // libproc; the iOS SDK has no header for it

static uint64_t TaskEnergy(void)
{
    struct rusage_info_v6 ri;
    return proc_pid_rusage(getpid(), RUSAGE_INFO_V6, (rusage_info_t *)&ri) == 0 ? ri.ri_energy_nj : 0;
}

static void UpdateOverlay(void)
{
    BOOL want = [Defaults() boolForKey:@"HadesShowPerformance"];
    UIWindow *window = HadesRootViewController.view.window;
    if (!want || !window) { gOverlay.hidden = YES; return; }
    if (!gOverlay) {
        gOverlay = [UILabel new];
        gOverlay.font = [UIFont monospacedDigitSystemFontOfSize:11 weight:UIFontWeightSemibold];
        gOverlay.textColor = UIColor.whiteColor;
        gOverlay.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
        gOverlay.userInteractionEnabled = NO;
        gOverlay.layer.cornerRadius = 4;
        gOverlay.clipsToBounds = YES;
        gOverlay.textAlignment = NSTextAlignmentCenter;
    }
    if (gOverlay.superview != window) [window addSubview:gOverlay];
    [window bringSubviewToFront:gOverlay];
    gOverlay.hidden = NO;

    static double ticksToMs;
    if (!ticksToMs) { mach_timebase_info_data_t tb; mach_timebase_info(&tb); ticksToMs = (double)tb.numer / tb.denom / 1e6; }
    uint64_t now = mach_absolute_time(), energy = TaskEnergy();
    double seconds = gLastSample ? (now - gLastSample) * ticksToMs / 1000.0 : 0;
    double fps = seconds > 0 ? atomic_exchange(&gOverlayFrames, 0) / seconds : 0;
    double worst = atomic_exchange(&gOverlayWorst, 0) * ticksToMs;
    uint64_t gpuCount = atomic_exchange(&gOverlayGPUCount, 0), gpuSum = atomic_exchange(&gOverlayGPUSum, 0);
    double watts = seconds > 0 && energy && gLastEnergy ? (energy - gLastEnergy) / 1e9 / seconds : 0;
    gLastSample = now; gLastEnergy = energy;
    static const char *heat[] = { "cool", "fair", "hot", "critical" };
    NSInteger thermal = MIN(MAX((NSInteger)NSProcessInfo.processInfo.thermalState, 0), 3);
    CGSize layer = HadesRootViewController.view.bounds.size;
    CGFloat scale = window.windowScene.screen.scale;
    BOOL scaled = gDrawSize.width > 0 && gDrawSize.width < layer.width * scale * 0.98;
    NSString *res = gDrawSize.width > 0 ? [NSString stringWithFormat:@"%.0fx%.0f %s", gDrawSize.width, gDrawSize.height,
                                           !scaled ? "native" : gUpscale ? "MetalFX" : "scaled"] : @"";
    gOverlay.text = [NSString stringWithFormat:@" %.0f fps  worst %.0f ms  GPU %.1f ms  CPU %.1f W  %s  %@ ",
                     fps, worst, gpuCount ? gpuSum / 1000.0 / gpuCount : 0.0, watts, heat[thermal], res];
    [gOverlay sizeToFit];
    UIEdgeInsets inset = window.safeAreaInsets;
    CGRect f = gOverlay.frame;
    f.size.height += 6;
    // Bottom centre, above the home-swipe strip: the touch controls use the top corners and both sides.
    f.origin = CGPointMake(round((window.bounds.size.width - f.size.width) / 2),
                           window.bounds.size.height - MAX(inset.bottom, 34) - f.size.height - 4);
    gOverlay.frame = f;
}

/// Starts the half-second overlay refresh; it costs nothing while the setting is off.
void HadesOverlayStart(void)
{
    [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *t) { UpdateOverlay(); }];
}
