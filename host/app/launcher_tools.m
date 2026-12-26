// 工具页：导入游戏资源（选 zip）/ 导出存档与日志 / 日志页 / JIT 脚本 / 语言 / 两个开关（启动器优先、下次启动进诊断）。
// 小件与日志地基在 launcher.m。
#import "launcher_internal.h"
#import "unzip.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

// ---- 日志页：本轮 port17-ui.log 的全文（每 0.7 秒刷一次），可分享 ----

@interface LauncherLogVC : UIViewController
@property (strong, nonatomic) UITextView *textView;
@property (strong, nonatomic) NSTimer *timer;
@end

@implementation LauncherLogVC

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.title = P17L(@"日志", @"Logs");
    self.view.backgroundColor = UIColor.blackColor;
    _textView = [UITextView new];
    _textView.editable = NO;
    _textView.selectable = YES;
    _textView.backgroundColor = UIColor.blackColor;
    _textView.textColor = [UIColor colorWithWhite:0.92 alpha:1];
    _textView.font = [UIFont fontWithName:@"Menlo" size:11];
    _textView.alwaysBounceVertical = YES;
    _textView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_textView];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [_textView.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [_textView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_textView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_textView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];
    UIBarButtonItem *share = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAction
                                                                           target:self action:@selector(shareTapped)];
    UIBarButtonItem *close = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemClose
                                                                           target:self action:@selector(closeTapped)];
    self.navigationItem.rightBarButtonItems = @[share, close];
    [self refreshText];
}

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    [self refreshText];
    _timer = [NSTimer scheduledTimerWithTimeInterval:0.7 target:self selector:@selector(refreshText) userInfo:nil repeats:YES];
}

- (void)viewWillDisappear:(BOOL)animated
{
    [super viewWillDisappear:animated];
    [_timer invalidate];
    _timer = nil;
}

- (void)refreshText
{
    NSString *text = launcher_log_text();
    if ([text isEqualToString:_textView.text])
        return;
    _textView.text = text;
    if (text.length > 0) {
        NSRange end = { text.length - 1, 1 };
        [_textView scrollRangeToVisible:end];
    }
}

- (void)shareTapped
{
    NSURL *url = [NSURL fileURLWithPath:[port17_home() stringByAppendingPathComponent:@"Documents/port17-ui.log"]];
    UIActivityViewController *act = [[UIActivityViewController alloc] initWithActivityItems:@[url]
                                                                      applicationActivities:nil];
    act.popoverPresentationController.sourceView = self.view;
    [self presentViewController:act animated:YES completion:nil];
}

