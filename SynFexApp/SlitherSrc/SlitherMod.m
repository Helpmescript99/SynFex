#import <UIKit/UIKit.h>
#import <StoreKit/StoreKit.h>
#import <CoreFoundation/CoreFoundation.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <mach/mach.h>
#import <mach/mach_time.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <mach-o/nlist.h>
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
static BOOL gNoAds = YES, gSpeed = NO, gMagnet = NO, gSize = NO, gAuto = NO, gInv = NO, gSkin = NO;
static float gSpeedFactor = 2.0f;

static int gGlPatched = 0, gGlCalls = 0;
static int gTimePatched = 0, gTimeCalls = 0;

// ---------- symbol rebind ----------
static int rebind_symbol(const char *name, void *repl) {
    const struct mach_header_64 *mh = (const struct mach_header_64 *)_dyld_get_image_header(0);
    intptr_t slide = _dyld_get_image_vmaddr_slide(0);
    if (!mh || mh->magic != MH_MAGIC_64) return 0;
    struct symtab_command *symtab = NULL;
    struct dysymtab_command *dysym = NULL;
    struct load_command *lc = (struct load_command *)((uint8_t *)mh + sizeof(struct mach_header_64));
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        if (lc->cmd == LC_SYMTAB) symtab = (struct symtab_command *)lc;
        else if (lc->cmd == LC_DYSYMTAB) dysym = (struct dysymtab_command *)lc;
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
                        uintptr_t addr = (uintptr_t)&ptrs[k];
                        uintptr_t page = addr & ~(0x4000 - 1);
                        vm_size_t len = 0x8000;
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

// ---------- GL zoom + camera extract ----------
static double gCamX = 0.0, gCamY = 0.0;
static BOOL gCamValid = NO;

typedef void (*glUniformMatrix4fv_t)(int, int, unsigned char, const float *);
static glUniformMatrix4fv_t gOrigMatrix4fv = NULL;

static void my_glUniformMatrix4fv(int loc, int count, unsigned char trans, const float *val) {
    gGlCalls++;
    if (val && count == 1 && trans == 0) {
        float m0 = val[0], m5 = val[5], m12 = val[12], m13 = val[13];
        if (fabsf(val[1]) < 1e-4f && fabsf(val[4]) < 1e-4f &&
            fabsf(m0) > 1e-4f && fabsf(m5) > 1e-4f && fabsf(m0) < 100.0f && fabsf(m5) < 100.0f) {
            double cx = -(double)m12 / (double)m0;
            double cy = -(double)m13 / (double)m5;
            if (isfinite(cx) && isfinite(cy) && fabs(cx) < 1e6 && fabs(cy) < 1e6) {
                gCamX = cx; gCamY = cy; gCamValid = YES;
            }
        }
    }
    if (!gOrigMatrix4fv) return;
    if (gZoomScale == 1.0f || count != 1 || !val) { gOrigMatrix4fv(loc, count, trans, val); return; }
    float m[16]; memcpy(m, val, sizeof(m));
    if (fabsf(m[1]) < 1e-4f && fabsf(m[4]) < 1e-4f && fabsf(m[0]) > 1e-6f && fabsf(m[5]) > 1e-6f) {
        float inv = 1.0f / gZoomScale;
        m[0] *= inv; m[5] *= inv;
    }
    gOrigMatrix4fv(loc, count, trans, m);
}

// ---------- time hooks ----------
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
}

