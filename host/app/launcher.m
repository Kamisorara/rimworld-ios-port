// 启动器（0.4.76 起是四页的容器：启动 / Mod / 创意工坊 / 工具）。视觉沿用 s2arm 风格（参照
// s2arm/S2Arm/Engine/ios/notice.m 与 loadpage.m：游戏图标放大模糊铺底、圆角图标 + 品牌色角标、居中窄列、
// 胶囊按钮），iOS 26+ 卡片走 UIGlassEffect（液态玻璃），旧系统回退 UIBlurEffect。
//
// 本文件：日志地基（boot_log / append_log / sinks——main() 在 UIApplicationMain 之前就装好，引擎模式下宿主
// UIKit 未起时日志先落盘）、LiveContainer 一键 JIT、界面小件、容器、启动页、工具页。
// Mod 管理在 launcher_mods.m（原生），Steam 登录与创意工坊在 launcher_steam.m（经启动器桥调托管 PortWorkshop）。
// 开发测试期的三角形 / .NET 探针 / 键盘 / 音频 / 库自检按钮，连同诊断模式下后台自动跑的三角形和宿主
// CAMetalLayer 垫片接线，0.4.76 起全部拿掉（引擎的 IOS 后端自己建窗口，正式引擎路上它们从不参与）。
#import "launcher_internal.h"
#import "host.h"
#import "unzip.h"
#import "status.h"
#import "jit26.h"
#import <Foundation/Foundation.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/message.h>
#include <dlfcn.h>
#include <string.h>
#include <stdio.h>
#include <stdlib.h>

void (^launcher_open_import_request)(void) = nil;

// ---- 日志地基（原 main.m 的 M1 规矩原样带过来）----

// 本轮日志的内存缓冲（只在主线程碰）：日志页从它出全文；文件里是地面真相。
static NSMutableString *g_logBuffer = nil;

NSString *launcher_log_text(void)
{
    if (g_logBuffer == nil)
    {
        // 第一次打开：先把这一轮已经落盘的尾巴读进来（引擎模式下启动器出现之前就有行）。
        NSString *uiPath = [port17_home() stringByAppendingPathComponent:@"Documents/port17-ui.log"];
        NSString *prev = [NSString stringWithContentsOfFile:uiPath encoding:NSUTF8StringEncoding error:nil];
        g_logBuffer = [NSMutableString stringWithString:prev ?: @""];
        if (g_logBuffer.length > 200000)
            [g_logBuffer deleteCharactersInRange:NSMakeRange(0, g_logBuffer.length - 100000)];
    }
    return g_logBuffer;
}

void boot_log(NSString *line)
{
    NSString *path = [port17_home() stringByAppendingPathComponent:@"Documents/port17-ui.log"];
    NSDate *now = [NSDate date];
    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    fmt.dateFormat = @"HH:mm:ss.SSS";
    NSString *out = [NSString stringWithFormat:@"[%@] %@\n", [fmt stringFromDate:now], line];
    FILE *f = fopen(path.fileSystemRepresentation, "a");
    if (f != NULL) {
        fputs(out.UTF8String, f);
        fclose(f);
    }
}

static void status_store_set(const char *key, const char *value)
{
    port17_status_set(port17_home().UTF8String, key, value);
}

// [port17-status] 行入口：解析 "key=value"，落仓 + 主队列刷卡片。
void port17_launcher_status_line(const char *line)
{
    const char *eq = strchr(line, '=');
    if (eq == NULL || eq == line)
        return;
    char key[64], value[448];
    size_t klen = (size_t)(eq - line);
    if (klen >= sizeof key)
        klen = sizeof key - 1;
    memcpy(key, line, klen);
    key[klen] = '\0';
    snprintf(value, sizeof value, "%s", eq + 1);
    status_store_set(key, value);
    dispatch_async(dispatch_get_main_queue(), ^{
        launcher_home_refresh(); // 启动页不在时什么都不做（launcher_home.m）
    });
}

