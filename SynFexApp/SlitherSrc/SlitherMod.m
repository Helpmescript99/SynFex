#import <UIKit/UIKit.h>
#import <StoreKit/StoreKit.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <mach/mach.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <sys/mman.h>
#import <string.h>
#import <math.h>
#import <QuartzCore/QuartzCore.h>

static UIWindow *gWin = nil;
static UIView *gPanel = nil;
static UIButton *gFab = nil;
static UILabel *gStatus = nil;
static BOOL gMinimized = NO;

static float gZoomScale = 1.0f; // >1 = zoom out
static BOOL gNoAds = YES;

typedef void (*glUniformMatrix4fv_t)(int location, int count, unsigned char transpose, const float *value);
static glUniformMatrix4fv_t gOrigMatrix4fv = NULL;

static void my_glUniformMatrix4fv(int loc, int count, unsigned char trans, const float *val) {
    if (!gOrigMatrix4fv) return;
    if (gZoomScale == 1.0f || count != 1 || !val || trans != 0) {
        gOrigMatrix4fv(loc, count, trans, val);
        return;
    }
    float m[16];
    memcpy(m, val, sizeof(m));
    // projection-like: no translation in m[12..14], m[15] is 0 or 1
    if (fabsf(m[12]) < 1e-4f && fabsf(m[13]) < 1e-4f && fabsf(m[14]) < 1e-4f &&
        (fabsf(m[15]) < 1e-4f || fabsf(m[15] - 1.0f) < 1e-4f)) {
        float inv = 1.0f / gZoomScale;
        m[0] *= inv;
        m[5] *= inv;
    }
    gOrigMatrix4fv(loc, count, trans, m);
}

static void patch_gl_matrix_hook(void) {
    static int attempts = 0;
    void *orig = dlsym(RTLD_DEFAULT, "glUniformMatrix4fv");
    if (!orig) return;
    gOrigMatrix4fv = (glUniformMatrix4fv_t)orig;

    const struct mach_header_64 *mh = (const struct mach_header_64 *)_dyld_get_image_header(0);
    intptr_t slide = _dyld_get_image_vmaddr_slide(0);
    if (!mh || mh->magic != MH_MAGIC_64) return;

    struct load_command *lc = (struct load_command *)((uint8_t *)mh + sizeof(struct mach_header_64));
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        if (lc->cmd == LC_SEGMENT_64) {
            struct segment_command_64 *seg = (struct segment_command_64 *)lc;
            struct section_64 *sect = (struct section_64 *)((uint8_t *)seg + sizeof(*seg));
            for (uint32_t j = 0; j < seg->nsects; j++, sect++) {
                const char *sn = sect->sectname;
                if (strcmp(sn, "__got") != 0 && strcmp(sn, "__la_symbol_ptr") != 0 &&
                    strcmp(sn, "__auth_got") != 0 && strcmp(sn, "__const") != 0 &&
                    strcmp(sn, "__data") != 0) continue;
                if (sect->size < 8) continue;
                uintptr_t start = (uintptr_t)(slide + sect->addr);
                size_t cnt = sect->size / sizeof(void *);
                void **ptrs = (void **)start;
                for (size_t k = 0; k < cnt; k++) {
                    if (ptrs[k] == orig) {
                        uintptr_t page = start & ~(0x4000 - 1);
                        vm_size_t len = (start + sect->size) - page;
                        vm_protect(mach_task_self(), page, len, false,
                                   VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
                        ptrs[k] = (void *)my_glUniformMatrix4fv;
                        vm_protect(mach_task_self(), page, len, false, VM_PROT_READ);
                        NSLog(@"[SynFex] glUniformMatrix4fv GOT patched");
                        return;
                    }
                }
            }
        }
        lc = (struct load_command *)((uint8_t *)lc + lc->cmdsize);
    }
    if (attempts++ < 6) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            patch_gl_matrix_hook();
        });
    }
}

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
                method_setImplementation(m, imp_implementationWithBlock(^(id self, id trx) {
                    ((void(*)(id, SEL, id))orig)(self, sel, trx);
                    NSLog(@"[SynFex] IAP auto-finish");
                }));
            }
        }
        Class review = NSClassFromString(@"SKStoreReviewController");
        if (review) {
            Method m = class_getClassMethod(review, NSSelectorFromString(@"requestReview"));
            if (m) method_setImplementation(m, imp_implementationWithBlock(^(id self) {}));
        }
    });
}

+ (UIWindowScene *)activeScene {
    if (@available(iOS 13.0, *)) {
        for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
            if ([sc isKindOfClass:[UIWindowScene class]] &&
                sc.activationState == UISceneActivationStateForegroundActive)
                return (UIWindowScene *)sc;
        }
        for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
            if ([sc isKindOfClass:[UIWindowScene class]]) return (UIWindowScene *)sc;
        }
    }
    return nil;
}

+ (void)updateStatus {
    if (gStatus) {
        gStatus.text = [NSString stringWithFormat:@"Zoom %.2fx | NoAds %@",
                        gZoomScale, gNoAds ? @"ON" : @"OFF"];
    }
}