- (void)closeTapped
{
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end

// 一段长文本给人看（自动排序的报告、下载报告）：只读、可选、带关闭与分享。
@interface LauncherTextVC : UIViewController
@property (copy, nonatomic) NSString *shownText;
@end

@implementation LauncherTextVC

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.blackColor;
    UITextView *textView = [UITextView new];
    textView.editable = NO;
    textView.selectable = YES;
    textView.backgroundColor = UIColor.blackColor;
    textView.textColor = [UIColor colorWithWhite:0.92 alpha:1];
    textView.font = [UIFont systemFontOfSize:13];
    textView.text = _shownText;
    textView.alwaysBounceVertical = YES;
    textView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:textView];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [textView.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [textView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [textView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [textView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];
    UIBarButtonItem *close = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemClose
                                                                           target:self action:@selector(closeTapped)];
    self.navigationItem.rightBarButtonItems = @[close];
}

- (void)closeTapped
{
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end

void launcher_show_text(UIViewController *vc, NSString *title, NSString *text)
{
    LauncherTextVC *page = [[LauncherTextVC alloc] init];
    page.title = title;
    page.shownText = text ?: @"";
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:page];
    nav.modalPresentationStyle = UIModalPresentationFullScreen;
    nav.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    [vc presentViewController:nav animated:YES completion:nil];
}

// ---- 工具页 ----

@interface LauncherToolsPageVC : UIViewController <UIDocumentPickerDelegate>
@property (weak, nonatomic) LauncherVC *root;
@property (strong, nonatomic) UISwitch *launcherFirst;
@property (strong, nonatomic) UISwitch *diag;
@property (strong, nonatomic) UILabel *about;
@end

// 一行开关：标题 + 说明 + 开关，装进玻璃卡。
UIView *launcher_switch_row(NSString *title, NSString *detail, UIControl *control)
{
    UILabel *t = launcher_label(15, UIFontWeightSemibold, UIColor.labelColor);
    t.text = title;
    UILabel *d = launcher_label(12, UIFontWeightRegular, UIColor.secondaryLabelColor);
    d.text = detail;
    UIStackView *text = launcher_stack(@[t, d], UILayoutConstraintAxisVertical, 2);
    [text setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [control setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [control setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    UIStackView *row = launcher_stack(@[text, control], UILayoutConstraintAxisHorizontal, 12);
    row.alignment = UIStackViewAlignmentCenter;
    return launcher_card(row);
}

UIViewController *launcher_make_tools_page(LauncherVC *root)
{
    LauncherToolsPageVC *page = [[LauncherToolsPageVC alloc] init];
    page.root = root;
    return page;
}

@implementation LauncherToolsPageVC

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;
    __weak LauncherToolsPageVC *ws = self;

    UILabel *section = launcher_label(13, UIFontWeightSemibold, UIColor.secondaryLabelColor);
    section.text = P17L(@"游戏与数据", @"Game and data");

    UIButton *importBtn = launcher_button(P17L(@"导入游戏资源", @"Import game resources"), NO, ^(UIButton *b) { [ws importTapped:b]; });
    UIButton *exportBtn = launcher_button(P17L(@"导出存档与日志", @"Export saves and logs"), NO, ^(UIButton *b) { [ws exportTapped:b]; });
    UIButton *logBtn = launcher_button(P17L(@"查看日志", @"View logs"), NO, ^(UIButton *b) { [ws logTapped:b]; });
    UIButton *jitBtn = launcher_button(P17L(@"JIT 脚本", @"JIT script"), NO, ^(UIButton *b) { [ws jitScriptTapped:b]; });
    UIStackView *buttons1 = launcher_stack(@[importBtn, exportBtn], UILayoutConstraintAxisHorizontal, 8);
    UIStackView *buttons2 = launcher_stack(@[logBtn, jitBtn], UILayoutConstraintAxisHorizontal, 8);
    buttons1.distribution = UIStackViewDistributionFillEqually;
    buttons2.distribution = UIStackViewDistributionFillEqually;

    _launcherFirst = [UISwitch new];
    [_launcherFirst addTarget:self action:@selector(launcherFirstChanged:) forControlEvents:UIControlEventValueChanged];
    _diag = [UISwitch new];
    [_diag addTarget:self action:@selector(diagChanged:) forControlEvents:UIControlEventValueChanged];
    UISegmentedControl *language = [[UISegmentedControl alloc] initWithItems:@[P17L(@"中文", @"中文"), @"English"]];
    language.selectedSegmentIndex = [launcher_language_code() isEqualToString:@"en"] ? 1 : 0;
    [language addTarget:self action:@selector(languageChanged:) forControlEvents:UIControlEventValueChanged];
    UIView *languageRow = launcher_switch_row(P17L(@"语言", @"Language"),
        P17L(@"启动器、Mod 页、创意工坊页和提示使用这里选择的语言。", @"Use the selected language for the launcher, mods, Workshop pages and prompts."), language);
    UIView *firstRow = launcher_switch_row(P17L(@"启动器优先", @"Launcher first"),
        P17L(@"开：打开 app 先到启动器。关：下次启动直接进游戏（启动器出问题时的退路）。",
             @"On: opening the app goes to the launcher first. Off: the next launch goes straight into the game (fallback if the launcher has problems)."),
        _launcherFirst);
    UIView *diagRow = launcher_switch_row(P17L(@"下次启动进诊断", @"Start diagnostics next launch"),
        P17L(@"开：下次启动不拉引擎、不跑 setup，直接到启动器（反复导入 / 导出用）。",
             @"On: the next launch skips the engine and setup and opens the launcher (useful when repeatedly importing / exporting)."),
        _diag);

    _about = launcher_label(12, UIFontWeightRegular, UIColor.tertiaryLabelColor);

    UIStackView *col = launcher_stack(@[section, buttons1, buttons2, languageRow, firstRow, diagRow, _about], UILayoutConstraintAxisVertical, 12);
    launcher_page_scroll(self, col, 620);
}

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    __weak LauncherToolsPageVC *ws = self;
    launcher_open_import_request = ^{ [ws importTapped:nil]; };
    _launcherFirst.on = ![NSFileManager.defaultManager fileExistsAtPath:port17_engine_first_path()];
    _diag.on = [NSFileManager.defaultManager fileExistsAtPath:port17_diag_hold_path()];
    _about.text = [NSString stringWithFormat:
        P17L(@"Port17 v%@（%@）\n游戏目录：%@\nMod 配置：%@",
             @"Port17 v%@ (%@)\nGame folder: %@\nMod config: %@"),
        [NSBundle mainBundle].infoDictionary[@"CFBundleShortVersionString"] ?: @"?",
        [NSBundle mainBundle].bundleIdentifier,
        port17_game_dir() ?: P17L(@"（不在）", @"(missing)"),
        port17_mods_config_path() ?: P17L(@"（还没有 ModsConfig.xml，第一次进游戏后生成）",
                                          @"(no ModsConfig.xml yet; generated after first game launch)")];
}

- (void)viewWillDisappear:(BOOL)animated
{
    [super viewWillDisappear:animated];
    launcher_open_import_request = nil;
}

- (void)launcherFirstChanged:(UISwitch *)sw
{
    NSString *flag = port17_engine_first_path();
    NSFileManager *fm = NSFileManager.defaultManager;
    if (sw.on) {
        [fm removeItemAtPath:flag error:nil];
        boot_log(@"启动器优先：开——下次启动先到启动器");
    } else {
        [fm createFileAtPath:flag contents:[@"on" dataUsingEncoding:NSUTF8StringEncoding] attributes:nil];
        boot_log(@"启动器优先：关——下次启动直接进游戏（Documents/port17-engine-first.on）");
    }
}

- (void)languageChanged:(UISegmentedControl *)control
{
    launcher_set_language(control.selectedSegmentIndex == 1 ? @"en" : @"zh");
}

- (void)diagChanged:(UISwitch *)sw
{
    NSString *flag = port17_diag_hold_path();
    NSFileManager *fm = NSFileManager.defaultManager;
    if (sw.on) {
        [fm createFileAtPath:flag contents:[@"on" dataUsingEncoding:NSUTF8StringEncoding] attributes:nil];
        boot_log(@"诊断保持已开——下次启动不拉引擎、不跑 setup，直接到启动器");
    } else {
        [fm removeItemAtPath:flag error:nil];
        boot_log(@"诊断保持已关——下次启动进启动器，点「启动游戏」进引擎");
    }
}

// 引擎在等场景时「导入游戏资源」不做：换游戏要在引擎没起来的进程里做（引擎已在内存里）。导出只读文件，照常。
- (void)importTapped:(UIButton *)sender
{
    if (self.root.engineWaiting) {
        append_log("导入游戏资源：引擎已就位在等「启动游戏」，这一步现在不做——要换游戏，上划彻底关闭 app 后再打开时先不点启动，"
                   "或在「工具」页开「下次启动进诊断」后重开 app");
        launcher_alert(self, P17L(@"现在不能导入游戏资源", @"Cannot import game resources now"),
                       P17L(@"引擎已经在内存里等「启动游戏」，换游戏要先彻底关闭 app。想反复导入 / 导出，把「下次启动进诊断」打开后重开 app。",
                            @"The engine is already in memory waiting for Start game. Fully close the app before changing the game. To import / export repeatedly, turn on Start diagnostics next launch and reopen."));
        return;
    }
    if (sender == nil && self.presentedViewController != nil)
        return;
    // 经典初始化器（iOS 8 起就有，SDK 各代可见）。Import 模式 = 系统把文件拷进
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
    NSString *dest = [port17_docs_dir() stringByAppendingPathComponent:@"port17-game.zip"];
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
        boot_log([NSString stringWithFormat:@"导入：拷到 port17-game.zip 失败（%@）", err.localizedDescription]);
        return;
    }
    unsigned long long size = [[fm attributesOfItemAtPath:dest error:nil] fileSize];
    boot_log([NSString stringWithFormat:@"导入：%@ 已就位（%.2f GB），开始安装…",
              urls[0].lastPathComponent, size / 1073741824.0]);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        int rc = port17_install_game_zip(port17_home().UTF8String);
        dispatch_async(dispatch_get_main_queue(), ^{
            boot_log(rc == 0
                ? @"✅ 游戏就位——彻底关闭 app（上划划掉）再打开：第一次会自动跑 setup"
                   @"（改写游戏文件）并自己退出，再打开进启动器，点「启动游戏」进引擎"
                : [NSString stringWithFormat:@"❌ 安装失败（返回 %d，原因在「查看日志」里）——换一份 zip 再试", rc]);
            launcher_home_refresh();
        });
    });
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller
{
    (void)controller;
    boot_log(@"导入：取消了（没选文件）");
}