void append_log(const char *msg)
{
    if (msg == NULL)
        return;
    // managed 的状态行（PortMobile.Entry）：进日志留档，同时转状态仓 + 刷新卡片。
    if (strncmp(msg, "[port17-status] ", 16) == 0)
        port17_launcher_status_line(msg + 16);
    // setup 的收官行带改写计数（Port17Setup 的 Say 原文）：折进 setup_last，
    // 比宿主侧只知道 rc 的粗粒度信息有用（成功路径只有这里有计数）。
    else if (strncmp(msg, "[setup] done: ", 14) == 0)
        status_store_set("setup_last", msg + 14);
    // Text that is not valid UTF-8 (a character cut in half by a fixed-size buffer) gives nil, and appendString:nil
    // throws: read such a line as Latin-1, which takes any byte.
    NSString *line = [NSString stringWithUTF8String:msg]
        ?: [NSString stringWithCString:msg encoding:NSISOLatin1StringEncoding] ?: @"";
    boot_log(line);
    // 缓冲在主线程长：引擎把 stdout 整个泵进来，只留尾部的量（port17-ui.log 有全文）。
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_logBuffer == nil)
            g_logBuffer = [NSMutableString string];
        [g_logBuffer appendString:line];
        [g_logBuffer appendString:@"\n"];
        if (g_logBuffer.length > 200000)
            [g_logBuffer deleteCharactersInRange:NSMakeRange(0, g_logBuffer.length - 100000)];
    });
}

void port17_ui_install_sinks(void)
{
    static BOOL installed = NO;
    if (installed)
        return;
    installed = YES;
    host_set_log_sink(append_log);
    glfwIosSetLogSink(append_log); // 垫片自身的日志也走同一地面真相
    for (NSString *name in @[@"libvulkan.dylib", @"libwaylithaudio.dylib", @"libvma.dylib"])
    {
        NSString *entry = [name isEqualToString:@"libwaylithaudio.dylib"] ? @"port17_audio_set_log_sink"
                            : [name isEqualToString:@"libvma.dylib"] ? @"port17_vma_set_log_sink"
                            : @"port17_vulkan_set_log_sink";
        void *lib = dlopen([[[NSBundle mainBundle].bundlePath
            stringByAppendingPathComponent:name] fileSystemRepresentation], RTLD_NOW | RTLD_LOCAL);
        if (lib)
        {
            void (*sink)(void (*)(const char *)) =
                (void (*)(void (*)(const char *)))dlsym(lib, entry.UTF8String);
            if (sink) sink(append_log);
        }
    }
}

// 诊断保持开关（main() 的启动判定与工具页的开关共用）：present = next launch skips engine mode AND
// setup, straight to the launcher（反复导入 / 导出的回合不用跟游戏抢启动）。
NSString *port17_diag_hold_path(void)
{
    return [port17_home() stringByAppendingPathComponent:@"Documents/port17-diag.on"];
}

// 退路开关：在 = 场景立即转交引擎（0.4.72 及之前"打开即进引擎"的老路；工具页「启动器优先」关掉就是它）。
NSString *port17_engine_first_path(void)
{
    return [port17_home() stringByAppendingPathComponent:@"Documents/port17-engine-first.on"];
}

// setup 用掉本进程 CoreCLR 的标记（main() 的 setup 分支打，「启动游戏」读）。
static BOOL g_clrSpentBySetup = NO;
void port17_launcher_note_clr_spent(void) { g_clrSpentBySetup = YES; }

// 引擎在本进程跑完（run_engine 返回）的标记：之后落的启动器里「启动游戏」只能指引重开。
static BOOL g_engineDone = NO;
void port17_launcher_note_engine_done(void)
{
    g_engineDone = YES;
    glfwIosLauncherClose(); // 运行时可能已经收走：之后不能再调进去
}

