// 启动器：宿主诊断界面的 s2arm 风格改版（参照 s2arm/S2Arm/Engine/ios/notice.m 与
// loadpage.m 的视觉语言——游戏图标放大模糊铺底、圆角图标 + 品牌色状态角标、居中窄列、
// 胶囊按钮），外加状态卡片：执行模式（JIT/解释器）、setup v9、mod 数、上次引擎会话、
// 本次实况——裁决链的信号直接在屏上，不再只埋在 port17-ui.log 里。
// iOS 26+ 的卡片走 UIGlassEffect（液态玻璃）；旧系统回退 UIBlurEffect。
// main.m 保留生命周期与启动决策；这里的日志地基（boot_log / append_log / sinks）
// 由 main() 在 UIApplicationMain 之前就装好——引擎模式下宿主 UIKit 未起，日志先落盘。
#import "launcher.h"
#import "host.h"
#import "unzip.h"
#import "status.h"
#import "jit26.h"
#import "../glfw/glfw_ios.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <QuartzCore/QuartzCore.h>
#import <Metal/Metal.h>
#import <objc/message.h>
#include <dlfcn.h>
#include <string.h>
#include <stdio.h>
#include <stdlib.h>
#include <pthread.h>

int triangle_main(void);
int audio_test(void);
int libs_check(void);

// 当前活着的启动器实例（状态行到达时刷卡片；nil = 界面不在，只落仓）。
static __weak LauncherVC *g_live = nil;

// extension 在这两个类的 @interface 之前（属性类型要用）——前向声明。
@class MetalView;
@class KeyboardField;

@interface LauncherVC ()
@property (strong, nonatomic) MetalView *gameView;
@property (strong, nonatomic) KeyboardField *keyboard;
@property (strong, nonatomic) UITextView *log;
@property (strong, nonatomic) UIView *badgeDot;            // 角标圆点（状态符号）
@property (strong, nonatomic) NSArray<UIVisualEffectView *> *cards;
@property (strong, nonatomic) NSArray<UILabel *> *cardValues;
@property (strong, nonatomic) NSArray<UIView *> *cardDots;
@property (strong, nonatomic) UIButton *diagBtn;
@property (strong, nonatomic) NSArray<UIView *> *chrome;  // 启动器覆盖层（「画面」揭幕时整体隐藏，露出底层 _gameView）
@property (strong, nonatomic) UIButton *revealBtn;        // 「画面/启动器」浮标：引擎启动后出现，切游戏画面与启动器
@property (nonatomic) BOOL gameScreenOn;
@property (strong, nonatomic) NSLayoutConstraint *colWidthConstraint;
@property (nonatomic) BOOL triangleRan;
@property (nonatomic) BOOL probeRan;
@property (nonatomic) BOOL engineRan;
- (void)refreshCards;
- (BOOL)refuseWhileEngineWaits:(NSString *)what;
@end

// ---- 日志地基（原 main.m 的 M1 规矩原样带过来）----

static UITextView *g_text = nil;

void boot_log(NSString *line)
{
    NSString *path = [NSHomeDirectory()
        stringByAppendingPathComponent:@"Documents/port17-ui.log"];
    NSDate *now = [NSDate date];
    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    fmt.dateFormat = @"HH:mm:ss.SSS";
    NSString *out = [NSString stringWithFormat:@"[%@] %@\n",
                            [fmt stringFromDate:now], line];
    FILE *f = fopen(path.fileSystemRepresentation, "a");
    if (f != NULL) {
        fputs(out.UTF8String, f);
        fclose(f);
    }
}

static void status_store_set(const char *key, const char *value)
{
    port17_status_set(NSHomeDirectory().UTF8String, key, value);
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
        if (g_live)
            [g_live refreshCards];
    });
}

void append_log(const char *msg)
{
    // managed 的状态行（PortMobile.Entry）：进日志留档，同时转状态仓 + 刷新卡片。
    if (strncmp(msg, "[port17-status] ", 16) == 0)
        port17_launcher_status_line(msg + 16);
    // setup 的收官行带改写计数（Port17Setup 的 Say 原文）：折进 setup_last，
    // 比宿主侧只知道 rc 的粗粒度信息有用（成功路径只有这里有计数）。
    else if (strncmp(msg, "[setup] done: ", 14) == 0)
        status_store_set("setup_last", msg + 14);
    boot_log([NSString stringWithUTF8String:msg]);
    NSString *line = [NSString stringWithUTF8String:msg];
    dispatch_async(dispatch_get_main_queue(), ^{
        // 引擎把 stdout 整个泵进来，覆盖层不能无界增长：留尾部的量（port17-ui.log 有全文）。
        if (g_text.text.length > 200000)
            g_text.text = [g_text.text substringFromIndex:g_text.text.length - 100000];
        g_text.text = [g_text.text stringByAppendingString:
                              [line stringByAppendingString:@"\n"]];
        NSRange end = { g_text.text.length - 1, 1 };
        [g_text scrollRangeToVisible:end];
    });
}

