#import <UIKit/UIKit.h>
#import <StoreKit/StoreKit.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <mach/mach.h>
#import <mach/mach_time.h>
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
static NSMutableArray *gToggleButtons = nil;

static float gZoomScale = 1.0f;
static BOOL gNoAds = YES, gSpeed = NO, gMagnet = NO, gSize = NO, gAuto = NO, gInv = NO;
static float gSpeedFactor = 2.0f;

// --- GL matrix zoom GOT patch ---
typedef void (*glUniformMatrix4fv_t)(int, int, unsigned char, const float *);
static glUniformMatrix4fv_t gOrigMatrix4fv = NULL;

static void my_glUniformMatrix4fv(int loc, int count, unsigned char trans, const float *val) {
    if (!gOrigMatrix4fv) return;
    if (gZoomScale == 1.0f || count != 1 || !val) { gOrigMatrix4fv(loc, count, trans, val); return; }
    float m[16]; memcpy(m, val, sizeof(m));
    if (fabsf(m[1]) < 1e-4f && fabsf(m[4]) < 1e-4f && fabsf(m[0]) > 1e-6f && fabsf(m[5]) > 1e-6f) {
        float inv = 1.0f / gZoomScale;
        m[0] *= inv; m[5] *= inv;
    }
    gOrigMatrix4fv(loc, count, trans, m);
}

// --- mach_absolute_time GOT patch for speed ---
typedef uint64_t (*mach_time_t)(void);
static mach_time_t gOrigMachTime = NULL;

static uint64_t my_mach_time(void) {
    if (!gOrigMachTime) return 0;
    uint64_t t = gOrigMachTime();
    if (!gSpeed) return t;
    static uint64_t base = 0; static BOOL bs = NO;
    if (!bs) { base = t; bs = YES; }
    return base + (uint64_t)((double)(t - base) * gSpeedFactor);
}

static BOOL patch_got(void *origPtr, void *newPtr) {
    if (!origPtr) return NO;
    const struct mach_header_64 *mh = (const struct mach_header_64 *)_dyld_get_image_header(0);
    intptr_t slide = _dyld_get_image_vmaddr_slide(0);
    if (!mh || mh->magic != MH_MAGIC_64) return NO;
    struct load_command *lc = (struct load_command *)((uint8_t *)mh + sizeof(struct mach_header_64));
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        if (lc->cmd == LC_SEGMENT_64) {
            struct segment_command_64 *seg = (struct segment_command_64 *)lc;
            struct section_64 *sect = (struct section_64 *)((uint8_t *)seg + sizeof(*seg));
            for (uint32_t j = 0; j < seg->nsects; j++, sect++) {
                const char *sn = sect->sectname;
                if (strcmp(sn, "__got") && strcmp(sn, "__la_symbol_ptr") &&
                    strcmp(sn, "__auth_got") && strcmp(sn, "__const") && strcmp(sn, "__data")) continue;
                if (sect->size < 8) continue;
                uintptr_t start = (uintptr_t)(slide + sect->addr);
                size_t cnt = sect->size / sizeof(void *);
                void **ptrs = (void **)start;
                for (size_t k = 0; k < cnt; k++) {
                    if (ptrs[k] == origPtr) {
                        uintptr_t page = start & ~(0x4000 - 1);
                        vm_size_t len = (start + sect->size) - page;
                        vm_protect(mach_task_self(), page, len, false, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
                        ptrs[k] = newPtr;
                        vm_protect(mach_task_self(), page, len, false, VM_PROT_READ);
                        return YES;
                    }
                }
            }
        }
        lc = (struct load_command *)((uint8_t *)lc + lc->cmdsize);
    }
    return NO;
}

static void patch_gl_matrix_hook(int attempt) {
    if (gOrigMatrix4fv) return;
    void *orig = dlsym(RTLD_DEFAULT, "glUniformMatrix4fv");
    if (!orig) return;
    gOrigMatrix4fv = (glUniformMatrix4fv_t)orig;
    if (patch_got(orig, (void *)my_glUniformMatrix4fv)) {
        NSLog(@"[SynFex] glUniformMatrix4fv patched");
        return;
    }
    if (attempt < 10) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ patch_gl_matrix_hook(attempt + 1); });
}