// 引擎会话进行中（引擎线程生命周期；SceneDelegate 的后台断言按它决定要不要持有）。
static volatile BOOL g_engineRunning = NO;
BOOL port17_launcher_engine_running(void) { return g_engineRunning; }

// 容器的「启动游戏」（launcher_home.m）读上面两个标记。
BOOL launcher_engine_done(void) { return g_engineDone; }
BOOL launcher_clr_spent_by_setup(void) { return g_clrSpentBySetup; }

// ---- LiveContainer 一键 JIT（Garden Launcher JIT 的做法）----
// guest app 自己把随包脚本的 base64 写进 bundle 根的 LCAppInfo.plist。LC 的「Launch with JIT」会在启动时把这段
// base64 经 stikjit://enable-jit?...&script-data=... 交给 StikDebug，StikDebug 按 PID attach 并跑脚本；
// 玩家不再需要「JIT 脚本」分享面板，也不需要手动用 StikDebug 拉起 app。
//
// 只在 LC 环境动手：bundle 根有 LCAppInfo.plist，或 LC_HOME_PATH 在。非 LC 只落状态
// lc_jit=not_lc，不写任何文件。内容比对：脚本没变且 isJITNeeded 已是 YES 就不动。
NSString *port17_livecontainer_configure_jit(NSString *bundlePath, NSString *scriptPath)
{
    NSString *home = port17_home();
    NSString *lcInfoPath = [bundlePath stringByAppendingPathComponent:@"LCAppInfo.plist"];
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL inLC = [fm fileExistsAtPath:lcInfoPath] || getenv("LC_HOME_PATH") != NULL;
    if (!inLC) {
        port17_status_set(home.UTF8String, "lc_jit", "not_lc");
        return nil;
    }
    if (![fm fileExistsAtPath:lcInfoPath]) {
        port17_status_set(home.UTF8String, "lc_jit", "failed:no_plist");
        return [NSString stringWithFormat:
                @"LC 一键 JIT 配置失败：LC 环境但找不到 %@（LC_HOME_PATH 在，bundle 根没有 LCAppInfo.plist）",
                lcInfoPath];
    }
    NSData *script = [NSData dataWithContentsOfFile:scriptPath];
    if (script.length == 0) {
        port17_status_set(home.UTF8String, "lc_jit", "failed:no_script");
        return [NSString stringWithFormat:
                @"LC 一键 JIT 配置失败：读不到随包脚本 %@（build-ipa.sh 6.08 没跑？）",
                scriptPath];
    }
    NSString *b64 = [script base64EncodedStringWithOptions:0];
    NSDictionary *rawInfo = [NSDictionary dictionaryWithContentsOfFile:lcInfoPath];
    NSMutableDictionary *info = rawInfo ? [rawInfo mutableCopy]
                                        : [NSMutableDictionary dictionary];
    NSString *existing = info[@"jitLaunchScriptJs"];
    BOOL scriptCurrent = [existing isKindOfClass:[NSString class]] && [existing isEqualToString:b64];
    id jitFlag = info[@"isJITNeeded"];
    BOOL jitNeeded = jitFlag && [jitFlag respondsToSelector:@selector(boolValue)]
                    && [jitFlag boolValue];
    if (scriptCurrent && jitNeeded) {
        port17_status_set(home.UTF8String, "lc_jit", "already");
        return nil;
    }
    info[@"jitLaunchScriptJs"] = b64;
    info[@"isJITNeeded"] = @YES;
    if (![info writeToFile:lcInfoPath atomically:YES]) {
        port17_status_set(home.UTF8String, "lc_jit", "failed:write");
        return [NSString stringWithFormat:
                @"LC 一键 JIT 配置失败：写不了 %@（权限/签名？）", lcInfoPath];
    }
    port17_status_set(home.UTF8String, "lc_jit", "configured");
    return @"LiveContainer 一键 JIT 已配置：jitLaunchScriptJs + isJITNeeded 已写入 LCAppInfo.plist；"
            @"请关闭后从 LC 重新打开（长按 app → Settings → Launch with JIT）";
}

