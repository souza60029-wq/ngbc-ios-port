// app.mm - app iOS: quadro da GPU, controles de tela (3 estilos), menu "Guia" estilo Xbox 360 e o log.
#import <UIKit/UIKit.h>
#include <math.h>
#include <pthread.h>
#include <stdio.h>
#include <vector>

int ngbc_run(const char* image_path, const char* data_root, int seconds);
const uint8_t* ngbc_get_frame(int* w, int* h, uint64_t* counter);
void ngbc_set_pad(uint32_t buttons, uint8_t lt, uint8_t rt, int16_t lx, int16_t ly, int16_t rx, int16_t ry);

static NSString* gLogPath;

// ---------------------------------------------------------------- controles
enum { BTN_UP = 0x0001, BTN_DOWN = 0x0002, BTN_LEFT = 0x0004, BTN_RIGHT = 0x0008, BTN_START = 0x0010, BTN_BACK = 0x0020,
       BTN_LB = 0x0100, BTN_RB = 0x0200, BTN_A = 0x1000, BTN_B = 0x2000, BTN_X = 0x4000, BTN_Y = 0x8000 };
enum Kind { K_BTN, K_STICK, K_TRIG, K_GUIDE };

struct Ctl
{
    Kind kind;
    uint32_t mask;      // botoes: mascara XInput
    int which;          // analogico: 0 esquerdo, 1 direito; gatilho: 0 LT, 1 RT; direcional: 1 cima 2 baixo 3 esq 4 dir
    const char* label;
    bool circle;
    float fx, fy, hw, hh;   // centro (fracao da tela) e meias-dimensoes (em "u" = altura/100)
    CGRect rect;
};

@interface PadView : UIView
@property (nonatomic, assign) int style;          // 0 classico, 1 refinado, 2 vazado
@property (nonatomic, assign) CGFloat opacity;    // opacidade base dos botoes
@property (nonatomic, copy) void (^onGuide)(void);
@end

@implementation PadView
{
    std::vector<Ctl> _c;
    std::vector<char> _down;
    std::vector<CGPoint> _off;
    NSMutableDictionary<NSValue*, NSNumber*>* _map;
}

- (instancetype)initWithFrame:(CGRect)f
{
    self = [super initWithFrame:f];
    if (self)
    {
        self.multipleTouchEnabled = YES;
        self.backgroundColor = [UIColor clearColor];
        self.opaque = NO;
        _map = [NSMutableDictionary new];
        _style = 0; _opacity = 1.0;
        // ordem = prioridade de toque (botoes pequenos antes dos grandes)
        _c = {
            { K_GUIDE, 0,         0, "",      true,  0.50f, 0.10f, 6.5f, 6.5f },
            { K_BTN,   BTN_A,     0, "A",     true,  0.86f, 0.80f, 7.5f, 7.5f },
            { K_BTN,   BTN_B,     0, "B",     true,  0.93f, 0.66f, 7.5f, 7.5f },
            { K_BTN,   BTN_X,     0, "X",     true,  0.79f, 0.66f, 7.5f, 7.5f },
            { K_BTN,   BTN_Y,     0, "Y",     true,  0.86f, 0.52f, 7.5f, 7.5f },
            { K_BTN,   BTN_UP,    1, "",      false, 0.27f, 0.58f, 5.5f, 6.5f },
            { K_BTN,   BTN_DOWN,  2, "",      false, 0.27f, 0.84f, 5.5f, 6.5f },
            { K_BTN,   BTN_LEFT,  3, "",      false, 0.20f, 0.71f, 6.5f, 5.5f },
            { K_BTN,   BTN_RIGHT, 4, "",      false, 0.34f, 0.71f, 6.5f, 5.5f },
            { K_BTN,   BTN_BACK,  0, "BACK",  false, 0.43f, 0.91f, 8.0f, 4.0f },
            { K_BTN,   BTN_START, 0, "START", false, 0.57f, 0.91f, 8.0f, 4.0f },
            { K_BTN,   BTN_LB,    0, "LB",    false, 0.10f, 0.08f, 11.0f, 4.5f },
            { K_BTN,   BTN_RB,    0, "RB",    false, 0.90f, 0.08f, 11.0f, 4.5f },
            { K_TRIG,  0,         0, "LT",    false, 0.10f, 0.20f, 11.0f, 4.5f },
            { K_TRIG,  0,         1, "RT",    false, 0.90f, 0.20f, 11.0f, 4.5f },
            { K_STICK, 0,         0, "",      true,  0.11f, 0.40f, 11.0f, 11.0f },
            { K_STICK, 0,         1, "",      true,  0.66f, 0.77f, 11.0f, 11.0f },
        };
        _down.assign(_c.size(), 0);
        _off.assign(_c.size(), CGPointZero);
    }
    return self;
}

