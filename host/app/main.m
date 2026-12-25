// The M2 game host: lifecycle and boot decisions live here — the engine mode (the game's
// iOS backend takes the main thread and builds its own UIApplicationMain), the in-app setup
// run (iOS has no fork: it spends the process's one CoreCLR, then exits back), the zip
// auto-install, the crash rescue. All the UI — the s2arm-style launcher with its status
// cards (jit mode, setup, mods) — and the log plumbing live in launcher.m; the sinks are
// installed from main() before UIApplicationMain, so the engine mode still gets its log
// lines to disk (Documents/port17-ui.log survives crashes; Files app can take them out).
// 0.4.73 launcher first: in engine mode the scene goes to the launcher until the player taps
// 「启动游戏」 (SceneDelegate below); the engine keeps waiting for its willConnect exactly as it
// did at launch, so its UIApplicationMain stays the only one and the main-thread rule holds.
// 0.4.75: the engine's WaylithSceneDelegate is made to hand its willConnect to the host first
// (scene gate below) — UIKit connects the scene straight to it on 5041.
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#import "host.h"
#import "unzip.h"
#import "status.h"
#import "launcher.h"
#import "jit26.h"
#import "logs.h"

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@property (strong, nonatomic) UIWindow *window;
@end

// 场景生命周期：Info.plist 开了 UIApplicationSceneManifest（引擎的 iOS 后端要它——
// WaylithApplicationDelegate 经 configurationForConnectingSceneSession 给自己的 scene
// delegate），我们的启动器也跟着搬到 scene 里，否则清单在而窗口不走 scene = 黑屏。
@interface SceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (strong, nonatomic) UIWindow *window;
@property (strong, nonatomic) LauncherVC *launcherVC; // 启动器优先：引擎等场景时的前门
@property (nonatomic) BOOL handedOver;                // 场景只转交一次
- (void)handOverToEngine:(UIScene *)scene session:(UISceneSession *)session options:(UISceneConnectionOptions *)options;
@end

@implementation SceneDelegate

// 引擎会话的后台任务断言。iOS 在 app 进后台（熄屏/上划/切走）时拒绝执行 Metal 命令缓冲
// （kIOGPUCommandBufferCallbackErrorBackgroundExecutionNotPermitted），而 MoltenVK 对这个
// 错误无条件判 VK_ERROR_DEVICE_LOST——v1.4.2 与上游 main 同款：handleMTLCommandBufferError
// 的 NotPermitted 分支把 markDeviceLoss 强制 true，无视 MVK_CONFIG_RESUME_LOST_DEVICE（引擎
// 自己配的救不了）——m2-engine-14 的熄屏闪退链：在途命令缓冲被杀 → 设备丢失 → 引擎退出
// 路径 RenderThread.Stop 再撞 → UIKit 循环未处理异常 FailFast。持有 UIKit 后台断言后 iOS
// 给 ~30 秒"完成在途工作"窗口（Metal 后台的标准姿势）；引擎自己的 HoldBackgroundTask 只在
// 抑制节流时才拿，装载期是空的。过期干净归还，回前台重新持有（下一次熄屏又有窗口）。
static UIBackgroundTaskIdentifier g_engineBgTask = (UIBackgroundTaskIdentifier)~(NSUInteger)0; // = UIBackgroundTaskInvalid（extern const 当不了编译期常量）
static id g_bgTaskObserver = nil; // 观察者令牌要持有（不持有可能被提前释放，重挂静默失效）
static id g_activeObserver = nil, g_inactiveObserver = nil;
static id g_engineSceneDelegate = nil; // 转交给引擎的 WaylithSceneDelegate 实例（UIScene.delegate 是 weak，见 handOverToEngine）
static IMP g_engineWillConnectOriginal = NULL; // 引擎 willConnect 的原 IMP（场景闸装上后才有值；宿主两条转交路都直接调它）

// waylithaudio 的帧停摆看门狗要区分前后台（后台显示链接本来就停，不算停摆）——宿主
// 在这里通报状态。宿主链接了 -lwaylithaudio，符号直接可用。
extern void wa_port17_set_active(int active);

// 装载期观测：主 runloop 心跳。引擎装载期 stdout 安静（卡 Initializing 排查），这行
// 是主线程死活的信号——主 runloop 卡死即停跳（主队列的 dispatch_after 不再伺候）；
// 配合 waylithaudio 的帧计数心跳区分三种形态：主 runloop 停+帧停=主线程忙/死锁，
// 主 runloop 活+帧停=引擎循环卡，两者都活=纯慢，等就是了。
static void engine_main_heartbeat(void)
{
    append_log("💓 主 runloop 存活（引擎装载期 stdout 安静属正常）");
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ engine_main_heartbeat(); });
}
static void engine_hold_background_task(void)
{
    if (g_engineBgTask != UIBackgroundTaskInvalid)
        return;
    g_engineBgTask = [[UIApplication sharedApplication]
        beginBackgroundTaskWithExpirationHandler:^{
            if (g_engineBgTask != UIBackgroundTaskInvalid)
            {
                [[UIApplication sharedApplication] endBackgroundTask:g_engineBgTask];
                g_engineBgTask = UIBackgroundTaskInvalid;
            }
        }];
    append_log("🛡️ 引擎后台断言已持有（熄屏/切走时在途 GPU 工作有约 30 秒完成窗口）");
}

