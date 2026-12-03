// Touch preview: the game's touch controls (shims/AppKit/TouchControls.m) over a game screenshot, for
// checking layouts in the iPhone Duo simulator without the game. Pass -HadesTouchLayout classic to see
// the classic layout. Button presses print as "pad: X down" on the console.
#import <UIKit/UIKit.h>
void HadesInstallTouchControls(UIWindow *window);

@interface PreviewVC : UIViewController
@end
@implementation PreviewVC
- (void)loadView
{
    UIImageView *v = [[UIImageView alloc] initWithImage:[UIImage imageNamed:@"background.png"]];
    v.contentMode = UIViewContentModeScaleAspectFill;
    v.clipsToBounds = YES;
    v.backgroundColor = UIColor.blackColor;
    self.view = v;
}
- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
- (UIVerticalBarBehavior)preferredVerticalBarBehavior { return UIVerticalBarBehaviorDisabled; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskLandscape; }
@end

@interface PreviewScene : UIResponder <UIWindowSceneDelegate>
@property (nonatomic, strong) UIWindow *window;
@end
@implementation PreviewScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)s options:(UISceneConnectionOptions *)o
{
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [PreviewVC new];
    [self.window makeKeyAndVisible];
    HadesInstallTouchControls(self.window);
}
@end

@interface PreviewApp : UIResponder <UIApplicationDelegate>
@end
@implementation PreviewApp
- (BOOL)application:(UIApplication *)a didFinishLaunchingWithOptions:(NSDictionary *)o
{
    [NSUserDefaults.standardUserDefaults registerDefaults:@{ @"HadesTouchControls": @"on" }];
    return YES;
}
@end

int main(int argc, char *argv[])
{
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass(PreviewApp.class)); }
}
