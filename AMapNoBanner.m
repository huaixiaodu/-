//  AMapNoBanner.m  v7
//  高德地图(iOS) 导航顶部转向提示条去除 —— TrollStore + TrollFools(巨魔注入)用
//
//  v6 实测定稿(2026-12-29): iPhone 屏幕转向条已消除, 无误伤
//
//  v7 变化(CarPlay 取证):
//   · CarPlay 是独立 UIScene, sharedApplication.windows 扫不到它的窗口
//     -> dump 改为遍历 connectedScenes 所有 UIWindowScene.windows (+原窗口去重)
//   · hook CPManeuver.instructionVariants / CPNavigationSession.setUpcomingManeuvers:
//     -> ring 记录 'M' 行, 证明车机转向条数据是否由 iPhone 端发出
//   · CarPlay 类用 objc_getClass 动态获取, 不链接 CarPlay.framework
//   · v6 隐藏逻辑原样保留
//
//  静态分析结论(基于 16.20.0 解密主程序):
//   · iPhone 屏幕转向条真身 = AJXContainerView frame=(8,0 377x143)
//     内含 AJXScrollView (8,53 377x90), 纯 UIKit 节点, hidden 有效
//   · widget 显隐链(isVisibleFromConfig:/displayProperty:)已证伪放弃
//
//  手势:
//   三指单击 = dump    三指快速双击 = 宽泛隐藏试验(恢复同手势)    摇一摇 = dump
//
//  bundle id 匹配: containsString:@"autonavi" (实测 com.autonavi.amap)

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

#pragma clang diagnostic ignored "-Wdeprecated-declarations"

#pragma mark - ===== 配置区(只需要改这里) =====

// 探针开关: 拿到目标之前保持 YES; 定稿后可改 NO 省开销
static const BOOL kProbeMode = YES;

// 启动回执: 开高德 3 秒后往剪贴板写一条加载确认(输入框粘贴即验证注入)
static const BOOL kStartupPing = YES;

// 自动采样间隔(秒): 前台每 N 秒静默 dump 到 Documents/amapnobanner_auto{0,1}.txt, 0=关闭
static const NSTimeInterval kAutoDumpSeconds = 15.0;