// ---------- IAP / ad kill ----------
static void applyIAPKill(void) {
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

// ---------- HID touch injection (auto-play) ----------
static void *gIOKit = NULL;
static void *gHIDClient = NULL;
static BOOL gHIDDown = NO;
typedef void *(*hid_create_client_t)(CFAllocatorRef);
typedef void *(*hid_create_digitizer_t)(CFAllocatorRef, uint64_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, double, double, double, double, double, double, bool);
typedef void (*hid_dispatch_t)(void *, void *);
typedef void (*hid_set_int_t)(void *, uint32_t, int);
typedef void (*hid_set_float_t)(void *, uint32_t, double);
static hid_create_client_t pHIDCreateClient;
static hid_create_digitizer_t pHIDCreateDigitizer;
static hid_dispatch_t pHIDDispatch;
static hid_set_int_t pHIDSetInt;
static hid_set_float_t pHIDSetFloat;

static void hidInit(void) {
    if (gHIDClient) return;
    const char *paths[] = {
        "/System/Library/PrivateFrameworks/IOKit.framework/IOKit",
        "/System/Library/PrivateFrameworks/IOKit.framework/Versions/A/IOKit",
        "/usr/lib/libIOHID.dylib",
        NULL
    };
    for (int i = 0; paths[i]; i++) {
        gIOKit = dlopen(paths[i], RTLD_LAZY);
        if (gIOKit) break;
    }
    if (!gIOKit) return;
    pHIDCreateClient = dlsym(gIOKit, "IOHIDEventSystemClientCreateSimpleClient");
    pHIDCreateDigitizer = dlsym(gIOKit, "IOHIDEventCreateDigitizerEvent");
    pHIDDispatch = dlsym(gIOKit, "IOHIDEventSystemClientDispatchEvent");
    pHIDSetInt = dlsym(gIOKit, "IOHIDEventSetIntegerValue");
    pHIDSetFloat = dlsym(gIOKit, "IOHIDEventSetFloatValue");
    if (pHIDCreateClient && pHIDCreateDigitizer && pHIDDispatch) {
        gHIDClient = pHIDCreateClient(kCFAllocatorDefault);
    }
}

static void hidSendTouch(double x, double y, uint32_t mask) {
    if (!gHIDClient || !pHIDCreateDigitizer || !pHIDDispatch) return;
    void *ev = pHIDCreateDigitizer(kCFAllocatorDefault, 0, 3, 0, 1, mask, 0, x, y, 0, 1.0, 0, 0, false);
    if (!ev) return;
    if (pHIDSetInt) pHIDSetInt(ev, 0xB000A, 1);
    if (pHIDSetFloat) { pHIDSetFloat(ev, 0xB0002, x); pHIDSetFloat(ev, 0xB0003, y); }
    pHIDDispatch(gHIDClient, ev);
    CFRelease(ev);
}

// ---------- solo AOT scan ----------
static uintptr_t gHeadAddr = 0;
static uintptr_t gRadAddr = 0;
static uintptr_t gSpeedAddr = 0;
static intptr_t gSlide = 0;
static uintptr_t gStrSnakes = 0, gStrFoods = 0, gStrCamera = 0;
static uintptr_t gFoundSnakesPtr = 0, gFoundFoodsPtr = 0, gFoundCameraPtr = 0;

static int is_readable(uintptr_t addr) {
    vm_address_t region = addr;
    vm_size_t size = 0;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t object_name;
    kern_return_t kr = vm_region_64(mach_task_self(), &region, &size, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &count, &object_name);
    if (kr != KERN_SUCCESS) return 0;
    if (addr < region || addr >= region + size) return 0;
    return (info.protection & VM_PROT_READ) != 0;
}

static void scanMemoryForDoublePair(double cx, double cy) {
    vm_address_t addr = 0;
    while (1) {
        vm_size_t size = 0;
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t obj;
        kern_return_t kr = vm_region_64(mach_task_self(), &addr, &size, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &cnt, &obj);
        if (kr != KERN_SUCCESS) break;
        if ((info.protection & VM_PROT_READ) && (info.protection & VM_PROT_WRITE) && size > 64 && size < 128ULL*1024*1024) {
            uintptr_t start = (uintptr_t)addr;
            uintptr_t end = start + size;
            for (uintptr_t p = (start + 7) & ~7ULL; p + 16 <= end; p += 8) {
                double dx = *(double *)p;
                double dy = *(double *)(p + 8);
                if (isfinite(dx) && isfinite(dy) && fabs(dx - cx) < 150.0 && fabs(dy - cy) < 150.0) {
                    gHeadAddr = p;
                    // scan nearby for radius double
                    uintptr_t lo = p > 512 ? p - 512 : p;
                    uintptr_t hi = p + 512;
                    if (hi > end) hi = end;
                    for (uintptr_t q = (lo + 7) & ~7ULL; q + 8 <= hi; q += 8) {
                        double v = *(double *)q;
                        if (isfinite(v) && v >= 5.0 && v <= 400.0) {
                            gRadAddr = q;
                            break;
                        }
                    }
                    if (gRadAddr) return;
                }
            }
        }
        if (size == 0) break;
        addr += size;
    }
}

static void asyncScanForSolo(void) {
    if (!gCamValid) return;
    double cx = gCamX, cy = gCamY;
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        scanMemoryForDoublePair(cx, cy);
    });
}

static void applySoloPatch(void) {
    if ((gSize || gMagnet) && gRadAddr && is_readable(gRadAddr)) {
        double *p = (double *)gRadAddr;
        double v = *p;
        if (isfinite(v) && v > 0.0 && v < 2000.0) {
            if (gSize) v *= 1.03;
            if (gMagnet) v *= 1.02;
            if (v > 1500.0) v = 1500.0;
            *p = v;
        }
    }
    if (gInv && gHeadAddr && is_readable(gHeadAddr)) {
        // best-effort: keep radius large so head rarely registers hits
        if (gRadAddr && is_readable(gRadAddr)) {
            double *p = (double *)gRadAddr;
            if (isfinite(*p) && *p < 500.0) *p = 500.0;
        }
    }
}

