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

static NSString *CloudString(id value);
static NSString *CloudStateTitle(id value);
static UIColor *CloudStateColor(id value);
static NSString *CloudSize(long long bytes);
static NSString *CloudDate(long long unix);
static UIButton *CloudToolbarButton(NSString *title, NSString *symbol, void (^tap)(UIButton *button));
static void CloudSetToolbarButton(UIButton *button, NSString *title, NSString *symbol, BOOL enabled, BOOL emphasized);
static UIButton *CloudRowButton(NSString *title, NSString *symbol, UIColor *color, BOOL enabled);
static void CloudUpdateRowButton(UIButton *button, NSString *title, NSString *symbol, UIColor *color, BOOL enabled);
static UIView *CloudBadge(NSString *title, UIColor *color);
static UIView *CloudMetaLine(NSString *label, NSString *value, NSString *date);

@interface CloudSaveCell : UITableViewCell
@property (strong, nonatomic) UILabel *title;
@property (strong, nonatomic) UIStackView *local;
@property (strong, nonatomic) UIStackView *cloud;
@property (strong, nonatomic) UIView *badgeHost;
@property (strong, nonatomic) UIView *badge;
@property (strong, nonatomic) UILabel *badgeLabel;
@property (copy, nonatomic) NSString *name;
@property (strong, nonatomic) UIButton *action;
@property (copy, nonatomic) void (^handler)(NSString *name);
@property (copy, nonatomic) NSString *actionTitle;
@property (copy, nonatomic) NSString *actionSymbol;
@property (strong, nonatomic) UIColor *actionColor;
@property (nonatomic) BOOL actionEnabled;
@property (nonatomic) BOOL controlsEnabled;
@property (nonatomic) BOOL operationActive;
@end

@implementation CloudSaveCell

- (void)updateAction;

@synthesize operationActive = _operationActive;

- (void)actionTapped
{
    if (self.handler)
        self.handler(self.name);
}

- (void)setOperationActive:(BOOL)operationActive
{
    _operationActive = operationActive;
    [self updateAction];
}

- (void)updateAction
{
    if (self.operationActive)
        CloudUpdateRowButton(self.action, P17L(@"处理中…", @"Working..."), @"clock", UIColor.secondaryLabelColor, NO);
    else
        CloudUpdateRowButton(self.action, self.actionTitle, self.actionSymbol, self.actionColor,
                             self.actionEnabled && self.controlsEnabled);
}

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier
{
    if ((self = [super initWithStyle:style reuseIdentifier:reuseIdentifier])) {
        self.backgroundColor = UIColor.clearColor;
        self.selectionStyle = UITableViewCellSelectionStyleNone;

        _title = launcher_label(15, UIFontWeightSemibold, UIColor.labelColor);
        _title.numberOfLines = 1;
        _title.lineBreakMode = NSLineBreakByTruncatingMiddle;
        _local = (UIStackView *)CloudMetaLine(P17L(@"手机", @"Phone"), @"-", @"-");
        _cloud = (UIStackView *)CloudMetaLine(P17L(@"云端", @"Cloud"), @"-", @"-");
        UIStackView *text = launcher_stack(@[_title, _local, _cloud], UILayoutConstraintAxisVertical, 6);
        text.translatesAutoresizingMaskIntoConstraints = NO;

        _action = CloudRowButton(P17L(@"已同步", @"Synced"), @"checkmark.circle.fill", UIColor.systemGreenColor, NO);
        [_action addTarget:self action:@selector(actionTapped) forControlEvents:UIControlEventTouchUpInside];
        _badge = CloudBadge(@"", UIColor.secondaryLabelColor);
        _badgeLabel = (UILabel *)_badge.subviews.firstObject;
        _badgeHost = [UIView new];
        _badgeHost.translatesAutoresizingMaskIntoConstraints = NO;
        [_badgeHost addSubview:_badge];

        UIView *inner = [UIView new];
        inner.translatesAutoresizingMaskIntoConstraints = NO;
        [inner addSubview:text];
        [inner addSubview:_badgeHost];
        [inner addSubview:_action];
        UIVisualEffectView *card = launcher_card(inner);

        UIView *content = self.contentView;
        [content addSubview:card];
        NSLayoutConstraint *fillWidth = [card.widthAnchor constraintEqualToAnchor:content.widthAnchor constant:-32];
        fillWidth.priority = UILayoutPriorityDefaultHigh;
        NSLayoutConstraint *textWidth = [text.trailingAnchor constraintEqualToAnchor:_action.leadingAnchor constant:-14];
        textWidth.priority = UILayoutPriorityDefaultHigh;
        [NSLayoutConstraint activateConstraints:@[
            [card.topAnchor constraintEqualToAnchor:content.topAnchor constant:5],
            [card.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-5],
            [card.leadingAnchor constraintGreaterThanOrEqualToAnchor:content.leadingAnchor constant:16],
            [card.trailingAnchor constraintLessThanOrEqualToAnchor:content.trailingAnchor constant:-16],
            [card.centerXAnchor constraintEqualToAnchor:content.centerXAnchor],
            [card.widthAnchor constraintLessThanOrEqualToConstant:820],
            fillWidth,

            [text.topAnchor constraintEqualToAnchor:inner.topAnchor constant:2],
            [text.leadingAnchor constraintEqualToAnchor:inner.leadingAnchor],
            [text.bottomAnchor constraintEqualToAnchor:inner.bottomAnchor constant:-2],
            [text.trailingAnchor constraintLessThanOrEqualToAnchor:_action.leadingAnchor constant:-14],
            textWidth,

            [_badgeHost.topAnchor constraintEqualToAnchor:inner.topAnchor constant:1],
            [_badgeHost.trailingAnchor constraintEqualToAnchor:inner.trailingAnchor],
            [_title.trailingAnchor constraintLessThanOrEqualToAnchor:_badgeHost.leadingAnchor constant:-9],

            [_badge.topAnchor constraintEqualToAnchor:_badgeHost.topAnchor],
            [_badge.bottomAnchor constraintEqualToAnchor:_badgeHost.bottomAnchor],
            [_badge.leadingAnchor constraintEqualToAnchor:_badgeHost.leadingAnchor],
            [_badge.trailingAnchor constraintEqualToAnchor:_badgeHost.trailingAnchor],

            [_action.centerYAnchor constraintEqualToAnchor:inner.centerYAnchor],
            [_action.trailingAnchor constraintEqualToAnchor:inner.trailingAnchor],
            [_action.widthAnchor constraintEqualToConstant:88],
        ]];
    }
    return self;
}

