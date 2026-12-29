//  AMapNoBanner.m  v4
//  高德地图(iOS) 导航顶部转向提示条去除 —— TrollStore + TrollFools(巨魔注入)用
//
//  静态分析结论(基于 16.20.0 解密主程序):
//   · 顶部转向条大概率由 Horus/vmap 引擎渲染(非 UIView), 走 WCP widget 显隐链:
//     -[state displayPropertyWithWidgetType:shouldShow:] -> WCPNaviWidgetDisplayProperty.isHidden
//     -[WCPBaseWidgetControl isVisibleFromConfig:state:] / showMapWidgetType: / hideMapWidgetType:
//   · WCPMapWidgetConfig 携带 viewId/viewName/widgetConfigType, 可作目标标识。
//
//  v3 变化:
//   · 启动 3 秒后往剪贴板写"注入成功"回执(输入框粘贴即验证, 不再靠猜)
//   · 三指判定改为 0.6s 窗口内累计触点, 三指先后落下也能触发
//   · 落盘改到 app 沙盒 Documents 目录(Filza 可见), tmp 保留一份
//   · 新增自动采样: 前台每 15s 把顶部视图树+widget日志静默写入
//     Documents/amapnobanner_auto.txt (不碰剪贴板, 手势没触发也能捞数据)
//  两段式:
//   [探针] 导航中"三指触屏"或"摇一摇" -> 剪贴板 + Documents/amapnobanner_dump.txt
//   [隐藏] 探针结果填配置区, 重编译注入即生效
//
//  只在 bundle id = com.autonavi.minimap 时生效。

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

#pragma clang diagnostic ignored "-Wdeprecated-declarations"

#pragma mark - ===== 配置区(只需要改这里) =====

// 探针开关: 拿到目标之前保持 YES; 定稿后可改 NO 省开销
static const BOOL kProbeMode = YES;

// 启动回执: 开高德 3 秒后往剪贴板写一条加载确认(输入框粘贴即可验证注入)
static const BOOL kStartupPing = YES;

// 自动采样间隔(秒): 前台每 N 秒静默 dump 到 Documents/amapnobanner_auto.txt, 0=关闭
static const NSTimeInterval kAutoDumpSeconds = 15.0;

// ---- 隐藏手段 A: UIView 类名关键字(大小写不敏感)。探针发现顶部条是 UIView 时填这里
static NSString *const kHideViewKeywords[] = {
    // @"真实类名片段",
    nil
};

// ---- 隐藏手段 B: widget 显隐链
// 1) 按 viewName 隐藏: isVisibleFromConfig: 直接判 NO(最干净, 从探针日志里抄)
static NSString *const kHideWidgetViewNames[] = {
    // @"NaviGuideBar",  // 示例
    nil
};
// 2) 按 widgetType 隐藏(整数, 从探针日志里抄): displayProperty 返回值强制 isHidden
//    列表以哨兵值 -12345 结尾
static const NSInteger kHideWidgetTypes[] = {
    -12345  // 哨兵
};

// 防误伤(A 路径): 只处理"位于屏幕顶部区域"的视图(窗口坐标系)
static const CGFloat kMaxTopY = 160.0;
static const CGFloat kMaxTopH = 180.0;
static const NSTimeInterval kScanSeconds = 0.3;

// 探针关键字: 类名命中(大小写不敏感)即导出, 不受区域限制
static NSString *const kProbeKeywords[] = {
    @"navi", @"banner", @"turn", @"guide", @"maneuver",
    @"route", @"remind", @"roadboard", @"tip", @"cross", @"lane",
    nil
};

#pragma mark - ===== 内部状态 =====

static IMP g_origMotion     = NULL;
static IMP g_origSendEvent  = NULL;
static IMP g_origDidMoveWin = NULL;
static NSTimer *g_scanTimer = nil;
static CFAbsoluteTime g_lastDump = 0;

// 三指窗口累计: 0.6s 内落下的触点算同一组
static CFAbsoluteTime g_touchWindowStart = 0;
static int g_touchBeganCount = 0;

// swizzle 失败计数(启动回执里报告)
static int g_swizzleMiss = 0;

// widget 调用环形日志
#define RING_N 96
static NSInteger g_ringType[RING_N];
static BOOL g_ringShow[RING_N];
static BOOL g_ringHidden[RING_N];
static char g_ringKind[RING_N];   // 'v'=isVisible 'd'=displayProperty
static char g_ringName[RING_N][64];
static int g_ringHead = 0;
static int g_ringCount = 0;
static NSLock *g_ringLock = nil;