- (void)layoutSubviews
{
    [super layoutSubviews];
    CGFloat W = self.bounds.size.width, H = self.bounds.size.height, u = H / 100.0;
    for (auto& c : _c)
        c.rect = CGRectMake(c.fx * W - c.hw * u, c.fy * H - c.hh * u, c.hw * 2 * u, c.hh * 2 * u);
    [self setNeedsDisplay];
}

- (int)hit:(CGPoint)p
{
    CGFloat u = self.bounds.size.height / 100.0;
    for (size_t i = 0; i < _c.size(); i++)
    {
        const Ctl& c = _c[i];
        CGRect r = CGRectInset(c.rect, -2 * u, -2 * u);
        if (c.circle)
        {
            CGPoint m = CGPointMake(CGRectGetMidX(c.rect), CGRectGetMidY(c.rect));
            CGFloat rad = c.hw * u + 2 * u;
            if (hypot(p.x - m.x, p.y - m.y) <= rad) return (int)i;
        }
        else if (CGRectContainsPoint(r, p)) return (int)i;
    }
    return -1;
}

- (void)updateStick:(int)i with:(CGPoint)p
{
    const Ctl& c = _c[i];
    CGFloat u = self.bounds.size.height / 100.0, rad = c.hw * u * 1.4;
    CGPoint m = CGPointMake(CGRectGetMidX(c.rect), CGRectGetMidY(c.rect));
    CGFloat dx = (p.x - m.x) / rad, dy = (p.y - m.y) / rad, len = hypot(dx, dy);
    if (len > 1) { dx /= len; dy /= len; }
    _off[i] = CGPointMake(dx, dy);
}

- (void)push
{
    uint32_t buttons = 0; uint8_t lt = 0, rt = 0; int16_t lx = 0, ly = 0, rx = 0, ry = 0;
    for (size_t i = 0; i < _c.size(); i++)
    {
        if (_c[i].kind == K_STICK)
        {
            int16_t x = (int16_t)(_off[i].x * 32767), y = (int16_t)(-_off[i].y * 32767);
            if (_c[i].which == 0) { lx = x; ly = y; } else { rx = x; ry = y; }
        }
        if (!_down[i]) continue;
        if (_c[i].kind == K_BTN) buttons |= _c[i].mask;
        else if (_c[i].kind == K_TRIG) { if (_c[i].which == 0) lt = 255; else rt = 255; }
    }
    ngbc_set_pad(buttons, lt, rt, lx, ly, rx, ry);
    [self setNeedsDisplay];
}

- (void)touchesBegan:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event
{
    for (UITouch* t in touches)
    {
        CGPoint p = [t locationInView:self];
        int i = [self hit:p];
        if (i < 0) continue;
        _map[[NSValue valueWithNonretainedObject:t]] = @(i);
        _down[i] = 1;
        if (_c[i].kind == K_STICK) [self updateStick:i with:p];
    }
    [self push];
}

- (void)touchesMoved:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event
{
    for (UITouch* t in touches)
    {
        NSNumber* n = _map[[NSValue valueWithNonretainedObject:t]];
        if (!n) continue;
        int i = n.intValue;
        if (_c[i].kind == K_STICK) [self updateStick:i with:[t locationInView:self]];
    }
    [self push];
}