// 「JIT 脚本」：把随包的 rw17-jit26.js 交给 StikDebug（分享面板里选 StikDebug 即导入；也可存储到
// 文件 / 隔空投送）。优先分享 Documents/stikdebug/ 的副本，同步没成时退回 bundle 原件。
// LiveContainer 用户不需要这一步：LC 一键 JIT 已把脚本 base64 写进 LCAppInfo.plist。
- (void)jitScriptTapped:(UIButton *)sender
{
    NSString *name = @"rw17-jit26.js";
    NSString *path = [port17_docs_dir() stringByAppendingPathComponent:
                      [NSString stringWithFormat:@"stikdebug/%@", name]];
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
    NSString *home = port17_home();
    boot_log(@"导出：打包 Documents/AppData（存档+偏好）为 port17-saves-backup.zip …");
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        char zipPath[1024], srcDir[1024];
        snprintf(zipPath, sizeof zipPath, "%s/Documents/port17-saves-backup.zip", home.UTF8String);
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
            // 创意工坊的流水（登录、下载的结果）一并带走；stderr 那份只留最后一次运行。
            NSURL *workshopURL = [NSURL fileURLWithPath:
                [home stringByAppendingPathComponent:@"Documents/port17-workshop.log"]];
            if ([NSFileManager.defaultManager fileExistsAtPath:workshopURL.path])
                [items addObject:workshopURL];
            NSURL *invalidReplyURL = [NSURL fileURLWithPath:
                [home stringByAppendingPathComponent:@"Documents/port17-bridge-invalid.json"]];
            if ([NSFileManager.defaultManager fileExistsAtPath:invalidReplyURL.path])
                [items addObject:invalidReplyURL];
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

- (void)logTapped:(UIButton *)sender
{
    (void)sender;
    LauncherLogVC *logVC = [[LauncherLogVC alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:logVC];
    nav.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:nav animated:YES completion:nil];
}

@end
