#import <UIKit/UIKit.h>
#import <StoreKit/StoreKit.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <mach/mach.h>
#import <mach/mach_time.h>
#import <mach/vm_region.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <sys/mman.h>
#import <sys/time.h>
#import <time.h>
#import <string.h>
#import <math.h>
#import <QuartzCore/QuartzCore.h>

static UIWindow *gWin = nil;
static UIView *gPanel = nil;
static UIButton *gFab = nil;
static UILabel *gStatus = nil;
static UILabel *gDiag = nil;
static BOOL gMinimized = NO;
static NSMutableArray *gToggleButtons = nil;

static float gZoomScale = 1.0f;
static BOOL gNoAds = YES, gSpeed = NO, gMagnet = NO, gSize = NO, gAuto = NO, gInv = NO;
static float gSpeedFactor = 2.0f;

static struct timeval gTodBase; static BOOL gTodSet = NO;
static struct timespec gMonoBase; static BOOL gMonoSet = NO;
static uint64_t gMachBase = 0; static BOOL gMachSet = NO;

static void resetTimeBases(void) { gTodSet = NO; gMonoSet = NO; gMachSet = NO; }

static int my_gettimeofday(struct timeval *tv, void *tz);
__attribute__((used)) static struct { const void *replacement; const void *replacee; }
_interpose_tod __attribute__((section("__DATA,__interpose"))) = {
    (const void *)&my_gettimeofday, (const void *)&gettimeofday
};
static int my_gettimeofday(struct timeval *tv, void *tz) {
    static int (*next)(struct timeval*, void*) = NULL;
    if (!next) next = dlsym(RTLD_NEXT, "gettimeofday");
    int r = next(tv, tz);
    if (r == 0 && tv && gSpeed) {
        if (!gTodSet) { gTodBase = *tv; gTodSet = YES; }
        double b = gTodBase.tv_sec + gTodBase.tv_usec / 1e6;
        double n = tv->tv_sec + tv->tv_usec / 1e6;
        double s = b + (n - b) * gSpeedFactor;
        tv->tv_sec = (time_t)s;
        tv->tv_usec = (suseconds_t)((s - (time_t)s) * 1e6);
    }
    return r;
}

static int my_clock_gettime(clockid_t clk, struct timespec *ts);
__attribute__((used)) static struct { const void *replacement; const void *replacee; }
_interpose_clock __attribute__((section("__DATA,__interpose"))) = {
    (const void *)&my_clock_gettime, (const void *)&clock_gettime
};
static int my_clock_gettime(clockid_t clk, struct timespec *ts) {
    static int (*next)(clockid_t, struct timespec*) = NULL;
    if (!next) next = dlsym(RTLD_NEXT, "clock_gettime");
    int r = next(clk, ts);
    if (r == 0 && ts && gSpeed && (clk == CLOCK_MONOTONIC || clk == CLOCK_MONOTONIC_RAW)) {
        if (!gMonoSet) { gMonoBase = *ts; gMonoSet = YES; }
        double b = gMonoBase.tv_sec + gMonoBase.tv_nsec / 1e9;
        double n = ts->tv_sec + ts->tv_nsec / 1e9;
        double s = b + (n - b) * gSpeedFactor;
        ts->tv_sec = (time_t)s;
        ts->tv_nsec = (long)((s - (time_t)s) * 1e9);
    }
    return r;
}

static uint64_t my_mach_absolute_time(void);
__attribute__((used)) static struct { const void *replacement; const void *replacee; }
_interpose_mach __attribute__((section("__DATA,__interpose"))) = {
    (const void *)&my_mach_absolute_time, (const void *)&mach_absolute_time
};
static uint64_t my_mach_absolute_time(void) {
    static uint64_t (*next)(void) = NULL;
    if (!next) next = dlsym(RTLD_NEXT, "mach_absolute_time");
    uint64_t t = next();
    if (!gSpeed) return t;
    if (!gMachSet) { gMachBase = t; gMachSet = YES; }
    return gMachBase + (uint64_t)((double)(t - gMachBase) * gSpeedFactor);
}

static void swizzleDisplayLink(void) {
    Class cl = NSClassFromString(@"CADisplayLink");
    if (!cl) return;
    SEL sel = @selector(timestamp);
    Method m = class_getInstanceMethod(cl, sel);
    if (!m) return;
    static double (*origF)(id, SEL) = NULL;
    origF = (double (*)(id, SEL))method_getImplementation(m);
    method_setImplementation(m, imp_implementationWithBlock(^double(id self) {
        double t = origF(self, sel);
        if (!gSpeed) return t;
        static double base = 0; static BOOL bs = NO;
        if (!bs) { base = t; bs = YES; }
        return base + (t - base) * gSpeedFactor;
    }));
}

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