- (void)endTouches:(NSSet<UITouch*>*)touches cancelled:(BOOL)cancelled
{
    BOOL guide = NO;
    for (UITouch* t in touches)
    {
        NSValue* k = [NSValue valueWithNonretainedObject:t];
        NSNumber* n = _map[k];
        if (!n) continue;
        int i = n.intValue;
        _down[i] = 0;
        _off[i] = CGPointZero;
        if (_c[i].kind == K_GUIDE && !cancelled && [self hit:[t locationInView:self]] == i) guide = YES;
        [_map removeObjectForKey:k];
    }
    [self push];
    if (guide && self.onGuide) self.onGuide();
}
- (void)touchesEnded:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event { [self endTouches:touches cancelled:NO]; }
- (void)touchesCancelled:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event { [self endTouches:touches cancelled:YES]; }

// so captura toques sobre os controles; o resto passa para a view de baixo
- (UIView*)hitTest:(CGPoint)point withEvent:(UIEvent*)event
{
    return [self hit:point] >= 0 ? self : nil;
}

// ---------------- desenho
- (UIColor*)classicColor:(const Ctl&)c
{
    switch (c.mask)
    {
    case BTN_A: return [UIColor colorWithRed:0.40 green:0.72 blue:0.20 alpha:1];
    case BTN_B: return [UIColor colorWithRed:0.82 green:0.20 blue:0.17 alpha:1];
    case BTN_X: return [UIColor colorWithRed:0.15 green:0.43 blue:0.80 alpha:1];
    case BTN_Y: return [UIColor colorWithRed:0.93 green:0.74 blue:0.10 alpha:1];
    default: break;
    }
    if (c.kind == K_GUIDE) return [UIColor colorWithRed:0.45 green:0.76 blue:0.12 alpha:1];
    if (c.mask == BTN_START || c.mask == BTN_BACK) return [UIColor colorWithWhite:0.14 alpha:1];
    return [UIColor colorWithWhite:0.30 alpha:1];
}

- (void)paint:(UIBezierPath*)path ctl:(const Ctl&)c down:(BOOL)down
{
    CGContextRef g = UIGraphicsGetCurrentContext();
    CGContextSaveGState(g);
    CGContextSetAlpha(g, (down ? 0.45 : 1.0) * self.opacity);
    if (self.style == 0)
    {
        [[self classicColor:c] setFill]; [path fill];
        [[UIColor colorWithWhite:0 alpha:0.5] setStroke]; path.lineWidth = 1.5; [path stroke];
    }
    else
    {
        CGContextSetShadowWithColor(g, CGSizeMake(0, 2), 4, [UIColor colorWithWhite:0 alpha:0.75].CGColor);
        if (self.style == 1) { [[UIColor colorWithWhite:1 alpha:0.95] setFill]; [path fill]; }
        else { [[UIColor whiteColor] setStroke]; path.lineWidth = 2.5; [path stroke]; }
    }
    CGContextRestoreGState(g);
}

- (void)glyph:(NSString*)s in:(CGRect)r size:(CGFloat)fs down:(BOOL)down
{
    CGContextRef g = UIGraphicsGetCurrentContext();
    CGContextSaveGState(g);
    CGContextSetAlpha(g, (down ? 0.45 : 1.0) * self.opacity);
    UIColor* col = (self.style == 1) ? [UIColor colorWithWhite:0.12 alpha:1] : [UIColor whiteColor];
    if (self.style == 2) CGContextSetShadowWithColor(g, CGSizeMake(0, 1.5), 3, [UIColor colorWithWhite:0 alpha:0.8].CGColor);
    NSMutableParagraphStyle* ps = [NSMutableParagraphStyle new]; ps.alignment = NSTextAlignmentCenter;
    NSDictionary* at = @{ NSFontAttributeName: [UIFont boldSystemFontOfSize:fs], NSForegroundColorAttributeName: col, NSParagraphStyleAttributeName: ps };
    CGSize sz = [s sizeWithAttributes:at];
    [s drawInRect:CGRectMake(r.origin.x, r.origin.y + (r.size.height - sz.height) / 2, r.size.width, sz.height) withAttributes:at];
    CGContextRestoreGState(g);
}

