#import <UIKit/UIKit.h>
#import <StoreKit/StoreKit.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <mach/mach.h>
#import <mach/mach_time.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <mach-o/nlist.h>
#import <mach/vm_param.h>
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
static BOOL gMinimized = NO;
static NSMutableArray *gToggleButtons = nil;

static float gZoomScale = 1.0f;
static BOOL gNoAds = YES, gSpeed = NO, gMagnet = NO, gSize = NO, gAuto = NO, gInv = NO;
static float gSpeedFactor = 2.0f;

static int gGlPatched = 0, gGlCalls = 0;
static int gTimePatched = 0, gTimeCalls = 0;
static int gTsCalls = 0;

// ---- rebind by symbol name ----
static int rebind_symbol(const char *name, void *repl) {
    const struct mach_header_64 *mh = (const struct mach_header_64 *)_dyld_get_image_header(0);
    intptr_t slide = _dyld_get_image_vmaddr_slide(0);
    if (!mh || mh->magic != MH_MAGIC_64) return 0;

    struct symtab_command *symtab = NULL;
    struct dysymtab_command *dysym = NULL;
    struct load_command *lc = (struct load_command *)((uint8_t *)mh + sizeof(struct mach_header_64));
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        if (lc->cmd == LC_SYMTAB) symtab = (struct symtab_command *)lc;
        if (lc->cmd == LC_DYSYMTAB) dysym = (struct dysymtab_command *)lc;
        lc = (struct load_command *)((uint8_t *)lc + lc->cmdsize);
    }
    if (!symtab || !dysym) return 0;

    struct nlist_64 *nl = (struct nlist_64 *)((uint8_t *)mh + symtab->symoff);
    const char *strbase = (const char *)mh + symtab->stroff;
    uint32_t *indirect = (uint32_t *)((uint8_t *)mh + dysym->indirectsymoff);

    uint32_t symidx = UINT32_MAX;
    for (uint32_t i = 0; i < symtab->nsyms; i++) {
        const char *nm = strbase + nl[i].n_un.n_strx;
        if (nm && strcmp(nm, name) == 0) { symidx = i; break; }
    }
    if (symidx == UINT32_MAX) return 0;

    int patched = 0;
    lc = (struct load_command *)((uint8_t *)mh + sizeof(struct mach_header_64));
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        if (lc->cmd == LC_SEGMENT_64) {
            struct segment_command_64 *seg = (struct segment_command_64 *)lc;
            struct section_64 *sect = (struct section_64 *)((uint8_t *)seg + sizeof(*seg));
            for (uint32_t j = 0; j < seg->nsects; j++, sect++) {
                uint32_t type = sect->flags & SECTION_TYPE;
                if (type != S_LAZY_SYMBOL_POINTERS && type != S_NON_LAZY_SYMBOL_POINTERS) continue;
                if (sect->size < 8 || sect->reserved1 == 0) continue;
                uint32_t *ind = indirect + sect->reserved1;
                size_t cnt = sect->size / sizeof(void *);
                void **ptrs = (void **)(slide + sect->addr);
                for (size_t k = 0; k < cnt; k++) {
                    if (ind[k] == symidx) {
                        uintptr_t page = ((uintptr_t)&ptrs[k]) & ~(0x4000 - 1);
                        vm_size_t len = 0x4000;
                        vm_protect(mach_task_self(), page, len, false, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
                        ptrs[k] = repl;
                        vm_protect(mach_task_self(), page, len, false, VM_PROT_READ);
                        patched++;
                    }
                }
            }
        }
        lc = (struct load_command *)((uint8_t *)lc + lc->cmdsize);
    }
    return patched;
}

// ---- GL zoom ----
typedef void (*glUniformMatrix4fv_t)(int, int, unsigned char, const float *);
static glUniformMatrix4fv_t gOrigMatrix4fv = NULL;
static void my_glUniformMatrix4fv(int loc, int count, unsigned char trans, const float *val) {
    gGlCalls++;
    if (!gOrigMatrix4fv) return;
    if (gZoomScale == 1.0f || count != 1 || !val) { gOrigMatrix4fv(loc, count, trans, val); return; }
    float m[16]; memcpy(m, val, sizeof(m));
    if (fabsf(m[1]) < 1e-4f && fabsf(m[4]) < 1e-4f && fabsf(m[0]) > 1e-6f && fabsf(m[5]) > 1e-6f) {
        float inv = 1.0f / gZoomScale;
        m[0] *= inv; m[5] *= inv;
    }
    gOrigMatrix4fv(loc, count, trans, m);
}

// ---- time scaling ----
static int (*gOrigTod)(struct timeval*, void*) = NULL;
static struct timeval gTodBase; static BOOL gTodSet = NO;
static int my_gettimeofday(struct timeval *tv, void *tz) {
    gTimeCalls++;
    if (!gOrigTod) return -1;
    int r = gOrigTod(tv, tz);
    if (r == 0 && tv && gSpeed) {
        if (!gTodSet) { gTodBase = *tv; gTodSet = YES; }
        double b = gTodBase.tv_sec + gTodBase.tv_usec / 1e6;
        double n = tv->tv_sec + tv->tv_usec / 1e6;
        double s = b + (n - b) * gSpeedFactor;
        tv->tv_sec = (time_t)s; tv->tv_usec = (suseconds_t)((s - (time_t)s) * 1e6);
    }
    return r;
}