static void patch_mach_time_hook(int attempt) {
    if (gOrigMachTime) return;
    void *orig = dlsym(RTLD_DEFAULT, "mach_absolute_time");
    if (!orig) return;
    gOrigMachTime = (mach_time_t)orig;
    if (patch_got(orig, (void *)my_mach_time)) {
        NSLog(@"[SynFex] mach_absolute_time patched");
        return;
    }
    if (attempt < 10) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ patch_mach_time_hook(attempt + 1); });
}

// --- CADisplayLink.timestamp swizzle ---
static double (*gOrigTimestamp)(id, SEL) = NULL;
static double my_timestamp(id self, SEL _cmd) {
    if (!gOrigTimestamp) return 0;
    double t = gOrigTimestamp(self, _cmd);
    if (!gSpeed) return t;
    static double base = 0; static BOOL bs = NO;
    if (!bs) { base = t; bs = YES; }
    return base + (t - base) * gSpeedFactor;
}

static void swizzleDisplayLink(void) {
    Class cl = NSClassFromString(@"CADisplayLink");
    if (!cl) return;
    Method m = class_getInstanceMethod(cl, NSSelectorFromString(@"timestamp"));
    if (!m) return;
    gOrigTimestamp = (double (*)(id, SEL))method_getImplementation(m);
    method_setImplementation(m, (IMP)my_timestamp);
    NSLog(@"[SynFex] CADisplayLink.timestamp swizzled");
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
            if ([sc isKindOfClass:[UIWindowScene class]] && sc.activationState == UISceneActivationStateForegroundActive)
                return (UIWindowScene *)sc;
        }
        for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
            if ([sc isKindOfClass:[UIWindowScene class]]) return (UIWindowScene *)sc;
        }
    }
    return nil;
}

+ (void)refreshUI {
    if (gStatus) gStatus.text = [NSString stringWithFormat:@"Zoom %.2fx  Speed x%.1f", gZoomScale, gSpeed ? gSpeedFactor : 1.0f];
    for (UIButton *b in gToggleButtons) {
        NSInteger tag = b.tag;
        BOOL on = NO; NSString *base = @"";
        switch (tag) {
            case 1: base = @"No Ads"; on = gNoAds; break;
            case 2: base = @"Speed x2"; on = gSpeed; break;
            case 3: base = @"Magnet"; on = gMagnet; break;
            case 4: base = @"Size x2"; on = gSize; break;
            case 5: base = @"Auto-play"; on = gAuto; break;
            case 6: base = @"Invincible"; on = gInv; break;
        }
        [b setTitle:[NSString stringWithFormat:@"%@: %@", base, on ? @"ON" : @"OFF"] forState:UIControlStateNormal];
    }
}

+ (void)tapZoomOut { gZoomScale = MIN(4.0f, gZoomScale + 0.25f); [self refreshUI]; }
+ (void)tapZoomIn  { gZoomScale = MAX(0.5f, gZoomScale - 0.25f); [self refreshUI]; }

+ (void)tapToggle:(UIButton *)sender {
    switch (sender.tag) {
        case 1: gNoAds = !gNoAds; break;
        case 2: gSpeed = !gSpeed; break;
        case 3: gMagnet = !gMagnet; break;
        case 4: gSize = !gSize; break;
        case 5: gAuto = !gAuto; break;
        case 6: gInv = !gInv; break;
    }
    [self refreshUI];
}

+ (void)toggleMinimize {
    gMinimized = !gMinimized;
    CGRect scr = UIScreen.mainScreen.bounds;
    CGRect panelRect = CGRectMake(scr.size.width - 250, 70, 230, 400);
    CGRect fabRect = CGRectMake(scr.size.width - 64, 70, 52, 52);
    if (gMinimized) { gPanel.hidden = YES; gFab.hidden = NO; if (gWin) gWin.frame = fabRect; }
    else { gPanel.hidden = NO; gFab.hidden = YES; if (gWin) gWin.frame = panelRect; }
}