- (void)drawRect:(CGRect)rect
{
    CGFloat u = self.bounds.size.height / 100.0;
    CGContextRef g = UIGraphicsGetCurrentContext();
    for (size_t i = 0; i < _c.size(); i++)
    {
        const Ctl& c = _c[i];
        BOOL down = _down[i] != 0;
        CGRect r = c.rect;
        UIBezierPath* path = c.circle ? [UIBezierPath bezierPathWithOvalInRect:r] : [UIBezierPath bezierPathWithRoundedRect:r cornerRadius:MIN(r.size.width, r.size.height) * 0.3];
        [self paint:path ctl:c down:down];
        if (c.kind == K_STICK)
        {
            CGFloat rad = c.hw * u * 0.55;
            CGPoint m = CGPointMake(CGRectGetMidX(r) + _off[i].x * c.hw * u * 0.6, CGRectGetMidY(r) + _off[i].y * c.hw * u * 0.6);
            UIBezierPath* knob = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(m.x - rad, m.y - rad, rad * 2, rad * 2)];
            Ctl k = c; k.kind = K_BTN; k.mask = BTN_BACK;   // cor escura do estilo classico
            [self paint:knob ctl:k down:down];
        }
        else if (c.kind == K_GUIDE)
        {
            CGContextSaveGState(g);
            CGContextSetAlpha(g, (down ? 0.45 : 1.0) * self.opacity);
            UIColor* col = (self.style == 1) ? [UIColor colorWithWhite:0.12 alpha:1] : [UIColor whiteColor];
            [col setStroke];
            if (self.style == 2) CGContextSetShadowWithColor(g, CGSizeMake(0, 1.5), 3, [UIColor colorWithWhite:0 alpha:0.8].CGColor);
            UIBezierPath* x = [UIBezierPath bezierPath]; x.lineWidth = 3.2; x.lineCapStyle = kCGLineCapRound;
            CGFloat d = c.hw * u * 0.42; CGPoint m = CGPointMake(CGRectGetMidX(r), CGRectGetMidY(r));
            [x moveToPoint:CGPointMake(m.x - d, m.y - d)]; [x addLineToPoint:CGPointMake(m.x + d, m.y + d)];
            [x moveToPoint:CGPointMake(m.x + d, m.y - d)]; [x addLineToPoint:CGPointMake(m.x - d, m.y + d)];
            [x stroke];
            CGContextRestoreGState(g);
        }
        else if (c.kind == K_BTN && c.which >= 1 && c.which <= 4)   // setas do direcional
        {
            CGPoint m = CGPointMake(CGRectGetMidX(r), CGRectGetMidY(r)); CGFloat a = MIN(r.size.width, r.size.height) * 0.28;
            UIBezierPath* t = [UIBezierPath bezierPath];
            if (c.which == 1) { [t moveToPoint:CGPointMake(m.x, m.y - a)]; [t addLineToPoint:CGPointMake(m.x - a, m.y + a * 0.7)]; [t addLineToPoint:CGPointMake(m.x + a, m.y + a * 0.7)]; }
            if (c.which == 2) { [t moveToPoint:CGPointMake(m.x, m.y + a)]; [t addLineToPoint:CGPointMake(m.x - a, m.y - a * 0.7)]; [t addLineToPoint:CGPointMake(m.x + a, m.y - a * 0.7)]; }
            if (c.which == 3) { [t moveToPoint:CGPointMake(m.x - a, m.y)]; [t addLineToPoint:CGPointMake(m.x + a * 0.7, m.y - a)]; [t addLineToPoint:CGPointMake(m.x + a * 0.7, m.y + a)]; }
            if (c.which == 4) { [t moveToPoint:CGPointMake(m.x + a, m.y)]; [t addLineToPoint:CGPointMake(m.x - a * 0.7, m.y - a)]; [t addLineToPoint:CGPointMake(m.x - a * 0.7, m.y + a)]; }
            [t closePath];
            CGContextSaveGState(g);
            CGContextSetAlpha(g, (down ? 0.45 : 1.0) * self.opacity);
            if (self.style == 1) { [[UIColor colorWithWhite:0.12 alpha:1] setFill]; [t fill]; }
            else if (self.style == 0) { [[UIColor whiteColor] setFill]; [t fill]; }
            else { [[UIColor whiteColor] setStroke]; t.lineWidth = 2; [t stroke]; }
            CGContextRestoreGState(g);
        }
        else if (c.label[0])
        {
            [self glyph:[NSString stringWithUTF8String:c.label] in:r size:(c.circle ? c.hw * u * 1.0 : c.hh * u * 1.1) down:down];
        }
    }
}
@end