// ---- 隐藏手段 A: UIView 类名关键字(大小写不敏感) + 顶部区几何特征
// v6 定稿: 转向条容器 = AJXContainerView, 几何特征 y<160 高∈[100,180] 宽>300
static NSString *const kHideViewKeywords[] = {
    @"AJX",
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
// v5: 加 AJX —— 抓引擎容器体系, 子树强制展开
static NSString *const kProbeKeywords[] = {
    @"navi", @"banner", @"turn", @"guide", @"maneuver",
    @"route", @"remind", @"roadboard", @"tip", @"cross", @"lane",
    @"AJX",
    nil
};

// 隐藏试验的目标类名片段
static NSString *const kTrialKeyword = @"AJX";

#pragma mark - ===== 内部状态 =====

static IMP g_origMotion     = NULL;
static IMP g_origSendEvent  = NULL;
static IMP g_origDidMoveWin = NULL;
static IMP g_origViewAppear = NULL;
static IMP g_origInstrVar   = NULL;   // -[CPManeuver instructionVariants]
static IMP g_origSetUpcoming = NULL;  // -[CPNavigationSession setUpcomingManeuvers:]
static NSTimer *g_scanTimer = nil;
static CFAbsoluteTime g_lastDump = 0;

// 三指窗口累计: 0.6s 内落下的触点算同一组
static CFAbsoluteTime g_touchWindowStart = 0;
static int g_touchBeganCount = 0;

// 三指双击判定: 上一次三指触发时刻
static CFAbsoluteTime g_lastTriple = 0;
static const NSTimeInterval kDoubleTapGap = 1.2;   // 两次三指间隔小于此 = 双击

// swizzle 失败计数(启动回执里报告)
static int g_swizzleMiss = 0;

// widget 调用环形日志 (v5: 512 条 + 时间戳)
#define RING_N 512
static CFAbsoluteTime g_ringTime[RING_N];
static NSInteger g_ringType[RING_N];
static BOOL g_ringShow[RING_N];
static BOOL g_ringHidden[RING_N];
static char g_ringKind[RING_N];   // 'v'=isVisible 'd'=displayProperty 'V'=ViewDidAppear 't'=trial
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
static NSMutableString *g_hookNames = nil;   // v5: 落盘用

// 隐藏试验状态
static char kTrialKey;
static int g_trialState = 0;   // 0=正常 1=已隐藏
static int g_trialHits = 0;

// 自动采样轮转
static int g_autoFlip = 0;

// CarPlay 取证计数
static int g_carPlayHookCount = 0;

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
    g_ringTime[idx] = CFAbsoluteTimeGetCurrent();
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

// v6 隐藏判定: 转向条容器专属特征
// 类名含关键字 + 顶部区 y<160 + 高∈[100,180] + 宽>300
// 排除: 首页搜索栏(h<100) / 全屏容器(h=852) / 底部面板(y>160) / 小工具(w<300)
static BOOL IsTargetBar(UIView *v) {
    if (!NameHas(NSStringFromClass(v.class), kHideViewKeywords)) return NO;
    UIWindow *w = v.window;
    if (!w) return NO;
    CGRect f = [v convertRect:v.bounds toView:w];
    if (f.origin.y >= kMaxTopY) return NO;
    if (f.size.height < 100 || f.size.height > kMaxTopH) return NO;
    if (f.size.width <= 300) return NO;
    return YES;
}

// 沿 responder 链上溯找所属 UIViewController
static NSString *OwnerVCName(UIView *v) {
    UIResponder *r = v.nextResponder;
    while (r) {
        if ([r isKindOfClass:UIViewController.class]) return NSStringFromClass(r.class);
        r = r.nextResponder;
    }
    return nil;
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

// forceDepth > 0: 该视图无论类名一律记录, 子树继续递减
// record 的视图: 子树强制展开 4 层(v5: AJX 容器内部结构必抓)
static void DumpTree(UIView *v, NSUInteger depth, int forceDepth, NSMutableString *out) {
    if (depth > 20 || out.length > 300 * 1024) return;
    NSString *cls = NSStringFromClass(v.class);
    BOOL record = (forceDepth > 0) || NameHas(cls, kProbeKeywords) || IsTopBarLike(v);
    if (record) {
        CGRect f = v.window ? [v convertRect:v.bounds toView:v.window] : v.frame;
        NSMutableString *texts = [NSMutableString string];
        CollectText(v, texts, 0);
        if (texts.length > 2) [texts deleteCharactersInRange:NSMakeRange(texts.length - 3, 3)];
        [out appendFormat:@"VIEW d=%-2lu %-40s frame=(%.0f,%.0f %.0fx%.0f) hidden=%d vc=%@ text=%@\n",
             (unsigned long)depth, [cls UTF8String],
             f.origin.x, f.origin.y, f.size.width, f.size.height,
             (int)v.isHidden, OwnerVCName(v) ?: @"-", (texts.length ? texts : @"-")];
    }
    int childForce = (forceDepth > 0) ? forceDepth - 1 : (record ? 4 : 0);
    for (UIView *s in v.subviews) DumpTree(s, depth + 1, childForce, out);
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

// v7: 枚举全部窗口的根 (含 CarPlay 独立 scene 的窗口, 去重)
static NSArray<UIWindow *> *AllRootWindows(void) {
    NSMutableArray *out = [NSMutableArray array];
    NSMutableSet<UIWindow *> *seen = [NSMutableSet set];
    for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
        if (![sc isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in ((UIWindowScene *)sc).windows) {
            if (![seen containsObject:w]) {
                [seen addObject:w];
                [out addObject:w];
            }
        }
    }
    // 兜底: 非 scene 化的遗留路径
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if (![seen containsObject:w]) {
            [seen addObject:w];
            [out addObject:w];
        }
    }
    return out;
}

// v7: scene 描述 (dump 头 + CarPlay 连接状态)
static NSString *ScenesDesc(void) {
    NSMutableString *s = [NSMutableString string];
    for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
        [s appendFormat:@"%@(%@)", sc.activationState == UISceneActivationStateForegroundActive ? @"fg"
             : sc.activationState == UISceneActivationStateBackground ? @"bg" : @"dis",
         NSStringFromClass(sc.class)];
    }
    return s.length ? s : @"(none)";
}

static void AppendToFile(NSString *path, NSString *text) {
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (fh) {
        [fh seekToEndOfFile];
        [fh writeData:[text dataUsingEncoding:NSUTF8StringEncoding]];
        [fh closeFile];
    } else {
        [text writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    }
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
    g_hookNames = [NSMutableString string];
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
            [g_hookNames appendFormat:@"%@ ", NSStringFromClass(c)];
            g_hookCount++;
        }
    }
    free(classes);
}