// 启动器「启动游戏」按钮（旧诊断模式的大线程引擎尝试）的熄屏保护入口：正式引擎路由
// scene 转交分支持有断言；这条入口保证诊断尝试从点击起也有同样的 DEVICE_LOST 保护
//（engineTapped 在主线程上调，UIApplication API 要求主线程）。
void port17_launcher_hold_bg_task(void) { engine_hold_background_task(); }

// 前后台通报 + 回前台补持断言（原来内联在转交分支里；启动器优先后从场景连上起就要跟，
// 引擎的 audio 看门狗靠它区分"后台显示链接停"和"帧停摆"）。
static void engine_observe_lifecycle(void)
{
    if (g_bgTaskObserver)
        return;
    g_bgTaskObserver = [[NSNotificationCenter defaultCenter]
        addObserverForName:UIApplicationDidBecomeActiveNotification
                    object:nil queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *_) {
                    wa_port17_set_active(1);
                    engine_hold_background_task();
                }];
    g_inactiveObserver = [[NSNotificationCenter defaultCenter]
        addObserverForName:UIApplicationDidEnterBackgroundNotification
                    object:nil queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *_) { wa_port17_set_active(0); }];
}

// 场景转交引擎（只转一次）：启动器窗口退场，WaylithSceneDelegate 实例化并补发 willConnect。
- (void)handOverToEngine:(UIScene *)scene session:(UISceneSession *)session options:(UISceneConnectionOptions *)options
{
    if (_handedOver)
        return;
    _handedOver = YES;
    engine_observe_lifecycle(); // 幂等：启动器优先后 willConnect 已挂过，退路分支在这里补上
    Class waylith = NSClassFromString(@"WaylithSceneDelegate");
    if (waylith == NULL)
    {
        append_log("❌ 场景转交失败：WaylithSceneDelegate 不在了（引擎已退出？）——重开 app");
        return;
    }
    append_log("⚠️ scene 转交引擎（WaylithSceneDelegate 在，实例化并转发 willConnect）");
    self.window.hidden = YES; // 启动器退场；引擎在同一 scene 里建自己的窗口（IOSWindow/CAMetalLayer）
    // 先持断言再转交（此时 UIApplicationMain 已在跑，sharedApplication 可用）
    engine_hold_background_task();
    engine_main_heartbeat();
    // UIScene.delegate 是 weak：转交后引擎的 delegate 由宿主强持有到进程结束（否则出了这个方法就被放掉，
    // 之后 sceneDidDisconnect / 重连等回调没人接；引擎直连时 UIKit 自己创建的 delegate 活多久它就活多久）。
    // 回调都是引擎的静态 thunk、不读 self，alloc/init 即可用——0.4.29–0.4.66 真机跑通的就是这条链。
    g_engineSceneDelegate = [[waylith alloc] init];
    scene.delegate = g_engineSceneDelegate;
    SEL willConnect = @selector(scene:willConnectToSession:options:);
    if (g_engineWillConnectOriginal != NULL)
        // 场景闸（0.4.75）装着：直接调引擎的原 IMP——经消息发会再进我们自己的 hook，二次出启动器。
        ((void (*)(id, SEL, UIScene *, UISceneSession *, NSObject *))g_engineWillConnectOriginal)(
            g_engineSceneDelegate, willConnect, scene, session, options);
    else if ([g_engineSceneDelegate respondsToSelector:willConnect])
        [g_engineSceneDelegate scene:scene willConnectToSession:session options:options];
}

- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options
{
    // 引擎的 UIKit 会话把 scene 交到了我们手里（七跑铁证：execute 活着、引擎的
    // UIApplicationMain 在等它的 WaylithSceneDelegate 收到 willConnect，UIKit 却调了
    // 我们的——引擎因此永远等不到 StartApplication，黑屏"无事发生"）。这里转交：
    // WaylithSceneDelegate 类在引擎跑起来时才注册（运行时 ClassBuilder），引擎没跑
    // 时不存在——正好也是"进引擎还是进启动器"的判据。
    Class waylith = NSClassFromString(@"WaylithSceneDelegate");
    if (waylith != NULL)
    {
        // 启动器优先（0.4.73）：引擎的 UIApplicationMain 在跑、在等它的 WaylithSceneDelegate 收到
        // willConnect；这里先把启动器窗口盖到同一个 scene 上，场景扣到玩家点「启动游戏」再转交。
        // 七跑的铁证是"不转交 = 引擎永远等 StartApplication"，没有超时——正好拿来当前门。
        if ([NSFileManager.defaultManager fileExistsAtPath:port17_engine_first_path()])
        {
            append_log("port17-engine-first.on 在：不进启动器，直接转交场景（老路：打开即进引擎）");
            [self handOverToEngine:scene session:session options:options];
            return;
        }
        engine_observe_lifecycle();
        [UIApplication sharedApplication].idleTimerDisabled = YES; // 读启动器时不熄屏；引擎接管后自己管
        self.launcherVC = [[LauncherVC alloc] init];
        self.launcherVC.engineWaiting = YES;
        __weak SceneDelegate *ws = self;
        self.launcherVC.startHandler = ^{ [ws handOverToEngine:scene session:session options:options]; };
        self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
        self.window.rootViewController = self.launcherVC;
        [self.window makeKeyAndVisible];
        append_log("启动器优先：引擎已就位在等场景，先出启动器——点「启动游戏」转交");
        return;
    }
    append_log("诊断 scene 连接（WaylithSceneDelegate 不在 = 引擎没跑，启动器）");
    UIWindowScene *windowScene = (UIWindowScene *)scene;
    self.window = [[UIWindow alloc] initWithWindowScene:windowScene];
    self.window.rootViewController = [[LauncherVC alloc] init];
    [self.window makeKeyAndVisible];
}

@end

@implementation AppDelegate

- (BOOL)application:(UIApplication *)application
    didFinishLaunchingWithOptions:(NSDictionary *)options
{
    (void)application;
    (void)options;
    return YES; // 日志 sink 已在 main() 装好（引擎模式要更早）
}

- (UISceneConfiguration *)application:(UIApplication *)application
    configurationForConnectingSceneSession:(UISceneSession *)connectingSceneSession
    options:(UISceneConnectionOptions *)options
{
    (void)application;
    (void)connectingSceneSession;
    (void)options;
    UISceneConfiguration *config = [UISceneConfiguration configurationWithName:@"diagnostics"
                                                             sessionRole:connectingSceneSession.role];
    config.delegateClass = SceneDelegate.class;
    return config;
}

@end

// ---- 启动器优先的场景闸（0.4.74 装在 App Delegate 的配置问上；0.4.75 改装 willConnect）----
// 0.4.73 真机：JIT 会话直接进引擎，宿主 SceneDelegate 的 willConnect 一行日志都没有——5041 的
// WaylithApplicationDelegate 在 application:configurationForConnectingSceneSession:options: 里把自己的
// WaylithSceneDelegate 交给 UIKit，宿主不在环里。
// 0.4.74 真机：把那一问换成宿主的 IMP，装上了（比场景连接早至少 25 ms）却一次没被调。UIKit 只在"新建场景"时问
// App Delegate（Apple 文档："shortly before creating a new scene"）；已有会话恢复时直接用持久化的配置，delegate
// 类名是上次存的 WaylithSceneDelegate，所以冷启动拦不到那一问。0.4.66 及之前之所以落到宿主的 SceneDelegate 上，
// 也是因为那时的持久化会话存的是它（诊断模式的 AppDelegate 给的配置），与 5014 的代码无关。
// 所以闸改装在必经之路上：UIKit 一定会对 WaylithSceneDelegate 实例调 scene:willConnectToSession:options:。
// 引擎的 RunCore 第一句就注册这个类，UIKit 的首次初始化、didFinishLaunching 排在场景连接之前（0.4.74 真机：
// 类注册后约 45 ms 才连场景）。后台线程盯类注册，类一出现就把 willConnect 的 IMP 换成宿主的：先出启动器，玩家点
// 「启动游戏」再把 willConnect 原样补发给 UIKit 创建的那个引擎 delegate（之后场景的断连 / 重连 / 前后台回调
// 照旧归它）。objc4 的 method_setImplementation 会清方法缓存，UIKit 之前做过的 respondsToSelector 不影响。
// 没截到（竞态）= 引擎直接拿场景，与 0.4.72 相同；日志写明闸装没装上、距开闸多少毫秒。
static Method g_engineWillConnectMethod = NULL; // WaylithSceneDelegate 的 scene:willConnectToSession:options:
static id g_gateDelegate = nil;                 // UIKit 创建的引擎 scene delegate 实例
static UIScene *g_gateScene = nil;
static UISceneSession *g_gateSession = nil;
static NSObject *g_gateOptions = nil;
static UIWindow *g_gateWindow = nil;            // 扣着场景时盖在 scene 上的启动器窗口