- (void)prepareForReuse
{
    [super prepareForReuse];
    self.handler = nil;
    self.name = nil;
    self.operationActive = NO;
    self.actionEnabled = NO;
    self.controlsEnabled = YES;
}

- (void)configureWithFile:(NSDictionary *)file pull:(void (^)(NSString *name))pull push:(void (^)(NSString *name))push
{
    NSString *name = CloudString(file[@"name"]);
    NSString *state = CloudString(file[@"state"]);
    self.name = name;
    self.title.text = name;

    ((UILabel *)self.local.arrangedSubviews.firstObject).text = P17L(@"手机", @"Phone");
    ((UILabel *)self.local.arrangedSubviews[1]).text = CloudSize([file[@"localSize"] longLongValue]);
    ((UILabel *)self.local.arrangedSubviews[2]).text = CloudDate([file[@"localTime"] longLongValue]);
    ((UILabel *)self.cloud.arrangedSubviews.firstObject).text = P17L(@"云端", @"Cloud");
    ((UILabel *)self.cloud.arrangedSubviews[1]).text = CloudSize([file[@"cloudSize"] longLongValue]);
    ((UILabel *)self.cloud.arrangedSubviews[2]).text = CloudDate([file[@"cloudTime"] longLongValue]);

    NSString *stateTitle = CloudStateTitle(file[@"state"]);
    UIColor *stateColor = CloudStateColor(file[@"state"]);
    self.badgeLabel.text = stateTitle;
    self.badgeLabel.textColor = stateColor;
    self.badge.backgroundColor = [stateColor colorWithAlphaComponent:0.15];
    self.operationActive = NO;
    self.controlsEnabled = YES;

    BOOL pullable = [state isEqualToString:@"cloudOnly"] || [state isEqualToString:@"cloudNewer"];
    BOOL pushable = [state isEqualToString:@"localOnly"] || [state isEqualToString:@"localNewer"];
    if (pullable) {
        self.actionTitle = P17L(@"拉取", @"Pull");
        self.actionSymbol = @"arrow.down";
        self.actionColor = UIColor.systemBlueColor;
        self.actionEnabled = YES;
        self.handler = pull;
    }
    else if (pushable) {
        self.actionTitle = P17L(@"上传", @"Push");
        self.actionSymbol = @"arrow.up";
        self.actionColor = UIColor.systemOrangeColor;
        self.actionEnabled = YES;
        self.handler = push;
    }
    else {
        self.actionTitle = P17L(@"已同步", @"Synced");
        self.actionSymbol = @"checkmark.circle.fill";
        self.actionColor = UIColor.systemGreenColor;
        self.actionEnabled = NO;
        self.handler = nil;
    }
    [self updateAction];
}

@end