#pragma mark - ===== CarPlay 取证钩子 (v7) =====

// -[CPManeuver instructionVariants] : 车机转向条文本的直接来源
static id My_InstructionVariants(id self, SEL _cmd) {
    id r = g_origInstrVar
        ? ((id (*)(id, SEL))g_origInstrVar)(self, _cmd)
        : nil;
    if ([r isKindOfClass:[NSArray class]] && [(NSArray *)r count] > 0) {
        id first = [(NSArray *)r firstObject];
        if ([first isKindOfClass:[NSString class]]) {
            RingPush('M', 0, NO, NO, [(NSString *)first UTF8String] ?: "");
        }
    }
    return r;
}

// -[CPNavigationSession setUpcomingManeuvers:] : 高德往车机提交转向序列的入口
static void My_SetUpcoming(id self, SEL _cmd, id arr) {
    ((void (*)(id, SEL, id))g_origSetUpcoming)(self, _cmd, arr);
    if ([arr isKindOfClass:[NSArray class]]) {
        NSString *first = nil;
        id m0 = [(NSArray *)arr firstObject];
        if ([m0 respondsToSelector:@selector(instructionVariants)]) {
            id iv = ((id (*)(id, SEL))objc_msgSend)(m0, @selector(instructionVariants));
            if ([iv isKindOfClass:[NSArray class]]) first = [iv firstObject];
        }
        const char *nm = [first isKindOfClass:[NSString class]]
            ? [(NSString *)first UTF8String] : "";
        RingPush('M', (NSInteger)[(NSArray *)arr count], NO, NO, nm);
        NSLog(@"[AMapNoBanner] setUpcomingManeuvers n=%lu first=%@",
              (unsigned long)[(NSArray *)arr count], first);
    }
}

// CarPlay 框架不显式链接, 全部动态取类; 没有就静默跳过
static void InstallCarPlayHooks(void) {
    Class clsM = objc_getClass("CPManeuver");
    Class clsS = objc_getClass("CPNavigationSession");
    if (clsM) {
        Method m = class_getInstanceMethod(clsM, @selector(instructionVariants));
        if (m) {
            g_origInstrVar = method_getImplementation(m);
            method_setImplementation(m, (IMP)My_InstructionVariants);
            g_carPlayHookCount++;
            NSLog(@"[AMapNoBanner] hooked CPManeuver.instructionVariants");
        }
    }
    if (clsS) {
        Method m = class_getInstanceMethod(clsS, @selector(setUpcomingManeuvers:));
        if (m) {
            g_origSetUpcoming = method_getImplementation(m);
            method_setImplementation(m, (IMP)My_SetUpcoming);
            g_carPlayHookCount++;
            NSLog(@"[AMapNoBanner] hooked CPNavigationSession.setUpcomingManeuvers:");
        }
    }
    NSLog(@"[AMapNoBanner] carplay hooks=%d", g_carPlayHookCount);
}

#pragma mark - ===== 隐藏试验 =====

