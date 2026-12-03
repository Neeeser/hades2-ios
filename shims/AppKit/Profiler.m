// A sampling profiler for finding what the game does during slow frames (HadesProfile=YES; off otherwise).
//
// A background thread suspends the game's main thread and its render thread every few milliseconds
// (HadesProfileIntervalMs, default 5), reads the program counter and the frame-pointer chain, and resumes
// them. Sampling every millisecond held the render thread up often enough to drop the game to 40 fps, so
// each report also prints how long the threads were held, to show what the profiler itself costs. Telemetry.m marks each slow
// frame's time span; every 10 s this prints, per thread, the functions most often on the stack inside
// slow frames and outside them, so the difference shows what the stalls are made of.
#import <dlfcn.h>
#import <mach/mach.h>
#import <mach/mach_time.h>
#import <pthread.h>
#import "AppKitShim.h"

#define kMaxSamples 200000
#define kDepth 12   // deep enough to see who called an OS wait during a slow frame

typedef struct {
    uint64_t time;
    uint8_t thread;   // 0 main, 1 render
    uintptr_t pc[kDepth];
} Sample;

static Sample *gSamples;
static _Atomic unsigned gCount;
static mach_port_t gThreads[2];
static _Atomic BOOL gEnabled;
static double gTicksToMs;
static _Atomic uint64_t gHeldTicks;   // time the sampled threads spent suspended, since the last report
static useconds_t gInterval = 5000;

// Slow frame spans, appended by Telemetry.m on the render thread.
#define kMaxSpans 4096
static uint64_t gSpanStart[kMaxSpans], gSpanEnd[kMaxSpans];
static _Atomic unsigned gSpans;

void HadesProfilerNoteSlowFrame(uint64_t start, uint64_t end)
{
    if (!gEnabled) return;
    unsigned i = gSpans;
    if (i >= kMaxSpans) return;
    gSpanStart[i] = start; gSpanEnd[i] = end;
    gSpans = i + 1;
}

void HadesProfilerSetRenderThread(void)
{
    if (gEnabled && !gThreads[1]) gThreads[1] = pthread_mach_thread_np(pthread_self());
}

static BOOL Readable(uintptr_t p) { return p > 0x100000000ull && p < 0x7fffffffffffull && (p & 7) == 0; }

static void SampleThread(int which)
{
    mach_port_t t = gThreads[which];
    if (!t) return;
    uint64_t held = mach_absolute_time();
    if (thread_suspend(t) != KERN_SUCCESS) return;
    arm_thread_state64_t st;
    mach_msg_type_number_t n = ARM_THREAD_STATE64_COUNT;
    if (thread_get_state(t, ARM_THREAD_STATE64, (thread_state_t)&st, &n) == KERN_SUCCESS) {
        unsigned i = gCount;
        if (i < kMaxSamples) {
            Sample *s = &gSamples[i];
            s->time = mach_absolute_time();
            s->thread = (uint8_t)which;
            s->pc[0] = (uintptr_t)arm_thread_state64_get_pc(st);
            s->pc[1] = (uintptr_t)arm_thread_state64_get_lr(st);
            uintptr_t fp = (uintptr_t)arm_thread_state64_get_fp(st);
            for (int d = 2; d < kDepth; d++) {
                if (!Readable(fp)) { s->pc[d] = 0; continue; }
                s->pc[d] = ((uintptr_t *)fp)[1];
                fp = ((uintptr_t *)fp)[0];
            }
            gCount = i + 1;
        }
    }
    thread_resume(t);
    gHeldTicks += mach_absolute_time() - held;
}

static NSString *Name(uintptr_t pc)
{
    if (!pc) return @"?";
    Dl_info info;
    if (dladdr((void *)pc, &info) && info.dli_sname) {
        const char *name = info.dli_sname;
        const char *image = info.dli_fname ? strrchr(info.dli_fname, '/') : NULL;
        return [NSString stringWithFormat:@"%s (%s)", name, image ? image + 1 : "?"];
    }
    return [NSString stringWithFormat:@"0x%lx", (unsigned long)pc];
}

static BOOL InSlowFrame(uint64_t t, unsigned spans)
{
    for (unsigned i = 0; i < spans; i++)
        if (t >= gSpanStart[i] && t <= gSpanEnd[i]) return YES;
    return NO;
}

