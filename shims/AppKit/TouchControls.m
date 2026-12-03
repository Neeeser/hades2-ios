// On-screen gamepad fallback. A UIKit overlay drives an SDL *virtual* joystick laid out like an Xbox
// pad, so the game sees an ordinary controller (and shows Xbox prompts, matching the labels here).
// HadesTouchControls: "auto" (default; shown only while no physical controller is connected),
// "on" or "off".
#import <GameController/GameController.h>
#import "AppKitShim.h"
#include "SDL.h"

#pragma mark - SDL virtual pad

static SDL_Joystick *sPad;
static int sPadDevice = -1;

static BOOL AttachPad(void)
{
    if (sPad) return YES;
    if (!SDL_WasInit(SDL_INIT_JOYSTICK)) return NO;   // game hasn't initialised input yet
    SDL_VirtualJoystickDesc d;
    SDL_zero(d);
    d.version = SDL_VIRTUAL_JOYSTICK_DESC_VERSION;
    d.type = SDL_JOYSTICK_TYPE_GAMECONTROLLER;
    d.naxes = SDL_CONTROLLER_AXIS_MAX;
    d.nbuttons = SDL_CONTROLLER_BUTTON_DPAD_RIGHT + 1;
    d.axis_mask = (1u << SDL_CONTROLLER_AXIS_MAX) - 1;
    d.button_mask = (1u << d.nbuttons) - 1;      // joystick button i == controller button i
    d.name = "Hades Touch Controls";
    sPadDevice = SDL_JoystickAttachVirtualEx(&d);
    if (sPadDevice < 0) { SHIM_LOG("touch: attach failed: %s", SDL_GetError()); return NO; }
    sPad = SDL_JoystickOpen(sPadDevice);
    // Triggers rest at -32768 on SDL joysticks; the gamecontroller layer maps that to 0.
    SDL_JoystickSetVirtualAxis(sPad, SDL_CONTROLLER_AXIS_TRIGGERLEFT, -32768);
    SDL_JoystickSetVirtualAxis(sPad, SDL_CONTROLLER_AXIS_TRIGGERRIGHT, -32768);
    SHIM_LOG("touch: virtual pad attached (device %d)", sPadDevice);
    return YES;
}

static void DetachPad(void)
{
    if (!sPad) return;
    SDL_JoystickClose(sPad);
    for (int i = 0; i < SDL_NumJoysticks(); i++)
        if (SDL_JoystickIsVirtual(i)) { SDL_JoystickDetachVirtual(i); break; }
    sPad = NULL;
    SHIM_LOG("touch: virtual pad detached");
}

static void SetButton(int b, BOOL down)
{
    if (!sPad) return;
    if (b == SDL_CONTROLLER_AXIS_TRIGGERLEFT + 100 || b == SDL_CONTROLLER_AXIS_TRIGGERRIGHT + 100)
        SDL_JoystickSetVirtualAxis(sPad, b - 100, down ? 32767 : -32768);   // triggers are axes
    else
        SDL_JoystickSetVirtualButton(sPad, b, down);
}

#pragma mark - Overlay

// Two layouts, chosen in Settings (HadesTouchLayout):
// - "arc" (default): Attack is the large button under the right thumb, with Dash, Special and Cast curving
//   around it and Interact, Hex and Auto-fire above; Boon Info, Inventory and the Book of Shadows (the
//   D-pad's left, right and up) and Pause run along the top. Each button shows an icon plus a badge with the
//   pad button the game names in its prompts, since prompts use the pad's letters ("A" also advances dialog).
// - "classic": the Xbox diamond, shoulder buttons in the top corners, and a three-button D-pad.

typedef NS_ENUM(NSInteger, HadesButtonKind) { HadesButtonNormal, HadesButtonPrimary, HadesButtonContext, HadesButtonSmall };

@interface HadesPadButton : NSObject
@property (nonatomic) int code;               // SDL button, or trigger axis + 100
@property (nonatomic) CGPoint center;
@property (nonatomic) CGFloat radius;
@property (nonatomic) HadesButtonKind kind;
@property (nonatomic, copy) NSString *icon;   // nil: show the letter in the middle instead
@property (nonatomic, copy) NSString *letter;
@property (nonatomic, strong) CAShapeLayer *shape, *glyph;
@property (nonatomic, strong) CATextLayer *label;
@property (nonatomic, strong) CALayer *badge;
@property (nonatomic, weak) UITouch *touch;
@end
@implementation HadesPadButton
@end