// ---------- UI ----------
@interface SlitherModPanel : NSObject
+ (void)refreshUI;
@end

@implementation SlitherModPanel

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
        gStatus.text = [NSString stringWithFormat:@"GL p%d c%d  T p%d c%d\ncam %.0f,%.0f  head 0x%lx rad 0x%lx",
                        gGlPatched, gGlCalls, gTimePatched, gTimeCalls,
                        gCamX, gCamY, (unsigned long)gHeadAddr, (unsigned long)gRadAddr];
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
            case 7: base = @"Skin Loader"; on = gSkin; break;
        }
        [b setTitle:[NSString stringWithFormat:@"%@: %@", base, on ? @"ON" : @"OFF"] forState:UIControlStateNormal];
    }
}

+ (void)tapZoomOut { gZoomScale = MIN(4.0f, gZoomScale + 0.25f); [self refreshUI]; }
+ (void)tapZoomIn  { gZoomScale = MAX(0.5f, gZoomScale - 0.25f); [self refreshUI]; }

+ (void)tapToggle:(UIButton *)sender {
    switch (sender.tag) {
        case 1: gNoAds = !gNoAds; break;
        case 2: gSpeed = !gSpeed; gTodSet = gMonoSet = gMachSet = gCFSet = NO; break;
        case 3: gMagnet = !gMagnet; if (gMagnet && !gHeadAddr) asyncScanForSolo(); break;
        case 4: gSize = !gSize; if (gSize && !gHeadAddr) asyncScanForSolo(); break;
        case 5:
            gAuto = !gAuto;
            if (gAuto) { hidInit(); } else if (gHIDDown && gHIDClient) { hidSendTouch(0,0,0x03); gHIDDown = NO; }
            break;
        case 6: gInv = !gInv; break;
        case 7: gSkin = !gSkin; break;
    }
    [self refreshUI];
}

+ (void)toggleMinimize {
    gMinimized = !gMinimized;
    CGRect scr = UIScreen.mainScreen.bounds;
    CGRect panelRect = CGRectMake(scr.size.width - 250, 70, 230, 460);
    CGRect fabRect = CGRectMake(scr.size.width - 64, 70, 52, 52);
    if (gMinimized) { gPanel.hidden = YES; gFab.hidden = NO; if (gWin) gWin.frame = fabRect; }
    else { gPanel.hidden = NO; gFab.hidden = YES; if (gWin) gWin.frame = panelRect; }
}

+ (void)buildPanelInView:(UIView *)rootView {
    CGFloat w = 230, h = 460;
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
    gStatus.textColor = UIColor.lightGrayColor;
    gStatus.font = [UIFont systemFontOfSize:9];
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

    NSArray *toggles = @[@"No Ads", @"Speed x2", @"Magnet", @"Size x2", @"Auto-play", @"Invincible", @"Skin Loader"];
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
    CGRect winRect = CGRectMake(scr.size.width - 250, 70, 230, 460);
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

// ---------- timers ----------
static void startTimers(void) {
    dispatch_source_t t1 = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(t1, dispatch_time(DISPATCH_TIME_NOW, 0), 500 * NSEC_PER_MSEC, 0);
    dispatch_source_set_event_handler(t1, ^{
        [SlitherModPanel refreshUI];
        if ((gMagnet || gSize || gInv) && gCamValid && !gHeadAddr) {
            asyncScanForSolo();
        }
        if (gMagnet || gSize || gInv) {
            applySoloPatch();
        }
        if (gAuto) {
            CGRect b = UIScreen.mainScreen.bounds;
            double t = CACurrentMediaTime();
            double cx = b.size.width * 0.5, cy = b.size.height * 0.5;
            double R = MIN(b.size.width, b.size.height) * 0.18;
            double x = cx + cos(t * 1.8) * R;
            double y = cy + sin(t * 1.8) * R;
            if (!gHIDDown && gHIDClient) { gHIDDown = YES; hidSendTouch(x, y, 0x07); }
            else if (gHIDClient) { hidSendTouch(x, y, 0x04); }
        }
    });
    dispatch_resume(t1);
}

__attribute__((constructor))
static void synfex_slither_init(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        gSlide = _dyld_get_image_vmaddr_slide(0);
        gStrSnakes = gSlide + 0xae5d2c;
        gStrFoods = gSlide + 0xae5d51;
        gStrCamera = gSlide + 0xae2d6d;

        applyIAPKill();
        swizzleDisplayLink();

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

        hidInit();
        [SlitherModPanel showPanel];
        startTimers();
    });
}
