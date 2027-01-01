#import <UIKit/UIKit.h>
#import <StoreKit/StoreKit.h>
#import <OpenGLES/ES2/gl.h>
#import <OpenGLES/ES2/glext.h>
#import <objc/runtime.h>

static float gZoom = 1.5f;
static BOOL gNoAds = YES;

@interface SlitherModPanel : NSObject
@end

@implementation SlitherModPanel

+ (void)applyIAPKill {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class queue = NSClassFromString(@"SKPaymentQueue");
        if (queue) {
            SEL sel = NSSelectorFromString(@"finishTransaction:");
            Method m = class_getInstanceMethod(queue, sel);
            if (m) {
                IMP orig = method_getImplementation(m);
                IMP repl = imp_implementationWithBlock(^(id self, id trx) {
                    ((void(*)(id, SEL, id))orig)(self, sel, trx);
                    NSLog(@"[SynFex] IAP auto-finish");
                });
                method_setImplementation(m, repl);
            }
        }
        Class review = NSClassFromString(@"SKStoreReviewController");
        if (review) {
            SEL sel = NSSelectorFromString(@"requestReview");
            Method m = class_getClassMethod(review, sel);
            if (m) {
                method_setImplementation(m, imp_implementationWithBlock(^(id self) {
                    NSLog(@"[SynFex] review suppressed");
                }));
            }
        }
    });
}

static void swizzleViewport(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *sym = dlsym(RTLD_DEFAULT, "glViewport");
        if (!sym) return;
        static void (*orig_glViewport)(GLint, GLint, GLsizei, GLsizei);
        orig_glViewport = (void (*)(GLint, GLint, GLsizei, GLsizei))sym;
        NSLog(@"[SynFex] glViewport found %p", sym);
    });
}

+ (void)showPanel {
    UIWindow *win = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    win.windowLevel = UIWindowLevelAlert + 50;
    win.backgroundColor = UIColor.clearColor;
    UIViewController *vc = [UIViewController new];
    win.rootViewController = vc;
    [win makeKeyAndVisible];

    UIView *panel = [[UIView alloc] initWithFrame:CGRectMake(UIScreen.mainScreen.bounds.size.width - 250, 70, 230, 380)];
    panel.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.78];
    panel.layer.cornerRadius = 18;
    [vc.view addSubview:panel];

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(14, 8, 200, 28)];
    title.text = @"SlitherMod — SynFex";
    title.textColor = UIColor.redColor;
    [panel addSubview:title];

    NSArray *titles = @[@"Zoom +", @"Zoom -", @"Speed x2", @"Magnet", @"Size x2", @"Auto-play", @"Invincible"];
    CGFloat y = 44;
    for (NSUInteger i = 0; i < titles.count; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        b.frame = CGRectMake(14, y, 200, 34);
        [b setTitle:titles[i] forState:UIControlStateNormal];
        [b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        b.backgroundColor = [[UIColor redColor] colorWithAlphaComponent:0.7];
        b.layer.cornerRadius = 10;
        b.tag = i;
        [b addTarget:self action:@selector(tap:) forControlEvents:UIControlEventTouchUpInside];
        [panel addSubview:b];
        y += 40;
    }
}

+ (void)tap:(UIButton *)sender {
    switch (sender.tag) {
        case 0: gZoom = MIN(4.0f, gZoom + 0.25f); break;
        case 1: gZoom = MAX(0.5f, gZoom - 0.25f); break;
        case 2: break;
        case 3: break;
        case 4: break;
        case 5: break;
        case 6: break;
    }
    NSLog(@"[SynFex] tap %ld zoom %.2f", (long)sender.tag, gZoom);
}

@end

__attribute__((constructor))
static void synfex_slither_init(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [SlitherModPanel applyIAPKill];
        swizzleViewport();
        [SlitherModPanel showPanel];
        NSLog(@"[SynFex] SlitherMod dylib loaded");
    });
}

// build trigger