// ---------------------------------------------------------------- menu "Guia" (estilo Xbox 360)
@interface MenuView : UIView
@property (nonatomic, assign) int style;
@property (nonatomic, assign) CGFloat opacity;
@property (nonatomic, assign) BOOL showLog;
@property (nonatomic, copy) void (^onChange)(void);
@property (nonatomic, copy) void (^onClose)(void);
@end

@implementation MenuView
{
    UIView* _panel;
}

- (UIColor*)green { return [UIColor colorWithRed:0.45 green:0.76 blue:0.12 alpha:1]; }

- (UIButton*)row:(NSString*)title y:(CGFloat)y selected:(BOOL)sel action:(SEL)action tag:(NSInteger)tag
{
    UIButton* b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.frame = CGRectMake(12, y, _panel.bounds.size.width - 24, 30);
    b.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    b.contentEdgeInsets = UIEdgeInsetsMake(0, 12, 0, 0);
    b.titleLabel.font = [UIFont systemFontOfSize:15 weight:sel ? UIFontWeightBold : UIFontWeightRegular];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:(sel ? [UIColor blackColor] : [UIColor whiteColor]) forState:UIControlStateNormal];
    b.backgroundColor = sel ? [self green] : [UIColor colorWithWhite:1 alpha:0.08];
    b.layer.cornerRadius = 4;
    b.tag = tag;
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (UILabel*)section:(NSString*)t y:(CGFloat)y
{
    UILabel* l = [[UILabel alloc] initWithFrame:CGRectMake(14, y, _panel.bounds.size.width - 28, 18)];
    l.text = t; l.textColor = [self green]; l.font = [UIFont boldSystemFontOfSize:11];
    return l;
}

- (void)rebuild
{
    for (UIView* v in [_panel.subviews copy]) [v removeFromSuperview];
    CGFloat y = 8;
    UIView* bar = [[UIView alloc] initWithFrame:CGRectMake(0, 0, _panel.bounds.size.width, 44)];
    bar.backgroundColor = [self green];
    [_panel addSubview:bar];
    UILabel* t = [[UILabel alloc] initWithFrame:CGRectMake(14, 4, bar.bounds.size.width - 28, 20)];
    t.text = @"NGBC  •  Guia"; t.textColor = [UIColor blackColor]; t.font = [UIFont boldSystemFontOfSize:17];
    [bar addSubview:t];
    UILabel* st = [[UILabel alloc] initWithFrame:CGRectMake(14, 24, bar.bounds.size.width - 28, 16)];
    st.text = @"Configurações do app"; st.textColor = [UIColor colorWithWhite:0.1 alpha:1]; st.font = [UIFont systemFontOfSize:12];
    [bar addSubview:st];
    y = 52;
    [_panel addSubview:[self section:@"ESTILO DO CONTROLE" y:y]]; y += 20;
    NSArray* nomes = @[ @"Clássico", @"Refinado", @"Vazado" ];
    for (int i = 0; i < 3; i++)
    {
        [_panel addSubview:[self row:[NSString stringWithFormat:@"%@%@", self.style == i ? @"✓  " : @"    ", nomes[i]] y:y selected:(self.style == i) action:@selector(pickStyle:) tag:i]];
        y += 33;
    }
    y += 4;
    [_panel addSubview:[self section:@"BOTÕES" y:y]]; y += 20;
    [_panel addSubview:[self row:[NSString stringWithFormat:@"    Opacidade: %d%%", (int)round(self.opacity * 100)] y:y selected:NO action:@selector(cycleOpacity) tag:0]]; y += 33;
    y += 4;
    [_panel addSubview:[self section:@"DIAGNÓSTICO" y:y]]; y += 20;
    [_panel addSubview:[self row:[NSString stringWithFormat:@"    Registro (log): %@", self.showLog ? @"ligado" : @"desligado"] y:y selected:NO action:@selector(toggleLog) tag:0]]; y += 33;
    y += 6;
    [_panel addSubview:[self row:@"    Voltar ao jogo" y:y selected:YES action:@selector(close) tag:0]];
}