// 被钩类登记表(同一 selector 可能被多个类各自声明)
#define MAX_HOOKS 24
typedef struct {
    Class cls;
    IMP origVisible;   // isVisibleFromConfig:state:
    IMP origDisplay;   // displayPropertyWithWidgetType:shouldShow:
} HookEntry;
static HookEntry g_hooks[MAX_HOOKS];
static int g_hookCount = 0;

#pragma mark - ===== 工具 =====

static BOOL NameHas(NSString *name, NSString *const keys[]) {
    if (name.length == 0) return NO;
    for (int i = 0; keys[i] != nil; i++) {
        if ([name rangeOfString:keys[i] options:NSCaseInsensitiveSearch].location != NSNotFound) {
            return YES;
        }
    }
    return NO;
}

static BOOL TypeInHideList(NSInteger t) {
    for (int i = 0; ; i++) {
        NSInteger v = kHideWidgetTypes[i];
        if (v == -12345) return NO;   // 哨兵结尾, 不越界
        if (v == t) return YES;
    }
    return NO;
}

static BOOL ViewNameInHideList(NSString *vn) {
    if (vn.length == 0) return NO;
    for (int i = 0; kHideWidgetViewNames[i] != nil; i++) {
        if ([vn compare:kHideWidgetViewNames[i] options:NSCaseInsensitiveSearch] == NSOrderedSame) {
            return YES;
        }
    }
    return NO;
}

static void RingPush(char kind, NSInteger type, BOOL show, BOOL hidden, const char *name) {
    if (!g_ringLock) return;
    [g_ringLock lock];
    int idx = g_ringHead;
    g_ringKind[idx] = kind;
    g_ringType[idx] = type;
    g_ringShow[idx] = show;
    g_ringHidden[idx] = hidden;
    if (name) {
        strncpy(g_ringName[idx], name, sizeof(g_ringName[idx]) - 1);
        g_ringName[idx][sizeof(g_ringName[idx]) - 1] = 0;
    } else {
        g_ringName[idx][0] = 0;
    }
    g_ringHead = (g_ringHead + 1) % RING_N;
    if (g_ringCount < RING_N) g_ringCount++;
    [g_ringLock unlock];
}

static BOOL IsTopBarLike(UIView *v) {
    UIWindow *w = v.window;
    if (!w) return NO;
    CGRect f = [v convertRect:v.bounds toView:w];
    if (f.size.width < 40 || f.size.height <= 1) return NO;
    return f.origin.y <= kMaxTopY && f.size.height <= kMaxTopH;
}

static void CollectText(UIView *v, NSMutableString *out, int depth) {
    if (depth > 6 || out.length > 160) return;
    if ([v isKindOfClass:[UILabel class]]) {
        NSString *t = [(UILabel *)v text];
        if (t.length) [out appendFormat:@"%@ | ", t];
    } else if ([v isKindOfClass:[UIButton class]]) {
        NSString *t = [(UIButton *)v titleLabel].text;
        if (t.length) [out appendFormat:@"%@ | ", t];
    } else if ([v isKindOfClass:[UITextField class]]) {
        NSString *t = [(UITextField *)v text];
        if (t.length) [out appendFormat:@"%@ | ", t];
    }
    for (UIView *s in v.subviews) CollectText(s, out, depth + 1);
}

static void DumpTree(UIView *v, NSUInteger depth, NSMutableString *out) {
    if (depth > 16 || out.length > 240 * 1024) return;
    NSString *cls = NSStringFromClass(v.class);
    BOOL record = NameHas(cls, kProbeKeywords) || IsTopBarLike(v);
    if (record) {
        CGRect f = v.window ? [v convertRect:v.bounds toView:v.window] : v.frame;
        NSMutableString *texts = [NSMutableString string];
        CollectText(v, texts, 0);
        if (texts.length > 2) [texts deleteCharactersInRange:NSMakeRange(texts.length - 3, 3)];
        [out appendFormat:@"VIEW d=%-2lu %-44s frame=(%.0f,%.0f %.0fx%.0f) hidden=%d text=%@\n",
             (unsigned long)depth, [cls UTF8String],
             f.origin.x, f.origin.y, f.size.width, f.size.height,
             (int)v.isHidden, (texts.length ? texts : @"-")];
    }
    for (UIView *s in v.subviews) DumpTree(s, depth + 1, out);
}