static int (*gOrigClock)(clockid_t, struct timespec*) = NULL;
static struct timespec gMonoBase; static BOOL gMonoSet = NO;
static int my_clock_gettime(clockid_t clk, struct timespec *ts) {
    gTimeCalls++;
    if (!gOrigClock) return -1;
    int r = gOrigClock(clk, ts);
    if (r == 0 && ts && gSpeed && (clk == CLOCK_MONOTONIC || clk == CLOCK_MONOTONIC_RAW)) {
        if (!gMonoSet) { gMonoBase = *ts; gMonoSet = YES; }
        double b = gMonoBase.tv_sec + gMonoBase.tv_nsec / 1e9;
        double n = ts->tv_sec + ts->tv_nsec / 1e9;
        double s = b + (n - b) * gSpeedFactor;
        ts->tv_sec = (time_t)s; ts->tv_nsec = (long)((s - (time_t)s) * 1e9);
    }
    return r;
}

static uint64_t (*gOrigMach)(void) = NULL;
static uint64_t gMachBase = 0; static BOOL gMachSet = NO;
static uint64_t my_mach_absolute_time(void) {
    gTimeCalls++;
    if (!gOrigMach) return 0;
    uint64_t t = gOrigMach();
    if (!gSpeed) return t;
    if (!gMachSet) { gMachBase = t; gMachSet = YES; }
    return gMachBase + (uint64_t)((double)(t - gMachBase) * gSpeedFactor);
}

static double (*gOrigCFTime)(void) = NULL;
static double gCFBase = 0; static BOOL gCFSet = NO;
static double my_CFAbsoluteTimeGetCurrent(void) {
    gTimeCalls++;
    if (!gOrigCFTime) return 0;
    double t = gOrigCFTime();
    if (!gSpeed) return t;
    if (!gCFSet) { gCFBase = t; gCFSet = YES; }
    return gCFBase + (t - gCFBase) * gSpeedFactor;
}

// ---- CADisplayLink timestamp swizzle ----
static double (*gOrigTimestamp)(id, SEL) = NULL;
static double my_timestamp(id self, SEL _cmd) {
    gTsCalls++;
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
}

static void resetTimeBases(void) { gTodSet = NO; gMonoSet = NO; gMachSet = NO; gCFSet = NO; }

@interface SlitherModPanel : NSObject
+ (void)refreshUI;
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
    if (gStatus) {
        gStatus.text = [NSString stringWithFormat:@"GL p%d c%d\nT p%d c%d  TS %d", gGlPatched, gGlCalls, gTimePatched, gTimeCalls, gTsCalls];
    }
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

    gStatus = [[UILabel alloc] initWithFrame:CGRectMake(14, 34, 210, 44)];
    gStatus.numberOfLines = 2;
    gStatus.textColor = UIColor.lightGrayColor; gStatus.font = [UIFont systemFontOfSize:10];
    [gPanel addSubview:gStatus];

    CGFloat y = 82;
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
}

@end

static void installHooks(void) {
    gOrigMatrix4fv = (glUniformMatrix4fv_t)dlsym(RTLD_DEFAULT, "glUniformMatrix4fv");
    if (gOrigMatrix4fv) gGlPatched = rebind_symbol("_glUniformMatrix4fv", (void *)my_glUniformMatrix4fv);

    gOrigTod = dlsym(RTLD_DEFAULT, "gettimeofday");
    gOrigClock = dlsym(RTLD_DEFAULT, "clock_gettime");
    gOrigMach = dlsym(RTLD_DEFAULT, "mach_absolute_time");
    gOrigCFTime = dlsym(RTLD_DEFAULT, "CFAbsoluteTimeGetCurrent");

    int p = 0;
    if (gOrigTod) p += rebind_symbol("_gettimeofday", (void *)my_gettimeofday);
    if (gOrigClock) p += rebind_symbol("_clock_gettime", (void *)my_clock_gettime);
    if (gOrigMach) p += rebind_symbol("_mach_absolute_time", (void *)my_mach_absolute_time);
    if (gOrigCFTime) p += rebind_symbol("_CFAbsoluteTimeGetCurrent", (void *)my_CFAbsoluteTimeGetCurrent);
    gTimePatched = p;

    swizzleDisplayLink();
}

__attribute__((constructor))
static void synfex_slither_init(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [SlitherModPanel applyIAPKill];
        installHooks();
        [SlitherModPanel showPanel];
        dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, 0), 500 * NSEC_PER_MSEC, 0);
        dispatch_source_set_event_handler(t, ^{ [SlitherModPanel refreshUI]; });
        dispatch_resume(t);
        NSLog(@"[SynFex] loaded glP=%d timeP=%d", gGlPatched, gTimePatched);
    });
}