@interface LauncherCloudVC : UIViewController <UITableViewDataSource, UITableViewDelegate>
@property (strong, nonatomic) UILabel *status;
@property (strong, nonatomic) UIActivityIndicatorView *activity;
@property (strong, nonatomic) UITableView *table;
@property (strong, nonatomic) UIView *header;
@property (copy, nonatomic) NSArray<NSDictionary *> *files;
@property (strong, nonatomic) UIButton *refresh;
@property (strong, nonatomic) UIButton *pull;
@property (strong, nonatomic) UIButton *push;
@property (copy, nonatomic) NSArray<NSString *> *pendingNames;
@property (nonatomic) BOOL working;
@property (copy, nonatomic) NSString *operation;
@property (copy, nonatomic) NSSet<NSString *> *activeNames;
@property (strong, nonatomic) UIVisualEffectView *toast;
@property (strong, nonatomic) UIActivityIndicatorView *toastSpinner;
@property (strong, nonatomic) UILabel *toastLabel;
@property (strong, nonatomic) NSTimer *elapsedTimer;
@property (strong, nonatomic) NSDate *operationStarted;
@property (copy, nonatomic) NSString *operationTitle;
@property (nonatomic) NSUInteger toastGeneration;
@end

@implementation LauncherCloudVC

- (void)viewDidLoad
{
    [super viewDidLoad];
    __weak LauncherCloudVC *wsc = self;
    self.title = P17L(@"Steam 云存档", @"Steam Cloud saves");
    self.view.backgroundColor = UIColor.blackColor;

    _status = launcher_label(13, UIFontWeightSemibold, UIColor.secondaryLabelColor);
    _status.numberOfLines = 0;
    _status.textAlignment = NSTextAlignmentLeft;
    _activity = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    _activity.hidesWhenStopped = YES;
    _activity.translatesAutoresizingMaskIntoConstraints = NO;
    [_activity.heightAnchor constraintEqualToConstant:18].active = YES;
    [_activity.widthAnchor constraintEqualToConstant:18].active = YES;

    UIStackView *statusRow = launcher_stack(@[_activity, _status], UILayoutConstraintAxisHorizontal, 9);
    statusRow.alignment = UIStackViewAlignmentCenter;

    _refresh = CloudToolbarButton(P17L(@"对比", @"Compare"), @"arrow.triangle.2.circlepath", ^(UIButton *b) {
        [wsc run:@"cloudStatus" params:nil feedback:YES];
    });
    _pull = CloudToolbarButton(P17L(@"全部拉取", @"Pull all"), @"arrow.down.to.line", ^(UIButton *b) {
        [wsc confirmPull:nil];
    });
    _push = CloudToolbarButton(P17L(@"全部上传", @"Push all"), @"arrow.up.to.line", ^(UIButton *b) {
        wsc.pendingNames = nil;
        [wsc run:@"cloudPush" params:@{ @"force": @(NO) } feedback:YES];
    });
    UIStackView *buttons = launcher_stack(@[_refresh, _pull, _push], UILayoutConstraintAxisHorizontal, 9);
    buttons.distribution = UIStackViewDistributionFillEqually;
    UIStackView *col = launcher_stack(@[statusRow, buttons], UILayoutConstraintAxisVertical, 12);
    UIVisualEffectView *panel = launcher_card(col);

    _header = [UIView new];
    [_header addSubview:panel];
    panel.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [panel.topAnchor constraintEqualToAnchor:_header.topAnchor constant:10],
        [panel.bottomAnchor constraintEqualToAnchor:_header.bottomAnchor constant:-8],
        [panel.leadingAnchor constraintGreaterThanOrEqualToAnchor:_header.leadingAnchor constant:16],
        [panel.trailingAnchor constraintLessThanOrEqualToAnchor:_header.trailingAnchor constant:-16],
        [panel.centerXAnchor constraintEqualToAnchor:_header.centerXAnchor],
        [panel.widthAnchor constraintLessThanOrEqualToConstant:820],
    ]];
    [[panel.widthAnchor constraintEqualToAnchor:_header.widthAnchor constant:-32]
        setPriority:UILayoutPriorityDefaultHigh];

    _table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    _table.backgroundColor = UIColor.clearColor;
    _table.separatorStyle = UITableViewCellSeparatorStyleNone;
    _table.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentAutomatic;
    _table.rowHeight = UITableViewAutomaticDimension;
    _table.estimatedRowHeight = 82;
    _table.translatesAutoresizingMaskIntoConstraints = NO;
    [_table registerClass:CloudSaveCell.class forCellReuseIdentifier:@"cloudSave"];
    _table.dataSource = self;
    _table.delegate = self;
    [self.view addSubview:_table];
    [NSLayoutConstraint activateConstraints:@[
        [_table.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [_table.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_table.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_table.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];

    _toast = port17_glass(14);
    _toast.translatesAutoresizingMaskIntoConstraints = NO;
    _toast.hidden = YES;
    _toast.alpha = 0;
    _toast.userInteractionEnabled = NO;
    _toastSpinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    _toastSpinner.tintColor = port17_accent();
    _toastSpinner.hidesWhenStopped = NO;
    _toastSpinner.translatesAutoresizingMaskIntoConstraints = NO;
    _toastLabel = launcher_label(13, UIFontWeightSemibold, UIColor.labelColor);
    _toastLabel.numberOfLines = 2;
    _toastLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    UIStackView *toastRow = launcher_stack(@[_toastSpinner, _toastLabel], UILayoutConstraintAxisHorizontal, 10);
    toastRow.alignment = UIStackViewAlignmentCenter;
    [_toast.contentView addSubview:toastRow];
    [self.view addSubview:_toast];
    [NSLayoutConstraint activateConstraints:@[
        [_toast.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.view.leadingAnchor constant:16],
        [_toast.trailingAnchor constraintLessThanOrEqualToAnchor:self.view.trailingAnchor constant:-16],
        [_toast.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [_toast.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-16],
        [_toast.widthAnchor constraintLessThanOrEqualToConstant:560],
        [_toast.heightAnchor constraintGreaterThanOrEqualToConstant:46],
        [toastRow.topAnchor constraintEqualToAnchor:_toast.contentView.topAnchor constant:12],
        [toastRow.bottomAnchor constraintEqualToAnchor:_toast.contentView.bottomAnchor constant:-12],
        [toastRow.leadingAnchor constraintEqualToAnchor:_toast.contentView.leadingAnchor constant:14],
        [toastRow.trailingAnchor constraintEqualToAnchor:_toast.contentView.trailingAnchor constant:-14],
        [_toastSpinner.widthAnchor constraintEqualToConstant:18],
        [_toastSpinner.heightAnchor constraintEqualToConstant:18],
    ]];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemClose
                                                                                           target:self action:@selector(closeTapped)];
}

- (void)viewWillLayoutSubviews
{
    [super viewWillLayoutSubviews];
    [self sizeHeader];
}

- (void)sizeHeader
{
    CGFloat width = self.table.bounds.size.width;
    if (width <= 0 || !self.header)
        return;
    CGSize fit = [self.header systemLayoutSizeFittingSize:CGSizeMake(width, 0)
                            withHorizontalFittingPriority:UILayoutPriorityRequired
                                  verticalFittingPriority:UILayoutPriorityFittingSizeLevel];
    if (fabs(self.header.frame.size.height - fit.height) > 0.5 || fabs(self.header.frame.size.width - width) > 0.5) {
        self.header.frame = CGRectMake(0, 0, width, fit.height);
        self.table.tableHeaderView = self.header;
    }
}

- (void)refreshHeader
{
    [self.header setNeedsLayout];
    [self.header layoutIfNeeded];
    [self sizeHeader];
    [UIView performWithoutAnimation:^{
        [self.table beginUpdates];
        [self.table endUpdates];
    }];
}

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    [self run:@"cloudStatus" params:nil feedback:NO];
}

- (void)viewWillDisappear:(BOOL)animated
{
    [super viewWillDisappear:animated];
    [self.elapsedTimer invalidate];
    self.elapsedTimer = nil;
}

- (void)closeTapped
{
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)setWorking:(BOOL)working
{
    _working = working;
    _activity.hidden = !working;
    if (working)
        [_activity startAnimating];
    else
        [_activity stopAnimating];
    if (working) {
        CloudSetToolbarButton(_refresh,
            [self.operation isEqualToString:@"cloudStatus"] ? P17L(@"对比中…", @"Comparing...") : P17L(@"对比", @"Compare"),
            @"arrow.triangle.2.circlepath", NO, [self.operation isEqualToString:@"cloudStatus"]);
        CloudSetToolbarButton(_pull,
            [self.operation isEqualToString:@"cloudPull"] ? P17L(@"拉取中…", @"Pulling...") : P17L(@"全部拉取", @"Pull all"),
            @"arrow.down.to.line", NO, [self.operation isEqualToString:@"cloudPull"]);
        CloudSetToolbarButton(_push,
            [self.operation isEqualToString:@"cloudPush"] ? P17L(@"上传中…", @"Pushing...") : P17L(@"全部上传", @"Push all"),
            @"arrow.up.to.line", NO, [self.operation isEqualToString:@"cloudPush"]);
    }
    else {
        CloudSetToolbarButton(_refresh, P17L(@"对比", @"Compare"), @"arrow.triangle.2.circlepath", YES, NO);
        CloudSetToolbarButton(_pull, P17L(@"全部拉取", @"Pull all"), @"arrow.down.to.line", YES, NO);
        CloudSetToolbarButton(_push, P17L(@"全部上传", @"Push all"), @"arrow.up.to.line", YES, NO);
    }
    for (UIView *view in self.table.visibleCells) {
        if ([view isKindOfClass:CloudSaveCell.class]) {
            CloudSaveCell *cell = (CloudSaveCell *)view;
            cell.controlsEnabled = !working;
            BOOL active = working && self.activeNames != nil && [self.activeNames containsObject:cell.name ?: @""];
            cell.operationActive = active;
        }
    }
    [self refreshHeader];
}

- (void)hapticStart
{
    UIImpactFeedbackGenerator *generator = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [generator impactOccurred];
}

- (void)hapticSuccess
{
    UINotificationFeedbackGenerator *generator = [[UINotificationFeedbackGenerator alloc] init];
    [generator notificationOccurred:UINotificationFeedbackTypeSuccess];
}

- (void)hapticFailure
{
    UINotificationFeedbackGenerator *generator = [[UINotificationFeedbackGenerator alloc] init];
    [generator notificationOccurred:UINotificationFeedbackTypeError];
}

- (void)showOperationToast:(NSString *)title
{
    self.toastGeneration++;
    self.operationTitle = title;
    self.operationStarted = [NSDate date];
    self.toastLabel.text = title;
    self.toastLabel.textColor = UIColor.labelColor;
    self.toast.hidden = NO;
    self.toast.alpha = 0;
    self.toast.transform = CGAffineTransformMakeTranslation(0, 8);
    [self.toastSpinner startAnimating];
    [UIView animateWithDuration:0.18 animations:^{
        self.toast.alpha = 1;
        self.toast.transform = CGAffineTransformIdentity;
    }];

    [self.elapsedTimer invalidate];
    self.elapsedTimer = [NSTimer timerWithTimeInterval:1.0 target:self selector:@selector(updateElapsed)
                                               userInfo:nil repeats:YES];
    [NSRunLoop.mainRunLoop addTimer:self.elapsedTimer forMode:NSRunLoopCommonModes];
}

- (void)updateElapsed
{
    if (!self.operationStarted || self.toast.hidden)
        return;
    NSTimeInterval elapsed = MAX(0, -[self.operationStarted timeIntervalSinceNow]);
    self.toastLabel.text = [NSString stringWithFormat:P17L(@"%@ · %ld 秒", @"%@ · %lds"),
                            self.operationTitle, (long)elapsed];
}

- (void)finishOperationToast:(NSString *)message success:(BOOL)success
{
    [self.elapsedTimer invalidate];
    self.elapsedTimer = nil;
    [self.toastSpinner stopAnimating];
    self.toastLabel.text = message;
    self.toastLabel.textColor = success ? UIColor.systemGreenColor : UIColor.systemRedColor;
    NSUInteger generation = self.toastGeneration;
    [UIView animateWithDuration:0.2 delay:0.9 options:UIViewAnimationOptionAllowUserInteraction
                     animations:^{
                         if (generation == self.toastGeneration)
                             self.toast.alpha = 0;
                     }
                     completion:^(BOOL finished) {
                         if (generation == self.toastGeneration) {
                             self.toast.hidden = YES;
                             self.toastLabel.textColor = UIColor.labelColor;
                         }
                     }];
}

- (void)hideOperationToast
{
    self.toastGeneration++;
    [self.elapsedTimer invalidate];
    self.elapsedTimer = nil;
    [self.toastSpinner stopAnimating];
    [self.toast.layer removeAllAnimations];
    self.toast.hidden = YES;
    self.toast.alpha = 0;
    self.toastLabel.textColor = UIColor.labelColor;
}

- (void)confirmPull:(NSArray<NSString *> *)names
{
    NSString *target = names.count == 1 ? names.firstObject :
        [NSString stringWithFormat:P17L(@"%lu 个存档", @"%lu saves"), (unsigned long)names.count];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:P17L(@"拉取 Steam 云存档？", @"Pull Steam Cloud saves?")
        message:[NSString stringWithFormat:P17L(@"将拉取 %@。云端版本会覆盖手机同名存档，被覆盖的文件先备份。",
                                                    @"Pull %@. Cloud versions replace same-named phone saves; replaced files are backed up first."), target]
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:P17L(@"取消", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:P17L(@"拉取", @"Pull") style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [self run:@"cloudPull" params:names.count ? @{ @"names": names } : nil feedback:YES];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)pushAll:(BOOL)force
{
    self.pendingNames = nil;
    [self run:@"cloudPush" params:@{ @"force": @(force) } feedback:YES];
}

- (void)pushSelected:(BOOL)force
{
    NSArray<NSString *> *names = self.pendingNames ?: @[];
    if (names.count == 0)
        return;
    [self run:@"cloudPush" params:@{ @"force": @(force), @"names": names } feedback:YES];
}

- (void)run:(NSString *)op params:(NSDictionary<NSString *, id> *)params feedback:(BOOL)feedback
{
    if (self.working)
        return;
    self.operation = op;
    NSMutableSet<NSString *> *active = [NSMutableSet set];
    id rawNames = params[@"names"];
    if ([rawNames isKindOfClass:NSArray.class]) {
        for (id name in (NSArray *)rawNames) {
            if ([name isKindOfClass:NSString.class])
                [active addObject:name];
        }
    }
    self.activeNames = active.count ? [active copy] : nil;
    self.working = YES;
    NSString *statusText = [op isEqualToString:@"cloudStatus"] ? P17L(@"正在对比……", @"Comparing...") :
        [op isEqualToString:@"cloudPull"] ? P17L(@"准备拉取……", @"Preparing pull...") :
        P17L(@"准备上传……", @"Preparing push...");
    self.status.text = statusText;
    [self refreshHeader];
    if (feedback) {
        [self hapticStart];
        [self showOperationToast:statusText];
    }
    else {
        [self hideOperationToast];
    }
    __weak LauncherCloudVC *ws = self;
    launcher_cloud_call(op, params, ^(NSDictionary<NSString *, id> *reply, NSString *error) {
        ws.working = NO;
        if (error != nil) {
            ws.status.text = error;
            [ws refreshHeader];
            if (feedback)
                [ws finishOperationToast:P17L(@"操作失败", @"Operation failed") success:NO];
            if (feedback)
                [ws hapticFailure];
            launcher_alert(ws, P17L(@"云存档操作失败", @"The cloud-save operation failed"), error);
            return;
        }
        if (![reply[@"ok"] boolValue]) {
            NSString *message = reply[@"error"] ?: P17L(@"托管侧没有给出原因", @"The managed side gave no reason");
            ws.status.text = message;
            [ws refreshHeader];
            if (feedback)
                [ws finishOperationToast:P17L(@"操作失败", @"Operation failed") success:NO];
            if (feedback)
                [ws hapticFailure];
            launcher_alert(ws, P17L(@"云存档操作失败", @"The cloud-save operation failed"), message);
            return;
        }
        if ([reply[@"needsForce"] boolValue]) {
            NSArray *conflicts = reply[@"conflicts"] ?: @[];
            ws.status.text = [NSString stringWithFormat:P17L(@"云端有 %lu 个同名存档和手机不一样。", @"%lu same-named cloud saves differ from the phone."), (unsigned long)conflicts.count];
            [ws refreshHeader];
            if (feedback)
                [ws hideOperationToast];
            NSString *detail = [NSString stringWithFormat:P17L(@"云端有 %lu 个同名存档和手机不一样。覆盖前会把云端旧版下载备份。", @"%lu same-named cloud saves differ from the phone. The old cloud versions are backed up before they are replaced."), (unsigned long)conflicts.count];
            UIAlertController *confirm = [UIAlertController alertControllerWithTitle:P17L(@"覆盖云端存档？", @"Replace cloud saves?")
                message:detail preferredStyle:UIAlertControllerStyleAlert];
            [confirm addAction:[UIAlertAction actionWithTitle:P17L(@"取消", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
            [confirm addAction:[UIAlertAction actionWithTitle:P17L(@"覆盖", @"Replace") style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
                [ws.pendingNames count] ? [ws pushSelected:YES] : [ws pushAll:YES];
            }]];
            [ws presentViewController:confirm animated:YES completion:nil];
            return;
        }
        NSString *done = reply[@"result"] ?: reply[@"message"];
        ws.status.text = done ?: ([op isEqualToString:@"cloudStatus"] ? P17L(@"对比完成。", @"Comparison finished.") : P17L(@"操作完成。", @"Operation finished."));
        NSArray *files = reply[@"files"];
        if ([files isKindOfClass:NSArray.class])
            [ws showFiles:files];
        if ([op isEqualToString:@"cloudStatus"]) {
            if (feedback)
                [ws finishOperationToast:P17L(@"对比完成", @"Comparison complete") success:YES];
        }
        else {
            if (feedback) {
                NSString *toast = [op isEqualToString:@"cloudPull"] ? P17L(@"拉取完成", @"Pull complete") : P17L(@"上传完成", @"Push complete");
                [ws finishOperationToast:toast success:YES];
            }
        }
        if (feedback)
            [ws hapticSuccess];
        [ws refreshHeader];
    });
}

- (void)showFiles:(NSArray<NSDictionary *> *)files
{
    if (![files isKindOfClass:NSArray.class])
        files = @[];
    self.files = files;
    CGFloat offset = self.table.contentOffset.y;
    [UIView performWithoutAnimation:^{
        [self.table reloadData];
        [self.table layoutIfNeeded];
        self.table.contentOffset = CGPointMake(0, offset);
    }];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    (void)tableView;
    (void)section;
    return self.files.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    CloudSaveCell *cell = [tableView dequeueReusableCellWithIdentifier:@"cloudSave" forIndexPath:indexPath];
    NSDictionary *file = self.files[indexPath.row];
    if (![file isKindOfClass:NSDictionary.class])
        file = @{};
    __weak LauncherCloudVC *ws = self;
    [cell configureWithFile:file pull:^(NSString *name) {
        [ws confirmPull:@[name]];
    } push:^(NSString *name) {
        ws.pendingNames = @[name];
        [ws run:@"cloudPush" params:@{ @"force": @(NO), @"names": @[name] } feedback:YES];
    }];
    cell.controlsEnabled = !self.working;
    cell.operationActive = self.working && self.activeNames != nil && [self.activeNames containsObject:cell.name ?: @""];
    return cell;
}

static NSString *CloudString(id value)
{
    if ([value isKindOfClass:NSString.class])
        return value;
    return value ? [value description] : @"";
}

static NSString *CloudStateTitle(id value)
{
    NSString *state = CloudString(value);
    if ([state isEqualToString:@"cloudOnly"])
        return P17L(@"只在云端", @"Cloud");
    if ([state isEqualToString:@"localOnly"])
        return P17L(@"只在手机", @"Phone");
    if ([state isEqualToString:@"same"])
        return P17L(@"已同步", @"Synced");
    if ([state isEqualToString:@"cloudNewer"])
        return P17L(@"云端较新", @"Cloud newer");
    if ([state isEqualToString:@"localNewer"])
        return P17L(@"手机较新", @"Phone newer");
    return state;
}

static UIColor *CloudStateColor(id value)
{
    NSString *state = CloudString(value);
    if ([state isEqualToString:@"same"])
        return UIColor.systemGreenColor;
    if ([state isEqualToString:@"cloudNewer"] || [state isEqualToString:@"cloudOnly"])
        return UIColor.systemBlueColor;
    if ([state isEqualToString:@"localNewer"] || [state isEqualToString:@"localOnly"])
        return UIColor.systemOrangeColor;
    return UIColor.secondaryLabelColor;
}

static NSString *CloudSize(long long bytes)
{
    if (bytes <= 0)
        return @"-";
    if (bytes >= 1048576)
        return [NSString stringWithFormat:@"%.1f MB", bytes / 1048576.0];
    if (bytes >= 1024)
        return [NSString stringWithFormat:@"%.0f KB", bytes / 1024.0];
    return [NSString stringWithFormat:@"%lld B", bytes];
}

static NSString *CloudDate(long long unix)
{
    if (unix <= 0)
        return @"-";
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.dateFormat = @"yyyy-MM-dd HH:mm";
    formatter.timeZone = [NSTimeZone localTimeZone];
    return [formatter stringFromDate:[NSDate dateWithTimeIntervalSince1970:unix]];
}

static UIButton *CloudToolbarButton(NSString *title, NSString *symbol, void (^tap)(UIButton *button))
{
    UIButtonConfiguration *configuration = [UIButtonConfiguration filledButtonConfiguration];
    configuration.title = title;
    configuration.image = [UIImage systemImageNamed:symbol];
    configuration.imagePadding = 6;
    configuration.baseBackgroundColor = [UIColor colorWithWhite:1 alpha:0.13];
    configuration.baseForegroundColor = UIColor.whiteColor;
    configuration.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    configuration.buttonSize = UIButtonConfigurationSizeSmall;
    configuration.contentInsets = NSDirectionalEdgeInsetsMake(10, 12, 10, 12);
    configuration.titleTextAttributesTransformer = ^NSDictionary *(NSDictionary *attributes) {
        NSMutableDictionary *updated = [attributes mutableCopy];
        updated[NSFontAttributeName] = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        return updated;
    };
    UIButton *button = [UIButton buttonWithConfiguration:configuration primaryAction:[UIAction actionWithHandler:^(__kindof UIAction *action) {
        tap((UIButton *)action.sender);
    }]];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    return button;
}

static void CloudSetToolbarButton(UIButton *button, NSString *title, NSString *symbol, BOOL enabled, BOOL emphasized)
{
    UIButtonConfiguration *configuration = button.configuration;
    configuration.title = title;
    configuration.image = [UIImage systemImageNamed:symbol];
    button.configuration = configuration;
    button.enabled = enabled;
    button.alpha = enabled ? 1 : (emphasized ? 0.9 : 0.45);
}

static UIButton *CloudRowButton(NSString *title, NSString *symbol, UIColor *color, BOOL enabled)
{
    UIButtonConfiguration *configuration = [UIButtonConfiguration tintedButtonConfiguration];
    configuration.title = title;
    configuration.image = [UIImage systemImageNamed:symbol];
    configuration.preferredSymbolConfigurationForImage = [UIImageSymbolConfiguration configurationWithPointSize:12 weight:UIFontWeightSemibold];
    configuration.imagePadding = 4;
    configuration.baseForegroundColor = color;
    configuration.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    configuration.contentInsets = NSDirectionalEdgeInsetsMake(6, 10, 6, 10);
    configuration.titleTextAttributesTransformer = ^NSDictionary *(NSDictionary *attributes) {
        NSMutableDictionary *updated = [attributes mutableCopy];
        updated[NSFontAttributeName] = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
        return updated;
    };
    UIButton *button = [UIButton buttonWithConfiguration:configuration primaryAction:[UIAction actionWithHandler:^(__kindof UIAction *action) {
        (void)action;
    }]];
    button.enabled = enabled;
    button.translatesAutoresizingMaskIntoConstraints = NO;
    return button;
}

static void CloudUpdateRowButton(UIButton *button, NSString *title, NSString *symbol, UIColor *color, BOOL enabled)
{
    UIButtonConfiguration *configuration = button.configuration;
    configuration.title = title;
    configuration.image = [UIImage systemImageNamed:symbol];
    configuration.baseForegroundColor = color;
    button.configuration = configuration;
    button.enabled = enabled;
}

static UIView *CloudBadge(NSString *title, UIColor *color)
{
    UILabel *label = launcher_label(10, UIFontWeightSemibold, color);
    label.text = title;
    label.textAlignment = NSTextAlignmentCenter;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    UIView *badge = [UIView new];
    badge.backgroundColor = [color colorWithAlphaComponent:0.15];
    badge.layer.cornerRadius = 9;
    badge.layer.cornerCurve = kCACornerCurveContinuous;
    badge.layer.masksToBounds = YES;
    badge.translatesAutoresizingMaskIntoConstraints = NO;
    [badge addSubview:label];
    [NSLayoutConstraint activateConstraints:@[
        [label.topAnchor constraintEqualToAnchor:badge.topAnchor constant:4],
        [label.bottomAnchor constraintEqualToAnchor:badge.bottomAnchor constant:-4],
        [label.leadingAnchor constraintEqualToAnchor:badge.leadingAnchor constant:7],
        [label.trailingAnchor constraintEqualToAnchor:badge.trailingAnchor constant:-7],
    ]];
    [badge.heightAnchor constraintGreaterThanOrEqualToConstant:21].active = YES;
    return badge;
}

static UIView *CloudMetaLine(NSString *label, NSString *value, NSString *date)
{
    UILabel *kind = launcher_label(10, UIFontWeightSemibold, UIColor.tertiaryLabelColor);
    kind.text = label;
    UILabel *size = launcher_label(12, UIFontWeightSemibold, UIColor.labelColor);
    size.text = value;
    UILabel *time = launcher_label(11, UIFontWeightRegular, UIColor.secondaryLabelColor);
    time.text = date;
    time.textAlignment = NSTextAlignmentRight;
    time.lineBreakMode = NSLineBreakByTruncatingTail;
    time.adjustsFontSizeToFitWidth = YES;
    time.minimumScaleFactor = 0.8;
    time.numberOfLines = 1;
    size.numberOfLines = 1;
    kind.numberOfLines = 1;
    UIStackView *row = launcher_stack(@[kind, size, time], UILayoutConstraintAxisHorizontal, 6);
    row.alignment = UIStackViewAlignmentCenter;
    [kind setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [kind setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [size setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [size setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    return row;
}

@end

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
    UIButton *cloudBtn = launcher_button(P17L(@"Steam 云存档", @"Steam Cloud saves"), NO, ^(UIButton *b) { [ws cloudTapped:b]; });
    UIStackView *buttons2 = launcher_stack(@[cloudBtn, logBtn], UILayoutConstraintAxisHorizontal, 8);
    UIStackView *buttons3 = launcher_stack(@[jitBtn], UILayoutConstraintAxisHorizontal, 0);
    buttons3.distribution = UIStackViewDistributionFillEqually;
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

    UIStackView *col = launcher_stack(@[section, buttons1, buttons2, buttons3, languageRow, firstRow, diagRow, _about], UILayoutConstraintAxisVertical, 12);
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

- (void)cloudTapped:(UIButton *)sender
{
    (void)sender;
    LauncherCloudVC *cloud = [[LauncherCloudVC alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:cloud];
    nav.modalPresentationStyle = UIModalPresentationFullScreen;
    nav.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    [self presentViewController:nav animated:YES completion:nil];
}

@end