// 递归: hide=YES 把符合条件的 AJX 容器藏掉; NO 恢复被标记的
static void TrialPass(UIView *v, BOOL hide, NSMutableString *log) {
    if (hide) {
        NSString *cls = NSStringFromClass(v.class);
        UIWindow *w = v.window;
        if (w && NameHas(cls, (NSString *const[]){kTrialKeyword, nil}) &&
            !v.isHidden) {
            CGRect f = [v convertRect:v.bounds toView:w];
            if (f.size.width >= 200 && f.size.height >= 60) {
                objc_setAssociatedObject(v, &kTrialKey, @YES, OBJC_ASSOCIATION_RETAIN);
                v.hidden = YES;
                g_trialHits++;
                [log appendFormat:@"HID  d#%d  %-36s frame=(%.0f,%.0f %.0fx%.0f)\n",
                     g_trialHits, [cls UTF8String],
                     f.origin.x, f.origin.y, f.size.width, f.size.height];
            }
        }
    } else {
        if ([objc_getAssociatedObject(v, &kTrialKey) isEqual:@YES]) {
            v.hidden = NO;
            objc_setAssociatedObject(v, &kTrialKey, nil, OBJC_ASSOCIATION_RETAIN);
            [log appendFormat:@"SHOW %-36s\n", [NSStringFromClass(v.class) UTF8String]];
        }
    }
    for (UIView *s in v.subviews) TrialPass(s, hide, log);
}

static void TrialToggle(void) {
    BOOL hide = (g_trialState == 0);
    g_trialHits = 0;
    NSMutableString *log = [NSMutableString stringWithFormat:
        @"[%@] %@\n", [NSDate date], hide ? @"HIDE trial" : @"RESTORE trial"];
    for (UIWindow *w in AllRootWindows()) {
        TrialPass(w, hide, log);
    }
    g_trialState = hide ? 1 : 0;
    [log appendFormat:@"state=%d hits=%d\n", g_trialState, g_trialHits];
    RingPush('t', 0, hide, g_trialHits > 0, hide ? "trial-hide" : "trial-restore");

    // 剪贴板回执: 粘贴即知操作结果
    UIPasteboard.generalPasteboard.string =
        [NSString stringWithFormat:@"[AMapNoBanner] %@ %d 个 AJX 容器\n%@",
            hide ? @"已隐藏" : @"已恢复", g_trialHits, log];

    NSString *p = [DocsPath() stringByAppendingPathComponent:@"amapnobanner_trial.txt"];
    AppendToFile(p, [log stringByAppendingString:@"\n"]);
    NSLog(@"[AMapNoBanner] trial %@ hits=%d", hide ? @"hide" : @"restore", g_trialHits);
}

#pragma mark - ===== 探针导出 =====