void port17_ui_install_sinks(void)
{
    static BOOL installed = NO;
    if (installed)
        return;
    installed = YES;
    host_set_log_sink(append_log);
    glfwIosSetLogSink(append_log); // 垫片自身的日志也走同一地面真相（原 viewDidLoad 的位置早于 attach）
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

// 诊断保持开关（main() 的启动判定与下面的切换按钮共用；原 main.m 的注释照搬）：
// present = next launch skips engine mode AND setup, straight to the diagnostics screen
// (repeated import/export/debug rounds without the game taking the start).
NSString *port17_diag_hold_path(void)
{
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/port17-diag.on"];
}

// 退路开关：在 = SceneDelegate 收到场景立即转交引擎（0.4.72 及之前"打开即进引擎"的老路）。
NSString *port17_engine_first_path(void)
{
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/port17-engine-first.on"];
}

// setup 用掉本进程 CoreCLR 的标记（main() 的 setup 分支打，引擎按钮读）。
static BOOL g_clrSpentBySetup = NO;
void port17_launcher_note_clr_spent(void) { g_clrSpentBySetup = YES; }

// 引擎在本进程跑完（run_engine 返回）的标记：之后落的启动器里「启动游戏」只能指引重开。
static BOOL g_engineDone = NO;
void port17_launcher_note_engine_done(void) { g_engineDone = YES; }

// 引擎会话进行中（引擎线程生命周期；SceneDelegate 的后台断言按它决定要不要持有——
// 引擎渲染进宿主 CAMetalLayer，熄屏/切走的 GPU 窗口保护与旧引擎模式同需求）。
static volatile BOOL g_engineRunning = NO;
BOOL port17_launcher_engine_running(void) { return g_engineRunning; }
// main.m 的后台断言持有入口（engineTapped 用——DidBecomeActive 的补持只发生在冷启动，
// 那时引擎还没跑、门控跳过；「点启动游戏后再熄屏」这条路径必须点击时就持上）。
void port17_launcher_hold_bg_task(void);

// ---- 宿主自己的线程 spawner（16 MB，M1 的教训：GCD 队列的 ~512 KB 栈会死在 CoreCLR）----

static void *thread_run(void *arg)
{
    int (*fn)(void) = (int (*)(void))arg;
    fn();
    return NULL;
}

static void run_on_big_thread(int (*fn)(void))
{
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setstacksize(&attr, 16u * 1024 * 1024);
    pthread_t tid;
    if (pthread_create(&tid, &attr, thread_run, (void *)fn) != 0)
        append_log("线程创建失败");
    pthread_attr_destroy(&attr);
    pthread_detach(tid);
}

// probe 的大线程体（原 main.m 原样）：stderr 先重定向，再上 CoreCLR。
static void *probe_thread(void *unused)
{
    (void)unused;
    boot_log(@"probe 线程启动（16MB 栈）");
    NSString *errPath = [NSHomeDirectory()
        stringByAppendingPathComponent:@"Documents/coreclr-stderr.log"];
    FILE *errFile = freopen(errPath.fileSystemRepresentation, "w", stderr);
    setvbuf(stderr, NULL, _IONBF, 0);
    boot_log(errFile != NULL
        ? @"stderr 已重定向到 Documents/coreclr-stderr.log（无缓冲）"
        : @"stderr 重定向失败（沿用系统日志）");
    fprintf(stderr, "[probe] === 本会话 stderr 捕获自检 ===\n");

    const char *bundle = [[NSBundle mainBundle].bundlePath UTF8String];
    int rc = run_probe(bundle);
    if (rc != -4) {
        NSString *err = [NSString stringWithContentsOfFile:errPath
            encoding:NSUTF8StringEncoding error:nil];
        if (err.length > 0) {
            append_log("---- CoreCLR stderr ----");
            append_log(err.UTF8String);
        }
    }
    char buf[64];
    snprintf(buf, sizeof(buf), "run_probe 返回 %d", rc);
    append_log(buf);
    return NULL;
}

static int run_probe_thread(void)
{
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setstacksize(&attr, 16u * 1024 * 1024);
    pthread_t tid;
    if (pthread_create(&tid, &attr, probe_thread, NULL) != 0)
        append_log("probe 线程创建失败");
    pthread_attr_destroy(&attr);
    pthread_detach(tid);
    return 0;
}

// ---- 输入转发（原 main.m 原样）：USB HID -> GLFW，触点 -> 垫片 ----

// A USB HID usage (UIKey.keyCode) -> a GLFW key code. The contiguous blocks first, then the singles;
// the values are glfw3.h's (docs/ENGINE-NATIVE-CONTRACT.md keeps the table).
static int key_from_hid(int code)
{
    if (code >= 0x04 && code <= 0x1D) return 'A' + (code - 0x04);           // A-Z
    if (code >= 0x1E && code <= 0x27) return '0' + (code - 0x1E);           // 0-9
    if (code >= 0x3A && code <= 0x45) return 290 + (code - 0x3A);           // F1-F12
    if (code >= 0x59 && code <= 0x61) return 321 + (code - 0x59);           // keypad 1-9
    if (code == 0x62) return 320;                                           // keypad 0
    if (code >= 0xE0 && code <= 0xE7)
    {
        static const int modifiers[8] = { 341, 340, 342, 343, 345, 344, 346, 347 };
        return modifiers[code - 0xE0];
    }
    switch (code)
    {
    case 0x28: return 257;  // return
    case 0x29: return 256;  // escape
    case 0x2A: return 259;  // backspace
    case 0x2B: return 258;  // tab
    case 0x2C: return 32;   // space
    case 0x2D: return 45;   // -
    case 0x2E: return 61;   // =
    case 0x2F: return 91;   // [
    case 0x30: return 93;   // ]
    case 0x31: return 92;   // backslash
    case 0x33: return 59;   // ;
    case 0x34: return 39;   // '
    case 0x35: return 96;   // `
    case 0x36: return 44;   // ,
    case 0x37: return 46;   // .
    case 0x38: return 47;   // /
    case 0x39: return 280;  // caps lock
    case 0x46: return 283;  // print screen (sysrq)
    case 0x47: return 281;  // scroll lock
    case 0x48: return 284;  // pause (break)
    case 0x49: return 260;  // insert
    case 0x4A: return 268;  // home
    case 0x4B: return 266;  // page up
    case 0x4C: return 261;  // delete
    case 0x4D: return 269;  // end
    case 0x4E: return 267;  // page down
    case 0x4F: return 262;  // right
    case 0x50: return 263;  // left
    case 0x51: return 264;  // down
    case 0x52: return 265;  // up
    case 0x53: return 282;  // keypad num lock
    case 0x54: return 331;  // keypad /
    case 0x55: return 332;  // keypad *
    case 0x56: return 333;  // keypad -
    case 0x57: return 334;  // keypad +
    case 0x58: return 335;  // keypad enter
    case 0x63: return 330;  // keypad .
    case 0x67: return 336;  // keypad =
    case 0x65: return 348;  // application / menu
    default: return -1;
    }
}

static int mods_from_flags(UIKeyModifierFlags flags)
{
    int mods = 0;
    if (flags & UIKeyModifierShift) mods |= 0x0001;
    if (flags & UIKeyModifierControl) mods |= 0x0002;
    if (flags & UIKeyModifierAlternate) mods |= 0x0004;
    if (flags & UIKeyModifierCommand) mods |= 0x0008;
    if (flags & UIKeyModifierAlphaShift) mods |= 0x0010;
    return mods;
}

// Every finger of every phase goes to the shim as its raw event (the id is the UITouch object's
// address: stable for the finger's life, as Android's pointer id is; the double cast keeps ARC's
// pointer-introspection warning away).
@interface MetalView : UIView
@end

@implementation MetalView

+ (Class)layerClass { return [CAMetalLayer class]; }

- (void)commonInit
{
    self.multipleTouchEnabled = YES;
    self.exclusiveTouch = NO;
    self.backgroundColor = UIColor.blackColor;
}

- (instancetype)initWithFrame:(CGRect)frame
{
    self = [super initWithFrame:frame];
    if (self) [self commonInit];
    return self;
}

- (void)awakeFromNib
{
    [super awakeFromNib];
    [self commonInit];
}

static int touch_type(NSSet<UITouch *> *touches)
{
    UITouchPhase phase = [[touches anyObject] phase];
    switch (phase)
    {
    case UITouchPhaseBegan: return 1;
    case UITouchPhaseMoved: return 2;
    case UITouchPhaseStationary: return 2;
    case UITouchPhaseEnded: return 3;
    case UITouchPhaseCancelled: return 4;
    default: return 0;
    }
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { [self forward:touches]; }
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { [self forward:touches]; }
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { [self forward:touches]; }
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { [self forward:touches]; }

- (void)forward:(NSSet<UITouch *> *)touches
{
    int type = touch_type(touches);
    if (type == 0) return;
    for (UITouch *touch in touches)
    {
        CGPoint p = [touch locationInView:self];
        glfwIosTouch(type, (int)(intptr_t)(__bridge const void *)touch & 0x7fffffff, (float)p.x, (float)p.y);
    }
}

// A hardware keyboard (USB, Bluetooth — or the Magic Keyboard): the shim gets the key and the text.
- (void)pressesBegan:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event
{
    for (UIPress *press in presses)
    {
        UIKey *key = press.key;
        if (key == nil) continue;
        int glfwKey = key_from_hid((int)key.keyCode);
        int mods = mods_from_flags(key.modifierFlags);
        if (glfwKey >= 0) glfwIosKey(glfwKey, 1, mods);
        if (key.characters.length > 0 && (mods & ~0x0010) == 0)
        {
            unichar units[8] = { 0 };
            [key.characters getCharacters:units range:NSMakeRange(0, MIN(key.characters.length, 8))];
            unsigned int cp = units[0];
            if (cp >= 0xD800 && cp <= 0xDBFF && key.characters.length > 1 &&
                units[1] >= 0xDC00 && units[1] <= 0xDFFF)
                cp = 0x10000 + ((cp - 0xD800) << 10) + (units[1] - 0xDC00);
            glfwIosChar(cp, mods);
        }
    }
}

- (void)pressesEnded:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event
{
    for (UIPress *press in presses)
    {
        if (press.key == nil) continue;
        int glfwKey = key_from_hid((int)press.key.keyCode);
        if (glfwKey >= 0)
            glfwIosKey(glfwKey, 0, mods_from_flags(press.key.modifierFlags));
    }
}

@end

// ---- the soft-keyboard bridge: the iOS TextInputView ----

@interface KeyboardField : UITextField <UITextFieldDelegate>
@end

@implementation KeyboardField

- (instancetype)initWithFrame:(CGRect)frame
{
    self = [super initWithFrame:frame];
    if (self)
    {
        self.delegate = self;
        self.autocorrectionType = UITextAutocorrectionTypeNo;
        self.autocapitalizationType = UITextAutocapitalizationTypeNone;
        self.spellCheckingType = UITextSpellCheckingTypeNo;
        self.keyboardType = UIKeyboardTypeDefault;
        self.returnKeyType = UIReturnKeyDone;
        self.alpha = 0.01;                 // in the hierarchy, invisible
        self.userInteractionEnabled = YES;
        UIToolbar *bar = [[UIToolbar alloc] initWithFrame:CGRectMake(0, 0, 0, 44)];
        UIBarButtonItem *done = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                                              target:self
                                                                              action:@selector(doneTapped:)];
        UIBarButtonItem *space = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace
                                                                               target:nil action:nil];
        bar.items = @[space, done];
        self.inputAccessoryView = bar;
    }
    return self;
}

- (void)doneTapped:(id)sender
{
    glfwIosEditorAction();
    [self resignFirstResponder];
}