static NSString *DocsPath(void) {
    static NSString *p = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSArray *dirs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
        p = dirs.firstObject ?: @"";
    });
    return p;
}

#pragma mark - ===== widget 钩子 =====

static HookEntry *HookFind(id self) {
    Class c = object_getClass(self);
    while (c) {
        for (int i = 0; i < g_hookCount; i++) {
            if (g_hooks[i].cls == c) return &g_hooks[i];
        }
        c = class_getSuperclass(c);
    }
    return NULL;
}

static BOOL My_IsVisibleFromConfig(id self, SEL _cmd, id config, id state) {
    HookEntry *e = HookFind(self);
    BOOL r = (e && e->origVisible)
        ? ((BOOL (*)(id, SEL, id, id))e->origVisible)(self, _cmd, config, state)
        : YES;
    NSInteger t = 0;
    NSString *vn = nil, *vid = nil;
    if (config) {
        SEL st = sel_getUid("widgetConfigType");
        if ([config respondsToSelector:st]) t = ((NSInteger (*)(id, SEL))objc_msgSend)(config, st);
        SEL sn = sel_getUid("viewName");
        if ([config respondsToSelector:sn]) vn = ((id (*)(id, SEL))objc_msgSend)(config, sn);
        SEL si = sel_getUid("viewId");
        if ([config respondsToSelector:si]) vid = ((id (*)(id, SEL))objc_msgSend)(config, si);
    }
    const char *nm = vn ? [vn UTF8String] : "";
    RingPush('v', t, r, NO, nm);
    NSLog(@"[AMapNoBanner] isVisible type=%ld show=%d viewName=%@ viewId=%@",
          (long)t, (int)r, vn, vid);
    if (r && ViewNameInHideList(vn)) {
        NSLog(@"[AMapNoBanner] force-hide widget by viewName=%@", vn);
        return NO;
    }
    return r;
}

static id My_DisplayProperty(id self, SEL _cmd, NSInteger type, BOOL shouldShow) {
    HookEntry *e = HookFind(self);
    id ret = (e && e->origDisplay)
        ? ((id (*)(id, SEL, NSInteger, BOOL))e->origDisplay)(self, _cmd, type, shouldShow)
        : nil;
    BOOL hidden = NO;
    SEL gh = sel_getUid("isHidden");
    if (ret && [ret respondsToSelector:gh]) {
        hidden = ((BOOL (*)(id, SEL))objc_msgSend)(ret, gh);
    }
    RingPush('d', type, shouldShow, hidden, "");
    NSLog(@"[AMapNoBanner] displayProperty type=%ld shouldShow=%d retHidden=%d",
          (long)type, (int)shouldShow, (int)hidden);
    SEL sh = sel_getUid("setIsHidden:");
    if (ret && TypeInHideList(type) && [ret respondsToSelector:sh]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(ret, sh, YES);
        NSLog(@"[AMapNoBanner] force-hide widget type=%ld", (long)type);
    }
    return ret;
}

static void InstallWidgetHooks(void) {
    unsigned int count = 0;
    Class *classes = objc_copyClassList(&count);
    if (!classes) return;
    SEL selV = sel_getUid("isVisibleFromConfig:state:");
    SEL selD = sel_getUid("displayPropertyWithWidgetType:shouldShow:");
    for (unsigned int i = 0; i < count && g_hookCount < MAX_HOOKS; i++) {
        Class c = classes[i];
        // 只钩"自己声明"了方法的类, 避免继承链重复挂钩
        BOOL ownsV = NO, ownsD = NO;
        unsigned int mc = 0;
        Method *ml = class_copyMethodList(c, &mc);
        for (unsigned int j = 0; j < mc; j++) {
            SEL s = method_getName(ml[j]);
            if (s == selV) ownsV = YES;
            if (s == selD) ownsD = YES;
        }
        free(ml);
        if (!ownsV && !ownsD) continue;

        HookEntry *e = &g_hooks[g_hookCount];
        e->cls = c;
        e->origVisible = NULL;
        e->origDisplay = NULL;
        if (ownsV) {
            Method m = class_getInstanceMethod(c, selV);
            if (m) {
                IMP orig = method_getImplementation(m);
                if (class_addMethod(c, selV, (IMP)My_IsVisibleFromConfig, method_getTypeEncoding(m))) {
                    e->origVisible = orig;
                } else {
                    e->origVisible = orig;
                    method_setImplementation(m, (IMP)My_IsVisibleFromConfig);
                }
            }
        }
        if (ownsD) {
            Method m = class_getInstanceMethod(c, selD);
            if (m) {
                IMP orig = method_getImplementation(m);
                if (class_addMethod(c, selD, (IMP)My_DisplayProperty, method_getTypeEncoding(m))) {
                    e->origDisplay = orig;
                } else {
                    e->origDisplay = orig;
                    method_setImplementation(m, (IMP)My_DisplayProperty);
                }
            }
        }
        if (e->origVisible || e->origDisplay) {
            NSLog(@"[AMapNoBanner] hooked %@", NSStringFromClass(c));
            g_hookCount++;
        }
    }
    free(classes);
}

