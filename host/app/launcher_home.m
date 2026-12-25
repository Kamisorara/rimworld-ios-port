// 启动器的容器（头部：图标 / 角标 / 标题 / 页签 + 页面区）与启动页（状态卡片 + 「启动游戏」+ 页面入口）。
// 小件与日志地基在 launcher.m；其余页面在 launcher_mods.m / launcher_steam.m / launcher_tools.m。
#import "launcher_internal.h"
#import "host.h"
#import "status.h"
#import "jit26.h"
#import <QuartzCore/QuartzCore.h>
#include <string.h>

// ---- 容器 ----

@interface LauncherVC ()
@property (strong, nonatomic) NSArray<UIViewController *> *pages;
@property (strong, nonatomic) UIViewController *current;
@property (strong, nonatomic) UIView *content;
@property (strong, nonatomic) UISegmentedControl *tabs;
@property (strong, nonatomic) UIView *badgeDot;
@property (strong, nonatomic) UIImageView *badgeSymbol;
@property (strong, nonatomic) UILabel *subtitleLabel;
@end

@implementation LauncherVC

- (NSArray<UIViewController *> *)pages
{
    if (_pages == nil)
        _pages = @[launcher_make_home_page(self), launcher_make_mods_page(self),
                   launcher_make_steam_page(self), launcher_make_tools_page(self)];
    return _pages;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    boot_log(@"viewDidLoad（启动器）");
    launcher_sync_stikdebug_scripts(); // 随包 StikDebug 脚本 → Documents/stikdebug/
    self.view.backgroundColor = UIColor.blackColor;
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;

    // ---- 氛围底：App 图标放大铺满 + 强模糊压暗（只给颜色不抢内容）----
    UIImage *icon = [UIImage imageNamed:@"AppIcon60x60@3x"] ?: [UIImage imageNamed:@"AppIcon60x60@2x"];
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

    // ---- 头部：圆角图标 + 状态角标 + 标题/版本 + 页签 ----
    UIImageView *iconView = [[UIImageView alloc] initWithImage:icon];
    iconView.translatesAutoresizingMaskIntoConstraints = NO;
    iconView.contentMode = UIViewContentModeScaleAspectFill;
    iconView.layer.cornerRadius = 18;
    iconView.layer.cornerCurve = kCACornerCurveContinuous;
    iconView.layer.masksToBounds = YES;
    UIView *iconBox = [UIView new];
    iconBox.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:iconBox];
    [iconBox addSubview:iconView];
    _badgeDot = [UIView new];
    _badgeDot.translatesAutoresizingMaskIntoConstraints = NO;
    _badgeDot.backgroundColor = port17_accent();
    _badgeDot.layer.cornerRadius = 13;
    _badgeDot.layer.borderWidth = 2;
    _badgeDot.layer.borderColor = [UIColor colorWithWhite:0.08 alpha:1].CGColor;
    _badgeSymbol = [[UIImageView alloc] initWithImage:
        [UIImage systemImageNamed:@"tray.fill" withConfiguration:
            [UIImageSymbolConfiguration configurationWithPointSize:12 weight:UIImageSymbolWeightBold]]];
    _badgeSymbol.translatesAutoresizingMaskIntoConstraints = NO;
    _badgeSymbol.tintColor = UIColor.whiteColor;
    [_badgeDot addSubview:_badgeSymbol];
    [iconBox addSubview:_badgeDot];
    UILabel *title = launcher_label(20, UIFontWeightBold, UIColor.labelColor);
    title.text = @"Port17";
    title.numberOfLines = 1;
    UILabel *subtitle = launcher_label(12, UIFontWeightRegular, UIColor.secondaryLabelColor);
    subtitle.numberOfLines = 1;
    _subtitleLabel = subtitle;
    subtitle.text = [NSString stringWithFormat:P17L(@"v%@ · 启动器", @"v%@ · Launcher"),
        [NSBundle mainBundle].infoDictionary[@"CFBundleShortVersionString"] ?: @"?"];
    UIStackView *textColumn = launcher_stack(@[title, subtitle], UILayoutConstraintAxisVertical, 0);
    [self.view addSubview:textColumn];
    _tabs = [[UISegmentedControl alloc] initWithItems:@[P17L(@"启动", @"Start"), P17L(@"Mod", @"Mods"),
                                                       P17L(@"创意工坊", @"Workshop"), P17L(@"工具", @"Tools")]];
    _tabs.selectedSegmentIndex = 0;
    [_tabs addTarget:self action:@selector(tabChanged) forControlEvents:UIControlEventValueChanged];
    _tabs.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_tabs];
    _content = [UIView new];
    _content.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_content];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [backdrop.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [backdrop.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [backdrop.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [backdrop.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [backdropBlur.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [backdropBlur.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [backdropBlur.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [backdropBlur.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [iconBox.topAnchor constraintEqualToAnchor:safe.topAnchor constant:10],
        [iconBox.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:24],
        [iconBox.widthAnchor constraintEqualToConstant:60],
        [iconBox.heightAnchor constraintEqualToConstant:60],
        [iconView.topAnchor constraintEqualToAnchor:iconBox.topAnchor],
        [iconView.leadingAnchor constraintEqualToAnchor:iconBox.leadingAnchor],
        [iconView.trailingAnchor constraintEqualToAnchor:iconBox.trailingAnchor],
        [iconView.bottomAnchor constraintEqualToAnchor:iconBox.bottomAnchor],
        [_badgeDot.centerXAnchor constraintEqualToAnchor:iconBox.trailingAnchor constant:-4],
        [_badgeDot.centerYAnchor constraintEqualToAnchor:iconBox.bottomAnchor constant:-4],
        [_badgeDot.widthAnchor constraintEqualToConstant:26],
        [_badgeDot.heightAnchor constraintEqualToConstant:26],
        [_badgeSymbol.centerXAnchor constraintEqualToAnchor:_badgeDot.centerXAnchor],
        [_badgeSymbol.centerYAnchor constraintEqualToAnchor:_badgeDot.centerYAnchor],
        [textColumn.leadingAnchor constraintEqualToAnchor:iconBox.trailingAnchor constant:14],
        [textColumn.centerYAnchor constraintEqualToAnchor:iconBox.centerYAnchor],
        [_tabs.leadingAnchor constraintGreaterThanOrEqualToAnchor:textColumn.trailingAnchor constant:16],
        [_tabs.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-24],
        [_tabs.centerYAnchor constraintEqualToAnchor:iconBox.centerYAnchor],
        [_content.topAnchor constraintEqualToAnchor:iconBox.bottomAnchor constant:12],
        [_content.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_content.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_content.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];
    [self refreshBadge];
    [self showPage:0];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(languageChanged)
                                               name:@"Port17LauncherLanguageChanged" object:nil];
}

- (void)dealloc
{
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)updateLanguageControls
{
    [_tabs setTitle:P17L(@"启动", @"Start") forSegmentAtIndex:0];
    [_tabs setTitle:P17L(@"Mod", @"Mods") forSegmentAtIndex:1];
    [_tabs setTitle:P17L(@"创意工坊", @"Workshop") forSegmentAtIndex:2];
    [_tabs setTitle:P17L(@"工具", @"Tools") forSegmentAtIndex:3];
    _subtitleLabel.text = [NSString stringWithFormat:P17L(@"v%@ · 启动器", @"v%@ · Launcher"),
        [NSBundle mainBundle].infoDictionary[@"CFBundleShortVersionString"] ?: @"?"];
}

- (void)languageChanged
{
    dispatch_async(dispatch_get_main_queue(), ^{
        [self rebuildPagesForLanguage];
    });
}

- (void)rebuildPagesForLanguage
{
    NSUInteger wanted = _tabs.selectedSegmentIndex;
    [self updateLanguageControls];
    if (_current != nil) {
        [_current beginAppearanceTransition:NO animated:NO];
        [_current willMoveToParentViewController:nil];
        [_current.view removeFromSuperview];
        [_current removeFromParentViewController];
        [_current endAppearanceTransition];
        _current = nil;
    }
    _pages = nil; // 下一次访问按当前语言重建四页
    [self showPage:wanted];
}

- (void)viewDidAppear:(BOOL)animated
{
    [super viewDidAppear:animated];
    boot_log(@"viewDidAppear（启动器）");
}

- (void)tabChanged
{
    [self showPage:(NSUInteger)_tabs.selectedSegmentIndex];
}

- (NSUInteger)currentPage
{
    return (NSUInteger)_tabs.selectedSegmentIndex;
}

// 换页：子控制器的收纳。appearance 回调按容器的规矩自己发，页面的 viewWillAppear / viewDidDisappear 照常到。
- (void)showPage:(NSUInteger)index
{
    UIViewController *next = self.pages[index];
    if (next == _current)
        return;
    if (_current != nil) {
        [_current beginAppearanceTransition:NO animated:NO];
        [_current willMoveToParentViewController:nil];
        [_current.view removeFromSuperview];
        [_current removeFromParentViewController];
        [_current endAppearanceTransition];
    }
    _current = next;
    [next beginAppearanceTransition:YES animated:NO];
    [self addChildViewController:next];
    next.view.translatesAutoresizingMaskIntoConstraints = NO;
    [_content addSubview:next.view];
    [NSLayoutConstraint activateConstraints:@[
        [next.view.topAnchor constraintEqualToAnchor:_content.topAnchor],
        [next.view.leadingAnchor constraintEqualToAnchor:_content.leadingAnchor],
        [next.view.trailingAnchor constraintEqualToAnchor:_content.trailingAnchor],
        [next.view.bottomAnchor constraintEqualToAnchor:_content.bottomAnchor],
    ]];
    [next didMoveToParentViewController:self];
    [next endAppearanceTransition];
    if (_tabs.selectedSegmentIndex != (NSInteger)index)
        _tabs.selectedSegmentIndex = (NSInteger)index;
}

// 图标角标：按游戏状态换符号与颜色。
- (void)refreshBadge
{
    NSString *gameDir = port17_game_dir();
    BOOL stamped = gameDir != nil && [NSFileManager.defaultManager fileExistsAtPath:
        [gameDir stringByAppendingPathComponent:@"port17-setup.v13.stamp"]];
    _badgeSymbol.image = [UIImage systemImageNamed:stamped ? @"checkmark.seal.fill"
                                : gameDir ? @"wrench.and.screwdriver.fill" : @"tray.fill"
                     withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:12 weight:UIImageSymbolWeightBold]];
    _badgeDot.backgroundColor = stamped ? UIColor.systemGreenColor : port17_accent();
}

// 「启动游戏」：启动器优先后这是正式路——场景扣到这一下才转交。
// 不在等待态（游戏不在 / 未改写 / 诊断保持 / 无竞技场 / 引擎已跑完）就把原因说清，别让玩家猜。
- (void)startGame:(UIButton *)sender
{
    (void)sender;
    if (launcher_engine_done()) {
        append_log("启动游戏：引擎已经跑完——本进程的运行时用掉了，上划彻底关闭 app 再打开");
        launcher_alert(self, P17L(@"引擎已经跑过", @"The engine already ran"),
            P17L(@"本进程的运行时已经用掉。上划彻底关闭 app 再打开，进启动器点「启动游戏」。",
                 @"This process's runtime has already been used. Fully close the app, reopen it, then tap Start game in the launcher."));
        return;
    }
    if (launcher_clr_spent_by_setup()) {
        append_log("启动游戏：本进程的运行时已被 setup 用掉——上划彻底关闭 app 再打开");
        launcher_alert(self, P17L(@"刚跑完游戏文件改写", @"Game files were just rewritten"),
            P17L(@"上划彻底关闭 app 再打开，进启动器点「启动游戏」。",
                 @"Fully close the app, reopen it, then tap Start game in the launcher."));
        return;
    }
    if (self.engineWaiting && self.startHandler) {
        append_log("启动游戏：场景转交引擎，装载日志进 port17-ui.log（工具页「日志」下次可见）");
        boot_log(@"启动游戏：玩家点了启动，场景转交引擎");
        [UIApplication sharedApplication].idleTimerDisabled = YES;
        __weak LauncherVC *ws = self;
        // 先让托管侧收尾（Steam 会话、语言覆盖），再转交：有下载正在写 Mods/ 时不启动。
        launcher_bridge_prepare_handover(^(BOOL ok) {
            LauncherVC *me = ws;
            if (me == nil)
                return;
            if (!ok) {
                append_log("启动游戏：工坊还有下载在写 Mods/——等它完成再启动");
                launcher_alert(me, P17L(@"下载进行中", @"Download in progress"),
                    P17L(@"创意工坊还有 mod 在下载或安装，等它完成再点「启动游戏」。",
                         @"A Workshop mod is still downloading or installing. Wait for it to finish before tapping Start game."));
                return;
            }
            void (^handOver)(void) = me.startHandler;
            me.startHandler = nil;
            if (handOver)
                handOver();
        });
        return;
    }
    const char *h = port17_home().UTF8String;
    char gameDir[1024];
    if (port17_find_game(h, gameDir, sizeof gameDir) != 0) {
        append_log("启动游戏：游戏不在——「工具」里「导入游戏资源」导入 zip，或 文件 → 我的 iPad → Port17 → Documents/game 放游戏文件夹");
        launcher_alert(self, P17L(@"游戏不在", @"Game not found"),
            P17L(@"到「工具」页点「导入游戏资源」导入游戏包 zip，或者把游戏文件夹放进 Port17 的 Documents/game。",
                 @"Use Import game resources on the Tools page to import a game zip, or put the game folder in Port17's Documents/game."));
        return;
    }
    if (![NSFileManager.defaultManager fileExistsAtPath:
            [NSString stringWithFormat:@"%s/port17-setup.v13.stamp", gameDir]]) {
        append_log("启动游戏：游戏文件还没改写——重开 app，启动时自动跑 setup（约半分钟），再打开进启动器");
        launcher_alert(self, P17L(@"游戏文件还没改写", @"Game files are not rewritten yet"),
            P17L(@"彻底关闭 app 再打开：启动时会自动改写游戏文件（约半分钟），完成后再打开就能启动。",
                 @"Fully close and reopen the app. Startup automatically rewrites the game files (about 30 seconds); reopen once more before starting."));
        return;
    }
    if ([NSFileManager.defaultManager fileExistsAtPath:port17_diag_hold_path()]) {
        append_log("启动游戏：诊断保持开着（port17-diag.on）——「工具」页把「下次启动进诊断」关掉后重开 app");
        launcher_alert(self, P17L(@"诊断模式开着", @"Diagnostics mode is on"),
            P17L(@"到「工具」页关掉「下次启动进诊断」，再重开 app。",
                 @"Turn off Start diagnostics next launch on the Tools page, then reopen the app."));
        return;
    }
    char v[64];
    if (!port17_status_get(h, "jit_arena", v, sizeof v) || strcmp(v, "granted") != 0) {
        append_log("启动游戏：本进程没有 JIT 竞技场，引擎起不来——LiveContainer：长按 app → Settings → Launch with JIT；"
                   "SideStore：StikDebug + rw17-jit26.js 拉起。普通启动只能停在启动器");
        launcher_alert(self, P17L(@"没有 JIT", @"No JIT"),
            P17L(@"普通打开没有 JIT 竞技场，引擎起不来。请从 LiveContainer 的「Launch with JIT」或 StikDebug 拉起 Port17。",
                 @"A normal launch has no JIT arena, so the engine cannot start. Launch Port17 from LiveContainer's Launch with JIT or through StikDebug."));
        return;
    }
    append_log("启动游戏：本进程没在引擎等待态（引擎没随 app 起来）——重开 app；若仍如此，看「日志」里 main 的启动判定");
    launcher_alert(self, P17L(@"引擎没起来", @"The engine did not start"),
        P17L(@"重开 app 再试；如果还是这样，把「工具」页的日志发给开发者。",
             @"Try reopening the app. If this repeats, send the logs from the Tools page to the developer."));
}

@end

// ---- 启动页：状态卡片 + 「启动游戏」 + 页面入口 ----

@interface LauncherHomePageVC : UIViewController
@property (weak, nonatomic) LauncherVC *root;
@property (strong, nonatomic) NSArray<UIVisualEffectView *> *cards;
@property (strong, nonatomic) NSArray<UILabel *> *cardValues;
@property (strong, nonatomic) NSArray<UIView *> *cardDots;
- (void)refreshCards;
@end

static __weak LauncherHomePageVC *g_home_live = nil;

void launcher_home_refresh(void)
{
    [g_home_live refreshCards]; // nil 时什么都不做
}

UIViewController *launcher_make_home_page(LauncherVC *root)
{
    LauncherHomePageVC *page = [[LauncherHomePageVC alloc] init];
    page.root = root;
    return page;
}

@implementation LauncherHomePageVC

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;

    // ---- 状态卡片（六张：值由 refreshCards 填）----
    NSArray *cardNames = @[P17L(@"JIT（本次启动）", @"JIT (this launch)"), P17L(@"游戏文件", @"Game files"),
                           P17L(@"Mod（已启用）", @"Mods (enabled)"), P17L(@"Steam", @"Steam"),
                           P17L(@"上次引擎会话", @"Last engine session"), P17L(@"LC 一键 JIT", @"LC one-tap JIT")];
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
        UIStackView *row = launcher_stack(@[dot, cap, val], UILayoutConstraintAxisHorizontal, 8);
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
    self.cards = cards;
    self.cardValues = values;
    self.cardDots = dots;

    // ---- 操作：主=启动游戏，次级一行胶囊（四个页面入口）----
    __weak LauncherHomePageVC *ws = self;
    UIButton *engineBtn = launcher_button(P17L(@"启动游戏", @"Start game"), YES, ^(UIButton *b) { [ws.root startGame:b]; });
    [engineBtn.heightAnchor constraintEqualToConstant:52].active = YES;
    UIButton *modsBtn = launcher_button(P17L(@"Mod 管理", @"Mods"), NO, ^(UIButton *b) { [ws.root showPage:1]; });
    UIButton *steamBtn = launcher_button(P17L(@"创意工坊", @"Workshop"), NO, ^(UIButton *b) { [ws.root showPage:2]; });
    UIButton *importBtn = launcher_button(P17L(@"导入游戏资源", @"Import game resources"), NO, ^(UIButton *b) {
        [ws.root showPage:3];
        if (launcher_open_import_request)
            launcher_open_import_request();
    });
    UIButton *toolsBtn = launcher_button(P17L(@"工具", @"Tools"), NO, ^(UIButton *b) { [ws.root showPage:3]; });
    UIStackView *row = launcher_stack(@[modsBtn, steamBtn, importBtn, toolsBtn], UILayoutConstraintAxisHorizontal, 8);
    row.alignment = UIStackViewAlignmentCenter;
    row.distribution = UIStackViewDistributionFillEqually;

    UILabel *foot = launcher_label(12, UIFontWeightRegular, UIColor.tertiaryLabelColor);
    foot.text = self.root.engineWaiting
        ? P17L(@"打开 app 先到这里：看 JIT / Mod / Steam 的实况，点「启动游戏」才进引擎（引擎在后台等场景，还没装载）。\n"
               @"Mod 的开关、排序在「Mod」页；Steam 登录、工坊搜索与下载在「创意工坊」页；导入游戏资源、导出与日志在「工具」页。\n"
               @"JIT：LiveContainer 里长按 app → Settings → Launch with JIT；SideStore：StikDebug + 随包的 rw17-jit26.js。",
               @"Open the app to this screen first. Check live JIT / mods / Steam status, then tap Start game to enter the engine, which waits in the background and has not loaded yet.\n"
               @"Mod switches and ordering are on the Mods tab; Steam sign-in, Workshop search and downloads are on the Workshop tab; import game resources, export and logs are on the Tools tab.\n"
               @"JIT: in LiveContainer, long-press the app and choose Settings → Launch with JIT; for SideStore, use StikDebug with the bundled rw17-jit26.js.")
        : P17L(@"游戏不在 / 未改写 / 诊断模式 / 无 JIT 时停在这里：「工具」页导入游戏包，重开后自动改写。\n"
               "普通打开没有 JIT 竞技场，引擎起不来——从 LiveContainer 的 Launch with JIT 或 StikDebug 拉起。\n"
               "卡片是本次实况与上次会话；全文日志在「工具」页。",
               @"A missing game, unrewritten files, diagnostics mode or no JIT stays here. Import a game package from the Tools tab; reopening rewrites it automatically.\n"
               "A normal launch has no JIT arena, so the engine cannot start. Launch from LiveContainer's Launch with JIT or StikDebug.\n"
               "The cards show this launch and the last session; full logs are on the Tools tab.");
    foot.textAlignment = NSTextAlignmentCenter;

    UIStackView *col = launcher_stack(@[], UILayoutConstraintAxisVertical, 10);
    for (UIVisualEffectView *c in cards)
        [col addArrangedSubview:c];
    [col addArrangedSubview:engineBtn];
    [col addArrangedSubview:row];
    [col addArrangedSubview:foot];
    [col setCustomSpacing:18 afterView:cards.lastObject];
    [col setCustomSpacing:14 afterView:row];
    launcher_page_scroll(self, col, 560);
}

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    g_home_live = self;
    [self refreshCards];
}

- (void)setDot:(UIView *)dot value:(UILabel *)val color:(UIColor *)color text:(NSString *)text
{
    dot.backgroundColor = color ?: UIColor.tertiaryLabelColor;
    val.text = text;
}

// 状态卡片刷新：状态仓（上次会话）+ 本次实况
- (void)refreshCards
{
    if (self.cards == nil)
        return;
    const char *h = port17_home().UTF8String;
    char v[448];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *gameDir = port17_game_dir();
    BOOL game = gameDir != nil;
    BOOL stamped = NO;
    if (game)
        stamped = [fm fileExistsAtPath:[gameDir stringByAppendingPathComponent:@"port17-setup.v13.stamp"]];
    [self.root refreshBadge];

    // 1 JIT（本次启动）：竞技场（main() 开头拿，引擎启动前唯一的 JIT 前提）+ 调试器接管（实时）
    NSString *arena = port17_status_get(h, "jit_arena", v, sizeof v) ? @(v) : nil;
    int csdbg = port17_jit26_cs_debugged();
    NSString *jitText = [NSString stringWithFormat:P17L(@"竞技场 %@｜调试器%@", @"Arena %@ | debugger %@"),
                         arena ?: P17L(@"无记录", @"no record"),
                         csdbg == 1 ? P17L(@"已接管", @"attached") : csdbg == 0 ? P17L(@"未接管", @"not attached") : P17L(@"检测失败", @"detection failed")];
    if (self.root.engineWaiting)
        jitText = [jitText stringByAppendingString:P17L(@"\n引擎已就位，等「启动游戏」", @"\nEngine is ready, waiting for Start game")];
    [self setDot:self.cardDots[0] value:self.cardValues[0]
           color:[arena hasPrefix:@"granted"] ? UIColor.systemGreenColor : port17_accent()
            text:jitText];

    // 2 游戏文件：本次实况（在不在、改写戳）+ 上次 setup 结果
    NSString *setupLast = port17_status_get(h, "setup_last", v, sizeof v) ? @(v) : nil;
    NSString *setupText = !game ? P17L(@"不在（「工具」→「导入游戏资源」）", @"Missing (Tools → Import game resources)")
        : stamped ? P17L(@"就位·已改写（v13 戳在）", @"Ready · rewritten (v13 stamp present)")
        : P17L(@"就位·未改写（重开 app 自动跑 setup）", @"Ready · not rewritten (reopen to run setup)");
    if (setupLast)
        setupText = [NSString stringWithFormat:@"%@\n%@ %@", setupText, P17L(@"上次：", @"Last:"), setupLast];
    [self setDot:self.cardDots[1] value:self.cardValues[1]
           color:stamped ? UIColor.systemGreenColor : game ? port17_accent() : nil
            text:setupText];

    // 3 Mod（已启用）：ModsConfig.xml 的启用列表 + Mods/ 目录对账（引擎前就能读）；上次会话实际加载数对照
    int active = -1, inactive = 0, missing = 0;
    NSString *modsText = launcher_mods_summary(&active, &inactive, &missing);
    if (port17_status_get(h, "mods_last", v, sizeof v))
        modsText = [modsText stringByAppendingFormat:P17L(@"\n上次加载：%@", @"\nLoaded last: %@"), @(v)];
    UIColor *modsColor = !game ? nil : missing ? port17_accent() : active > 0 ? UIColor.systemGreenColor : nil;
    [self setDot:self.cardDots[2] value:self.cardValues[2] color:modsColor text:modsText];

    // 4 Steam：记住的登录（账号名）；在不在线是创意工坊页连上之后才知道的事
    NSString *account = launcher_steam_account();
    [self setDot:self.cardDots[3] value:self.cardValues[3]
           color:account ? UIColor.systemGreenColor : nil
            text:account ? [NSString stringWithFormat:P17L(@"已记住登录：%@", @"Sign-in remembered: %@"), account]
                         : P17L(@"未登录（「创意工坊」页扫码登录）", @"Signed out (scan on the Workshop tab)")];

    // 5 上次引擎会话：session_last（退而 coreclr_last）+ 上次 JIT 生效模式
    NSString *session = port17_status_get(h, "session_last", v, sizeof v) ? @(v) : nil;
    if (!session && port17_status_get(h, "coreclr_last", v, sizeof v))
        session = [NSString stringWithFormat:@"CoreCLR %@", @(v)];
    NSString *jitLast = port17_status_get(h, "jit_effective", v, sizeof v) ? @(v) : nil;
    NSString *sessionText = session ?: P17L(@"无记录", @"no record");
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
    [self setDot:self.cardDots[4] value:self.cardValues[4] color:sessionColor text:sessionText];

    // 6 LiveContainer 一键 JIT：本次启动的配置结果（lc_jit）
    NSString *lc = port17_status_get(h, "lc_jit", v, sizeof v) ? @(v) : nil;
    NSString *lcText = P17L(@"无记录", @"no record");
    UIColor *lcColor = nil;
    if ([lc isEqualToString:@"configured"]) {
        lcText = P17L(@"已配置，请关闭后从 LC 重新打开", @"Configured; close and reopen from LiveContainer");
        lcColor = UIColor.systemGreenColor;
    } else if ([lc isEqualToString:@"already"]) {
        lcText = P17L(@"已配置（脚本最新）", @"Configured (script is current)");
        lcColor = UIColor.systemGreenColor;
    } else if ([lc isEqualToString:@"not_lc"]) {
        lcText = P17L(@"非 LiveContainer 环境", @"Not a LiveContainer environment");
    } else if ([lc hasPrefix:@"failed"]) {
        NSString *reason = lc.length > 7 ? [lc substringFromIndex:7] : P17L(@"未知", @"unknown");
        if ([reason isEqualToString:@"write"])
            reason = P17L(@"写不了 LCAppInfo.plist", @"could not write LCAppInfo.plist");
        else if ([reason isEqualToString:@"no_plist"])
            reason = P17L(@"找不到 LCAppInfo.plist", @"could not find LCAppInfo.plist");
        else if ([reason isEqualToString:@"no_script"])
            reason = P17L(@"读不到随包脚本", @"could not read the bundled script");
        lcText = [NSString stringWithFormat:P17L(@"配置失败：%@", @"Configuration failed: %@"), reason];
        lcColor = UIColor.systemRedColor;
    }
    [self setDot:self.cardDots[5] value:self.cardValues[5] color:lcColor text:lcText];
}

@end