/// Stroke icons on a 24-unit grid, scaled to `size` and centred on 0,0.
static UIBezierPath *IconPath(NSString *name, CGFloat size)
{
    UIBezierPath *p = [UIBezierPath bezierPath];
    void (^M)(CGFloat, CGFloat) = ^(CGFloat x, CGFloat y) { [p moveToPoint:CGPointMake(x, y)]; };
    void (^L)(CGFloat, CGFloat) = ^(CGFloat x, CGFloat y) { [p addLineToPoint:CGPointMake(x, y)]; };
    if ([name isEqualToString:@"attack"]) { M(6, 18); L(17, 7); M(14, 6); L(18, 6); L(18, 10); M(5, 15); L(9, 19); }
    else if ([name isEqualToString:@"special"]) { M(12, 3); L(14, 10); L(21, 12); L(14, 14); L(12, 21); L(10, 14); L(3, 12); L(10, 10); [p closePath]; }
    else if ([name isEqualToString:@"cast"]) { [p appendPath:[UIBezierPath bezierPathWithOvalInRect:CGRectMake(5, 5, 14, 14)]]; [p appendPath:[UIBezierPath bezierPathWithOvalInRect:CGRectMake(10, 10, 4, 4)]]; }
    else if ([name isEqualToString:@"dash"]) { M(5, 7); L(10, 12); L(5, 17); M(12, 7); L(17, 12); L(12, 17); }
    else if ([name isEqualToString:@"interact"]) { M(12, 4); L(12, 14); M(8, 10); L(12, 14); L(16, 10); M(6, 19); L(18, 19); }
    else if ([name isEqualToString:@"hex"]) {
        [p addArcWithCenter:CGPointMake(12, 12) radius:8 startAngle:-M_PI_2 endAngle:M_PI_2 clockwise:NO];
        [p addArcWithCenter:CGPointMake(15, 12) radius:6.4 startAngle:2.2 endAngle:-2.2 clockwise:YES];
    }
    else if ([name isEqualToString:@"auto"]) { M(5, 10); L(15, 10); M(12, 7); L(15, 10); L(12, 13); M(19, 14); L(9, 14); M(12, 11); L(9, 14); L(12, 17); }
    else if ([name isEqualToString:@"boons"]) { M(7, 6); L(17, 6); M(7, 10.5); L(17, 10.5); M(7, 15); L(17, 15); M(7, 19.5); L(13, 19.5); }
    else if ([name isEqualToString:@"bag"]) { M(6, 9); L(18, 9); L(17, 20); L(7, 20); [p closePath]; [p appendPath:[UIBezierPath bezierPathWithArcCenter:CGPointMake(12, 9) radius:3 startAngle:M_PI endAngle:0 clockwise:YES]]; }
    else if ([name isEqualToString:@"book"]) { M(4, 5); L(11, 7); L(11, 20); L(4, 18); [p closePath]; M(20, 5); L(13, 7); L(13, 20); L(20, 18); [p closePath]; }
    else if ([name isEqualToString:@"pause"]) { M(9, 6); L(9, 18); M(15, 6); L(15, 18); }
    else if ([name isEqualToString:@"salute"]) { M(7, 13); L(7, 7); M(10, 12); L(10, 5); M(13, 12); L(13, 6); M(16, 13); L(16, 9); M(7, 13); [p addQuadCurveToPoint:CGPointMake(12, 20) controlPoint:CGPointMake(7, 20)]; [p addQuadCurveToPoint:CGPointMake(16, 13) controlPoint:CGPointMake(17, 20)]; }
    CGAffineTransform t = CGAffineTransformMakeScale(size / 24, size / 24);
    t = CGAffineTransformTranslate(t, -12, -12);
    [p applyTransform:t];
    return p;
}

@interface HadesTouchOverlay : UIView
@end

@implementation HadesTouchOverlay {
    NSArray<HadesPadButton *> *_buttons;
    NSString *_layoutName;
    UITouch *_stickTouch;
    CGPoint _stickOrigin;
    CAShapeLayer *_stickBase, *_stickKnob;
}

static const CGFloat kStickRadius = 64;
static const CGFloat kHomeZone = 34;   // the home-swipe strip at the bottom edge stays free of buttons