static void Report(void)
{
    unsigned count = gCount, spans = gSpans;
    if (!count) return;
    double heldMs = atomic_exchange(&gHeldTicks, 0) * gTicksToMs;
    // Reports come every 10 s; the share is of that window, for the two threads together.
    SHIM_LOG("profile: %u samples, %u slow frames; threads held %.1f ms in total (%.2f%% of the time)",
             count, spans, heldMs, heldMs / 10000.0 * 100.0);
    for (int which = 0; which < 2; which++) {
        NSMutableDictionary<NSString *, NSNumber *> *slow = [NSMutableDictionary new], *normal = [NSMutableDictionary new];
        unsigned slowTotal = 0, normalTotal = 0;
        for (unsigned i = 0; i < count; i++) {
            Sample *s = &gSamples[i];
            if (s->thread != which) continue;
            BOOL inSlow = InSlowFrame(s->time, spans);
            // Slow frames get the whole chain (innermost first, up to the first few game frames) so an OS wait
            // shows who called it; normal frames keep the short key, since they are only the baseline.
            NSString *key;
            if (inSlow) {
                NSMutableArray *chain = [NSMutableArray array];
                int game = 0;
                for (int d = 0; d < kDepth && s->pc[d] && game < 3; d++) {
                    NSString *n = Name(s->pc[d]);
                    if ([n containsString:@"HadesII"]) game++;
                    if (![chain.lastObject isEqualToString:n]) [chain addObject:n];
                }
                key = [chain componentsJoinedByString:@" <- "];
            } else {
                key = Name(s->pc[0]);
                for (int d = 1; d < kDepth && ![key containsString:@"HadesII"]; d++)
                    if (s->pc[d]) { NSString *caller = Name(s->pc[d]); if ([caller containsString:@"HadesII"]) key = [NSString stringWithFormat:@"%@ <- %@", Name(s->pc[0]), caller]; }
            }
            NSMutableDictionary<NSString *, NSNumber *> *bucket = inSlow ? slow : normal;
            bucket[key] = @(bucket[key].unsignedIntValue + 1);
            if (inSlow) slowTotal++; else normalTotal++;
        }
        const char *thread = which ? "render" : "main";
        for (int pass = 0; pass < 2; pass++) {
            NSDictionary *bucket = pass ? normal : slow;
            unsigned total = pass ? normalTotal : slowTotal;
            if (!total) continue;
            NSArray *top = [bucket keysSortedByValueUsingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) { return [b compare:a]; }];
            SHIM_LOG("profile: %s thread, %s frames, %u samples:", thread, pass ? "normal" : "SLOW", total);
            for (NSUInteger k = 0; k < MIN(top.count, pass ? 12u : 25u); k++)
                SHIM_LOG("profile:   %4.1f%%  %s", 100.0 * [bucket[top[k]] unsignedIntValue] / total, [top[k] UTF8String]);
        }
    }
    gCount = 0;
    gSpans = 0;
}

static void *SamplerThread(void *arg)
{
    uint64_t lastReport = mach_absolute_time();
    while (gEnabled) {
        if (!HadesAppInBackground) { SampleThread(0); SampleThread(1); }
        usleep(gInterval);
        if ((mach_absolute_time() - lastReport) * gTicksToMs > 10000) { @autoreleasepool { Report(); } lastReport = mach_absolute_time(); }
    }
    return NULL;
}

/// Called on the main thread before the game starts.
void HadesProfilerStart(void)
{
    if (![NSUserDefaults.standardUserDefaults boolForKey:@"HadesProfile"]) return;
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    gTicksToMs = (double)tb.numer / tb.denom / 1e6;
    gSamples = calloc(kMaxSamples, sizeof(Sample));
    NSInteger ms = [NSUserDefaults.standardUserDefaults integerForKey:@"HadesProfileIntervalMs"];
    if (ms > 0) gInterval = (useconds_t)(ms * 1000);
    gThreads[0] = pthread_mach_thread_np(pthread_self());
    gEnabled = YES;
    pthread_t t;
    pthread_create(&t, NULL, SamplerThread, NULL);
    pthread_detach(t);
    SHIM_LOG("profile: sampling the main and render threads every %u ms; report every 10 s", gInterval / 1000);
}