- (instancetype)initWithFrame:(CGRect)f
{
    self = [super initWithFrame:f];
    if (self)
    {
        self.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
        CGFloat pw = MIN(330, f.size.width * 0.6);
        _panel = [[UIView alloc] initWithFrame:CGRectMake(0, 0, pw, f.size.height)];
        _panel.autoresizingMask = UIViewAutoresizingFlexibleHeight;
        CAGradientLayer* gl = [CAGradientLayer layer];
        gl.frame = CGRectMake(0, 0, pw, 2000);
        gl.colors = @[ (id)[UIColor colorWithWhite:0.20 alpha:0.97].CGColor, (id)[UIColor colorWithWhite:0.05 alpha:0.97].CGColor ];
        [_panel.layer addSublayer:gl];
        [self addSubview:_panel];
        UITapGestureRecognizer* tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(tapOutside:)];
        [self addGestureRecognizer:tap];
    }
    return self;
}

- (void)tapOutside:(UITapGestureRecognizer*)g
{
    if ([g locationInView:self].x > _panel.frame.size.width) [self close];
}
- (void)pickStyle:(UIButton*)b { self.style = (int)b.tag; [self rebuild]; if (self.onChange) self.onChange(); }
- (void)cycleOpacity
{
    self.opacity = (self.opacity > 0.9) ? 0.7 : (self.opacity > 0.6 ? 0.45 : 1.0);
    [self rebuild]; if (self.onChange) self.onChange();
}
- (void)toggleLog { self.showLog = !self.showLog; [self rebuild]; if (self.onChange) self.onChange(); }
- (void)close { if (self.onClose) self.onClose(); }
@end

// ---------------------------------------------------------------- tela principal
@interface MainVC : UIViewController
@property (nonatomic, strong) UITextView* tv;
@property (nonatomic, strong) UIImageView* iv;
@property (nonatomic, strong) PadView* pad;
@property (nonatomic, strong) MenuView* menu;
@property (nonatomic, assign) uint64_t lastCounter;
@property (nonatomic, assign) BOOL showLog;
@end