static NSString *LayoutName(void)
{
    NSString *l = [NSUserDefaults.standardUserDefaults stringForKey:@"HadesTouchLayout"];
    return [l isEqualToString:@"classic"] ? @"classic" : @"arc";
}

- (instancetype)initWithFrame:(CGRect)frame
{
    if ((self = [super initWithFrame:frame])) {
        self.multipleTouchEnabled = YES;
        self.backgroundColor = UIColor.clearColor;
        _stickBase = [self circleLayer:kStickRadius fill:0.10 stroke:0.45];
        _stickKnob = [self circleLayer:28 fill:0.35 stroke:0.45];
        _stickBase.hidden = _stickKnob.hidden = YES;
        [self.layer addSublayer:_stickBase];
        [self.layer addSublayer:_stickKnob];
        [self buildButtons];
        [NSNotificationCenter.defaultCenter addObserverForName:NSUserDefaultsDidChangeNotification object:nil
                                                         queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
            if (![LayoutName() isEqualToString:self->_layoutName]) { [self buildButtons]; [self setNeedsLayout]; }
        }];
    }
    return self;
}

- (CAShapeLayer *)circleLayer:(CGFloat)r fill:(CGFloat)fill stroke:(CGFloat)stroke
{
    CAShapeLayer *l = [CAShapeLayer layer];
    l.path = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(-r, -r, 2 * r, 2 * r)].CGPath;
    l.fillColor = [UIColor colorWithWhite:1 alpha:fill].CGColor;
    l.strokeColor = [UIColor colorWithWhite:1 alpha:stroke].CGColor;
    l.lineWidth = 1.5;
    return l;
}

static UIColor *Gold(CGFloat a) { return [UIColor colorWithRed:0.886 green:0.761 blue:0.478 alpha:a]; }

- (CGColorRef)fillFor:(HadesPadButton *)pb down:(BOOL)down
{
    if (pb.kind == HadesButtonPrimary) return Gold(down ? 0.55 : 0.22).CGColor;
    CGFloat base = pb.kind == HadesButtonContext ? 0.06 : pb.kind == HadesButtonSmall ? 0.10 : 0.14;
    return [UIColor colorWithWhite:1 alpha:down ? 0.45 : base].CGColor;
}