+ (void)buildPanelInView:(UIView *)rootView {
    CGFloat w = 230, h = 400;
    gPanel = [[UIView alloc] initWithFrame:CGRectMake(0, 0, w, h)];
    gPanel.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.8];
    gPanel.layer.cornerRadius = 16;
    [rootView addSubview:gPanel];
    gToggleButtons = [NSMutableArray new];

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(14, 8, 160, 26)];
    title.text = @"SlitherMod"; title.textColor = UIColor.redColor;
    title.font = [UIFont boldSystemFontOfSize:15];
    [gPanel addSubview:title];

    UIButton *min = [UIButton buttonWithType:UIButtonTypeSystem];
    min.frame = CGRectMake(w - 40, 6, 34, 30);
    [min setTitle:@"–" forState:UIControlStateNormal];
    [min setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [min addTarget:self action:@selector(toggleMinimize) forControlEvents:UIControlEventTouchUpInside];
    [gPanel addSubview:min];

    gStatus = [[UILabel alloc] initWithFrame:CGRectMake(14, 34, 200, 18)];
    gStatus.textColor = UIColor.lightGrayColor; gStatus.font = [UIFont systemFontOfSize:11];
    [gPanel addSubview:gStatus];

    CGFloat y = 58;
    UIButton *zOut = [UIButton buttonWithType:UIButtonTypeSystem];
    zOut.frame = CGRectMake(14, y, w - 28, 32);
    [zOut setTitle:@"Zoom Out (+)" forState:UIControlStateNormal];
    [zOut setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    zOut.backgroundColor = [[UIColor redColor] colorWithAlphaComponent:0.7];
    zOut.layer.cornerRadius = 10;
    [zOut addTarget:self action:@selector(tapZoomOut) forControlEvents:UIControlEventTouchUpInside];
    [gPanel addSubview:zOut]; y += 36;

    UIButton *zIn = [UIButton buttonWithType:UIButtonTypeSystem];
    zIn.frame = CGRectMake(14, y, w - 28, 32);
    [zIn setTitle:@"Zoom In (-)" forState:UIControlStateNormal];
    [zIn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    zIn.backgroundColor = [[UIColor redColor] colorWithAlphaComponent:0.7];
    zIn.layer.cornerRadius = 10;
    [zIn addTarget:self action:@selector(tapZoomIn) forControlEvents:UIControlEventTouchUpInside];
    [gPanel addSubview:zIn]; y += 40;

    NSArray *toggles = @[@"No Ads", @"Speed x2", @"Magnet", @"Size x2", @"Auto-play", @"Invincible"];
    for (NSUInteger i = 0; i < toggles.count; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        b.frame = CGRectMake(14, y, w - 28, 30);
        b.tag = (NSInteger)(i + 1);
        [b setTitle:[NSString stringWithFormat:@"%@: OFF", toggles[i]] forState:UIControlStateNormal];
        [b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        b.backgroundColor = [UIColor colorWithRed:0.15 green:0.15 blue:0.2 alpha:0.9];
        b.layer.cornerRadius = 8;
        [b addTarget:self action:@selector(tapToggle:) forControlEvents:UIControlEventTouchUpInside];
        [gPanel addSubview:b];
        [gToggleButtons addObject:b];
        y += 34;
    }

    gFab = [UIButton buttonWithType:UIButtonTypeSystem];
    gFab.frame = CGRectMake(0, 0, 52, 52);
    [gFab setTitle:@"SF" forState:UIControlStateNormal];
    [gFab setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    gFab.backgroundColor = UIColor.redColor;
    gFab.layer.cornerRadius = 26;
    gFab.hidden = YES;
    [gFab addTarget:self action:@selector(toggleMinimize) forControlEvents:UIControlEventTouchUpInside];
    [rootView addSubview:gFab];

    [self refreshUI];
}

+ (void)showPanel {
    if (gWin) return;
    CGRect scr = UIScreen.mainScreen.bounds;
    CGRect winRect = CGRectMake(scr.size.width - 250, 70, 230, 400);
    UIWindowScene *scene = [self activeScene];
    if (@available(iOS 13.0, *)) { if (scene) gWin = [[UIWindow alloc] initWithWindowScene:scene]; }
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
    NSLog(@"[SynFex] panel shown");
}

@end

__attribute__((constructor))
static void synfex_slither_init(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [SlitherModPanel applyIAPKill];
        patch_gl_matrix_hook(0);
        patch_mach_time_hook(0);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            swizzleDisplayLink();
        });
        [SlitherModPanel showPanel];
        NSLog(@"[SynFex] SlitherMod loaded");
    });
}