// v5: isAuto 区分文件名(auto0/auto1 轮转), 手动写 amapnobanner_dump.txt
static void DumpNow(BOOL toClipboard, BOOL isAuto) {
    if (!kProbeMode) return;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - g_lastDump < 2.0) return;
    g_lastDump = now;

    NSMutableString *out = [NSMutableString string];
    [out appendFormat:@"== AMapNoBanner dump v7 %@  %@ ==\n",
         isAuto ? @"AUTO" : @"MANUAL", [NSDate date]];
    [out appendFormat:@"bundleId=%@  ver=%@\n",
         NSBundle.mainBundle.bundleIdentifier ?: @"?",
         NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"] ?: @"?"];
    [out appendFormat:@"hooks=%d  carplay=%d  ringCount=%d  trial=%d  swizzleMiss=%d\n",
         g_hookCount, g_carPlayHookCount, g_ringCount, g_trialState, g_swizzleMiss];
    [out appendFormat:@"scenes=%@\n", ScenesDesc()];

    for (UIWindow *w in AllRootWindows()) {
        [out appendFormat:@"-- window %@ scene=%@ --\n",
             NSStringFromClass(w.class), NSStringFromClass(w.windowScene.class) ?: @"?"];
        DumpTree(w, 0, 0, out);
    }

    // widget 显隐调用日志(时间序, t=相对本次 dump 的秒数, 负=多久前)
    [out appendString:@"\n== widget display calls (ring buffer, oldest->newest) ==\n"];
    if (g_ringLock) {
        [g_ringLock lock];
        int start = (g_ringHead - g_ringCount + RING_N) % RING_N;
        for (int k = 0; k < g_ringCount; k++) {
            int idx = (start + k) % RING_N;
            double dt = g_ringTime[idx] - now;
            switch (g_ringKind[idx]) {
                case 'v':
                    [out appendFormat:@"VIS  t=%-7.1f type=%-4ld show=%-2d viewName=%s\n",
                         dt, (long)g_ringType[idx], (int)g_ringShow[idx], g_ringName[idx]];
                    break;
                case 'd':
                    [out appendFormat:@"DISP t=%-7.1f type=%-4ld shouldShow=%-2d retHidden=%d\n",
                         dt, (long)g_ringType[idx], (int)g_ringShow[idx], (int)g_ringHidden[idx]];
                    break;
                case 'V':
                    [out appendFormat:@"VC   t=%-7.1f %@\n", dt,
                         [NSString stringWithUTF8String:g_ringName[idx]] ?: @"?"];
                    break;
                case 't':
                    [out appendFormat:@"TRIAL t=%-6.1f %@ hits>0=%d\n", dt,
                         g_ringShow[idx] ? @"hide" : @"restore", (int)g_ringHidden[idx]];
                    break;
                case 'H':
                    [out appendFormat:@"HIDE  t=%-7.1f %@\n", dt,
                         [NSString stringWithUTF8String:g_ringName[idx]] ?: @"?"];
                    break;
                case 'M':
                    [out appendFormat:@"MANV t=%-7.1f n=%-3ld %s\n", dt,
                         (long)g_ringType[idx], g_ringName[idx]];
                    break;
            }
        }
        [g_ringLock unlock];
    }

    if (toClipboard) UIPasteboard.generalPasteboard.string = out;

    // v5: auto 与 manual 分文件, 轮转防覆盖
    NSString *fname;
    if (isAuto) {
        fname = g_autoFlip ? @"amapnobanner_auto1.txt" : @"amapnobanner_auto0.txt";
        g_autoFlip ^= 1;
    } else {
        fname = @"amapnobanner_dump.txt";
    }
    NSString *docPath = [DocsPath() stringByAppendingPathComponent:fname];
    NSString *tmpPath = [NSTemporaryDirectory() stringByAppendingPathComponent:fname];
    [out writeToFile:docPath atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    [out writeToFile:tmpPath atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    NSLog(@"[AMapNoBanner] dump %lu chars auto=%d -> clip=%d docs=%@",
          (unsigned long)out.length, (int)isAuto, (int)toClipboard, docPath);
}

#pragma mark - ===== 触发与扫描 =====

static void My_MotionEnded(id self, SEL _cmd, UIEventSubtype motion, UIEvent *event) {
    ((void (*)(id, SEL, UIEventSubtype, UIEvent *))g_origMotion)(self, _cmd, motion, event);
    if (motion == UIEventSubtypeMotionShake) DumpNow(YES, NO);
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
        if (g_touchBeganCount >= 3) {           // 0.6s 内累计 3 指落下 = 一次三指
            g_touchBeganCount = 0;
            CFAbsoluteTime now2 = CFAbsoluteTimeGetCurrent();
            if (now2 - g_lastTriple < kDoubleTapGap) {
                // 三指双击 -> 隐藏试验
                g_lastTriple = 0;
                TrialToggle();
            } else {
                g_lastTriple = now2;
                DumpNow(YES, NO);
            }
        }
    }
}

static void My_DidMoveToWindow(id self, SEL _cmd) {
    ((void (*)(id, SEL))g_origDidMoveWin)(self, _cmd);
    // 注意: 子类若重写 didMoveToWindow 则走不到这里, 兜底靠周期扫描
    // v6: 此时尚未布局(frame 可能全 0), 只记 ring, 实际隐藏交给 HidePass
    UIView *v = (UIView *)self;
    if (NameHas(NSStringFromClass(v.class), kHideViewKeywords) && !v.isHidden) {
        RingPush('H', 0, NO, NO, "seen-didMove");
    }
}

// 页面切换记录: 证明 dump/采样发生时处于哪个页面
static void My_ViewDidAppear(id self, SEL _cmd, BOOL animated) {
    ((void (*)(id, SEL, BOOL))g_origViewAppear)(self, _cmd, animated);
    RingPush('V', 0, NO, NO, [NSStringFromClass(object_getClass(self)) UTF8String]);
}

static void HidePass(UIView *root) {
    if (!root.isHidden && IsTargetBar(root)) {
        root.hidden = YES;
        RingPush('H', 0, NO, NO, [NSStringFromClass(root.class) UTF8String]);
        NSLog(@"[AMapNoBanner] hid %@", NSStringFromClass(root.class));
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
        @"AMapNoBanner v7 boot\n"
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
        SwizzleGlobal([UIViewController class], @selector(viewDidAppear:),
                      (IMP)My_ViewDidAppear, &g_origViewAppear);

        InstallWidgetHooks();
        InstallCarPlayHooks();

        // hook 类名清单落盘 (hooks=0 时此文件内容为 none, 一眼定位)
        NSString *hooksPath = [DocsPath() stringByAppendingPathComponent:@"amapnobanner_hooks.txt"];
        [[NSString stringWithFormat:@"AMapNoBanner v7 hooks=%d carplay=%d\n%@\n",
              g_hookCount, g_carPlayHookCount, g_hookNames ?: @"(none)"]
             writeToFile:hooksPath atomically:YES encoding:NSUTF8StringEncoding error:NULL];

        g_scanTimer = [NSTimer timerWithTimeInterval:kScanSeconds
                                              repeats:YES
                                                block:^(NSTimer *t) {
            if (UIApplication.sharedApplication.applicationState == UIApplicationStateActive) {
                // v7: 连 CarPlay scene 的窗口一起扫, 车机同款转向条容器若在 iPhone 端渲染即被隐藏
                for (UIWindow *w in AllRootWindows()) HidePass(w);
            }
        }];
        [NSRunLoop.mainRunLoop addTimer:g_scanTimer forMode:NSRunLoopCommonModes];

        if (kAutoDumpSeconds > 0) {
            NSTimer *t2 = [NSTimer timerWithTimeInterval:kAutoDumpSeconds
                                                  repeats:YES
                                                    block:^(NSTimer *tt) {
                if (UIApplication.sharedApplication.applicationState == UIApplicationStateActive) {
                    DumpNow(NO, YES);   // 只落盘 auto0/auto1 轮转, 不碰剪贴板
                }
            }];
            [NSRunLoop.mainRunLoop addTimer:t2 forMode:NSRunLoopCommonModes];
        }

        NSLog(@"[AMapNoBanner] v7 loaded, probe=%d hooks=%d carplay=%d miss=%d",
              (int)kProbeMode, g_hookCount, g_carPlayHookCount, g_swizzleMiss);

        // 启动回执: 3 秒后写剪贴板, 输入框粘贴即验证注入
        if (kStartupPing) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                NSString *ver = NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"] ?: @"?";
                UIPasteboard.generalPasteboard.string =
                    [NSString stringWithFormat:
                        @"[AMapNoBanner v7] 注入成功✓ 高德%@ (%@) | hooks=%d carplay=%d\n"
                        "连车机后: 导航中三指单击发回 dump\n"
                        "三指单击=采集  三指双击=宽泛试验  摇一摇=采集",
                        ver, NSBundle.mainBundle.bundleIdentifier ?: @"?",
                        g_hookCount, g_carPlayHookCount];
            });
        }
    });
}