- (void)buildButtons
{
    for (HadesPadButton *pb in _buttons) { [pb.shape removeFromSuperlayer]; [pb.glyph removeFromSuperlayer]; [pb.label removeFromSuperlayer]; [pb.badge removeFromSuperlayer]; }
    _layoutName = LayoutName();
    BOOL arc = [_layoutName isEqualToString:@"arc"];
    typedef struct { int code; const char *letter; const char *icon; CGFloat r; HadesButtonKind kind; } Def;
    const int LT = SDL_CONTROLLER_AXIS_TRIGGERLEFT + 100, RT = SDL_CONTROLLER_AXIS_TRIGGERRIGHT + 100;
    // Order matters: layoutSubviews places them in this order.
    static const Def arcDefs[] = {
        { SDL_CONTROLLER_BUTTON_X, "X", "attack", 44, HadesButtonPrimary },
        { SDL_CONTROLLER_BUTTON_A, "A", "dash", 36, HadesButtonNormal },
        { SDL_CONTROLLER_BUTTON_Y, "Y", "special", 32, HadesButtonNormal },
        { SDL_CONTROLLER_BUTTON_B, "B", "cast", 32, HadesButtonNormal },
        { SDL_CONTROLLER_BUTTON_RIGHTSHOULDER, "RB", "interact", 26, HadesButtonContext },
        { SDL_CONTROLLER_AXIS_TRIGGERRIGHT + 100, "RT", "hex", 26, HadesButtonContext },
        { SDL_CONTROLLER_AXIS_TRIGGERLEFT + 100, "LT", "auto", 22, HadesButtonNormal },
        { SDL_CONTROLLER_BUTTON_LEFTSHOULDER, "LB", "salute", 20, HadesButtonSmall },
        { SDL_CONTROLLER_BUTTON_DPAD_LEFT, "◀", "boons", 20, HadesButtonSmall },
        { SDL_CONTROLLER_BUTTON_DPAD_RIGHT, "▶", "bag", 20, HadesButtonSmall },
        { SDL_CONTROLLER_BUTTON_DPAD_UP, "▲", "book", 20, HadesButtonSmall },
        { SDL_CONTROLLER_BUTTON_START, NULL, "pause", 20, HadesButtonSmall },
    };
    static const Def classicDefs[] = {
        { SDL_CONTROLLER_BUTTON_A, "A", NULL, 34, HadesButtonNormal }, { SDL_CONTROLLER_BUTTON_B, "B", NULL, 34, HadesButtonNormal },
        { SDL_CONTROLLER_BUTTON_X, "X", NULL, 34, HadesButtonNormal }, { SDL_CONTROLLER_BUTTON_Y, "Y", NULL, 34, HadesButtonNormal },
        { SDL_CONTROLLER_BUTTON_LEFTSHOULDER, "LB", NULL, 24, HadesButtonSmall }, { SDL_CONTROLLER_AXIS_TRIGGERLEFT + 100, "LT", NULL, 24, HadesButtonSmall },
        { SDL_CONTROLLER_BUTTON_RIGHTSHOULDER, "RB", NULL, 24, HadesButtonSmall }, { SDL_CONTROLLER_AXIS_TRIGGERRIGHT + 100, "RT", NULL, 24, HadesButtonSmall },
        { SDL_CONTROLLER_BUTTON_BACK, "⧉", NULL, 18, HadesButtonSmall }, { SDL_CONTROLLER_BUTTON_START, "☰", NULL, 18, HadesButtonSmall },
        { SDL_CONTROLLER_BUTTON_DPAD_UP, "▲", NULL, 18, HadesButtonSmall }, { SDL_CONTROLLER_BUTTON_DPAD_LEFT, "◀", NULL, 18, HadesButtonSmall },
        { SDL_CONTROLLER_BUTTON_DPAD_RIGHT, "▶", NULL, 18, HadesButtonSmall },
    };
    (void)LT; (void)RT;
    const Def *defs = arc ? arcDefs : classicDefs;
    size_t n = arc ? sizeof arcDefs / sizeof *arcDefs : sizeof classicDefs / sizeof *classicDefs;
    NSMutableArray *b = [NSMutableArray new];
    for (size_t i = 0; i < n; i++) {
        HadesPadButton *pb = [HadesPadButton new];
        pb.code = defs[i].code;
        pb.radius = defs[i].r;
        pb.kind = defs[i].kind;
        pb.icon = defs[i].icon ? @(defs[i].icon) : nil;
        pb.letter = defs[i].letter ? @(defs[i].letter) : nil;
        pb.shape = [self circleLayer:pb.radius fill:0 stroke:0.45];
        pb.shape.fillColor = [self fillFor:pb down:NO];
        if (pb.kind == HadesButtonPrimary) pb.shape.strokeColor = Gold(0.85).CGColor;
        if (pb.kind == HadesButtonContext) { pb.shape.strokeColor = [UIColor colorWithWhite:1 alpha:0.6].CGColor; pb.shape.lineDashPattern = @[ @4, @4 ]; }
        [self.layer addSublayer:pb.shape];
        if (pb.icon) {
            pb.glyph = [CAShapeLayer layer];
            pb.glyph.path = IconPath(pb.icon, pb.radius * (pb.kind == HadesButtonSmall ? 0.95 : 0.82)).CGPath;
            pb.glyph.fillColor = UIColor.clearColor.CGColor;
            pb.glyph.strokeColor = [UIColor colorWithWhite:1 alpha:0.92].CGColor;
            pb.glyph.lineWidth = pb.radius >= 30 ? 2.2 : 1.8;
            pb.glyph.lineCap = kCALineCapRound;
            pb.glyph.lineJoin = kCALineJoinRound;
            [self.layer addSublayer:pb.glyph];
            if (pb.letter) pb.badge = [self badgeWithText:pb.letter];
        } else if (pb.letter) {
            pb.label = [self textLayer:pb.letter size:pb.radius * 0.75 color:[UIColor colorWithWhite:1 alpha:0.85]];
            [self.layer addSublayer:pb.label];
        }
        if (pb.badge) [self.layer addSublayer:pb.badge];
        [b addObject:pb];
    }
    _buttons = b;
}

- (CATextLayer *)textLayer:(NSString *)text size:(CGFloat)size color:(UIColor *)color
{
    CATextLayer *t = [CATextLayer layer];
    t.string = text;
    t.font = (__bridge CFTypeRef)[UIFont systemFontOfSize:size weight:UIFontWeightSemibold];
    t.fontSize = size;
    t.alignmentMode = kCAAlignmentCenter;
    t.foregroundColor = color.CGColor;
    t.contentsScale = 3;   // every current iPhone is 3x
    return t;
}