// 把随包的 StikDebug 脚本（bundle 的 stikdebug/*.js，build-ipa.sh 6.08）同步到 Documents/stikdebug/：
// 文件 app 里可见（UIFileSharingEnabled），「JIT 脚本」分享的就是这份副本。按内容比对——bundle 的那份是资源
// 不是用户数据；升级安装不会覆盖 Documents，所以每次启动都同步，副本永远跟当前包一致。写不进只记日志。
void launcher_sync_stikdebug_scripts(void)
{
    NSString *src = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"stikdebug"];
    NSString *dst = [port17_home() stringByAppendingPathComponent:@"Documents/stikdebug"];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:src error:nil];
    if (names.count == 0) {
        boot_log(@"stikdebug：包里没有 stikdebug/*.js（build-ipa.sh 6.08 没跑？）");
        return;
    }
    NSError *err = nil;
    if (![fm createDirectoryAtPath:dst withIntermediateDirectories:YES attributes:nil error:&err]) {
        boot_log([NSString stringWithFormat:@"stikdebug：建不了 %@（%@）", dst, err.localizedDescription]);
        return;
    }
    NSUInteger copied = 0;
    for (NSString *name in names) {
        if (![name hasSuffix:@".js"])
            continue;
        NSString *to = [dst stringByAppendingPathComponent:name];
        NSData *a = [NSData dataWithContentsOfFile:[src stringByAppendingPathComponent:name]];
        if (a == nil || [a isEqualToData:[NSData dataWithContentsOfFile:to]])
            continue;
        if ([a writeToFile:to atomically:YES])
            copied++;
        else
            boot_log([NSString stringWithFormat:@"stikdebug：写不了 %@", to]);
    }
    boot_log([NSString stringWithFormat:@"stikdebug：同步到 Documents/stikdebug/（%lu 个更新，共 %lu 个脚本）",
              (unsigned long)copied, (unsigned long)names.count]);
}

// ---- 界面小件 ----

// 品牌色：RimWorld 琥珀金（对齐 s2arm 的 s2a_notice_accent 单点定义，一行可换）。
UIColor *port17_accent(void)
{
    return [UIColor colorWithRed:0.91 green:0.64 blue:0.24 alpha:1];
}

NSString *port17_home(void)
{
    return NSHomeDirectory();
}

NSString *port17_docs_dir(void)
{
    return [port17_home() stringByAppendingPathComponent:@"Documents"];
}

NSString *port17_game_dir(void)
{
    char gameDir[1024];
    if (port17_find_game(port17_home().UTF8String, gameDir, sizeof gameDir) != 0)
        return nil;
    return [NSString stringWithUTF8String:gameDir];
}

NSString *port17_game_version_line(void)
{
    NSString *gameDir = port17_game_dir();
    if (gameDir == nil)
        return nil;
    NSString *all = [NSString stringWithContentsOfFile:[gameDir stringByAppendingPathComponent:@"Version.txt"]
                                              encoding:NSUTF8StringEncoding error:nil];
    return [all componentsSeparatedByString:@"\n"].firstObject ?: nil;
}

BOOL port17_ui_chinese(void)
{
    return [launcher_language_code() isEqualToString:@"zh"];
}

NSString *launcher_language_code(void)
{
    NSString *saved = [NSUserDefaults.standardUserDefaults stringForKey:@"port17.launcher.language"];
    if ([saved isEqualToString:@"zh"] || [saved isEqualToString:@"en"])
        return saved;
    NSString *system = NSLocale.preferredLanguages.firstObject ?: @"en";
    return [system hasPrefix:@"zh"] ? @"zh" : @"en";
}

NSString *launcher_text(NSString *chinese, NSString *english)
{
    return port17_ui_chinese() ? chinese : english;
}