- (BOOL)textField:(UITextField *)textField shouldChangeCharactersInRange:(NSRange)range replacementString:(NSString *)string
{
    if (string.length == 0)
    {
        glfwIosBackspace();
        return NO;
    }
    unsigned int codepoints[64];
    int n = 0;
    for (int i = 0; i < (int)string.length && n < 64; i++)
    {
        unsigned int cp = [string characterAtIndex:i];
        if (cp >= 0xD800 && cp <= 0xDBFF && i + 1 < (int)string.length)
        {
            unsigned int lo = [string characterAtIndex:(NSUInteger)(i + 1)];
            if (lo >= 0xDC00 && lo <= 0xDFFF)
            {
                cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                i++;
            }
        }
        codepoints[n++] = cp;
    }
    glfwIosTextCommit(codepoints, n);
    return NO;
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField
{
    glfwIosEditorAction();
    return NO;
}

@end

// ---- 启动器视觉常量与小件（s2arm notice.m 的同款件）----

// 品牌色：RimWorld 琥珀金（对齐 s2arm 的 s2a_notice_accent 单点定义，一行可换）。
static UIColor *port17_accent(void)
{
    return [UIColor colorWithRed:0.91 green:0.64 blue:0.24 alpha:1];
}

static UILabel *launcher_label(CGFloat size, UIFontWeight w, UIColor *c)
{
    UILabel *l = [UILabel new];
    l.font = [UIFont systemFontOfSize:size weight:w];
    l.textColor = c;
    l.numberOfLines = 0;
    l.translatesAutoresizingMaskIntoConstraints = NO;
    return l;
}

// 玻璃卡：iOS 26 走 UIGlassEffect（液态玻璃），旧系统回退系统材质模糊。
// CI 的 SDK（macos-15 的 Xcode 16 系）没有 UIGlassEffect 头——类只在 iOS 26+ 设备的
// UIKit 二进制里，按运行时查找（<26 的 NSClassFromString 返回 nil，天然降级到模糊）。
// style=0 = UIGlassEffect.Style regular（NS_ENUM 零基；isInteractive 的 setter 同路）。
// CI 将来若升 Xcode 26+，这里可换回编译期 API 直写。
static UIVisualEffectView *port17_glass(CGFloat radius)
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
    UIVisualEffectView *v = [[UIVisualEffectView alloc] initWithEffect:effect];
    v.layer.cornerRadius = radius;
    v.layer.cornerCurve = kCACornerCurveContinuous;
    v.translatesAutoresizingMaskIntoConstraints = NO;
    return v;
}

// 胶囊按钮（s2arm notice.m 的 s2a_notice_button 同款）。
static UIButton *launcher_button(NSString *title, BOOL primary, void (^tap)(UIButton *b))
{
    UIButtonConfiguration *c = [UIButtonConfiguration filledButtonConfiguration];
    c.title = title;
    c.baseBackgroundColor = primary ? port17_accent() : [UIColor colorWithWhite:1 alpha:0.14];
    c.baseForegroundColor = primary ? [UIColor colorWithWhite:0.1 alpha:1] : UIColor.whiteColor;
    c.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    c.contentInsets = NSDirectionalEdgeInsetsMake(10, 20, 10, 20);
    c.titleTextAttributesTransformer = ^NSDictionary *(NSDictionary *a) {
        NSMutableDictionary *m = a.mutableCopy;
        m[NSFontAttributeName] = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
        return m;
    };
    return [UIButton buttonWithConfiguration:c primaryAction:[UIAction actionWithHandler:^(UIAction *a) { tap((UIButton *)a.sender); }]];
}

// 把随包的 StikDebug 脚本（bundle 的 stikdebug/*.js，build-ipa.sh 6.08）同步到 Documents/stikdebug/：
// 文件 app 里可见（UIFileSharingEnabled），StikDebug 可从「文件」导入，也能长按分享给它；「JIT 脚本」
// 按钮分享的就是这份副本。按内容比对——bundle 的那份是资源不是用户数据；升级安装不会覆盖 Documents，
// 所以每次启动都同步，副本永远跟当前包一致。写不进只记日志，不阻断。
static void sync_stikdebug_scripts(void)
{
    NSString *src = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"stikdebug"];
    NSString *dst = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/stikdebug"];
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