+ (void)tapZoomOut { gZoomScale = MIN(4.0f, gZoomScale + 0.25f); [self updateStatus]; }
+ (void)tapZoomIn  { gZoomScale = MAX(0.5f, gZoomScale - 0.25f); [self updateStatus]; }
+ (void)tapNoAds   { gNoAds = !gNoAds; [self updateStatus]; }

+ (void)toggleMinimize {
    gMinimized = !gMinimized;
    CGRect scr = UIScreen.mainScreen.bounds;
    CGRect panelRect = CGRectMake(scr.size.width - 250, 70, 230, 360);
    CGRect fabRect = CGRectMake(scr.size.width - 64, 70, 52, 52);
    if (gMinimized) {
        gPanel.hidden = YES;
        gFab.hidden = NO;
        if (gWin) gWin.frame = fabRect;
    } else {
        gPanel.hidden = NO;
        gFab.hidden = YES;
        if (gWin) gWin.frame = panelRect;
    }
}

+ (void)buildPanelInView:(UIView *)rootView {
    CGRect scr = UIScreen.mainScreen.bounds;
    CGFloat w = 230, h = 360;
    CGRect panelRect = CGRectMake(0, 0, w, h);
    gPanel = [[UIView alloc] initWithFrame:panelRect];
    gPanel.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.8];
    gPanel.layer.cornerRadius = 16;
    [rootView addSubview:gPanel];

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(14, 8, 160, 26)];
    title.text = @"SlitherMod";
    title.textColor = UIColor.redColor;
    title.font = [UIFont boldSystemFontOfSize:15];
    [gPanel addSubview:title];

    UIButton *min = [UIButton buttonWithType:UIButtonTypeSystem];
    min.frame = CGRectMake(w - 40, 6, 34, 30);
    [min setTitle:@"–" forState:UIControlStateNormal];
    [min setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [min addTarget:self action:@selector(toggleMinimize) forControlEvents:UIControlEventTouchUpInside];
    [gPanel addSubview:min];

    gStatus = [[UILabel alloc] initWithFrame:CGRectMake(14, h - 34, 200, 24)];
    gStatus.textColor = UIColor.lightGrayColor;
    gStatus.font = [UIFont systemFontOfSize:11];
    [gPanel addSubview:gStatus];

    NSArray *names = @[@"Zoom Out (+)", @"Zoom In (-)", @"No Ads ON/OFF"];
    SEL sels[3] = {@selector(tapZoomOut), @selector(tapZoomIn), @selector(tapNoAds)};
    CGFloat y = 42;
    for (int i = 0; i < 3; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        b.frame = CGRectMake(14, y, w - 28, 36);
        [b setTitle:names[i] forState:UIControlStateNormal];
        [b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        b.backgroundColor = [[UIColor redColor] colorWithAlphaComponent:0.7];
        b.layer.cornerRadius = 10;
        [b addTarget:self action:sels[i] forControlEvents:UIControlEventTouchUpInside];
        [gPanel addSubview:b];
        y += 42;
    }

    // labels for solo-only items (next build)
    NSArray *solo = @[@"Speed x2  (solo)", @"Magnet    (solo)", @"Size x2   (solo)", @"Auto-play (solo)", @"Invincible(solo)"];
    y += 6;
    for (NSString *t in solo) {
        UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(18, y, w - 36, 22)];
        l.text = t;
        l.textColor = [UIColor colorWithWhite:1 alpha:0.45];
        l.font = [UIFont systemFontOfSize:12];
        [gPanel addSubview:l];
        y += 24;
    }

    // minimized FAB
    gFab = [UIButton buttonWithType:UIButtonTypeSystem];
    gFab.frame = CGRectMake(0, 0, 52, 52);
    [gFab setTitle:@"SF" forState:UIControlStateNormal];
    [gFab setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    gFab.backgroundColor = UIColor.redColor;
    gFab.layer.cornerRadius = 26;
    gFab.hidden = YES;
    [gFab addTarget:self action:@selector(toggleMinimize) forControlEvents:UIControlEventTouchUpInside];
    [rootView addSubview:gFab];

    [self updateStatus];
}

+ (void)showPanel {
    if (gWin) return;
    CGRect scr = UIScreen.mainScreen.bounds;
    CGRect winRect = CGRectMake(scr.size.width - 250, 70, 230, 360);

    UIWindowScene *scene = [self activeScene];
    if (@available(iOS 13.0, *)) {
        if (scene) gWin = [[UIWindow alloc] initWithWindowScene:scene];
    }
    if (!gWin) gWin = [[UIWindow alloc] initWithFrame:winRect];
    gWin.frame = winRect;
    gWin.windowLevel = UIWindowLevelAlert + 100;
    gWin.backgroundColor = UIColor.clearColor;
    UIViewController *vc = [UIViewController new];
    vc.view.backgroundColor = UIColor.clearColor;
    gWin.rootViewController = vc;
    gWin.hidden = NO;
    [gWin makeKeyAndVisible];

    [self buildPanelInView:vc.view];
    NSLog(@"[SynFex] panel shown, scene=%p", scene);
}

@end

__attribute__((constructor))
static void synfex_slither_init(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [SlitherModPanel applyIAPKill];
        patch_gl_matrix_hook();
        [SlitherModPanel showPanel];
        NSLog(@"[SynFex] SlitherMod loaded");
    });
}