@implementation MainVC
- (void)applySettings
{
    NSUserDefaults* d = [NSUserDefaults standardUserDefaults];
    [d setInteger:self.menu.style forKey:@"ctl_style"];
    [d setDouble:self.menu.opacity forKey:@"ctl_opacity"];
    [d setBool:self.menu.showLog forKey:@"show_log"];
    self.pad.style = self.menu.style;
    self.pad.opacity = self.menu.opacity;
    self.showLog = self.menu.showLog;
    self.tv.hidden = !(self.showLog || self.lastCounter == 0);
    [self.pad setNeedsDisplay];
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    NSUserDefaults* d = [NSUserDefaults standardUserDefaults];
    self.view.backgroundColor = [UIColor blackColor];

    self.iv = [[UIImageView alloc] initWithFrame:self.view.bounds];
    self.iv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.iv.contentMode = UIViewContentModeScaleAspectFit;
    self.iv.backgroundColor = [UIColor blackColor];
    [self.view addSubview:self.iv];

    self.tv = [[UITextView alloc] initWithFrame:self.view.bounds];
    self.tv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.tv.backgroundColor = [UIColor colorWithWhite:0 alpha:0.75];
    self.tv.textColor = [UIColor greenColor];
    self.tv.font = [UIFont fontWithName:@"Menlo" size:9];
    self.tv.editable = NO;
    self.tv.userInteractionEnabled = NO;
    [self.view addSubview:self.tv];

    self.pad = [[PadView alloc] initWithFrame:self.view.bounds];
    self.pad.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.pad.style = [d objectForKey:@"ctl_style"] ? (int)[d integerForKey:@"ctl_style"] : 0;
    self.pad.opacity = [d objectForKey:@"ctl_opacity"] ? [d doubleForKey:@"ctl_opacity"] : 1.0;
    self.showLog = [d boolForKey:@"show_log"];
    [self.view addSubview:self.pad];

    self.menu = [[MenuView alloc] initWithFrame:self.view.bounds];
    self.menu.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.menu.style = self.pad.style; self.menu.opacity = self.pad.opacity; self.menu.showLog = self.showLog;
    self.menu.hidden = YES;
    [self.menu rebuild];
    [self.view addSubview:self.menu];

    __weak MainVC* weak = self;
    self.pad.onGuide = ^{ weak.menu.hidden = NO; };
    self.menu.onClose = ^{ weak.menu.hidden = YES; };
    self.menu.onChange = ^{ [weak applySettings]; };

    [NSTimer scheduledTimerWithTimeInterval:0.1 repeats:YES block:^(NSTimer* t) {
        // quadro novo?
        int fw = 0, fh = 0; uint64_t cnt = 0;
        const uint8_t* fb = ngbc_get_frame(&fw, &fh, &cnt);
        if (cnt > 0 && cnt != weak.lastCounter && fb)
        {
            weak.lastCounter = cnt;
            NSData* data = [NSData dataWithBytes:fb length:(NSUInteger)fw * fh * 4];
            CGDataProviderRef prov = CGDataProviderCreateWithCFData((__bridge CFDataRef)data);
            CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
            CGImageRef img = CGImageCreate(fw, fh, 8, 32, (size_t)fw * 4, cs, (CGBitmapInfo)kCGImageAlphaNoneSkipLast, prov, NULL, false, kCGRenderingIntentDefault);
            if (img)
            {
                weak.iv.image = [UIImage imageWithCGImage:img];
                CGImageRelease(img);
            }
            CGColorSpaceRelease(cs);
            CGDataProviderRelease(prov);
            weak.tv.hidden = !weak.showLog;   // com o primeiro quadro o log some (a menos que esteja ligado no menu)
        }
        // log
        if (weak.tv.hidden) return;
        NSData* dd = [NSData dataWithContentsOfFile:gLogPath];
        if (!dd) return;
        NSUInteger n = dd.length, head = 1800, keep = 6000;
        NSString* s;
        if (n > head + keep)
        {
            NSString* h = [[NSString alloc] initWithData:[dd subdataWithRange:NSMakeRange(0, head)] encoding:NSISOLatin1StringEncoding];
            NSString* tl = [[NSString alloc] initWithData:[dd subdataWithRange:NSMakeRange(n - keep, keep)] encoding:NSISOLatin1StringEncoding];
            s = [NSString stringWithFormat:@"%@\n[...]\n%@", h, tl];
        }
        else
        {
            s = [[NSString alloc] initWithData:dd encoding:NSISOLatin1StringEncoding];
        }
        if (!s) s = @"";
        if (![weak.tv.text isEqualToString:s])
        {
            weak.tv.text = s;
            [weak.tv scrollRangeToVisible:NSMakeRange(s.length, 0)];
        }
    }];
}

- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
@end

static void* game_thread(void*)
{
    NSString* res = [[NSBundle mainBundle] resourcePath];
    NSString* img = [res stringByAppendingPathComponent:@"image.bin"];
    NSString* root = [res stringByAppendingPathComponent:@"game"];
    int rc = ngbc_run(img.UTF8String, root.UTF8String, 0);
    fprintf(stderr, "[app] ngbc_run retornou %d\n", rc);
    return NULL;
}

@interface AppDel : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow* window;
@end

@implementation AppDel
- (BOOL)application:(UIApplication*)app didFinishLaunchingWithOptions:(NSDictionary*)opts
{
    NSString* docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    gLogPath = [docs stringByAppendingPathComponent:@"ngbc_log.txt"];
    freopen(gLogPath.UTF8String, "w", stderr);
    setvbuf(stderr, NULL, _IOLBF, 0);
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.window.rootViewController = [MainVC new];
    [self.window makeKeyAndVisible];
    pthread_attr_t a;
    pthread_attr_init(&a);
    pthread_attr_setstacksize(&a, 16 * 1024 * 1024);
    pthread_attr_setdetachstate(&a, PTHREAD_CREATE_DETACHED);
    pthread_t t;
    pthread_create(&t, &a, game_thread, NULL);
    return YES;
}
@end

int main(int argc, char* argv[])
{
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, @"AppDel"); }
}