// LiveContainer 一键 JIT（Garden Launcher JIT 的做法）：guest app 自己把随包脚本的 base64
// 写进 bundle 根的 LCAppInfo.plist。LC 的「Launch with JIT」会在启动时把这段 base64 经
// stikjit://enable-jit?...&script-data=... 交给 StikDebug，StikDebug 按 PID attach 并跑脚本；
// 玩家不再需要「JIT 脚本」分享面板，也不需要手动用 StikDebug 拉起 app。
//
// 只在 LC 环境动手：bundle 根有 LCAppInfo.plist，或 LC_HOME_PATH 在。非 LC 只落状态
// lc_jit=not_lc，不写任何文件。内容比对：脚本没变且 isJITNeeded 已是 YES 就不动。
NSString *port17_livecontainer_configure_jit(NSString *bundlePath, NSString *scriptPath)
{
    NSString *home = NSHomeDirectory();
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

// ---- 启动器优先：引擎起来之前就能读到的三样东西（全是文件，不碰 CoreCLR）----
//
// ModsConfig.xml：Application.persistentDataPath = Documents/AppData/LocalLow/<公司>/<产品>（setup 的
// GetLocalAppDataLow 改道，落在 game/ 之外、换版保留——0.4.61 复审）。<activeMods><li>packageId</li>…
// 就是启用列表与加载顺序；Mods/ 在 game/Mods。公司/产品名不在宿主里写死，走两层目录找。
// Steam 的记住登录在 app 私有目录（Session.WriteLogin：第一行账号、第二行 refresh token）。
// 启动器这一轮只读不改：开关/排序/导入是下一步。

@interface ModsConfigParser : NSObject <NSXMLParserDelegate>
@property (strong, nonatomic) NSMutableArray<NSString *> *active;
@end

@implementation ModsConfigParser
{
    BOOL _inActive, _inLi;
    NSMutableString *_text;
}

- (instancetype)init
{
    if ((self = [super init]))
        _active = [NSMutableArray array];
    return self;
}

- (void)parser:(NSXMLParser *)parser didStartElement:(NSString *)element
    namespaceURI:(NSString *)namespaceURI qualifiedName:(NSString *)qualifiedName
    attributes:(NSDictionary<NSString *, NSString *> *)attributes
{
    (void)parser; (void)namespaceURI; (void)qualifiedName; (void)attributes;
    if ([element isEqualToString:@"activeMods"]) {
        _inActive = YES;
    } else if (_inActive && [element isEqualToString:@"li"]) {
        _inLi = YES;
        _text = [NSMutableString string];
    }
}

- (void)parser:(NSXMLParser *)parser foundCharacters:(NSString *)string
{
    (void)parser;
    if (_inLi)
        [_text appendString:string];
}

- (void)parser:(NSXMLParser *)parser didEndElement:(NSString *)element
    namespaceURI:(NSString *)namespaceURI qualifiedName:(NSString *)qualifiedName
{
    (void)parser; (void)namespaceURI; (void)qualifiedName;
    if ([element isEqualToString:@"li"] && _inLi) {
        NSString *packageId = [_text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (packageId.length)
            [_active addObject:packageId];
        _inLi = NO;
    } else if ([element isEqualToString:@"activeMods"]) {
        _inActive = NO;
    }
}
@end

// About/About.xml 只要 <name> 与 <packageId>（Mods/ 下每个 mod 一份，都是叶子文本）。
@interface AboutParser : NSObject <NSXMLParserDelegate>
@property (strong, nonatomic) NSString *name;
@property (strong, nonatomic) NSString *packageId;
@end

@implementation AboutParser
{
    NSString *_want;
    NSMutableString *_text;
}

- (void)parser:(NSXMLParser *)parser didStartElement:(NSString *)element
    namespaceURI:(NSString *)namespaceURI qualifiedName:(NSString *)qualifiedName
    attributes:(NSDictionary<NSString *, NSString *> *)attributes
{
    (void)parser; (void)namespaceURI; (void)qualifiedName; (void)attributes;
    if ([element isEqualToString:@"name"] || [element isEqualToString:@"packageId"]) {
        _want = element;
        _text = [NSMutableString string];
    }
}

- (void)parser:(NSXMLParser *)parser foundCharacters:(NSString *)string
{
    (void)parser;
    if (_want)
        [_text appendString:string];
}

- (void)parser:(NSXMLParser *)parser didEndElement:(NSString *)element
    namespaceURI:(NSString *)namespaceURI qualifiedName:(NSString *)qualifiedName
{
    (void)parser; (void)namespaceURI; (void)qualifiedName;
    if (_want && [element isEqualToString:_want]) {
        NSString *value = [_text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if ([element isEqualToString:@"name"])
            self.name = value;
        else
            self.packageId = value;
        _want = nil;
    }
}
@end

static NSString *port17_mods_config_path(void)
{
    NSString *low = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/AppData/LocalLow"];
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *company in [fm contentsOfDirectoryAtPath:low error:nil])
    {
        NSString *companyDir = [low stringByAppendingPathComponent:company];
        NSString *direct = [companyDir stringByAppendingPathComponent:@"Config/ModsConfig.xml"];
        if ([fm fileExistsAtPath:direct])
            return direct;
        for (NSString *product in [fm contentsOfDirectoryAtPath:companyDir error:nil])
        {
            NSString *nested = [[companyDir stringByAppendingPathComponent:product]
                stringByAppendingPathComponent:@"Config/ModsConfig.xml"];
            if ([fm fileExistsAtPath:nested])
                return nested;
        }
    }
    return nil;
}

// 一个 mod 目录（About/About.xml 在）→ packageId 与名字。没有 packageId 的目录 RimWorld 自己也排不进序列。
static BOOL port17_mod_at(NSString *dir, NSString **packageId, NSString **name)
{
    NSData *data = [NSData dataWithContentsOfFile:[dir stringByAppendingPathComponent:@"About/About.xml"]];
    if (!data)
        return NO;
    AboutParser *about = [AboutParser new];
    NSXMLParser *xml = [[NSXMLParser alloc] initWithData:data];
    xml.delegate = about;
    [xml parse];
    if (about.packageId.length == 0)
        return NO;
    if (packageId) *packageId = about.packageId;
    if (name) *name = about.name.length ? about.name : about.packageId;
    return YES;
}

// 「Mod」卡的正文：启用数（含官方内容）、Mods/ 里未启用的、启用了却找不到目录的（ludeon.* 官方内容
// 不算缺）。Mods/ 允许套一层目录（工坊原样 / 整合包常见）：没有 About/About.xml 的目录当容器往下找。
static NSString *port17_mods_summary(NSString *gameDir, NSString *configPath, int *activeOut, int *missingOut)
{
    NSMutableArray<NSString *> *ids = [NSMutableArray array];
    if (configPath)
    {
        ModsConfigParser *config = [ModsConfigParser new];
        NSXMLParser *xml = [[NSXMLParser alloc] initWithData:[NSData dataWithContentsOfFile:configPath]];
        xml.delegate = config;
        [xml parse];
        ids = config.active ?: ids;
    }
    NSMutableDictionary<NSString *, NSString *> *installed = [NSMutableDictionary dictionary]; // 小写 packageId → 名字
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSString *> *queue = [NSMutableArray array];
    if (gameDir)
        [queue addObject:[gameDir stringByAppendingPathComponent:@"Mods"]];
    while (queue.count)
    {
        NSString *dir = queue.firstObject;
        [queue removeObjectAtIndex:0];
        NSString *packageId = nil, *name = nil;
        if (port17_mod_at(dir, &packageId, &name))
            installed[packageId.lowercaseString] = name;
        else
            for (NSString *sub in [fm contentsOfDirectoryAtPath:dir error:nil])
            {
                NSString *path = [dir stringByAppendingPathComponent:sub];
                if ([fm fileExistsAtPath:path isDirectory:NULL])
                    [queue addObject:path];
            }
    }
    NSMutableSet *activeSet = [NSMutableSet set];
    for (NSString *packageId in ids)
        [activeSet addObject:packageId.lowercaseString];
    int inactive = 0;
    for (NSString *key in installed)
        if (![activeSet containsObject:key])
            inactive++;
    int missing = 0;
    for (NSString *packageId in ids)
        if (![installed objectForKey:packageId.lowercaseString] && ![packageId hasPrefix:@"ludeon."])
            missing++;
    int active = (int)ids.count;
    if (activeOut) *activeOut = active;
    if (missingOut) *missingOut = missing;
    if (!gameDir)
        return @"游戏不在";
    if (!configPath)
        return @"Config/ModsConfig.xml 不在（首次进游戏后生成）";
    NSString *text = [NSString stringWithFormat:@"已启用 %d · 未启用 %d", active, inactive];
    if (missing)
        text = [text stringByAppendingFormat:@" · 缺目录 %d", missing];
    return text;
}

// Steam 记住的登录（Session.WriteLogin：账号一行、refresh token 一行）。只报"记住了谁"：
// 在不在线是游戏里 SteamKit2 连上之后才知道的事。
static NSString *port17_steam_account(void)
{
    NSString *path = [NSHomeDirectory()
        stringByAppendingPathComponent:@"Library/Application Support/Port17/steam/login"];
    NSArray<NSString *> *lines = [[NSString stringWithContentsOfFile:path
                                                            encoding:NSUTF8StringEncoding error:nil]
        componentsSeparatedByString:@"\n"];
    if (lines.count < 2)
        return nil;
    NSCharacterSet *ws = NSCharacterSet.whitespaceAndNewlineCharacterSet;
    NSString *account = [lines[0] stringByTrimmingCharactersInSet:ws];
    NSString *token = [lines[1] stringByTrimmingCharactersInSet:ws];
    return account.length && token.length ? account : nil;
}

@implementation LauncherVC

- (void)viewDidLoad
{
    [super viewDidLoad];
    boot_log(@"viewDidLoad（启动器）");
    sync_stikdebug_scripts(); // 随包 StikDebug 脚本 → Documents/stikdebug/，按钮可点之前就位
    self.view.backgroundColor = UIColor.blackColor;
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;

    _gameView = [[MetalView alloc] initWithFrame:CGRectZero];
    _gameView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_gameView];

    _keyboard = [[KeyboardField alloc] initWithFrame:CGRectMake(8, 4, 120, 30)];
    _keyboard.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_keyboard]; // under everything, never seen

    // ---- 氛围底：App 图标放大铺满 + 强模糊压暗（s2arm 同款，只给颜色不抢内容）----
    UIImage *icon = [UIImage imageNamed:@"AppIcon60x60@3x"] ?:
                     [UIImage imageNamed:@"AppIcon60x60@2x"];
    UIImageView *backdrop = [[UIImageView alloc] initWithImage:icon];
    backdrop.contentMode = UIViewContentModeScaleAspectFill;
    backdrop.clipsToBounds = YES;
    backdrop.alpha = 0.9;
    backdrop.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:backdrop];
    UIVisualEffectView *backdropBlur = [[UIVisualEffectView alloc]
        initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterialDark]];
    backdropBlur.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:backdropBlur];

    // 日志覆盖层（可收起；样式从绿底黑字升级为深玻璃 + 浅色 Menlo，游戏获得屏幕时隐藏）。
    g_text = [[UITextView alloc] initWithFrame:CGRectZero];
    g_text.translatesAutoresizingMaskIntoConstraints = NO;
    g_text.editable = NO;
    g_text.selectable = YES;
    g_text.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0.72];
    g_text.textColor = [UIColor colorWithWhite:0.92 alpha:1];
    g_text.font = [UIFont fontWithName:@"Menlo" size:11];
    g_text.layer.cornerRadius = 12;
    g_text.layoutManager.allowsNonContiguousLayout = NO;
    g_text.hidden = YES;
    g_text.layer.zPosition = 500;
    [self.view addSubview:g_text];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    UIScrollView *scroll = [UIScrollView new];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.alwaysBounceVertical = YES;
    [self.view addSubview:scroll];
    UIView *col = [UIView new];
    col.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:col];

    // ---- 头部：圆角图标 + 状态角标 + 标题/版本（s2arm badge_icon 同款）----
    UIImageView *iconView = [[UIImageView alloc] initWithImage:icon];
    iconView.translatesAutoresizingMaskIntoConstraints = NO;
    iconView.contentMode = UIViewContentModeScaleAspectFill;
    iconView.layer.cornerRadius = 22;
    iconView.layer.cornerCurve = kCACornerCurveContinuous;
    iconView.layer.masksToBounds = YES;
    iconView.layer.shadowColor = UIColor.blackColor.CGColor;
    iconView.layer.shadowOpacity = 0.35;
    iconView.layer.shadowRadius = 12;
    iconView.layer.shadowOffset = CGSizeMake(0, 6);
    _badgeDot = [UIView new];
    _badgeDot.translatesAutoresizingMaskIntoConstraints = NO;
    _badgeDot.backgroundColor = port17_accent();
    _badgeDot.layer.cornerRadius = 16;
    _badgeDot.layer.borderWidth = 2.5;
    _badgeDot.layer.borderColor = [UIColor colorWithWhite:0.08 alpha:1].CGColor;
    UIImageView *badgeSym = [[UIImageView alloc] initWithImage:
        [UIImage systemImageNamed:@"tray.fill" withConfiguration:
            [UIImageSymbolConfiguration configurationWithPointSize:14 weight:UIImageSymbolWeightBold]]];
    badgeSym.tintColor = UIColor.whiteColor;
    badgeSym.translatesAutoresizingMaskIntoConstraints = NO;
    [_badgeDot addSubview:badgeSym];
    [self.view addSubview:iconView]; // 挂根视图：阴影不被模糊层裁掉，布局仍对齐列
    [self.view addSubview:_badgeDot];

    UILabel *title = launcher_label(24, UIFontWeightBold, UIColor.labelColor);
    title.text = @"Port17";
    title.textAlignment = NSTextAlignmentCenter;
    UILabel *subtitle = launcher_label(13, UIFontWeightRegular, UIColor.secondaryLabelColor);
    subtitle.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightRegular];
    subtitle.textAlignment = NSTextAlignmentCenter;
    subtitle.text = [NSString stringWithFormat:@"v%@ · 启动器",
        [NSBundle mainBundle].infoDictionary[@"CFBundleShortVersionString"] ?: @"?"];

    // ---- 状态卡片（六张：值由 refreshCards 填）----
    NSArray *cardNames = @[@"JIT（本次启动）", @"游戏文件", @"Mod（已启用）",
                           @"Steam", @"上次引擎会话", @"LC 一键 JIT"];
    NSMutableArray *cards = [NSMutableArray array];
    NSMutableArray *values = [NSMutableArray array];
    NSMutableArray *dots = [NSMutableArray array];
    for (NSString *name in cardNames)
    {
        UIVisualEffectView *card = port17_glass(16);
        UILabel *cap = launcher_label(13, UIFontWeightMedium, UIColor.secondaryLabelColor);
        cap.text = name;
        UILabel *val = launcher_label(13, UIFontWeightMedium, UIColor.labelColor);
        val.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightMedium];
        val.textAlignment = NSTextAlignmentRight;
        val.numberOfLines = 2;
        [val setContentCompressionResistancePriority:UILayoutPriorityDefaultLow
                                             forAxis:UILayoutConstraintAxisHorizontal];
        UIView *dot = [UIView new];
        dot.translatesAutoresizingMaskIntoConstraints = NO;
        dot.layer.cornerRadius = 4;
        dot.backgroundColor = UIColor.tertiaryLabelColor;
        UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[dot, cap, val]];
        row.translatesAutoresizingMaskIntoConstraints = NO;
        row.axis = UILayoutConstraintAxisHorizontal;
        row.spacing = 8;
        row.alignment = UIStackViewAlignmentCenter;
        [card.contentView addSubview:row];
        [NSLayoutConstraint activateConstraints:@[
            [row.topAnchor constraintEqualToAnchor:card.contentView.topAnchor constant:10],
            [row.bottomAnchor constraintEqualToAnchor:card.contentView.bottomAnchor constant:-10],
            [row.leadingAnchor constraintEqualToAnchor:card.contentView.leadingAnchor constant:14],
            [row.trailingAnchor constraintEqualToAnchor:card.contentView.trailingAnchor constant:-14],
            [dot.widthAnchor constraintEqualToConstant:8],
            [dot.heightAnchor constraintEqualToConstant:8],
        ]];
        [cards addObject:card];
        [values addObject:val];
        [dots addObject:dot];
    }
    _cards = cards;
    _cardValues = values;
    _cardDots = dots;

    // ---- 操作按钮：主=启动引擎，次级两行胶囊 ----
    UIButton *engineBtn = launcher_button(@"启动游戏", YES, ^(UIButton *b) { [self engineTapped:b]; });
    UIButton *importBtn = launcher_button(@"更新游戏", NO, ^(UIButton *b) { [self importTapped:b]; });
    UIButton *exportBtn = launcher_button(@"导出", NO, ^(UIButton *b) { [self exportTapped:b]; });
    _diagBtn = launcher_button([LauncherVC diagHoldOn] ? @"下次正常" : @"下次诊断", NO, ^(UIButton *b) { [self diagTapped:b]; });
    UIButton *probeBtn = launcher_button(@".NET 探针", NO, ^(UIButton *b) { [self probeTapped:b]; });
    UIButton *jitBtn = launcher_button(@"JIT 脚本", NO, ^(UIButton *b) { [self jitScriptTapped:b]; });
    UIButton *triBtn = launcher_button(@"三角形", NO, ^(UIButton *b) { [self triangleTapped:b]; });
    UIButton *kbBtn = launcher_button(@"键盘", NO, ^(UIButton *b) { [self keyboardTapped:b]; });
    UIButton *audioBtn = launcher_button(@"音频", NO, ^(UIButton *b) { [self audioTapped:b]; });
    UIButton *libsBtn = launcher_button(@"库", NO, ^(UIButton *b) { [self libsTapped:b]; });
    UIButton *logBtn = launcher_button(@"日志", NO, ^(UIButton *b) { [self logTapped:b]; });

    UIStackView *row1 = [[UIStackView alloc] initWithArrangedSubviews:@[importBtn, exportBtn, _diagBtn, probeBtn, jitBtn]];
    UIStackView *row2 = [[UIStackView alloc] initWithArrangedSubviews:@[triBtn, kbBtn, audioBtn, libsBtn, logBtn]];
    for (UIStackView *r in @[row1, row2])
    {
        r.axis = UILayoutConstraintAxisHorizontal;
        r.spacing = 8;
        r.alignment = UIStackViewAlignmentCenter;
        r.translatesAutoresizingMaskIntoConstraints = NO;
    }

    UILabel *foot = launcher_label(12, UIFontWeightRegular, UIColor.tertiaryLabelColor);
    foot.text = _engineWaiting
        ? @"打开 app 先到这里：看 JIT / Mod / Steam 的实况，点「启动游戏」才进引擎（引擎在后台等场景，还没装载）。\n"
          @"导入导出与诊断探针现在不做：点「下次诊断」后重开 app 再用。\n"
          @"JIT：LiveContainer 里长按 app → Settings → Launch with JIT；SideStore：点「JIT 脚本」把 rw17-jit26.js 交给 StikDebug。"
        : @"游戏不在 / 未改写 / 诊断保持时停在这里：导入导出与诊断入口；「启动游戏」会说清为什么现在不能进。\n"
          @"卡片是本次实况（JIT 竞技场、ModsConfig.xml、Steam 登录）与上次会话；「日志」随时看全文（port17-ui.log）。\n"
          @"JIT：LiveContainer 里长按 app → Settings → Launch with JIT（脚本自动写入 "
          "LCAppInfo.plist）；SideStore 手动路线：点「JIT 脚本」把 rw17-jit26.js 交给 "
          "StikDebug，或 文件 → 我的 iPad → Port17 → stikdebug。";
    foot.textAlignment = NSTextAlignmentCenter;

    // ---- 列布局（s2arm place() 的收窄版：居中窄列，屏窄让安全区，放不下可滚）----
    UIStackView *colStack = [[UIStackView alloc] initWithArrangedSubviews:@[
        title, subtitle,
    ]];
    for (UIVisualEffectView *c in _cards)
        [colStack addArrangedSubview:c];
    [colStack addArrangedSubview:engineBtn];
    [colStack addArrangedSubview:row1];
    [colStack addArrangedSubview:row2];
    [colStack addArrangedSubview:foot];
    colStack.axis = UILayoutConstraintAxisVertical;
    colStack.alignment = UIStackViewAlignmentCenter;
    colStack.spacing = 10;
    [colStack setCustomSpacing:20 afterView:subtitle];
    [colStack setCustomSpacing:18 afterView:_cards.lastObject];
    [colStack setCustomSpacing:14 afterView:engineBtn];
    [colStack setCustomSpacing:16 afterView:row2];
    colStack.translatesAutoresizingMaskIntoConstraints = NO;
    [col addSubview:colStack];
    _colWidthConstraint = [colStack.widthAnchor constraintEqualToConstant:520];
    _colWidthConstraint.priority = UILayoutPriorityDefaultHigh;
    [NSLayoutConstraint activateConstraints:@[
        [_gameView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [_gameView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_gameView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_gameView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [_keyboard.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [_keyboard.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [backdrop.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [backdrop.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [backdrop.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [backdrop.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [backdropBlur.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [backdropBlur.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [backdropBlur.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [backdropBlur.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [scroll.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [col.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
        [col.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
        [col.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
        [col.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
        [col.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor],
        [colStack.topAnchor constraintEqualToAnchor:col.topAnchor constant:32],
        [colStack.bottomAnchor constraintEqualToAnchor:col.bottomAnchor constant:-32],
        [colStack.centerXAnchor constraintEqualToAnchor:col.centerXAnchor],
        [colStack.widthAnchor constraintLessThanOrEqualToAnchor:safe.widthAnchor constant:-48],
        _colWidthConstraint, // 裸对象元素（[_x] 在 @[] 里会被解析成残缺消息表达式——CI 738 行的 expected identifier）
        [iconView.centerXAnchor constraintEqualToAnchor:colStack.centerXAnchor],
        [iconView.bottomAnchor constraintEqualToAnchor:title.topAnchor constant:-20],
        [iconView.widthAnchor constraintEqualToConstant:96],
        [iconView.heightAnchor constraintEqualToConstant:96],
        [_badgeDot.centerXAnchor constraintEqualToAnchor:iconView.trailingAnchor constant:-2],
        [_badgeDot.centerYAnchor constraintEqualToAnchor:iconView.bottomAnchor constant:-2],
        [_badgeDot.widthAnchor constraintEqualToConstant:32],
        [_badgeDot.heightAnchor constraintEqualToConstant:32],
        [badgeSym.centerXAnchor constraintEqualToAnchor:_badgeDot.centerXAnchor],
        [badgeSym.centerYAnchor constraintEqualToAnchor:_badgeDot.centerYAnchor],
        [g_text.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8],
        [g_text.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [g_text.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [g_text.heightAnchor constraintEqualToAnchor:safe.heightAnchor multiplier:0.4],
    ]];

    // ---- 画面交接：启动器覆盖层清单 + 「画面」浮标 ----
    // 引擎画面渲染进 _gameView（viewDidLoad 里最底层的 subview），启动器的氛围底/模糊/
    // 滚动列/图标角标全压在它上面——没有这一步，主菜单就算渲染成功也看不见、摸不着
    // （触点永远先命中 scroll/按钮，到不了 MetalView）。「画面」浮标把覆盖层整体翻走：
    // 游戏装载完成后点一下，露出 Metal 层、触点直达游戏；再点切回启动器（诊断/数据入口）。
    _chrome = @[backdrop, backdropBlur, scroll, iconView, _badgeDot];
    _revealBtn = launcher_button(@"画面", YES, ^(UIButton *b) { [self revealTapped]; });
    _revealBtn.translatesAutoresizingMaskIntoConstraints = NO;
    _revealBtn.layer.zPosition = 600; // 日志覆盖层（500）之上，游戏画面之上永远可点
    _revealBtn.hidden = YES;          // 引擎启动才出现（诊断模式不需要画面交接）
    [self.view addSubview:_revealBtn];
    [NSLayoutConstraint activateConstraints:@[
        [_revealBtn.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8],
        [_revealBtn.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-8],
    ]];

    // ---- 垫片接线（原 viewDidLoad 原样：日志钩子已由 main() 先装）----
    if (!_engineWaiting) {
        CAMetalLayer *layer = (CAMetalLayer *)_gameView.layer;
        layer.device = MTLCreateSystemDefaultDevice();
        layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        layer.framebufferOnly = YES; // present only, no reads: the fastest path, what a game takes
        glfwIosAttach((__bridge void *)layer, (__bridge void *)_gameView, (__bridge void *)_keyboard);
    } else {
        // 引擎的 IOS 后端自己建 IOSWindow/CAMetalLayer（0.4.23 裁决：宿主那块 layer 不在屏幕上），
        // 垫片在正式引擎路上从不接线；等待态也不接，免得宿主层和引擎层抢同一块屏幕。
        boot_log(@"启动器优先：不接 GLFW 垫片（引擎自己的 IOSWindow 走自己的路）");
    }

    // 启动即回放既有 ui 日志：上一次会话（含抢救出的 stderr 尾部）直接可见（M1 的规矩）。
    NSString *uiPath = [NSHomeDirectory()
        stringByAppendingPathComponent:@"Documents/port17-ui.log"];
    NSString *prev = [NSString stringWithContentsOfFile:uiPath
                                              encoding:NSUTF8StringEncoding
                                                 error:nil];
    if (prev.length > 32000)
        prev = [prev substringFromIndex:prev.length - 32000];
    if (prev.length > 0) {
        g_text.text = prev;
        NSRange end = { g_text.text.length - 1, 1 };
        [g_text scrollRangeToVisible:end];
    }

    // 前后台：垫片把后台当作窗口消失（fbsize 0x0，引擎当作最小化），回前台再宣布回来。
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    NSOperationQueue *main = [NSOperationQueue mainQueue];
    if (!_engineWaiting) {
        [nc addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:main
                      usingBlock:^(NSNotification *note) { (void)note; glfwIosApplicationEvent(GLFWIOS_WILL_RESIGN_ACTIVE); }];
        [nc addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:main
                      usingBlock:^(NSNotification *note) { (void)note; glfwIosApplicationEvent(GLFWIOS_DID_ENTER_BACKGROUND); }];
        [nc addObserverForName:UIApplicationWillEnterForegroundNotification object:nil queue:main
                      usingBlock:^(NSNotification *note) { (void)note; glfwIosApplicationEvent(GLFWIOS_WILL_ENTER_FOREGROUND); }];
        [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:main
                      usingBlock:^(NSNotification *note) { (void)note; glfwIosApplicationEvent(GLFWIOS_DID_BECOME_ACTIVE); }];
    }

    g_live = self;
    [self refreshCards];
}

- (void)viewDidAppear:(BOOL)animated
{
    [super viewDidAppear:animated];
    boot_log(@"viewDidAppear（启动器）");
    append_log("==== Port17 M2 宿主 ====");
    if (_engineWaiting) {
        // 引擎的 Vulkan 实例可能已在它自己的 didFinishLaunching 里立起来：同一进程再拖一个三角形
        // 去抢 GPU 没有意义（正式引擎路上也从不跑）。等待态只做状态与转交。
        append_log("启动器优先：引擎已就位在等场景，三角形/探针不跑；点「启动游戏」转交");
        return;
    }
    if (!_triangleRan) {
        _triangleRan = YES;
        append_log("Vulkan 三角形自动启动（启动器背后渲染，拖顶点；「日志」看全文）");
        run_on_big_thread(triangle_main);
    }
}

- (void)viewDidLayoutSubviews
{
    [super viewDidLayoutSubviews];
    // 布局定了窗口尺寸才有效：attach 时（viewDidLoad）视图还是零尺寸，旋转/Stage
    // 变化也走这里。垫片自己判断尺寸没变就什么都不做。
    if (!_engineWaiting)
        glfwIosViewResized();
}

- (void)dealloc
{
    if (g_live == self)
        g_live = nil;
}

// ---- 状态卡片刷新：状态仓（上次会话）+ 本次实况 ----

- (void)setDot:(UIView *)dot value:(UILabel *)val
        color:(UIColor *)color text:(NSString *)text
{
    dot.backgroundColor = color ?: UIColor.tertiaryLabelColor;
    val.text = text;
}

- (void)refreshCards
{
    const char *h = NSHomeDirectory().UTF8String;
    char v[448];
    NSFileManager *fm = NSFileManager.defaultManager;

    char gameDir[1024];
    BOOL game = port17_find_game(h, gameDir, sizeof gameDir) == 0;
    BOOL stamped = NO;
    if (game)
        stamped = [fm fileExistsAtPath:
            [NSString stringWithFormat:@"%s/port17-setup.v13.stamp", gameDir]];

    // 1 JIT（本次启动）：竞技场（main() 开头拿，引擎启动前唯一的 JIT 前提）+ 调试器接管（实时）
    NSString *arena = port17_status_get(h, "jit_arena", v, sizeof v) ? @(v) : nil;
    int csdbg = port17_jit26_cs_debugged();
    NSString *jitText = [NSString stringWithFormat:@"竞技场 %@｜调试器%@",
                         arena ?: @"无记录",
                         csdbg == 1 ? @"已接管" : csdbg == 0 ? @"未接管" : @"检测失败"];
    if (_engineWaiting)
        jitText = [jitText stringByAppendingString:@"\n引擎已就位，等「启动游戏」"];
    [self setDot:_cardDots[0] value:_cardValues[0]
           color:[arena hasPrefix:@"granted"] ? UIColor.systemGreenColor : port17_accent()
            text:jitText];

    // 2 游戏文件：本次实况（在不在、改写戳）+ 上次 setup 结果
    NSString *setupLast = port17_status_get(h, "setup_last", v, sizeof v) ? @(v) : nil;
    NSString *setupText = !game ? @"不在（「更新游戏」导入）"
        : stamped ? @"就位·已改写（v13 戳在）"
        : @"就位·未改写（重开 app 自动跑 setup）";
    if (setupLast)
        setupText = [NSString stringWithFormat:@"%@\n上次：%@", setupText, setupLast];
    [self setDot:_cardDots[1] value:_cardValues[1]
           color:stamped ? UIColor.systemGreenColor : game ? port17_accent() : nil
            text:setupText];

    // 3 Mod（已启用）：ModsConfig.xml 的启用列表 + Mods/ 目录对账（引擎前就能读）；上次会话实际加载数对照
    int active = 0, missing = 0;
    NSString *modsText = port17_mods_summary(game ? [NSString stringWithUTF8String:gameDir] : nil,
                                             port17_mods_config_path(), &active, &missing);
    if (port17_status_get(h, "mods_last", v, sizeof v))
        modsText = [modsText stringByAppendingFormat:@"\n上次加载：%@", @(v)];
    UIColor *modsColor = !game ? nil : missing ? port17_accent() : active ? UIColor.systemGreenColor : nil;
    [self setDot:_cardDots[2] value:_cardValues[2] color:modsColor text:modsText];

    // 4 Steam：记住的登录（账号名）；在不在线是游戏里连上之后才知道的事
    NSString *account = port17_steam_account();
    [self setDot:_cardDots[3] value:_cardValues[3]
           color:account ? UIColor.systemGreenColor : nil
            text:account ? [NSString stringWithFormat:@"已记住登录：%@", account]
                         : @"未登录（游戏内 Mod 页登录工坊）"];

    // 5 上次引擎会话：session_last（退而 coreclr_last）+ 上次 JIT 生效模式
    NSString *session = port17_status_get(h, "session_last", v, sizeof v) ? @(v) : nil;
    if (!session && port17_status_get(h, "coreclr_last", v, sizeof v))
        session = [NSString stringWithFormat:@"CoreCLR %@", @(v)];
    NSString *jitLast = port17_status_get(h, "jit_effective", v, sizeof v) ? @(v) : nil;
    NSString *sessionText = session ?: @"无记录";
    if (jitLast)
        sessionText = [NSString stringWithFormat:@"%@\n%@", sessionText, jitLast];
    UIColor *sessionColor = nil;
    if (session) {
        if ([session hasPrefix:@"信号"])
            sessionColor = UIColor.systemRedColor;
        else if ([session containsString:@"rc 0"] || [session containsString:@"退出码 0"])
            sessionColor = UIColor.systemGreenColor;
        else
            sessionColor = port17_accent();
    }
    [self setDot:_cardDots[4] value:_cardValues[4] color:sessionColor text:sessionText];

    // 6 LiveContainer 一键 JIT：本次启动的配置结果（lc_jit）
    NSString *lc = port17_status_get(h, "lc_jit", v, sizeof v) ? @(v) : nil;
    NSString *lcText = @"无记录";
    UIColor *lcColor = nil;
    if ([lc isEqualToString:@"configured"]) {
        lcText = @"已配置，请关闭后从 LC 重新打开";
        lcColor = UIColor.systemGreenColor;
    } else if ([lc isEqualToString:@"already"]) {
        lcText = @"已配置（脚本最新）";
        lcColor = UIColor.systemGreenColor;
    } else if ([lc isEqualToString:@"not_lc"]) {
        lcText = @"非 LiveContainer 环境";
    } else if ([lc hasPrefix:@"failed"]) {
        NSString *reason = lc.length > 7 ? [lc substringFromIndex:7] : @"未知";
        if ([reason isEqualToString:@"write"])
            reason = @"写不了 LCAppInfo.plist";
        else if ([reason isEqualToString:@"no_plist"])
            reason = @"找不到 LCAppInfo.plist";
        else if ([reason isEqualToString:@"no_script"])
            reason = @"读不到随包脚本";
        lcText = [NSString stringWithFormat:@"配置失败：%@", reason];
        lcColor = UIColor.systemRedColor;
    }
    [self setDot:_cardDots[5] value:_cardValues[5] color:lcColor text:lcText];

    // 角标符号按游戏状态换（图标常驻，符号只换语义）
    ((UIImageView *)_badgeDot.subviews.firstObject).image =
        [UIImage systemImageNamed:stamped ? @"checkmark.seal.fill"
                    : game ? @"wrench.and.screwdriver.fill" : @"tray.fill"
             withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:14 weight:UIImageSymbolWeightBold]];
    _badgeDot.backgroundColor = stamped ? UIColor.systemGreenColor : port17_accent();
}

// ---- 诊断动作（原 HostVC 原样迁移）----

+ (BOOL)diagHoldOn
{
    return [NSFileManager.defaultManager
        fileExistsAtPath:port17_diag_hold_path()];
}

// 「启动游戏」：启动器优先后这是正式路——SceneDelegate 把引擎的场景扣到这一下，转交即装载。
// 不在等待态（游戏不在 / 未改写 / 诊断保持 / 无竞技场 / 引擎已跑完）就把原因说清，别让玩家猜。
- (void)engineTapped:(id)sender
{
    (void)sender;
    if (_engineRan || g_engineDone) {
        append_log("引擎已结束；CoreCLR 单实例，本进程不能再跑——上划彻底关闭 app 再打开");
        return;
    }
    if (g_clrSpentBySetup) {
        append_log("本进程的运行时已被 setup 用掉（CoreCLR 单实例）——上划彻底关闭 app 再打开，进启动器点「启动游戏」");
        return;
    }
    if (_engineWaiting && self.startHandler) {
        _engineRan = YES;
        [UIApplication sharedApplication].idleTimerDisabled = YES;
        append_log("启动游戏：场景转交引擎，装载日志进 port17-ui.log（下次落回启动器时「日志」可见）");
        boot_log(@"启动游戏：玩家点了启动，场景转交引擎");
        void (^handOver)(void) = self.startHandler;
        self.startHandler = nil;
        handOver();
        return;
    }
    const char *h = NSHomeDirectory().UTF8String;
    char gameDir[1024];
    if (port17_find_game(h, gameDir, sizeof gameDir) != 0) {
        append_log("启动游戏：游戏不在——点「更新游戏」导入 zip，或 文件 → 我的 iPad → Port17 → Documents/game 放游戏文件夹");
        return;
    }
    if (![NSFileManager.defaultManager fileExistsAtPath:
            [NSString stringWithFormat:@"%s/port17-setup.v13.stamp", gameDir]]) {
        append_log("启动游戏：游戏文件还没改写——重开 app，启动时自动跑 setup（约半分钟，完成后自己退出），再打开进启动器");
        return;
    }
    if ([LauncherVC diagHoldOn]) {
        append_log("启动游戏：诊断保持开着（port17-diag.on）——点「下次正常」后重开 app");
        return;
    }
    char v[64];
    if (!port17_status_get(h, "jit_arena", v, sizeof v) || strcmp(v, "granted") != 0) {
        append_log("启动游戏：本进程没有 JIT 竞技场，引擎起不来——LiveContainer：长按 app → Settings → Launch with JIT；"
                   "SideStore：StikDebug + rw17-jit26.js 拉起（「JIT 脚本」）。普通启动只能停在启动器");
        return;
    }
    append_log("启动游戏：本进程没在引擎等待态（引擎没随 app 起来）——重开 app；若仍如此，看「日志」里 main 的启动判定");
}

// 画面交接：on=YES 揭幕（覆盖层整体翻走、触点直达游戏），on=NO 切回启动器。
- (void)setGameScreen:(BOOL)on
{
    _gameScreenOn = on;
    for (UIView *v in _chrome)
        v.hidden = on;
    // 软键盘桥的隐形输入条（120×30，alpha 0.01 恰好在 hit-test 边界内）平时无感，
    // 游戏画面时正好压住左上角——彻底摘掉（alpha 0 不参与 hit-test；becomeFirstResponder
    // 不受可见性影响，glfwAndroidShowKeyboard 照常工作），回启动器再放回。
    _keyboard.alpha = on ? 0.0 : 0.01;
    g_text.hidden = YES; // 揭幕收日志；切回启动器后「日志」按钮随时再看
    UIButtonConfiguration *c = _revealBtn.configuration;
    c.title = on ? @"启动器" : @"画面";
    _revealBtn.configuration = c;
    boot_log(on ? @"画面交接：启动器覆盖层已翻走（触点直达游戏）"
                : @"切回启动器（引擎继续在后台跑）");
}

- (void)revealTapped
{
    [self setGameScreen:!_gameScreenOn];
}

- (void)triangleTapped:(id)sender
{
    (void)sender;
    if ([self refuseWhileEngineWaits:@"三角形"])
        return;
    if (!_triangleRan) {
        _triangleRan = YES;
        run_on_big_thread(triangle_main);
    } else {
        append_log("三角形已在跑（一个实例；重启 app 再来一次）");
    }
}

- (void)diagTapped:(UIButton *)sender
{
    NSString *flag = port17_diag_hold_path();
    NSFileManager *fm = NSFileManager.defaultManager;
    if ([fm fileExistsAtPath:flag]) {
        [fm removeItemAtPath:flag error:nil];
        boot_log(@"诊断保持已关——下次启动进启动器，点「启动游戏」进引擎");
        [sender setTitle:@"下次诊断" forState:UIControlStateNormal];
    } else {
        [fm createFileAtPath:flag
                    contents:[@"on" dataUsingEncoding:NSUTF8StringEncoding]
                  attributes:nil];
        boot_log(@"诊断保持已开——下次启动不拉引擎、不跑 setup，直接这个界面（再点一次恢复）");
        [sender setTitle:@"下次正常" forState:UIControlStateNormal];
    }
}

// 引擎在等场景时这些动作都不能做：CoreCLR 已被引擎占着（探针）、宿主没接垫片（三角形/键盘/音频）、
// 换游戏要在引擎没起来的进程里做（更新/导出）。出路是「下次诊断」。
- (BOOL)refuseWhileEngineWaits:(NSString *)what
{
    if (!_engineWaiting)
        return NO;
    append_log([NSString stringWithFormat:
        @"%@：引擎已就位在等「启动游戏」，这一步现在不做——要导入/导出/诊断，点「下次诊断」后重开 app", what].UTF8String);
    return YES;
}

- (void)importTapped:(id)sender
{
    (void)sender;
    if ([self refuseWhileEngineWaits:@"更新游戏"])
        return;
    // 经典初始化器（iOS 8 起就有，SDK 各代可见；新的 forOpeningContentTypes 家族在
    // CI 的 SDK 下两代形态都报 no visible @interface）。Import 模式 = 系统把文件拷进
    // 我们的 tmp 再交 URL——天然的拷贝语义，安全域包装都省。
    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc] initWithDocumentTypes:@[UTTypeZIP.identifier]
                                                                inMode:UIDocumentPickerModeImport];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
    didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls
{
    (void)controller;
    if (urls.count == 0)
        return;
    NSURL *src = urls[0];
    NSString *dest = [NSHomeDirectory()
        stringByAppendingPathComponent:@"Documents/port17-game.zip"];
    NSFileManager *fm = NSFileManager.defaultManager;
    // iCloud/别的 app 沙盒来的 URL 带 security scope：拷贝期间要持着访问权（本地
    // 文件时这是无害的 no-op）。
    BOOL scoped = [src startAccessingSecurityScopedResource];
    [fm removeItemAtPath:dest error:nil]; // 旧的一份先清（copy 不覆盖已存在的目标；上次装失败的残件也一并清）
    NSError *err = nil;
    BOOL copied = [fm copyItemAtURL:src toURL:[NSURL fileURLWithPath:dest] error:&err];
    if (scoped)
        [src stopAccessingSecurityScopedResource];
    if (!copied) {
        boot_log([NSString stringWithFormat:@"导入：拷到 port17-game.zip 失败（%@）",
                  err.localizedDescription]);
        return;
    }
    unsigned long long size = [[fm attributesOfItemAtPath:dest error:nil] fileSize];
    boot_log([NSString stringWithFormat:@"导入：%@ 已就位（%.2f GB），开始安装…",
              urls[0].lastPathComponent, size / 1073741824.0]);
    g_text.hidden = NO; // 看得见安装进度（每 500 项一行）
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        int rc = port17_install_game_zip(NSHomeDirectory().UTF8String);
        dispatch_async(dispatch_get_main_queue(), ^{
            boot_log(rc == 0
                ? @"✅ 游戏就位——彻底关闭 app（上划划掉）再打开：第一次会自动跑 setup"
                   @"（改写游戏文件）并自己退出，再打开进启动器，点「启动游戏」进引擎"
                : [NSString stringWithFormat:@"❌ 安装失败（返回 %d，原因在上面日志里）——换一份 zip 再试", rc]);
            [g_live refreshCards];
        });
    });
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller
{
    (void)controller;
    boot_log(@"导入：取消了（没选文件）");
}

// 「JIT 脚本」：把随包的 rw17-jit26.js 交给 StikDebug（分享面板里选 StikDebug 即导入；也可存储到
// 文件 / 隔空投送）。优先分享 Documents/stikdebug/ 的副本（文件 app 可见的那份），同步没成时退回 bundle 原件。
// LiveContainer 用户不需要这一步：LC 一键 JIT 已把脚本 base64 写进 LCAppInfo.plist。
- (void)jitScriptTapped:(UIButton *)sender
{
    NSString *name = @"rw17-jit26.js";
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:
                      [NSString stringWithFormat:@"Documents/stikdebug/%@", name]];
    if (![NSFileManager.defaultManager fileExistsAtPath:path])
        path = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:
                [NSString stringWithFormat:@"stikdebug/%@", name]];
    if (![NSFileManager.defaultManager fileExistsAtPath:path]) {
        boot_log(@"JIT 脚本：包里没有 rw17-jit26.js——这包出错了（build-ipa.sh 6.08）");
        return;
    }
    boot_log(@"JIT 脚本：分享 rw17-jit26.js——分享面板里选 StikDebug 导入，或存储到文件；"
             "LiveContainer 用户可跳过（LC 一键 JIT 已自动配置）");
    UIActivityViewController *act =
        [[UIActivityViewController alloc] initWithActivityItems:@[[NSURL fileURLWithPath:path]]
                                           applicationActivities:nil];
    act.popoverPresentationController.sourceView = sender; // iPad 必须：分享面板要锚点
    act.popoverPresentationController.sourceRect = sender.bounds;
    [self presentViewController:act animated:YES completion:nil];
}

- (void)exportTapped:(UIButton *)sender
{
    if ([self refuseWhileEngineWaits:@"导出"])
        return;
    NSString *home = NSHomeDirectory();
    boot_log(@"导出：打包 Documents/AppData（存档+偏好）为 port17-saves-backup.zip …");
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        char zipPath[1024], srcDir[1024];
        snprintf(zipPath, sizeof zipPath, "%s/Documents/port17-saves-backup.zip",
                 home.UTF8String);
        snprintf(srcDir, sizeof srcDir, "%s/Documents/AppData", home.UTF8String);
        int n = port17_zip_tree(srcDir, zipPath);
        // C 数组进不了 block 的捕获（按值拷数组禁止）——先落到对象再带进去。
        NSString *zipNS = [NSString stringWithUTF8String:zipPath];
        dispatch_async(dispatch_get_main_queue(), ^{
            NSMutableArray<NSURL *> *items = [NSMutableArray array];
            if (n >= 0) {
                boot_log([NSString stringWithFormat:@"导出：AppData 打包完成（%d 个文件）——分享面板里可「存储到文件」或隔空投送", n]);
                [items addObject:[NSURL fileURLWithPath:zipNS]];
            } else {
                boot_log(n == -20
                    ? @"导出：Documents/AppData 不在（还没有存档？）——只分享日志"
                    : [NSString stringWithFormat:@"导出：AppData 打包失败（%d）——只分享日志", n]);
            }
            NSURL *logURL = [NSURL fileURLWithPath:
                [home stringByAppendingPathComponent:@"Documents/port17-ui.log"]];
            if ([NSFileManager.defaultManager fileExistsAtPath:logURL.path])
                [items addObject:logURL];
            // 0.4.43：创意工坊的流水（登录、下载的结果）一并带走；stderr 那份只留最后一次运行。
            NSURL *workshopURL = [NSURL fileURLWithPath:
                [home stringByAppendingPathComponent:@"Documents/port17-workshop.log"]];
            if ([NSFileManager.defaultManager fileExistsAtPath:workshopURL.path])
                [items addObject:workshopURL];
            if (items.count == 0) {
                boot_log(@"导出：日志和 AppData 都不在——没有可导出的");
                return;
            }
            UIActivityViewController *act =
                [[UIActivityViewController alloc] initWithActivityItems:items
                                                    applicationActivities:nil];
            act.popoverPresentationController.sourceView = sender; // iPad 必须：分享面板要锚点
            act.popoverPresentationController.sourceRect = sender.bounds;
            [self presentViewController:act animated:YES completion:nil];
        });
    });
}

- (void)probeTapped:(id)sender
{
    if ([self refuseWhileEngineWaits:@".NET 探针"])
        return;
    (void)sender;
    if (_probeRan) {
        // CoreCLR 单实例：进程内二次 coreclr_initialize 会 0x80131022（M1 的已知债）。
        append_log("探针已跑过一次；CoreCLR 单实例，重启 app 才能再跑");
        return;
    }
    _probeRan = YES;
    run_probe_thread();
}

- (void)logTapped:(id)sender
{
    (void)sender;
    g_text.hidden = !g_text.hidden;
    if (!g_text.hidden) {
        NSRange end = { g_text.text.length - 1, 1 };
        [g_text scrollRangeToVisible:end];
    }
}

- (void)keyboardTapped:(id)sender
{
    if ([self refuseWhileEngineWaits:@"键盘"])
        return;
    (void)sender;
    // 直接走垫片的软键盘入口（引擎将来的同一条路）。
    glfwAndroidShowKeyboard(_keyboard.isFirstResponder ? 0 : 1);
}

- (void)audioTapped:(id)sender
{
    if ([self refuseWhileEngineWaits:@"音频"])
        return;
    (void)sender;
    // waylithaudio 的 CoreAudio 自检（引擎的 wa_* API 面；结束后可再跑）。
    append_log("音频自检启动（waylithaudio / CoreAudio）");
    run_on_big_thread(audio_test);
}

- (void)libsTapped:(id)sender
{
    if ([self refuseWhileEngineWaits:@"库"])
        return;
    (void)sender;
    // 全部引擎 dylib 的装载自检（install_name/依赖链在设备上是否成立）。
    run_on_big_thread(libs_check);
}

@end