/// The pad button's name in a small light disc, so a button matches the letter the game shows in a prompt.
- (CALayer *)badgeWithText:(NSString *)text
{
    CGFloat w = text.length > 1 ? 24 : 18;
    CALayer *disc = [CALayer layer];
    disc.bounds = CGRectMake(0, 0, w, 18);
    disc.cornerRadius = 9;
    disc.backgroundColor = [UIColor colorWithRed:0.937 green:0.914 blue:0.969 alpha:0.95].CGColor;
    CATextLayer *t = [self textLayer:text size:text.length > 1 ? 9.5 : 11 color:[UIColor colorWithRed:0.08 green:0.06 blue:0.12 alpha:1]];
    t.frame = CGRectMake(0, text.length > 1 ? 3.5 : 2.5, w, 14);
    [disc addSublayer:t];
    return disc;
}

static CGPoint OnArc(CGPoint c, CGFloat r, CGFloat degrees)
{
    CGFloat a = degrees * M_PI / 180;
    return CGPointMake(c.x + r * cos(a), c.y - r * sin(a));
}

- (void)layoutSubviews
{
    [super layoutSubviews];
    UIEdgeInsets in = self.safeAreaInsets;
    CGFloat W = self.bounds.size.width, H = self.bounds.size.height;
    CGFloat right = W - in.right, left = in.left, bottom = H - MAX(in.bottom, kHomeZone);
    NSMutableArray<NSValue *> *pos = [NSMutableArray new];
    if ([_layoutName isEqualToString:@"arc"]) {
        CGPoint c = CGPointMake(right - 74, bottom - 70);
        // A foldable's outer screen has a camera strip along one long edge (its safe-area inset). When it is at
        // the top, the menu row sits inside it, with the leftmost button moved clear of the camera at that end.
        BOOL strip = in.top >= 60;
        CGFloat top = strip ? in.top / 2 : in.top + 30;
        CGPoint pts[] = {
            c, OnArc(c, 104, 186), OnArc(c, 104, 142), OnArc(c, 104, 97),   // Attack, Dash, Special, Cast
            OnArc(c, 180, 128), OnArc(c, 184, 86), OnArc(c, 186, 166),        // Interact, Hex, Auto-fire
            // The top-left corner holds the game's own counters (gold, keys), so Salute joins the centre group.
            { W / 2 - 99, top },                                               // Salute
            { W / 2 - 33, top }, { W / 2 + 33, top }, { W / 2 + 99, top },     // Boon Info, Inventory, Book of Shadows
            { right - 40, top },                                               // Pause
        };
        for (size_t i = 0; i < sizeof pts / sizeof *pts; i++) [pos addObject:[NSValue valueWithCGPoint:pts[i]]];
    } else {
        CGPoint face = CGPointMake(right - 96, bottom - 104);
        CGFloat s = 66, top = MAX(in.top, 0) + 44;
        CGPoint pts[] = {
            { face.x, face.y + s }, { face.x + s, face.y }, { face.x - s, face.y }, { face.x, face.y - s },   // A B X Y
            { left + 44, top }, { left + 104, top }, { right - 104, top }, { right - 44, top },               // LB LT RB RT
            { W / 2 - 34, MAX(in.top, 0) + 26 }, { W / 2 + 34, MAX(in.top, 0) + 26 },                        // View, Menu
            { left + 96, top + 60 }, { left + 60, top + 96 }, { left + 132, top + 96 },                       // D-pad up, left, right
        };
        for (size_t i = 0; i < sizeof pts / sizeof *pts; i++) [pos addObject:[NSValue valueWithCGPoint:pts[i]]];
    }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (NSUInteger i = 0; i < _buttons.count && i < pos.count; i++) {
        HadesPadButton *pb = _buttons[i];
        pb.center = pos[i].CGPointValue;
        pb.shape.position = pb.glyph.position = pb.center;
        if (pb.label) {
            CGFloat h = pb.label.fontSize * 1.25;
            pb.label.frame = CGRectMake(pb.center.x - pb.radius, pb.center.y - h / 2, 2 * pb.radius, h);
        }
        if (pb.badge) {
            CGFloat d = pb.radius * 0.72;   // on the rim, up and to the right
            pb.badge.position = CGPointMake(pb.center.x + d, pb.center.y - d);
        }
    }
    [CATransaction commit];
}

