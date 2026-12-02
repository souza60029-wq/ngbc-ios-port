// app.mm - casca do app iOS: mostra o quadro da GPU (com botao para ver o log) e inicia o jogo.
#import <UIKit/UIKit.h>
#include <pthread.h>
#include <stdio.h>

int ngbc_run(const char* image_path, const char* data_root, int seconds);
const uint8_t* ngbc_get_frame(int* w, int* h, uint64_t* counter);

static NSString* gLogPath;

@interface MainVC : UIViewController
@property (nonatomic, strong) UITextView* tv;
@property (nonatomic, strong) UIImageView* iv;
@property (nonatomic, assign) uint64_t lastCounter;
@end

@implementation MainVC
- (void)toggleLog
{
    self.tv.hidden = !self.tv.hidden;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor blackColor];

    self.iv = [[UIImageView alloc] initWithFrame:self.view.bounds];
    self.iv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.iv.contentMode = UIViewContentModeScaleAspectFit;
    self.iv.backgroundColor = [UIColor blackColor];
    [self.view addSubview:self.iv];

    self.tv = [[UITextView alloc] initWithFrame:self.view.bounds];
    self.tv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.tv.backgroundColor = [UIColor colorWithWhite:0 alpha:0.85];
    self.tv.textColor = [UIColor greenColor];
    self.tv.font = [UIFont fontWithName:@"Menlo" size:9];
    self.tv.editable = NO;
    [self.view addSubview:self.tv];

    UIButton* b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:@"LOG" forState:UIControlStateNormal];
    b.frame = CGRectMake(10, 30, 60, 32);
    b.backgroundColor = [UIColor colorWithWhite:0.2 alpha:0.7];
    [b addTarget:self action:@selector(toggleLog) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:b];

    __weak MainVC* weak = self;
    [NSTimer scheduledTimerWithTimeInterval:0.1 repeats:YES block:^(NSTimer* t) {
        // quadro novo?
        int fw = 0, fh = 0; uint64_t cnt = 0;
        const uint8_t* fb = ngbc_get_frame(&fw, &fh, &cnt);
        if (cnt > 0 && cnt != weak.lastCounter && fb)
        {
            BOOL first = (weak.lastCounter == 0);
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
            if (first) weak.tv.hidden = YES;   // com o primeiro quadro o log some (botao LOG traz de volta)
        }
        // log
        if (weak.tv.hidden) return;
        NSData* d = [NSData dataWithContentsOfFile:gLogPath];
        if (!d) return;
        NSUInteger n = d.length, head = 1800, keep = 6000;
        NSString* s;
        if (n > head + keep)
        {
            NSString* h = [[NSString alloc] initWithData:[d subdataWithRange:NSMakeRange(0, head)] encoding:NSISOLatin1StringEncoding];
            NSString* tl = [[NSString alloc] initWithData:[d subdataWithRange:NSMakeRange(n - keep, keep)] encoding:NSISOLatin1StringEncoding];
            s = [NSString stringWithFormat:@"%@\n[...]\n%@", h, tl];
        }
        else
        {
            s = [[NSString alloc] initWithData:d encoding:NSISOLatin1StringEncoding];
        }
        if (!s) s = @"";
        if (![weak.tv.text isEqualToString:s])
        {
            weak.tv.text = s;
            [weak.tv scrollRangeToVisible:NSMakeRange(s.length, 0)];
        }
    }];
}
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