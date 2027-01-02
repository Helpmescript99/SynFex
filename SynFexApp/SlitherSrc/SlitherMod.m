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
static NSMutableArray *gToggleButtons = nil;

static float gZoomScale = 1.0f;
static BOOL gNoAds = YES, gSpeed = NO, gMagnet = NO, gSize = NO, gAuto = NO, gInv = NO;

typedef void (*glUniformMatrix4fv_t)(int, int, unsigned char, const float *);
static glUniformMatrix4fv_t gOrigMatrix4fv = NULL;

static void my_glUniformMatrix4fv(int loc, int count, unsigned char trans, const float *val) {
    if (!gOrigMatrix4fv) return;
    if (gZoomScale == 1.0f || count != 1 || !val) {
        gOrigMatrix4fv(loc, count, trans, val);
        return;
    }
    float m[16];
    memcpy(m, val, sizeof(m));
    if (fabsf(m[1]) < 1e-4f && fabsf(m[4]) < 1e-4f &&
        fabsf(m[0]) > 1e-6f && fabsf(m[5]) > 1e-6f) {
        float inv = 1.0f / gZoomScale;
        m[0] *= inv;
        m[5] *= inv;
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
                    strcmp(sn, "__auth_got") && strcmp(sn, "__const") && strcmp(sn, "__data"))
                    continue;
                if (sect->size < 8) continue;
                uintptr_t start = (uintptr_t)(slide + sect->addr);
                size_t cnt = sect->size / sizeof(void *);
                void **ptrs = (void **)start;
                for (size_t k = 0; k < cnt; k++) {
                    uintptr_t v = (uintptr_t)ptrs[k];
                    if (v == (uintptr_t)orig || (v & 0x0000000FFFFFFFFFULL) == ((uintptr_t)orig & 0x0000000FFFFFFFFFULL)) {
                        uintptr_t page = start & ~(0x4000 - 1);
                        vm_size_t len = (start + sect->size) - page;
                        vm_protect(mach_task_self(), page, len, false,
                                   VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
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
    if (attempt < 10) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            patch_gl_matrix_hook(attempt + 1);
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

+ (void)refreshUI {
    if (gStatus)
        gStatus.text = [NSString stringWithFormat:@"Zoom %.2fx", gZoomScale];
    for (UIButton *b in gToggleButtons) {
        NSInteger tag = b.tag;
        BOOL on = NO;
        if (tag == 1) on = gNoAds;
        if (tag == 2) on = gSpeed;
        if (tag == 3) on = gMagnet;
        if (tag == 4) on = gSize;
        if (tag == 5) on = gAuto;
        if (tag == 6) on = gInv;
        NSString *base = @"";
        switch (tag) {
            case 1: base = @"No Ads"; break;
            case 2: base = @"Speed x2"; break;
            case 3: base = @"Magnet"; break;
            case 4: base = @"Size x2"; break;
            case 5: base = @"Auto-play"; break;
            case 6: base = @"Invincible"; break;
        }
        [b setTitle:[NSString stringWithFormat:@"%@: %@", base, on ? @"ON" : @"OFF"]
           forState:UIControlStateNormal];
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
    NSLog(@"[SynFex] toggle %ld -> %d", (long)sender.tag, (int)gNoAds);
    [self refreshUI];
}

+ (void)toggleMinimize {
    gMinimized = !gMinimized;
    CGRect scr = UIScreen.mainScreen.bounds;
    CGRect panelRect = CGRectMake(scr.size.width - 250, 70, 230, 400);
    CGRect fabRect = CGRectMake(scr.size.width - 64, 70, 52, 52);
    if (gMinimized) {
        gPanel.hidden = YES; gFab.hidden = NO;
        if (gWin) gWin.frame = fabRect;
    } else {
        gPanel.hidden = NO; gFab.hidden = YES;
        if (gWin) gWin.frame = panelRect;
    }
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

    gStatus = [[UILabel alloc] initWithFrame:CGRectMake(14, h - 28, 200, 20)];
    gStatus.textColor = UIColor.lightGrayColor;
    gStatus.font = [UIFont systemFontOfSize:11];
    [gPanel addSubview:gStatus];

    CGFloat y = 42;
    UIButton *zOut = [UIButton buttonWithType:UIButtonTypeSystem];
    zOut.frame = CGRectMake(14, y, w - 28, 34);
    [zOut setTitle:@"Zoom Out (+)" forState:UIControlStateNormal];
    [zOut setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    zOut.backgroundColor = [[UIColor redColor] colorWithAlphaComponent:0.7];
    zOut.layer.cornerRadius = 10;
    [zOut addTarget:self action:@selector(tapZoomOut) forControlEvents:UIControlEventTouchUpInside];
    [gPanel addSubview:zOut]; y += 40;

    UIButton *zIn = [UIButton buttonWithType:UIButtonTypeSystem];
    zIn.frame = CGRectMake(14, y, w - 28, 34);
    [zIn setTitle:@"Zoom In (-)" forState:UIControlStateNormal];
    [zIn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    zIn.backgroundColor = [[UIColor redColor] colorWithAlphaComponent:0.7];
    zIn.layer.cornerRadius = 10;
    [zIn addTarget:self action:@selector(tapZoomIn) forControlEvents:UIControlEventTouchUpInside];
    [gPanel addSubview:zIn]; y += 44;

    NSArray *toggles = @[@"No Ads", @"Speed x2", @"Magnet", @"Size x2", @"Auto-play", @"Invincible"];
    for (NSUInteger i = 0; i < toggles.count; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        b.frame = CGRectMake(14, y, w - 28, 32);
        b.tag = (NSInteger)(i + 1);
        [b setTitle:[NSString stringWithFormat:@"%@: OFF", toggles[i]] forState:UIControlStateNormal];
        [b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        b.backgroundColor = [[UIColor colorWithRed:0.15 green:0.15 blue:0.2 alpha:0.9] colorWithAlphaComponent:1];
        b.layer.cornerRadius = 8;
        [b addTarget:self action:@selector(tapToggle:) forControlEvents:UIControlEventTouchUpInside];
        [gPanel addSubview:b];
        [gToggleButtons addObject:b];
        y += 36;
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
    NSLog(@"[SynFex] panel shown");
}

@end

__attribute__((constructor))
static void synfex_slither_init(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [SlitherModPanel applyIAPKill];
        patch_gl_matrix_hook(0);
        [SlitherModPanel showPanel];
        NSLog(@"[SynFex] SlitherMod loaded");
    });
}