static void patch_gl_matrix_hook(int attempt) {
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
                if (strcmp(sn, "__got") && strcmp(sn, "__la_symbol_ptr") &&
                    strcmp(sn, "__auth_got") && strcmp(sn, "__const") && strcmp(sn, "__data")) continue;
                if (sect->size < 8) continue;
                uintptr_t start = (uintptr_t)(slide + sect->addr);
                size_t cnt = sect->size / sizeof(void *);
                void **ptrs = (void **)start;
                for (size_t k = 0; k < cnt; k++) {
                    if (ptrs[k] == orig) {
                        uintptr_t page = start & ~(0x4000 - 1);
                        vm_size_t len = (start + sect->size) - page;
                        vm_protect(mach_task_self(), page, len, false, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
                        ptrs[k] = (void *)my_glUniformMatrix4fv;
                        vm_protect(mach_task_self(), page, len, false, VM_PROT_READ);
                        NSLog(@"[SynFex] glUniformMatrix4fv patched");
                        return;
                    }
                }
            }
        }
        lc = (struct load_command *)((uint8_t *)lc + lc->cmdsize);
    }
    if (attempt < 10) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ patch_gl_matrix_hook(attempt + 1); });
}

static uintptr_t scanFirst(const char *needle) {
    vm_address_t addr = 0;
    while (1) {
        vm_size_t size = 0; natural_t depth = 1;
        vm_region_submap_info_data_64_t info;
        mach_msg_type_number_t count = VM_REGION_SUBMAP_INFO_COUNT_64;
        kern_return_t kr = vm_region_recurse_64(mach_task_self(), &addr, &size, &depth, (vm_region_recurse_info_t)&info, &count);
        if (kr != KERN_SUCCESS) break;
        if ((info.protection & VM_PROT_READ) && size > 0 && size < 512ULL*1024*1024) {
            const uint8_t *p = (const uint8_t *)addr;
            size_t nl = strlen(needle);
            if (nl < size) {
                for (size_t i = 0; i + nl <= size; i++) {
                    if (p[i] == (uint8_t)needle[0] && memcmp(p + i, needle, nl) == 0) return (uintptr_t)(p + i);
                }
            }
        }
        if (size == 0) break;
        addr += size;
    }
    return 0;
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
        case 2: gSpeed = !gSpeed; resetTimeBases(); break;
        case 3: gMagnet = !gMagnet; break;
        case 4: gSize = !gSize; break;
        case 5: gAuto = !gAuto; break;
        case 6: gInv = !gInv; break;
    }
    NSLog(@"[SynFex] toggle %ld", (long)sender.tag);
    [self refreshUI];
}

+ (void)toggleMinimize {
    gMinimized = !gMinimized;
    CGRect scr = UIScreen.mainScreen.bounds;
    CGRect panelRect = CGRectMake(scr.size.width - 250, 70, 230, 420);
    CGRect fabRect = CGRectMake(scr.size.width - 64, 70, 52, 52);
    if (gMinimized) { gPanel.hidden = YES; gFab.hidden = NO; if (gWin) gWin.frame = fabRect; }
    else { gPanel.hidden = NO; gFab.hidden = YES; if (gWin) gWin.frame = panelRect; }
}

+ (void)runDiag {
    dispatch_async(dispatch_get_global_queue(0,0), ^{
        uintptr_t a = scanFirst("snakes_by_id");
        uintptr_t b = scanFirst("foods_cm1");
        uintptr_t c = scanFirst("Camera");
        NSString *s = [NSString stringWithFormat:@"sn=0x%lx fd=0x%lx cm=0x%lx", (unsigned long)a, (unsigned long)b, (unsigned long)c];
        dispatch_async(dispatch_get_main_queue(), ^{ if (gDiag) gDiag.text = s; });
    });
}

+ (void)buildPanelInView:(UIView *)rootView {
    CGFloat w = 230, h = 420;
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

    gStatus = [[UILabel alloc] initWithFrame:CGRectMake(14, 36, 210, 18)];
    gStatus.textColor = UIColor.lightGrayColor; gStatus.font = [UIFont systemFontOfSize:11];
    [gPanel addSubview:gStatus];

    gDiag = [[UILabel alloc] initWithFrame:CGRectMake(14, 54, 210, 16)];
    gDiag.textColor = UIColor.orangeColor; gDiag.font = [UIFont systemFontOfSize:9];
    [gPanel addSubview:gDiag];

    CGFloat y = 76;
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
    CGRect winRect = CGRectMake(scr.size.width - 250, 70, 230, 420);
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
        swizzleDisplayLink();
        patch_gl_matrix_hook(0);
        [SlitherModPanel showPanel];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [SlitherModPanel runDiag];
        });
        NSLog(@"[SynFex] SlitherMod loaded");
    });
}