void launcher_set_language(NSString *code)
{
    if (![code isEqualToString:@"zh"] && ![code isEqualToString:@"en"])
        return;
    if ([launcher_language_code() isEqualToString:code])
        return;
    [[NSUserDefaults standardUserDefaults] setObject:code forKey:@"port17.launcher.language"];
    [[NSUserDefaults standardUserDefaults] synchronize];
    boot_log(port17_ui_chinese() ? @"启动器语言：中文" : @"Launcher language: English");
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:@"Port17LauncherLanguageChanged" object:nil];
    });
}

UILabel *launcher_label(CGFloat size, UIFontWeight weight, UIColor *color)
{
    UILabel *l = [UILabel new];
    l.font = [UIFont systemFontOfSize:size weight:weight];
    l.textColor = color;
    l.numberOfLines = 0;
    l.translatesAutoresizingMaskIntoConstraints = NO;
    return l;
}

UIStackView *launcher_stack(NSArray<UIView *> *views, UILayoutConstraintAxis axis, CGFloat spacing)
{
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:views];
    stack.axis = axis;
    stack.spacing = spacing;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    return stack;
}

// 玻璃卡片：iOS 26 走 UIGlassEffect（液态玻璃），旧系统回退系统材质模糊。
// CI 的 SDK（macos-15 的 Xcode 16 系）没有 UIGlassEffect 头——类只在 iOS 26+ 设备的
// UIKit 二进制里，按运行时查找（<26 的 NSClassFromString 返回 nil，天然降级到模糊）。
// style=0 = UIGlassEffect.Style regular（NS_ENUM 零基；isInteractive 的 setter 同路）。
static UIVisualEffect *port17_glass_effect(void)
{
    UIVisualEffect *effect = nil;
    if (@available(iOS 26.0, *)) {
        Class glassClass = NSClassFromString(@"UIGlassEffect");
        if (glassClass != NULL &&
            [glassClass instancesRespondToSelector:@selector(initWithStyle:)])
        {
            id glass = ((id (*)(id, SEL, NSInteger))objc_msgSend)(
                ((id (*)(id, SEL))objc_msgSend)(glassClass, @selector(alloc)),
                @selector(initWithStyle:), 0);
            if (glass != nil) {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(
                    glass, @selector(setIsInteractive:), NO);
                effect = glass;
            }
        }
    }
    if (effect == nil)
        effect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterial];
    return effect;
}

UIVisualEffectView *port17_glass(CGFloat radius)
{
    UIVisualEffectView *v = [[UIVisualEffectView alloc] initWithEffect:port17_glass_effect()];
    v.layer.cornerRadius = radius;
    v.layer.cornerCurve = kCACornerCurveContinuous;
    v.translatesAutoresizingMaskIntoConstraints = NO;
    return v;
}

UIVisualEffectView *launcher_card(UIView *inner)
{
    UIVisualEffectView *card = port17_glass(16);
    inner.translatesAutoresizingMaskIntoConstraints = NO;
    [card.contentView addSubview:inner];
    [NSLayoutConstraint activateConstraints:@[
        [inner.topAnchor constraintEqualToAnchor:card.contentView.topAnchor constant:14],
        [inner.bottomAnchor constraintEqualToAnchor:card.contentView.bottomAnchor constant:-14],
        [inner.leadingAnchor constraintEqualToAnchor:card.contentView.leadingAnchor constant:16],
        [inner.trailingAnchor constraintEqualToAnchor:card.contentView.trailingAnchor constant:-16],
    ]];
    return card;
}