#pragma mark - ===== 探针导出 =====

static void DumpNow(BOOL toClipboard) {
    if (!kProbeMode) return;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - g_lastDump < 2.0) return;
    g_lastDump = now;

    NSMutableString *out = [NSMutableString string];
    [out appendFormat:@"== AMapNoBanner dump v3  %@  v%@ ==\n",
         NSBundle.mainBundle.bundleIdentifier ?: @"?",
         NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"] ?: @"?"];

    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        [out appendFormat:@"-- window %@ --\n", NSStringFromClass(w.class)];
        DumpTree(w, 0, out);
    }

    // widget 显隐调用日志(时间序)
    [out appendString:@"\n== widget display calls (ring buffer, oldest->newest) ==\n"];
    if (g_ringLock) {
        [g_ringLock lock];
        int start = (g_ringHead - g_ringCount + RING_N) % RING_N;
        for (int k = 0; k < g_ringCount; k++) {
            int idx = (start + k) % RING_N;
            if (g_ringKind[idx] == 'v') {
                [out appendFormat:@"VIS  type=%-4ld show=%-2d viewName=%s\n",
                     (long)g_ringType[idx], (int)g_ringShow[idx], g_ringName[idx]];
            } else if (g_ringKind[idx] == 'd') {
                [out appendFormat:@"DISP type=%-4ld shouldShow=%-2d retHidden=%d\n",
                     (long)g_ringType[idx], (int)g_ringShow[idx], (int)g_ringHidden[idx]];
            }
        }
        [g_ringLock unlock];
    }

    if (toClipboard) UIPasteboard.generalPasteboard.string = out;

    NSString *docPath = [DocsPath() stringByAppendingPathComponent:@"amapnobanner_dump.txt"];
    NSString *tmpPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"amapnobanner_dump.txt"];
    [out writeToFile:docPath atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    [out writeToFile:tmpPath atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    NSLog(@"[AMapNoBanner] dump %lu chars -> clip=%d docs=%@",
          (unsigned long)out.length, (int)toClipboard, docPath);
}

#pragma mark - ===== 触发与扫描 =====

static void My_MotionEnded(id self, SEL _cmd, UIEventSubtype motion, UIEvent *event) {
    ((void (*)(id, SEL, UIEventSubtype, UIEvent *))g_origMotion)(self, _cmd, motion, event);
    if (motion == UIEventSubtypeMotionShake) DumpNow(YES);
}

static void My_SendEvent(id self, SEL _cmd, UIEvent *event) {
    ((void (*)(id, SEL, UIEvent *))g_origSendEvent)(self, _cmd, event);
    if (event.type != UIEventTypeTouches) return;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    int began = 0;
    for (UITouch *t in event.allTouches) {
        if (t.phase == UITouchPhaseBegan) began++;
    }
    if (began > 0) {
        if (now - g_touchWindowStart > 0.6) {   // 新窗口
            g_touchWindowStart = now;
            g_touchBeganCount = 0;
        }
        g_touchBeganCount += began;
        if (g_touchBeganCount >= 3) {           // 0.6s 内累计 3 指落下即触发
            g_touchBeganCount = 0;
            DumpNow(YES);
        }
    }
}

static void My_DidMoveToWindow(id self, SEL _cmd) {
    ((void (*)(id, SEL))g_origDidMoveWin)(self, _cmd);
    // 注意: 子类若重写 didMoveToWindow 则走不到这里, 兜底靠周期扫描
    UIView *v = (UIView *)self;
    if (NameHas(NSStringFromClass(v.class), kHideViewKeywords)) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (IsTopBarLike(v) && !v.isHidden) {
                v.hidden = YES;
                NSLog(@"[AMapNoBanner] hid %@ (didMoveToWindow)", NSStringFromClass(v.class));
            }
        });
    }
}