// 玩家点了「启动游戏」（LauncherVC.startHandler，主线程）：启动器退场，把 willConnect 补发给引擎。
static void port17_engine_gate_release(void)
{
    if (g_gateWindow == nil)
        return;
    g_gateWindow.hidden = YES;
    g_gateWindow = nil;
    engine_hold_background_task();
    engine_main_heartbeat();
    id delegate = g_gateDelegate;
    UIScene *scene = g_gateScene;
    UISceneSession *session = g_gateSession;
    NSObject *options = g_gateOptions;
    g_gateDelegate = nil;
    g_gateScene = nil;
    g_gateSession = nil;
    g_gateOptions = nil;
    append_log("⚠️ scene 转交引擎（把 willConnect 补发给 UIKit 创建的 WaylithSceneDelegate）");
    ((void (*)(id, SEL, UIScene *, UISceneSession *, NSObject *))g_engineWillConnectOriginal)(
        delegate, @selector(scene:willConnectToSession:options:), scene, session, options);
}

// 换上去的 willConnect（UIKit 在主线程调，self 是它自己创建的 WaylithSceneDelegate 实例）。
static void port17_engine_will_connect(id self, SEL _cmd, UIScene *scene, UISceneSession *session, NSObject *options)
{
    (void)_cmd;
    // 一次性：原 IMP 装回，之后的场景连接（断连后的重连）直接给引擎。
    if (g_engineWillConnectMethod != NULL && g_engineWillConnectOriginal != NULL)
        method_setImplementation(g_engineWillConnectMethod, g_engineWillConnectOriginal);
    SEL willConnect = @selector(scene:willConnectToSession:options:);
    if ([NSFileManager.defaultManager fileExistsAtPath:port17_engine_first_path()])
    {
        append_log("port17-engine-first.on 在：场景直接给引擎（老路）");
        ((void (*)(id, SEL, UIScene *, UISceneSession *, NSObject *))g_engineWillConnectOriginal)(
            self, willConnect, scene, session, options);
        return;
    }
    g_gateDelegate = self;
    g_gateScene = scene;
    g_gateSession = session;
    g_gateOptions = options;
    engine_observe_lifecycle();
    [UIApplication sharedApplication].idleTimerDisabled = YES; // 读启动器时不熄屏；引擎接管后自己管
    LauncherVC *launcher = [[LauncherVC alloc] init];
    launcher.engineWaiting = YES;
    launcher.startHandler = ^{ port17_engine_gate_release(); };
    g_gateWindow = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    g_gateWindow.rootViewController = launcher;
    [g_gateWindow makeKeyAndVisible];
    append_log("启动器优先：引擎的场景到了（UIKit 直接连给 WaylithSceneDelegate），先出启动器——点「启动游戏」转交");
}

static BOOL scene_gate_install(void)
{
    Class cls = NSClassFromString(@"WaylithSceneDelegate");
    if (cls == Nil)
        return NO;
    Method method = class_getInstanceMethod(cls, @selector(scene:willConnectToSession:options:));
    if (method == NULL)
        return NO;
    g_engineWillConnectMethod = method;
    g_engineWillConnectOriginal = method_getImplementation(method);
    method_setImplementation(method, (IMP)port17_engine_will_connect);
    return YES;
}

static void scene_gate_watch(void)
{
    CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
    while (CFAbsoluteTimeGetCurrent() - start < 60.0)
    {
        if (scene_gate_install())
        {
            append_log([[NSString stringWithFormat:
                @"[scene gate] 已装上：引擎 WaylithSceneDelegate 的 willConnect 换成宿主的（距开闸 %.1f ms）",
                (CFAbsoluteTimeGetCurrent() - start) * 1000.0] UTF8String]);
            return;
        }
        usleep(100);
    }
    append_log("[scene gate] 60 秒内没等到引擎的 WaylithSceneDelegate 类——闸没装上，引擎直接拿场景");
}

// 只在引擎模式、且没有 port17-engine-first.on 时开（退路 = 老路直进引擎）。
static void port17_scene_gate_arm(void)
{
    static BOOL armed = NO;
    if (armed)
        return;
    armed = YES;
    append_log("[scene gate] 开闸：盯引擎 WaylithSceneDelegate 类的注册，一出现就把它的 willConnect 换成宿主的");
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ scene_gate_watch(); });
}