UIButton *launcher_button(NSString *title, BOOL primary, void (^tap)(UIButton *button))
{
    UIButtonConfiguration *c = [UIButtonConfiguration filledButtonConfiguration];
    c.title = title;
    c.baseBackgroundColor = primary ? port17_accent() : [UIColor colorWithWhite:1 alpha:0.14];
    c.baseForegroundColor = primary ? [UIColor colorWithWhite:0.1 alpha:1] : UIColor.whiteColor;
    c.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    c.contentInsets = NSDirectionalEdgeInsetsMake(10, 20, 10, 20);
    c.titleTextAttributesTransformer = ^NSDictionary *(NSDictionary *a) {
        NSMutableDictionary *m = [a mutableCopy];
        m[NSFontAttributeName] = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
        return m;
    };
    return [UIButton buttonWithConfiguration:c primaryAction:[UIAction actionWithHandler:^(UIAction *a) { tap((UIButton *)a.sender); }]];
}

// 次级小胶囊（页面里的行内按钮）。
UIButton *launcher_small_button(NSString *title, void (^tap)(UIButton *button))
{
    UIButtonConfiguration *c = [UIButtonConfiguration tintedButtonConfiguration];
    c.title = title;
    c.baseForegroundColor = port17_accent();
    c.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    c.contentInsets = NSDirectionalEdgeInsetsMake(6, 14, 6, 14);
    c.titleTextAttributesTransformer = ^NSDictionary *(NSDictionary *a) {
        NSMutableDictionary *m = [a mutableCopy];
        m[NSFontAttributeName] = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        return m;
    };
    return [UIButton buttonWithConfiguration:c primaryAction:[UIAction actionWithHandler:^(UIAction *a) { tap((UIButton *)a.sender); }]];
}

// 单行输入框：圆角深底，左侧留白，高 44。
UITextField *launcher_field(NSString *placeholder, BOOL secure)
{
    UITextField *f = [UITextField new];
    f.placeholder = placeholder;
    f.borderStyle = UITextBorderStyleNone;
    f.secureTextEntry = secure;
    f.autocorrectionType = UITextAutocorrectionTypeNo;
    f.autocapitalizationType = UITextAutocapitalizationTypeNone;
    f.spellCheckingType = UITextSpellCheckingTypeNo;
    f.keyboardType = secure ? UIKeyboardTypeASCIICapable : UIKeyboardTypeDefault;
    f.returnKeyType = UIReturnKeyDone;
    f.clearButtonMode = UITextFieldViewModeWhileEditing;
    f.font = [UIFont systemFontOfSize:16];
    f.textColor = UIColor.labelColor;
    f.backgroundColor = [UIColor colorWithWhite:1 alpha:0.08];
    f.layer.cornerRadius = 12;
    f.layer.masksToBounds = YES;
    f.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 12, 1)];
    f.leftViewMode = UITextFieldViewModeAlways;
    f.translatesAutoresizingMaskIntoConstraints = NO;
    [f.heightAnchor constraintEqualToConstant:44].active = YES;
    return f;
}

// 页面的滚动底：content 居中窄列（最宽 maxWidth），铺满 vc.view。
UIScrollView *launcher_page_scroll(UIViewController *vc, UIView *content, CGFloat maxWidth)
{
    UIScrollView *scroll = [UIScrollView new];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.alwaysBounceVertical = YES;
    scroll.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [vc.view addSubview:scroll];
    [scroll addSubview:content];
    NSLayoutConstraint *width = [content.widthAnchor constraintEqualToConstant:maxWidth];
    width.priority = UILayoutPriorityDefaultHigh;
    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:vc.view.topAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:vc.view.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:vc.view.trailingAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:vc.view.bottomAnchor],
        [content.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:20],
        [content.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-28],
        [content.centerXAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.centerXAnchor],
        [content.widthAnchor constraintLessThanOrEqualToAnchor:scroll.frameLayoutGuide.widthAnchor constant:-40],
        width,
    ]];
    return scroll;
}

void launcher_alert(UIViewController *vc, NSString *title, NSString *message)
{
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                    message:message
                                                             preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:P17L(@"好", @"OK") style:UIAlertActionStyleDefault handler:nil]];
    [vc presentViewController:alert animated:YES completion:nil];
}