- (HadesPadButton *)buttonAt:(CGPoint)p
{
    HadesPadButton *best = nil;
    CGFloat bestD = CGFLOAT_MAX;
    for (HadesPadButton *pb in _buttons) {
        CGFloat d = hypot(p.x - pb.center.x, p.y - pb.center.y);
        // Generous slop, but a touch goes to the nearest button so the arc's neighbours never steal it.
        if (d < pb.radius + 14 && d < bestD) { best = pb; bestD = d; }
    }
    return best;
}

- (void)setPressed:(HadesPadButton *)pb down:(BOOL)down
{
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    pb.shape.fillColor = [self fillFor:pb down:down];
    [CATransaction commit];
    SetButton(pb.code, down);
}

- (void)updateStick:(CGPoint)p
{
    CGFloat dx = p.x - _stickOrigin.x, dy = p.y - _stickOrigin.y, len = hypot(dx, dy);
    if (len > kStickRadius) { dx *= kStickRadius / len; dy *= kStickRadius / len; }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _stickKnob.position = CGPointMake(_stickOrigin.x + dx, _stickOrigin.y + dy);
    [CATransaction commit];
    if (sPad) {
        SDL_JoystickSetVirtualAxis(sPad, SDL_CONTROLLER_AXIS_LEFTX, (Sint16)(dx / kStickRadius * 32767));
        SDL_JoystickSetVirtualAxis(sPad, SDL_CONTROLLER_AXIS_LEFTY, (Sint16)(dy / kStickRadius * 32767));
    }
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event
{
    AttachPad();
    for (UITouch *t in touches) {
        CGPoint p = [t locationInView:self];
        HadesPadButton *pb = [self buttonAt:p];
        if (pb && !pb.touch) {
            pb.touch = t;
            [self setPressed:pb down:YES];
        } else if (!_stickTouch && p.x < self.bounds.size.width * 0.5) {
            _stickTouch = t;
            _stickOrigin = p;
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            _stickBase.position = _stickKnob.position = p;
            _stickBase.hidden = _stickKnob.hidden = NO;
            [CATransaction commit];
        }
    }
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event
{
    for (UITouch *t in touches)
        if (t == _stickTouch) [self updateStick:[t locationInView:self]];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event
{
    for (UITouch *t in touches) {
        if (t == _stickTouch) {
            _stickTouch = nil;
            _stickBase.hidden = _stickKnob.hidden = YES;
            [self updateStick:_stickOrigin];   // recentre
        }
        for (HadesPadButton *pb in _buttons)
            if (pb.touch == t) { pb.touch = nil; [self setPressed:pb down:NO]; }
    }
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event
{
    [self touchesEnded:touches withEvent:event];
}
@end

#pragma mark - Visibility

static HadesTouchOverlay *sOverlay;

static BOOL WantOverlay(void)
{
    NSString *mode = [NSUserDefaults.standardUserDefaults stringForKey:@"HadesTouchControls"] ?: @"auto";
    if ([mode isEqualToString:@"on"]) return YES;
    if ([mode isEqualToString:@"off"]) return NO;
    return GCController.controllers.count == 0;   // our SDL virtual pad is not a GCController
}

static void UpdateOverlay(void)
{
    BOOL want = WantOverlay();
    sOverlay.hidden = !want;
    if (want) {
        if (!AttachPad()) {   // SDL not up yet: retry shortly
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ UpdateOverlay(); });
        }
    } else {
        DetachPad();
    }
}

void HadesInstallTouchControls(UIWindow *window)
{
    sOverlay = [[HadesTouchOverlay alloc] initWithFrame:window.bounds];
    sOverlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [window addSubview:sOverlay];   // above the root view controller's view (and the game)
    for (NSString *name in @[ GCControllerDidConnectNotification, GCControllerDidDisconnectNotification ])
        [NSNotificationCenter.defaultCenter addObserverForName:name object:nil queue:NSOperationQueue.mainQueue
                                                    usingBlock:^(NSNotification *n) { UpdateOverlay(); }];
    UpdateOverlay();
}

// SDL on iOS exposes the accelerometer as joystick 0 by default; this game has no use for it and it
// would sit in front of real/virtual pads. Hints must be set before the game calls SDL_Init.
__attribute__((constructor)) static void DisableAccelerometerJoystick(void)
{
    SDL_SetHint(SDL_HINT_ACCELEROMETER_AS_JOYSTICK, "0");
}