// 崩溃信号：落一行打点 + 把 coreclr-stderr.log 尾部抢救进持久化的 port17-ui.log（M1 的 best-effort），
// 然后交还系统默认处理写 .ips 报告。没有任何信号行而进程消失 = SIGKILL（jetsam/看门狗）。
// session_last 也记一笔：启动器「上次引擎会话」卡片直接给出崩溃信号（status 仓与
// port17-ui.log 同一份磁盘，信号上下文里写文件与既有 boot_log 同一风险面）。
static void crash_handler(int sig)
{
    char buf[96];
    snprintf(buf, sizeof(buf),
             "收到信号 %d（SIGSEGV=11, SIGBUS=10, SIGABRT=6, SIGTRAP=5, SIGILL=4），转系统写崩溃报告",
             sig);
    boot_log([NSString stringWithUTF8String:buf]);
    {
        char s[32];
        snprintf(s, sizeof(s), "信号 %d", sig);
        port17_status_set(NSHomeDirectory().UTF8String, "session_last", s);
    }
    NSString *errPath = [NSHomeDirectory()
        stringByAppendingPathComponent:@"Documents/coreclr-stderr.log"];
    NSString *uiPath = [NSHomeDirectory()
        stringByAppendingPathComponent:@"Documents/port17-ui.log"];
    NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:errPath];
    if (fh != nil) {
        unsigned long long len = [fh seekToEndOfFile];
        unsigned long long tail = len > 8192 ? 8192 : len;
        [fh seekToFileOffset:len - tail];
        NSData *data = [fh readDataToEndOfFile];
        [fh closeFile];
        NSString *tailStr = [[NSString alloc] initWithData:data
                                                  encoding:NSUTF8StringEncoding];
        if (tailStr.length > 0) {
            NSString *out = [NSString stringWithFormat:
                @"---- 崩溃时 stderr 尾部（抢救）----\n%@\n---- 抢救完毕 ----\n", tailStr];
            FILE *f = fopen(uiPath.fileSystemRepresentation, "a");
            if (f != NULL) {
                fputs(out.UTF8String, f);
                fclose(f);
            }
        }
    }
    signal(sig, SIG_DFL);
    raise(sig);
}

static char *trim_perf_value(char *value)
{
    while (*value == ' ' || *value == '\t') value++;
    char *end = value + strlen(value);
    while (end > value && (end[-1] == ' ' || end[-1] == '\t' ||
                           end[-1] == '\r' || end[-1] == '\n'))
        end--;
    *end = 0;
    return value;
}

// Perf controls live beside the game and are read before MoltenVK can be loaded. Since 0.4.29
// the engine's triple-buffer default lives in the interposer; 0 disables it and 2 forces the
// double-buffer comparison.
static void apply_perf_config(void)
{
    NSString *path = [NSHomeDirectory()
        stringByAppendingPathComponent:@"Documents/game/port17-perf.txt"];
    FILE *file = fopen(path.fileSystemRepresentation, "r");
    if (!file)
        return;

    char line[128];
    while (fgets(line, sizeof line, file))
    {
        char *cursor = line;
        while (*cursor == ' ' || *cursor == '\t') cursor++;
        if (*cursor == 0 || *cursor == '#' || *cursor == ';')
            continue;
        char *separator = strchr(cursor, '=');
        if (!separator)
            continue;
        *separator = 0;
        char *key = trim_perf_value(cursor);
        char *value = trim_perf_value(separator + 1);
        if (!strcmp(key, "swapchainImages") || !strcmp(key, "triangleImages"))
        {
            int wanted = atoi(value);
            if (wanted >= 0 && wanted <= 8)
            {
                setenv(!strcmp(key, "swapchainImages") ? "PORT17_SWAPCHAIN_IMAGES"
                                                       : "PORT17_TRIANGLE_IMAGES",
                       value, 1);
                boot_log([NSString stringWithFormat:@"perf config: %s=%s", key, value]);
            }
        }
        else if (!strcmp(key, "mvkPerformanceTracking") ||
                 !strcmp(key, "mvkSynchronousQueueSubmits") ||
                 !strcmp(key, "mvkPrefillMetalCommandBuffers"))
        {
            const char *env = "MVK_CONFIG_PREFILL_METAL_COMMAND_BUFFERS";
            if (!strcmp(key, "mvkPerformanceTracking"))
                env = "MVK_CONFIG_PERFORMANCE_TRACKING";
            else if (!strcmp(key, "mvkSynchronousQueueSubmits"))
                env = "MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS";
            setenv(env, value, 1);
            boot_log([NSString stringWithFormat:@"perf config: %s=%s", key, value]);
        }
    }
    fclose(file);
}

