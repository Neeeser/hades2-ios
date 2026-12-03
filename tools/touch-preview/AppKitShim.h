// Stand-in for the AppKit shim's header, so TouchControls.m builds alone in the touch preview app.
#import <UIKit/UIKit.h>
#define SHIM_LOG(fmt, ...) NSLog(@"[preview] " fmt, ##__VA_ARGS__)