static void HidePass(UIView *root) {
    NSString *cls = NSStringFromClass(root.class);
    if (NameHas(cls, kHideViewKeywords) && IsTopBarLike(root) && !root.isHidden) {
        root.hidden = YES;
        NSLog(@"[AMapNoBanner] hid %@", cls);
    }
    for (UIView *s in root.subviews) HidePass(s);
}

static void SwizzleGlobal(Class cls, SEL sel, IMP newImp, IMP *origOut) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) {
        g_swizzleMiss++;
        NSLog(@"[AMapNoBanner] swizzle miss: %@ %@", cls, NSStringFromSelector(sel));
        return;
    }
    *origOut = method_getImplementation(m);
    method_setImplementation(m, newImp);
}

__attribute__((constructor)) static void AMapNoBannerEntry(void) {
    // 启动诊断: 无论 bundle id 是否匹配, 先落一份 boot 记录到 Documents (Filza 可见)
    // v3 教训: bundle id 写错(com.autonavi.minimap, 实际是 com.autonavi.amap)导致静默退出
    NSString *bid = NSBundle.mainBundle.bundleIdentifier ?: @"";
    BOOL match = [bid containsString:@"autonavi"];
    NSString *boot = [NSString stringWithFormat:
        @"AMapNoBanner v4 boot\n"
        "  time    = %@\n"
        "  bundleId= %@\n"
        "  match   = %d\n",
        [NSDate date], bid, (int)match];
    NSString *bootPath = [DocsPath() stringByAppendingPathComponent:@"amapnobanner_boot.txt"];
    [boot writeToFile:bootPath atomically:YES encoding:NSUTF8StringEncoding error:NULL];

    if (!match) return;

    g_ringLock = [NSLock new];

    dispatch_async(dispatch_get_main_queue(), ^{
        SwizzleGlobal([UIApplication class], @selector(motionEnded:withEvent:),
                      (IMP)My_MotionEnded, &g_origMotion);
        SwizzleGlobal([UIApplication class], @selector(sendEvent:),
                      (IMP)My_SendEvent, &g_origSendEvent);
        SwizzleGlobal([UIView class], @selector(didMoveToWindow),
                      (IMP)My_DidMoveToWindow, &g_origDidMoveWin);

        InstallWidgetHooks();

        g_scanTimer = [NSTimer timerWithTimeInterval:kScanSeconds
                                              repeats:YES
                                                block:^(NSTimer *t) {
            if (UIApplication.sharedApplication.applicationState == UIApplicationStateActive) {
                for (UIWindow *w in UIApplication.sharedApplication.windows) HidePass(w);
            }
        }];
        [NSRunLoop.mainRunLoop addTimer:g_scanTimer forMode:NSRunLoopCommonModes];

        if (kAutoDumpSeconds > 0) {
            NSTimer *t2 = [NSTimer timerWithTimeInterval:kAutoDumpSeconds
                                                  repeats:YES
                                                    block:^(NSTimer *tt) {
                if (UIApplication.sharedApplication.applicationState == UIApplicationStateActive) {
                    DumpNow(NO);   // 只落盘 Documents, 不碰剪贴板
                }
            }];
            [NSRunLoop.mainRunLoop addTimer:t2 forMode:NSRunLoopCommonModes];
        }

        NSLog(@"[AMapNoBanner] v4 loaded, probe=%d hooks=%d miss=%d",
              (int)kProbeMode, g_hookCount, g_swizzleMiss);

        // 启动回执: 3 秒后写剪贴板, 输入框粘贴即验证注入
        if (kStartupPing) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                NSString *ver = NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"] ?: @"?";
                UIPasteboard.generalPasteboard.string =
                    [NSString stringWithFormat:
                        @"[AMapNoBanner v4] 注入成功✓ 高德%@ (%@) | hooks=%d miss=%d\n"
                        "进导航后: 三指触屏 或 摇一摇 导出诊断数据",
                        ver, NSBundle.mainBundle.bundleIdentifier ?: @"?",
                        g_hookCount, g_swizzleMiss];
            });
        }
    });
}