int main(int argc, char *argv[])
{
    @autoreleasepool {
        // 0.4.48：日志只留一轮——先把上一轮挪进 Documents/prev-log（已有就丢），
        // （声明在 logs.h；实现见 logs.m——本轮开始前轮转，main 里第一行日志之前。）
        // 再开始本轮的第一行日志；此后本轮所有日志（宿主 + 托管）都从零追加。
        int rotated = port17_logs_rotate();
        boot_log([NSString stringWithFormat:@"日志轮转：上一轮 %d 项已挪进 Documents/prev-log（下次启动时丢弃）",
            rotated]);
        boot_log(@"==== main 进入（新会话）====");
        NSString *errPath = [NSHomeDirectory()
            stringByAppendingPathComponent:@"Documents/coreclr-stderr.log"];
        freopen(errPath.fileSystemRepresentation, "w", stderr);
        setvbuf(stderr, NULL, _IONBF, 0);
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *docDir = [NSHomeDirectory()
            stringByAppendingPathComponent:@"Documents"];
        BOOL isDir = NO;
        BOOL docOk = [fm fileExistsAtPath:docDir isDirectory:&isDir] && isDir;
        boot_log(docOk ? @"Documents 目录存在（Files app：浏览 → 我的 iPhone → Port17）"
                       : @"Documents 目录缺失（沙盒异常，日志只剩屏幕一份）");
        // 自证身份 + 安装后 plist 完整性：运行时读到的就是 SideStore 重写后的 plist
        // （ResignAppOperation 无条件重命名 App.app/注入 URL 类型）。如果
        // UIFileSharingEnabled/CFBundleIcons 不在下面的键列表里 = 重写丢键实锤。
        boot_log([NSString stringWithFormat:@"安装身份：id=%@ 版本=%@ bundle=%@",
            [NSBundle mainBundle].bundleIdentifier,
            [NSBundle mainBundle].infoDictionary[@"CFBundleShortVersionString"] ?: @"?",
            [NSBundle mainBundle].bundlePath.lastPathComponent]);
        NSArray<NSString *> *plistKeys = [[NSBundle mainBundle].infoDictionary.allKeys
            sortedArrayUsingSelector:@selector(compare:)];
        boot_log([NSString stringWithFormat:@"安装后 plist 键（%lu 个）：%@",
            (unsigned long)plistKeys.count, [plistKeys componentsJoinedByString:@", "]]);
        signal(SIGSEGV, crash_handler);
        signal(SIGBUS, crash_handler);
        signal(SIGABRT, crash_handler);
        signal(SIGTRAP, crash_handler);
        signal(SIGILL, crash_handler);
        // 日志 sink 一开始就装：引擎模式下宿主 UIKit 还没起来，host_log 的行经
        // append_log 落 port17-ui.log（启动器的屏幕部分排队等 UIApplicationMain 后补上屏）。
        port17_ui_install_sinks();
        apply_perf_config();
        setenv("HELLO_OUT", [[NSHomeDirectory()
            stringByAppendingPathComponent:@"Documents/hello.log"]
            fileSystemRepresentation], 1);
        // MoltenVK 稳定性旋钮（MHGURecomp-iOS 的实战教训，M2/iOS18 起 residency sets 不稳）：
        // 必须在 MoltenVK 装载前设置——它读环境变量的时机是实例创建。用户设备 M4/iOS27 属于
        // 同一风险面，关掉只影响性能优化路径，不影响功能。
        setenv("MVK_CONFIG_RESIDENCY_SETS", "0", 0);
        setenv("MVK_CONFIG_USE_MTLRESIDENCYSETS", "0", 0);

        // “打开方式 → Port17”的备用导入通道（Files 里看不到 Port17 文件夹时的正路）：
        // 在文件 app 里点 port17 开头的 zip → 打开方式 → Port17，iOS 把它拷进
        // Documents/Inbox 再拉起 app——冷启动时这里收件挪成 port17-game.zip，下面的
        // 自动安装照常接手。只认 port17 开头的 zip（用户点开别的 zip 不误吞）；
        // 暖启动（app 已在跑）时拷贝要到下次冷启动才被收——“没反应就彻底关掉重开”。
        {
            NSString *inbox = [docDir stringByAppendingPathComponent:@"Inbox"];
            for (NSString *f in [fm contentsOfDirectoryAtPath:inbox error:nil])
            {
                if (![f.pathExtension.lowercaseString isEqualToString:@"zip"] ||
                    ![f.lowercaseString hasPrefix:@"port17"])
                    continue;
                NSString *src = [inbox stringByAppendingPathComponent:f];
                NSString *dst = [docDir stringByAppendingPathComponent:@"port17-game.zip"];
                [fm removeItemAtPath:dst error:nil]; // 旧的一份先清（copy 不覆盖已存在的目标）
                NSError *mvErr = nil;
                if ([fm moveItemAtPath:src toPath:dst error:&mvErr])
                    boot_log([NSString stringWithFormat:@"Inbox 收件：%@ → port17-game.zip（打开方式导入，自动安装接手）", f]);
                else
                    boot_log([NSString stringWithFormat:@"Inbox 收件失败（%@）：%@", f, mvErr.localizedDescription]);
            }
        }

        // zip 自动安装：Documents/port17-game.zip 在就解压成 Documents/game（PC 上
        // scripts/pack-game-zip.py 的产物；换新版游戏也是丢一个新 zip 的事——旧 game
        // 轮换出局，mod 等玩家数据并进新版，装好即删不保留）。主线程上活儿放线程里干，
        // runloop 切片泵着等（launch watchdog 数的是 app 不伺候 runloop 的秒数）。
        int installed = port17_install_game_zip(NSHomeDirectory().UTF8String);
        if (installed < 0)
            boot_log(@"zip 安装失败——见日志；继续按有无 game 判定");
        // 0.4.62：装包本身已在 install_now 里删掉；这里再清旧版留下的 .installed 记录
        // （完整 zip 一份）——升级到本版后不用重新导入就腾出空间。没有该文件时是无害空操作。
        port17_forget_installed_zip(NSHomeDirectory().UTF8String);
        // 0.4.63：旧版目录 game.previous 不再跨更新保留（装好即删，mod 先并走）。这里只清
        // 真正的陈年残留——当前 game 完整且带改写戳、又没有待装的 zip；别的状态它还是失败
        // 安装的唯一回退，不能动。
        port17_prune_previous(NSHomeDirectory().UTF8String);

        // 引擎模式：Documents/game 有游戏就走（port17_find_game 也认手动解压套了一层/改名
        // 的目录）。游戏目录没有改写戳（Steam 原件直接拷的场景）→ 先跑设备内 setup（安卓
        // SetupService 的体验：app 自己改写游戏文件，玩家无感 PC）；setup 用掉本进程的
        // CoreCLR（iOS 无 fork），完成或失败都回落启动器——重开即引擎。
        // 诊断保持开着则整个让路（导入/导出/JIT 实验的反复回合不用跟游戏抢启动）。
        BOOL diagHold = [fm fileExistsAtPath:port17_diag_hold_path()];
        if (diagHold)
            boot_log(@"诊断保持开着（port17-diag.on）——引擎与 setup 让路，直接启动器");

        // LiveContainer 一键 JIT：必须在 JIT 门之前落 plist。LC 的「Launch with JIT」可能
        // 在第一次启动就已打开；如果游戏目录就绪，下面的门会直接等调试器、启动器永远
        // 不出现，启动器就没机会写 LCAppInfo.plist。这里是唯一调用点：内容比对，已配置
        // 则静默；脚本随包升级后每次启动都会重新比对并重写。
        NSString *lcNote = port17_livecontainer_configure_jit(
            [NSBundle mainBundle].bundlePath,
            [[NSBundle mainBundle].bundlePath stringByAppendingPathComponent:@"stikdebug/rw17-jit26.js"]);
        if (lcNote.length)
            boot_log(lcNote);
        else {
            // 构建时随包已带正确的 LCAppInfo.plist（6.081），函数会返回 nil/already。
            // 普通启动（没有调试器）仍要让卡片提示「关闭后从 LC 重新打开」——LC 可能
            // 已经把旧 app 模型读进内存，玩家需要完全退出 LC 再进一次才会重读 plist。
            char lcStatus[32];
            if (port17_status_get([NSHomeDirectory() UTF8String], "lc_jit", lcStatus, sizeof lcStatus)
                && strcmp(lcStatus, "already") == 0
                && port17_jit26_cs_debugged() != 1)
                port17_status_set([NSHomeDirectory() UTF8String], "lc_jit", "configured");
        }

        char gameDir[1024];
        if (!diagHold && port17_find_game(NSHomeDirectory().UTF8String, gameDir, sizeof gameDir) == 0) {
            NSString *gameNS = [NSString stringWithUTF8String:gameDir];
            // 只认当前版本的 setup 戳——旧的 os-detect+platform 组合旁路曾把版本轮换架空
            // （v6 补丁在设备上从未执行：用户游戏目录里有这对老戳，setupDone 恒真）。
            // PC 打包流程的旧戳副本：setup 重跑一遍全幂等，顺手补写当前版戳，无害。
            NSString *stamp = [gameNS stringByAppendingPathComponent:@"port17-setup.v13.stamp"];
            BOOL setupDone = [fm fileExistsAtPath:stamp];
            // 竞技场必须先于任何 coreclr_initialize 到位：混合运行时在 iOS 27 上没有
            // 竞技场就没有可执行内存——解释器会话同样要执行生成的桩/预代码（.ips 裁决：
            // CreateAppDomainWithManager 里 blr 进 rw- 页，CODESIGNING Invalid Page；非 JIT
            // 从 0.3.3 起就没真正通过）。0.4.0 把这一步漏在 setup 之后，JIT 会话也死在
            // setup 的初始化里（黑屏）。0.4.1：启动路径先拿竞技场，再决定 setup 还是引擎。
            int csdbg = port17_jit26_cs_debugged();
            int arena = csdbg == 1 ? port17_jit26_acquire() : 0;
            port17_status_set([NSHomeDirectory() UTF8String], "jit_arena",
                              csdbg == 1 ? (arena == 1 ? "granted" : "failed")
                                         : "skipped（无调试器）");
            if (arena != 1) {
                boot_log(@"没有 JIT 竞技场——本版运行时在 iOS 27 上只能走 JIT 会话（解释器会话"
                         @"同样需要可执行内存，0.3.3 起非 JIT 从未通过）。LiveContainer：长按 app → "
                         @"Settings → Launch with JIT（脚本自动写入 LCAppInfo.plist）；SideStore：经 StikDebug + "
                         @"rw17-jit26.js 拉起（脚本随包：启动器「JIT 脚本」或 文件 app → Port17 → stikdebug）；"
                         @"普通启动停在启动器，不硬闯引擎。");
                append_log("⚠️ 本版需经 StikDebug + rw17-jit26.js 拉起，或 LiveContainer 里开 Launch with JIT"
                           "（脚本已自动配置）；普通启动无竞技场，引擎不启动");
            }
            else if (!setupDone) {
                boot_log(@"游戏文件是原件（没有改写戳）——先跑设备内 setup（安卓同款体验），完成后请重开 app");
                int rc = port17_run_setup([[NSBundle mainBundle].bundlePath UTF8String], gameDir);
                boot_log([NSString stringWithFormat:@"setup 返回 %d——%@",
                    rc,
                    rc == 0 ? @"改写完成，请彻底关闭 app（上划划掉）再打开：进启动器，点「启动游戏」进引擎"
                           : @"改写没完成（原因在上面日志），可重试或换打包好的 zip"]);
                if (rc == 0) {
                    port17_launcher_note_clr_spent();
                    append_log("✅ 游戏文件改写完成——app 几秒后自动关闭，重新打开进启动器，点「启动游戏」进引擎");
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4 * NSEC_PER_SEC)),
                                   dispatch_get_main_queue(), ^{
                        boot_log(@"setup 完成后自动关闭（重新打开进启动器）");
                        exit(0);
                    });
                }
                else
                    append_log("⚠️ setup 没有完成——按日志里的原因处理（重开 app 会再试一次）");
            } else {
                // 引擎模式（0.4.73 起"启动器优先"）：IOS 后端 + 主线程仍是唯一有真机工时的
                // 引擎路（0.3.6 出图/可玩/JIT 全在这条链上，M4 触控六件套本就为它设计）。
                // 与 0.4.0 回退裁决的区别只在场景：SceneDelegate 收到 willConnect 先盖启动器，
                // 玩家点「启动游戏」才转交——引擎的 UIApplicationMain 仍是进程里第一次也是
                // 唯一一次（不碰 UIKit 双 UIApplicationMain 的未知数），主线程规矩不变。
                // 0.4.75：场景要先被扣在宿主这边（场景闸，见 port17_scene_gate_arm）——UIKit 直接连
                // 引擎的 WaylithSceneDelegate，0.4.73 写在宿主 SceneDelegate 里的 willConnect 根本没被调。
                // 退路：Documents/port17-engine-first.on 在 = 不装闸（老路直进引擎）。v2（AndroidPlatform
                // + 大线程 + 桥）仍关着（engine.c 不置 WAYLITH_BACKEND，v10 补丁休眠无害）。
                if ([NSFileManager.defaultManager fileExistsAtPath:port17_engine_first_path()])
                    boot_log(@"port17-engine-first.on 在：不装场景闸，引擎直接拿场景（老路）");
                else
                    port17_scene_gate_arm();
                boot_log(@"引擎模式：游戏目录在且已改写，主线程跑引擎；场景先给启动器，点「启动游戏」转交");
                const char *bundle = [[NSBundle mainBundle].bundlePath UTF8String];
                const char *home = [NSHomeDirectory() UTF8String];
                int rc = run_engine(bundle, home);
                char s[64];
                snprintf(s, sizeof(s), "引擎 rc %d", rc);
                port17_status_set(home, "session_last", s);
                port17_launcher_note_engine_done();
                boot_log([NSString stringWithFormat:@"引擎模式结束（run_engine 返回 %d）——落回启动器（本进程 CoreCLR 已用掉，只能指引重开）", rc]);
            }
        }
        else {
            // 没走引擎分支（诊断保持 / 游戏不在）：竞技场不拿，状态如实写——卡片别把上一次的
            // granted 当成本次的。
            port17_status_set([NSHomeDirectory() UTF8String], "jit_arena",
                              diagHold ? "skipped（诊断保持）" : "skipped（游戏不在）");
        }

        boot_log(@"UIApplicationMain 开始");
        int rc = UIApplicationMain(argc, argv, nil,
                                   NSStringFromClass([AppDelegate class]));
        boot_log(@"UIApplicationMain 返回");
        return rc;
    }
}
