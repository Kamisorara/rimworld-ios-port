// 创意工坊页（Steam 登录 + 工坊搜索 / 下载）与启动器桥的原生这一头。
// Steam 与工坊都在托管侧（workshop/Session.cs、Downloads.cs，SteamKit2），它们要 CoreCLR：引擎模式下等待态里
// 引擎的运行时已经起来（StartupHook 先于游戏 Main 跑），PortHooks.LauncherBridge 把两个 Cdecl 指针交给 GLFW 垫片
// （glfwIosSetLauncherBridge），这边经 glfwIosLauncherCall 发 JSON、收 JSON。非 JIT 启动没有运行时 → 没有桥 →
// 这一页只出说明（Mod 管理不依赖它，launcher_mods.m）。
// 账号名和令牌不进日志；密码只走这一次请求的 JSON，不存不写。
#import "launcher_internal.h"
#import <CoreImage/CoreImage.h>
#include <string.h>
#include <math.h>

static NSString *P17Str(id value);
static NSString *P17ASCIIEscape(NSString *text);
static void P17SaveInvalidReply(NSString *op, NSString *text, NSError *error);

// ---- 桥 ----

@interface P17Bridge : NSObject
@property (class, nonatomic, readonly) P17Bridge *shared;
@property (atomic, assign) NSInteger inFlightCount;   // 正在跑的请求（此时不轮询：请求是串行排队的）
@property (nonatomic) BOOL closed;                    // 场景已转交引擎
@property (nonatomic) BOOL autoStartSent;             // 有记住的登录时，第一次状态轮询自动连 Steam
@property (nonatomic) BOOL subscriptionsSent;         // 登录成功后自动读一次订阅，不反复触发
@property (atomic, strong) NSDictionary<NSString *, id> *lastStatus;
@property (strong, nonatomic) NSTimer *statusTimer;
@property (readonly, nonatomic) BOOL ready;
// 请求 = params 加上 op，JSON 发过去；托管侧回 {"ok":true,…} 或 {"ok":false,"error":…}。
// 完成后在主线程回调：reply 为 nil 时 error 说明原因。
- (void)call:(NSString *)op params:(NSDictionary<NSString *, id> *)params
   completion:(void (^)(NSDictionary<NSString *, id> *reply, NSString *error))done;
- (void)startStatusPolling;
- (void)pollStatus;
- (void)storeStatus:(NSDictionary<NSString *, id> *)reply error:(NSString *)error;
@end

@implementation P17Bridge
{
    dispatch_queue_t _queue;
}

+ (P17Bridge *)shared
{
    static P17Bridge *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        shared = [P17Bridge new];
    });
    return shared;
}

- (instancetype)init
{
    if ((self = [super init]))
        _queue = dispatch_queue_create("port17.launcher.bridge", DISPATCH_QUEUE_SERIAL);
    return self;
}

- (BOOL)ready
{
    return !self.closed && glfwIosLauncherReady() != 0;
}

- (void)call:(NSString *)op params:(NSDictionary<NSString *, id> *)params
   completion:(void (^)(NSDictionary<NSString *, id> *, NSString *))done
{
    NSMutableDictionary<NSString *, id> *request = [params mutableCopy] ?: [NSMutableDictionary dictionary];
    if (op)
        request[@"op"] = op;
    NSError *error = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:request options:0 error:&error];
    if (!data) {
        dispatch_async(dispatch_get_main_queue(), ^{
            done(nil, error.localizedDescription ?: P17L(@"请求没能转成 JSON", @"The request could not be converted to JSON"));
        });
        return;
    }
    self.inFlightCount++;
    dispatch_async(_queue, ^{
        // 不在主线程：托管那边可能等网络
        char *reply = NULL;
        int length = 0;
        int rc = glfwIosLauncherCall((const char *)data.bytes, (int)data.length, &reply, &length);
        NSString *text = nil;
        if (rc == 0 && reply != NULL && length > 0)
            text = [[NSString alloc] initWithBytes:reply length:(NSUInteger)length encoding:NSUTF8StringEncoding];
        if (reply != NULL)
            glfwIosLauncherFree(reply);
        NSDictionary *parsed = nil;
        NSString *failure = nil;
        if (rc != 0)
            failure = P17L(@"启动器桥没接上（引擎的运行时不在）", @"The launcher bridge is not connected (the engine runtime is absent)");
        else if (!text)
            failure = P17L(@"托管侧没有回复", @"The managed side did not reply");
        else {
            NSError *parseError = nil;
            id object = [NSJSONSerialization JSONObjectWithData:[text dataUsingEncoding:NSUTF8StringEncoding] options:0 error:&parseError];
            if ([object isKindOfClass:NSDictionary.class])
                parsed = object;
            else {
                // The managed replies are already ASCII JSON, but an old or foreign assembly can still hand back
                // raw titles. Escape and parse once more before giving up; keep the original for the next log.
                NSData *ascii = [P17ASCIIEscape(text) dataUsingEncoding:NSUTF8StringEncoding];
                object = [NSJSONSerialization JSONObjectWithData:ascii options:0 error:nil];
                if ([object isKindOfClass:NSDictionary.class])
                    parsed = object;
                else {
                    P17SaveInvalidReply(op, text, parseError);
                    failure = text.length > 240
                        ? [NSString stringWithFormat:P17L(@"回复不是有效 JSON（%lu 字节）：", @"The reply is not valid JSON (%lu bytes): "),
                           (unsigned long)text.length]
                        : text;
                }
            }
        }
        NSDictionary *answer = parsed;
        dispatch_async(dispatch_get_main_queue(), ^{
            self.inFlightCount--;
            done(answer, failure);
        });
    });
}

// 首页打开时就开始查实况；这张卡不能只读 login 文件——那只说明凭据被记住了。
- (void)startStatusPolling
{
    if (self.statusTimer)
        return;
    _statusTimer = [NSTimer timerWithTimeInterval:1.0 target:self selector:@selector(pollStatus)
                                         userInfo:nil repeats:YES];
    [NSRunLoop.mainRunLoop addTimer:_statusTimer forMode:NSRunLoopCommonModes];
    [self pollStatus];
}

- (void)pollStatus
{
    if (self.closed || !self.ready || self.inFlightCount > 0)
        return;
    __weak P17Bridge *ws = self;
    [self call:@"status" params:nil completion:^(NSDictionary<NSString *, id> *reply, NSString *error) {
        [ws storeStatus:reply error:error];
    }];
}

// 存最近一次实况，并让“已记住的登录”自动上线。失败时不清 lastStatus：上一份在线状态还能给首页参考。
- (void)storeStatus:(NSDictionary<NSString *, id> *)reply error:(NSString *)error
{
    (void)error;
    if ([reply[@"ok"] boolValue])
        _lastStatus = reply;
    if ([P17Str(_lastStatus[@"state"]) isEqualToString:@"Off"] && [_lastStatus[@"remembered"] boolValue]
        && !self.autoStartSent) {
        self.autoStartSent = YES;
        boot_log(@"Steam：首页发现记住的登录，自动连接");
        __weak P17Bridge *ws = self;
        [self call:@"start" params:nil completion:^(NSDictionary<NSString *, id> *startReply, NSString *startError) {
            [ws storeStatus:startReply error:startError];
        }];
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        launcher_home_refresh();
    });
}

@end

// 「启动游戏」之前的收尾：托管侧关 Steam 会话、撤回语言覆盖（有下载在写 Mods/ 时它留着会话，这时不能启动），
// 然后关桥。桥不在（非引擎模式 / 启动钩没报到 / 已关）直接放行。
void launcher_bridge_prepare_handover(void (^done)(BOOL ok))
{
    P17Bridge *bridge = P17Bridge.shared;
    if (bridge.closed || glfwIosLauncherReady() == 0) {
        done(YES);
        return;
    }
    [bridge call:@"close" params:nil completion:^(NSDictionary<NSString *, id> *reply, NSString *error) {
        BOOL busy = [reply[@"busy"] boolValue];
        if (error == nil && !busy) {
            bridge.closed = YES;
            glfwIosLauncherClose();
        }
        append_log(busy ? "启动器桥：close——工坊还有下载在跑，桥留着"
                        : (error ? "启动器桥：close 没有回复，桥关上" : "启动器桥：托管侧已收尾，桥关闭"));
        done(!busy);
    }];
}

// Steam 记住的登录（Session.WriteLogin：账号一行、refresh token 一行，在 app 私有目录）。
// 只报"记住了谁"：在不在线是连上之后才知道的事。令牌不读出来。
NSString *launcher_steam_account(void)
{
    NSString *path = [port17_home() stringByAppendingPathComponent:@"Library/Application Support/Port17/steam/login"];
    NSString *all = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    NSArray<NSString *> *lines = [all componentsSeparatedByString:@"\n"];
    if (lines.count >= 2 && lines[0].length > 0 && lines[1].length > 0)
        return lines[0];
    return nil;
}

// The Tools page's cloud-save page uses the same bridge as the Workshop page. Keeping the entry point here
// avoids exposing P17Bridge (and its serial queue) to another translation unit.
void launcher_cloud_call(NSString *op, NSDictionary<NSString *, id> *params,
                         void (^done)(NSDictionary<NSString *, id> *reply, NSString *error))
{
    [P17Bridge.shared call:op params:params completion:done];
}

// ---- 小件 ----

static NSString *P17Str(id value)
{
    if ([value isKindOfClass:NSString.class])
        return value;
    return value ? [value description] : @"";
}

static NSString *P17ASCIIEscape(NSString *text)
{
    NSMutableString *escaped = [NSMutableString stringWithCapacity:text.length];
    for (NSUInteger at = 0; at < text.length; at++) {
        unichar c = [text characterAtIndex:at];
        if (c == '"' || c == '\\')
            [escaped appendFormat:@"\\%C", c];
        else if (c < 0x20)
            [escaped appendFormat:@"\\u%04x", c];
        else if (c <= 0x7e)
            [escaped appendFormat:@"%C", c];
        else if (c >= 0xd800 && c <= 0xdbff && at + 1 < text.length)
        {
            unichar next = [text characterAtIndex:at + 1];
            if (next >= 0xdc00 && next <= 0xdfff) {
                [escaped appendFormat:@"\\u%04x\\u%04x", c, next];
                at++;
            }
            else
                [escaped appendString:@"\\uFFFD"];
        }
        else if (c >= 0xd800 && c <= 0xdfff)
            [escaped appendString:@"\\uFFFD"];
        else
            [escaped appendFormat:@"\\u%04x", c];
    }
    return escaped;
}

static void P17SaveInvalidReply(NSString *op, NSString *text, NSError *error)
{
    NSString *docs = port17_docs_dir();
    if (text.length)
        [text writeToFile:[docs stringByAppendingPathComponent:@"port17-bridge-invalid.json"]
               atomically:YES encoding:NSUTF8StringEncoding error:nil];
    boot_log([NSString stringWithFormat:@"桥：%@ 回复不是 JSON（%lu 字节，%@）；原文存 port17-bridge-invalid.json",
              op, (unsigned long)text.length, error.localizedDescription ?: @"unknown"]);
}

static NSString *P17Size(long long bytes)
{
    if (bytes >= 1073741824LL)
        return [NSString stringWithFormat:@"%.2f GB", bytes / 1073741824.0];
    if (bytes >= 1048576LL)
        return [NSString stringWithFormat:@"%.1f MB", bytes / 1048576.0];
    if (bytes >= 1024LL)
        return [NSString stringWithFormat:@"%.0f KB", bytes / 1024.0];
    return [NSString stringWithFormat:@"%lld B", bytes];
}

static NSString *P17Date(long long unix)
{
    if (unix <= 0)
        return @"";
    return [NSDateFormatter localizedStringFromDate:[NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)unix]
                                           dateStyle:NSDateFormatterMediumStyle timeStyle:NSDateFormatterNoStyle];
}

// 工坊条目的状态字（Downloads 的 ItemState，按启动器语言）
static NSString *P17StateText(NSDictionary<NSString *, id> *item)
{
    NSInteger state = [item[@"state"] integerValue];
    switch (state) {
        case 0: return P17L(@"未安装", @"Not installed");
        case 1: return P17L(@"已是最新", @"Up to date");
        case 2: return P17L(@"有更新", @"Update available");
        case 3: return P17L(@"已安装（版本未知）", @"Installed (version unknown)");
        case 4: return P17L(@"等待下载", @"Waiting to download");
        case 5: return [NSString stringWithFormat:P17L(@"下载中 %.0f%%", @"Downloading %.0f%%"), [item[@"progress"] doubleValue] * 100];
        case 6: return P17L(@"安装中……", @"Installing…");
        case 7: {
            NSString *e = P17Str(item[@"error"]);
            return e.length ? [P17L(@"已装好：", @"Installed: ") stringByAppendingString:e] : P17L(@"已装好", @"Installed");
        }
        case 8: return [P17L(@"失败：", @"Failed: ") stringByAppendingString:P17Str(item[@"error"])];
        default: return @"";
    }
}

// 搜索结果的状态（托管侧给的，加上下载列表里已经装好的）
static NSString *P17ResultState(NSString *state)
{
    if ([state isEqualToString:@"Installed"])
        return P17L(@"已安装", @"Installed");
    if ([state isEqualToString:@"Outdated"])
        return P17L(@"有更新", @"Update available");
    if ([state isEqualToString:@"Untracked"])
        return P17L(@"已安装（版本未知）", @"Installed (version unknown)");
    return P17L(@"未安装", @"Not installed");
}

// ---- 二维码：CoreImage 生成（一个码块一个像素），再整数倍最近邻放大到白底位图上，四周留 4 个码块 ----
// （直接对 CIImage 做缩放是线性插值：放大十几倍后每个码块的边都是渐变，手机扫得慢甚至扫不出）

static UIImage *P17QrImage(NSString *text, CGFloat points)
{
    NSData *message = [text dataUsingEncoding:NSUTF8StringEncoding];
    CIFilter *generator = [CIFilter filterWithName:@"CIQRCodeGenerator"];
    if (!generator || message.length == 0)
        return nil;
    [generator setValue:message forKey:@"inputMessage"];
    [generator setValue:@"M" forKey:@"inputCorrectionLevel"];
    CIImage *code = generator.outputImage;
    if (!code)
        return nil;
    static CIContext *context;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        context = [CIContext contextWithOptions:@{kCIContextUseSoftwareRenderer: @YES}];
    });
    CGRect extent = code.extent;
    if (extent.size.width < 1 || extent.size.height < 1)
        return nil;
    CGImageRef small = [context createCGImage:code fromRect:extent];
    if (!small)
        return nil;
    CGFloat scale = UIScreen.mainScreen.scale;
    NSInteger unit = (NSInteger)floor(points * scale / (extent.size.width + 8)); // 一个码块占几个像素
    if (unit < 1)
        unit = 1;
    CGFloat modules = extent.size.width + 8, quiet = 4 * unit;
    CGFloat side = modules * unit;
    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    CGContextRef bitmap = CGBitmapContextCreate(NULL, (size_t)side, (size_t)side, 8, 0, colorSpace, kCGImageAlphaPremultipliedLast);
    UIImage *result = nil;
    if (bitmap) {
        CGContextSetInterpolationQuality(bitmap, kCGInterpolationNone);
        CGContextSetRGBFillColor(bitmap, 1, 1, 1, 1);
        CGContextFillRect(bitmap, CGRectMake(0, 0, side, side));
        CGContextDrawImage(bitmap, CGRectMake(quiet, quiet, extent.size.width * unit, extent.size.height * unit), small);
        CGImageRef image = CGBitmapContextCreateImage(bitmap);
        if (image) {
            result = [UIImage imageWithCGImage:image scale:scale orientation:UIImageOrientationUp];
            CGImageRelease(image);
        }
        CGContextRelease(bitmap);
    }
    CGImageRelease(small);
    CGColorSpaceRelease(colorSpace);
    return result;
}

// ---- 条目的行：预览图 + 标题 + 副标题 + 右侧状态字 ----

static NSCache<NSString *, UIImage *> *P17Images(void)
{
    static NSCache<NSString *, UIImage *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [NSCache new];
        cache.totalCostLimit = 24 * 1024 * 1024;
    });
    return cache;
}

@interface P17ItemCell : UITableViewCell
@property (strong, nonatomic) UIImageView *preview;
@property (strong, nonatomic) UILabel *title;
@property (strong, nonatomic) UILabel *subtitle;
@property (strong, nonatomic) UILabel *badge;
@property (strong, nonatomic) UIProgressView *progress;
@property (strong, nonatomic) UIActivityIndicatorView *imageSpinner;
@property (nonatomic) NSInteger generation;
- (void)showPreview:(NSString *)url;
@end

@implementation P17ItemCell
{
    NSURLSessionDataTask *_task;
}
- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier
{
    if ((self = [super initWithStyle:UITableViewCellStyleDefault reuseIdentifier:reuseIdentifier])) {
        self.backgroundColor = UIColor.clearColor;
        _preview = [[UIImageView alloc] init];
        _preview.contentMode = UIViewContentModeScaleAspectFill;
        _preview.clipsToBounds = YES;
        _preview.layer.cornerRadius = 10;
        _preview.backgroundColor = [UIColor colorWithWhite:1 alpha:0.08];
        _title = launcher_label(15, UIFontWeightSemibold, UIColor.labelColor);
        _title.numberOfLines = 2;
        _subtitle = launcher_label(12, UIFontWeightRegular, UIColor.secondaryLabelColor);
        _subtitle.numberOfLines = 3;
        _badge = launcher_label(12, UIFontWeightSemibold, port17_accent());
        _badge.numberOfLines = 2;
        _badge.textAlignment = NSTextAlignmentRight;
        [_badge setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
        [_badge setContentCompressionResistancePriority:UILayoutPriorityDefaultHigh forAxis:UILayoutConstraintAxisHorizontal];
        _progress = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleBar];
        _progress.progressTintColor = port17_accent();
        _progress.trackTintColor = [UIColor colorWithWhite:1 alpha:0.16];
        _progress.layer.cornerRadius = 1.5;
        _progress.layer.masksToBounds = YES;
        _progress.hidden = YES;
        [_preview addSubview:_progress];
        _imageSpinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
        _imageSpinner.color = port17_accent();
        _imageSpinner.hidesWhenStopped = YES;
        [_preview addSubview:_imageSpinner];
        UIView *content = self.contentView;
        [content addSubview:_preview];
        [content addSubview:_title];
        [content addSubview:_subtitle];
        [content addSubview:_badge];
        UILayoutGuide *margin = content.layoutMarginsGuide;
        [NSLayoutConstraint activateConstraints:@[
            [_preview.leadingAnchor constraintEqualToAnchor:margin.leadingAnchor],
            [_preview.topAnchor constraintEqualToAnchor:content.topAnchor constant:10],
            [_preview.widthAnchor constraintEqualToConstant:56],
            [_preview.heightAnchor constraintEqualToConstant:56],
            [_preview.bottomAnchor constraintLessThanOrEqualToAnchor:content.bottomAnchor constant:-10], // 文字短时行高也容得下图
            [_progress.leadingAnchor constraintEqualToAnchor:_preview.leadingAnchor constant:2],
            [_progress.trailingAnchor constraintEqualToAnchor:_preview.trailingAnchor constant:-2],
            [_progress.bottomAnchor constraintEqualToAnchor:_preview.bottomAnchor constant:-5],
            [_imageSpinner.centerXAnchor constraintEqualToAnchor:_preview.centerXAnchor],
            [_imageSpinner.centerYAnchor constraintEqualToAnchor:_preview.centerYAnchor],
            [_title.topAnchor constraintEqualToAnchor:content.topAnchor constant:10],
            [_title.leadingAnchor constraintEqualToAnchor:_preview.trailingAnchor constant:12],
            [_title.trailingAnchor constraintLessThanOrEqualToAnchor:_badge.leadingAnchor constant:-8],
            [_badge.trailingAnchor constraintEqualToAnchor:margin.trailingAnchor],
            [_badge.centerYAnchor constraintEqualToAnchor:content.centerYAnchor],
            [_badge.widthAnchor constraintLessThanOrEqualToConstant:104],
            [_subtitle.topAnchor constraintEqualToAnchor:_title.bottomAnchor constant:2],
            [_subtitle.leadingAnchor constraintEqualToAnchor:_title.leadingAnchor],
            [_subtitle.trailingAnchor constraintEqualToAnchor:margin.trailingAnchor],
            [_subtitle.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-10],
        ]];
    }
    return self;
}

// 预览图：缓存里有就用，没有取一次（复用给了别的行就不再往里放）
- (void)showPreview:(NSString *)url
{
    [_task cancel];
    _task = nil;
    self.generation++;
    NSInteger generation = self.generation;
    self.preview.image = nil;
    self.progress.hidden = YES;
    self.progress.progress = 0;
    [self.imageSpinner stopAnimating];
    if (url.length == 0)
        return;
    UIImage *hit = [P17Images() objectForKey:url];
    if (hit) {
        self.preview.image = hit;
        [self.imageSpinner stopAnimating];
        return;
    }
    [self.imageSpinner startAnimating];
    __weak P17ItemCell *ws = self;
    _task = [NSURLSession.sharedSession dataTaskWithURL:[NSURL URLWithString:url]
                                     completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        (void)response;
        NSInteger cost = (NSInteger)data.length;
        UIImage *image = (error == nil && data.length > 0) ? [UIImage imageWithData:data] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            P17ItemCell *me = ws;
            if (!me || me.generation != generation)
                return;
            [me.imageSpinner stopAnimating];
            me.preview.image = image;
            if (!image)
                me.preview.image = [UIImage systemImageNamed:@"square.grid.2x2"];
            if (image)
                [P17Images() setObject:image forKey:url cost:cost];
        });
    }];
    [_task resume];
}

- (void)prepareForReuse
{
    [super prepareForReuse];
    self.progress.hidden = YES;
    self.progress.progress = 0;
    [self.imageSpinner stopAnimating];
    [self showPreview:nil];
}

@end

// 搜索首屏的骨架：形状和真实结果行一致，比一整块 spinner 更能说明“在等数据”。
@interface P17SkeletonCell : UITableViewCell
@end

@implementation P17SkeletonCell
- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier
{
    if ((self = [super initWithStyle:UITableViewCellStyleDefault reuseIdentifier:reuseIdentifier])) {
        self.backgroundColor = UIColor.clearColor;
        UIView *preview = [UIView new];
        preview.translatesAutoresizingMaskIntoConstraints = NO;
        preview.backgroundColor = [UIColor colorWithWhite:1 alpha:0.08];
        preview.layer.cornerRadius = 10;
        UIView *title = [UIView new];
        title.translatesAutoresizingMaskIntoConstraints = NO;
        title.backgroundColor = [UIColor colorWithWhite:1 alpha:0.13];
        title.layer.cornerRadius = 5;
        UIView *line1 = [UIView new];
        line1.translatesAutoresizingMaskIntoConstraints = NO;
        line1.backgroundColor = [UIColor colorWithWhite:1 alpha:0.08];
        line1.layer.cornerRadius = 4;
        UIView *line2 = [UIView new];
        line2.translatesAutoresizingMaskIntoConstraints = NO;
        line2.backgroundColor = [UIColor colorWithWhite:1 alpha:0.08];
        line2.layer.cornerRadius = 4;
        UIView *content = self.contentView;
        [content addSubview:preview];
        [content addSubview:title];
        [content addSubview:line1];
        [content addSubview:line2];
        UILayoutGuide *margin = content.layoutMarginsGuide;
        [NSLayoutConstraint activateConstraints:@[
            [preview.leadingAnchor constraintEqualToAnchor:margin.leadingAnchor],
            [preview.centerYAnchor constraintEqualToAnchor:content.centerYAnchor],
            [preview.widthAnchor constraintEqualToConstant:56],
            [preview.heightAnchor constraintEqualToConstant:56],
            [title.leadingAnchor constraintEqualToAnchor:preview.trailingAnchor constant:12],
            [title.topAnchor constraintEqualToAnchor:content.topAnchor constant:14],
            [title.heightAnchor constraintEqualToConstant:15],
            [line1.leadingAnchor constraintEqualToAnchor:title.leadingAnchor],
            [line1.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:9],
            [line1.heightAnchor constraintEqualToConstant:10],
            [line2.leadingAnchor constraintEqualToAnchor:title.leadingAnchor],
            [line2.topAnchor constraintEqualToAnchor:line1.bottomAnchor constant:8],
            [line2.heightAnchor constraintEqualToConstant:10],
            [line2.trailingAnchor constraintEqualToAnchor:margin.trailingAnchor],
            [line2.bottomAnchor constraintLessThanOrEqualToAnchor:content.bottomAnchor constant:-14],
        ]];
    }
    return self;
}
@end

// ---- 页面：上面两张卡（Steam 登录、工坊操作），下面两张表（搜索结果、下载列表）----

static const NSInteger P17SecResults = 0, P17SecList = 1;

@interface P17SteamPageVC : UIViewController <UITextFieldDelegate, UITableViewDataSource, UITableViewDelegate>
@property (weak, nonatomic) LauncherVC *root;
@property (strong, nonatomic) UITableView *list;
// 没有桥时的说明卡
@property (strong, nonatomic) UIView *noteCard;
// Steam 卡
@property (strong, nonatomic) UIView *steamCard;
@property (strong, nonatomic) UILabel *stateLabel, *messageLabel;
@property (strong, nonatomic) UIImageView *qrView;
@property (strong, nonatomic) UIStackView *formStack, *codeStack;
@property (strong, nonatomic) UITextField *accountField, *passwordField, *codeField;
@property (strong, nonatomic) UIButton *connectButton, *signOutButton;
@property (strong, nonatomic) UISwitch *playingSwitch;
@property (strong, nonatomic) UIView *playingRow;
// 工坊卡
@property (strong, nonatomic) UIView *workshopCard;
@property (strong, nonatomic) UITextField *searchField;
@property (strong, nonatomic) UIButton *searchButton, *selectButton, *downloadButton, *cancelButton;
@property (strong, nonatomic) UILabel *statusLabel;
@property (strong, nonatomic) UIActivityIndicatorView *searchSpinner;
@property (strong, nonatomic) UIProgressView *downloadProgress;
// 状态
@property (copy, nonatomic) NSString *state, *account, *message, *codePrompt, *qr;
@property (copy, nonatomic) NSString *managedStatus, *localNote, *bridgeError, *itemsSignature;
@property (strong, nonatomic) NSArray<NSDictionary<NSString *, id> *> *items, *results;
@property (nonatomic) BOOL busy, wasBusy, remembered, playing, searched, flip, languageSent, wasReady, moreResults;
@property (nonatomic) BOOL subscriptionsRequest;       // 页面上的一次“读取订阅”请求还没回第一份应答
@property (nonatomic) BOOL searchRequest;              // search 已交给托管后台任务，searchStatus 还没拿到结果
@property (nonatomic) NSInteger chosen, page;
@property (nonatomic) NSInteger searchGeneration;      // 新搜索作废旧 searchStatus 应答
@property (copy, nonatomic) NSString *searchText;
@property (strong, nonatomic) NSTimer *timer;
@end

UIViewController *launcher_make_steam_page(LauncherVC *root)
{
    P17SteamPageVC *page = [[P17SteamPageVC alloc] init];
    page.root = root;
    return page;
}

static NSString *P17DefaultHint(void)
{
    return P17L(@"搜到的或从「我的订阅」加进来的 mod 列在下面，勾选后点「下载 / 更新选中」。",
                @"Mods found in search or added from My subscriptions appear below. Tick them, then tap Download / update selected.");
}

@implementation P17SteamPageVC

- (instancetype)init
{
    if ((self = [super init])) {
        _items = @[];
        _results = @[];
        _state = @"Off";
        _page = 1;
    }
    return self;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;
    _list = [[UITableView alloc] initWithFrame:self.view.bounds style:UITableViewStylePlain];
    _list.delegate = self;
    _list.dataSource = self;
    _list.backgroundColor = UIColor.clearColor;
    _list.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    _list.rowHeight = UITableViewAutomaticDimension;
    _list.estimatedRowHeight = 76;
    [_list registerClass:P17ItemCell.class forCellReuseIdentifier:@"item"];
    [_list registerClass:P17SkeletonCell.class forCellReuseIdentifier:@"skeleton"];
    [_list registerClass:UITableViewCell.class forCellReuseIdentifier:@"plain"];
    UILongPressGestureRecognizer *details = [[UILongPressGestureRecognizer alloc]
        initWithTarget:self action:@selector(listLongPressed:)];
    details.minimumPressDuration = 0.45;
    [_list addGestureRecognizer:details];
    _list.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_list];
    [NSLayoutConstraint activateConstraints:@[
        [_list.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [_list.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_list.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_list.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];
    _list.tableHeaderView = [self buildHeader];
    [self refreshAvailability];
}

- (void)dealloc
{
    [_timer invalidate];
}

// 容器收纳时的 appearance 回调 + 容器自己的那一份，viewWillAppear 可能来两次：计时器换新，不叠。
- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    [_timer invalidate];
    [self tick];
    _timer = [NSTimer scheduledTimerWithTimeInterval:0.6 target:self selector:@selector(tick) userInfo:nil repeats:YES];
}

- (void)viewWillDisappear:(BOOL)animated
{
    [super viewWillDisappear:animated];
    [_timer invalidate];
    _timer = nil;
    [self.view endEditing:YES];
}

- (void)viewDidLayoutSubviews
{
    [super viewDidLayoutSubviews];
    [self sizeHeader];
}

// 表头自适应（宽度跟表走）
- (void)sizeHeader
{
    UIView *header = _list.tableHeaderView;
    if (!header)
        return;
    CGFloat width = _list.bounds.size.width;
    if (fabs(header.frame.size.width - width) > 0.5)
        header.frame = CGRectMake(0, 0, width, header.frame.size.height);
    CGSize fit = [header systemLayoutSizeFittingSize:CGSizeMake(width, 0)
                          withHorizontalFittingPriority:UILayoutPriorityRequired
                                verticalFittingPriority:UILayoutPriorityFittingSizeLevel];
    if (fabs(header.frame.size.height - fit.height) > 0.5 || fabs(header.frame.size.width - width) > 0.5) {
        header.frame = CGRectMake(0, 0, width, fit.height);
        _list.tableHeaderView = header;
    }
}

- (UIView *)buildHeader
{
    __weak P17SteamPageVC *ws = self;
    // 没有桥：说清楚为什么
    UILabel *note = launcher_label(13, UIFontWeightRegular, UIColor.secondaryLabelColor);
    note.numberOfLines = 0;
    note.text = self.root.engineWaiting
        ? P17L(@"Steam 和创意工坊要引擎的运行时，正在等它起来（启动钩报到后这里自动接上）。一直是这样的话，看「工具」页的日志里有没有 [launcher] bridge installed。",
               @"Steam and the Workshop need the engine runtime. It is starting, and the page connects automatically once the startup hook reports in. If it stays this way, check the Tools tab logs for [launcher] bridge installed.")
        : P17L(@"Steam 和创意工坊要引擎的运行时（CoreCLR）：普通打开 app 没有 JIT，起不了引擎，这一页就用不上。\n\n"
               "从 LiveContainer 的「Launch with JIT」或 StikDebug 拉起 Port17，进启动器后这里就能登录 Steam、搜索和下载 mod。"
               "\n\nMod 的开关和排序不依赖它，在「Mod」页。",
               @"Steam and the Workshop need the engine runtime (CoreCLR). A normal app launch has no JIT, so it cannot start the engine or use this page.\n\n"
               "Launch Port17 from LiveContainer's Launch with JIT or through StikDebug. After the launcher opens, this page can sign in to Steam and search for or download mods."
               "\n\nMod switches and ordering do not need it; use the Mods tab.");
    _noteCard = launcher_card(note);

    // Steam 卡：状态、说明、二维码、账号密码表单、验证码表单、连接 / 退出、计时开关
    _stateLabel = launcher_label(17, UIFontWeightBold, UIColor.labelColor);
    _stateLabel.numberOfLines = 0;
    _messageLabel = launcher_label(13, UIFontWeightRegular, UIColor.secondaryLabelColor);
    _messageLabel.numberOfLines = 0;
    _qrView = [[UIImageView alloc] init];
    _qrView.contentMode = UIViewContentModeScaleAspectFit;
    _qrView.backgroundColor = UIColor.whiteColor;
    _qrView.layer.cornerRadius = 12;
    _qrView.layer.masksToBounds = YES;
    [_qrView.widthAnchor constraintEqualToConstant:200].active = YES;
    [_qrView.heightAnchor constraintEqualToConstant:200].active = YES;
    _accountField = launcher_field(P17L(@"Steam 账号名 / 邮箱", @"Steam account / email"), NO);
    _accountField.delegate = self;
    _passwordField = launcher_field(P17L(@"密码（只用这一次，不保存）", @"Password (used once, not saved)"), YES);
    _passwordField.delegate = self;
    UIButton *signIn = launcher_button(P17L(@"用账号密码登录", @"Sign in with account and password"), NO, ^(UIButton *b) { [ws signInTapped:b]; });
    _formStack = launcher_stack(@[_accountField, _passwordField, signIn], UILayoutConstraintAxisVertical, 8);
    _codeField = launcher_field(P17L(@"验证码", @"Verification code"), NO);
    _codeField.keyboardType = UIKeyboardTypeNumberPad;
    _codeField.delegate = self;
    UIButton *sendCode = launcher_button(P17L(@"提交验证码", @"Submit code"), NO, ^(UIButton *b) { [ws codeTapped:b]; });
    _codeStack = launcher_stack(@[_codeField, sendCode], UILayoutConstraintAxisVertical, 8);
    _connectButton = launcher_small_button(P17L(@"连接 Steam", @"Connect Steam"), ^(UIButton *b) { [ws connectTapped:b]; });
    _signOutButton = launcher_small_button(P17L(@"退出登录", @"Sign out"), ^(UIButton *b) { [ws signOutTapped:b]; });
    UIStackView *row = launcher_stack(@[_connectButton, _signOutButton], UILayoutConstraintAxisHorizontal, 8);
    row.alignment = UIStackViewAlignmentCenter;
    _playingSwitch = [UISwitch new];
    _playingSwitch.onTintColor = port17_accent();
    [_playingSwitch addTarget:self action:@selector(playingChanged) forControlEvents:UIControlEventValueChanged];
    _playingRow = launcher_switch_row(P17L(@"在 Steam 上计时", @"Count Steam playtime"),
        P17L(@"开：启动器连着 Steam 期间，向 Steam 计入 RimWorld 的游戏时间（要有记住的登录）。",
             @"On: while the launcher is connected to Steam, report RimWorld playtime to Steam (requires a remembered sign-in)."),
        _playingSwitch);
    UIStackView *steam = launcher_stack(@[_stateLabel, _messageLabel, _qrView, _formStack, _codeStack, row, _playingRow],
                                        UILayoutConstraintAxisVertical, 12);
    _steamCard = launcher_card(steam);

    // 工坊卡：搜索、订阅 / 检查更新 / 全选、下载、状态
    _searchField = launcher_field(P17L(@"搜创意工坊：mod 名 / 关键词", @"Search Workshop: mod name / keywords"), NO);
    _searchField.delegate = self;
    _searchField.returnKeyType = UIReturnKeySearch;
    _searchField.clearButtonMode = UITextFieldViewModeWhileEditing;
    _searchButton = launcher_button(P17L(@"搜索", @"Search"), NO, ^(UIButton *b) { [ws searchTapped:b page:1 append:NO]; });
    _searchSpinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    _searchSpinner.color = port17_accent();
    _searchSpinner.hidesWhenStopped = YES;
    [_searchSpinner.widthAnchor constraintEqualToConstant:20].active = YES;
    [_searchSpinner.heightAnchor constraintEqualToConstant:20].active = YES;
    UIStackView *searchRow = launcher_stack(@[_searchField, _searchButton, _searchSpinner], UILayoutConstraintAxisHorizontal, 8);
    UIButton *subs = launcher_small_button(P17L(@"我的订阅", @"My subscriptions"), ^(UIButton *b) { [ws subsTapped:b]; });
    UIButton *check = launcher_small_button(P17L(@"检查更新", @"Check updates"), ^(UIButton *b) { [ws checkTapped:b]; });
    _selectButton = launcher_small_button(P17L(@"全选", @"Select all"), ^(UIButton *b) { [ws selectTapped:b]; });
    UIStackView *tools = launcher_stack(@[subs, check, _selectButton], UILayoutConstraintAxisHorizontal, 8);
    tools.distribution = UIStackViewDistributionFillEqually;
    _downloadButton = launcher_button(P17L(@"下载 / 更新选中", @"Download / update selected"), YES, ^(UIButton *b) { [ws downloadTapped:b]; });
    _cancelButton = launcher_small_button(P17L(@"取消", @"Cancel"), ^(UIButton *b) { [ws cancelDownloadTapped:b]; });
    UIStackView *downloadRow = launcher_stack(@[_downloadButton, _cancelButton], UILayoutConstraintAxisHorizontal, 8);
    downloadRow.alignment = UIStackViewAlignmentCenter;
    _downloadProgress = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleBar];
    _downloadProgress.progressTintColor = port17_accent();
    _downloadProgress.trackTintColor = [UIColor colorWithWhite:1 alpha:0.16];
    _downloadProgress.hidden = YES;
    _statusLabel = launcher_label(12, UIFontWeightRegular, UIColor.secondaryLabelColor);
    _statusLabel.numberOfLines = 0;
    UIStackView *workshop = launcher_stack(@[searchRow, tools, downloadRow, _downloadProgress, _statusLabel],
                                           UILayoutConstraintAxisVertical, 10);
    _workshopCard = launcher_card(workshop);

    UIStackView *column = launcher_stack(@[_noteCard, _steamCard, _workshopCard], UILayoutConstraintAxisVertical, 12);
    UIView *header = [UIView new];
    [header addSubview:column];
    [NSLayoutConstraint activateConstraints:@[
        [column.topAnchor constraintEqualToAnchor:header.topAnchor constant:12],
        [column.leadingAnchor constraintEqualToAnchor:header.leadingAnchor constant:20],
        [column.trailingAnchor constraintEqualToAnchor:header.trailingAnchor constant:-20],
        [column.bottomAnchor constraintEqualToAnchor:header.bottomAnchor constant:-12],
    ]];
    return header;
}

// 桥在不在：在就出两张卡，不在只出说明
- (void)refreshAvailability
{
    BOOL ready = P17Bridge.shared.ready;
    _noteCard.hidden = ready;
    _steamCard.hidden = !ready;
    _workshopCard.hidden = !ready;
    if (!ready)
        [self.searchSpinner stopAnimating];
    [self sizeHeader];
    [self.list reloadData];
}

// 每 0.6 秒：桥在、没别的请求在跑时，轮流问 status / items
- (void)tick
{
    P17Bridge *bridge = P17Bridge.shared;
    BOOL ready = bridge.ready;
    if (ready != self.wasReady) {
        self.wasReady = ready;
        [self refreshAvailability];
        if (ready)
            boot_log(@"创意工坊：启动器桥已接上，开始轮询 Steam / 工坊状态");
    }
    if (!ready || bridge.inFlightCount > 0)
        return;
    if (!self.languageSent) {
        // 页面重建时会回到这里，所以语言切换后的下一个 tick 会把新选择告诉托管侧。
        self.languageSent = YES;
        [bridge call:@"lang" params:@{@"zh": @(port17_ui_chinese())} completion:^(NSDictionary<NSString *, id> *reply, NSString *error) {
            (void)reply;
            if (error)
                boot_log([NSString stringWithFormat:@"创意工坊：告诉托管侧语言时桥没接上（%@）", error]);
        }];
        return;
    }
    if (self.searchRequest) {
        NSInteger generation = self.searchGeneration;
        [bridge call:@"searchStatus" params:nil completion:^(NSDictionary<NSString *, id> *reply, NSString *error) {
            [self applySearchReply:reply error:error generation:generation];
        }];
        return;
    }
    NSString *op = self.flip ? @"items" : @"status";
    self.flip = !self.flip;
    [bridge call:op params:nil completion:^(NSDictionary<NSString *, id> *reply, NSString *error) {
        if (error || ![reply[@"ok"] boolValue]) {
            self.bridgeError = error ?: P17Str(reply[@"error"]);
            [self showStatus];
            return;
        }
        self.bridgeError = nil;
        if ([op isEqualToString:@"status"])
            [self applyStatus:reply];
        else
            [self applyItems:reply];
    }];
}

// ---- 状态 → 界面 ----

- (void)applyStatus:(NSDictionary<NSString *, id> *)s
{
    P17Bridge.shared.lastStatus = s;
    self.state = P17Str(s[@"state"]);
    self.account = P17Str(s[@"account"]);
    self.message = P17Str(s[@"message"]);
    self.codePrompt = P17Str(s[@"codePrompt"]);
    self.remembered = [s[@"remembered"] boolValue];
    self.playing = [s[@"playing"] boolValue];
    self.chosen = [s[@"chosen"] integerValue];
    if (s[@"status"])
        self.managedStatus = P17Str(s[@"status"]);
    NSString *qr = P17Str(s[@"qr"]);
    if (![qr isEqualToString:self.qr]) {
        self.qr = qr;
        self.qrView.image = qr.length ? P17QrImage(qr, 200) : nil;
    }
    [self layoutSteamCard];
    [self updateButtons];
    [self showStatus];
    if ([self.state isEqualToString:@"Off"] && self.remembered && !P17Bridge.shared.autoStartSent) {
        P17Bridge.shared.autoStartSent = YES;
        boot_log(@"创意工坊：发现记住的登录，自动连接 Steam");
        [P17Bridge.shared call:@"start" params:nil completion:^(NSDictionary<NSString *, id> *reply, NSString *error) {
            if (error || ![reply[@"ok"] boolValue]) {
                self.localNote = error ?: P17Str(reply[@"error"]);
                [self showStatus];
            } else {
                [self applyStatus:reply];
            }
        }];
        return;
    }
    if ([self.state isEqualToString:@"Online"] && !P17Bridge.shared.subscriptionsSent && !self.subscriptionsRequest && !self.busy)
        [self loadSubscriptions:nil automatic:YES];
}

- (void)applyItems:(NSDictionary<NSString *, id> *)reply
{
    id items = reply[@"items"];
    self.items = [items isKindOfClass:NSArray.class] ? items : @[];
    self.busy = [reply[@"busy"] boolValue];
    if (reply[@"status"])
        self.managedStatus = P17Str(reply[@"status"]);
    NSDictionary<NSString *, id> *download = reply[@"download"];
    if ([download isKindOfClass:NSDictionary.class]) {
        BOOL active = [download[@"active"] boolValue];
        _downloadProgress.hidden = !active;
        _downloadProgress.progress = (float)[download[@"progress"] doubleValue];
    } else {
        _downloadProgress.hidden = YES;
    }
    if (self.wasBusy && !self.busy) {
        // 一批下载收工：Mods/ 变了（Mod 页重扫），报告取出来给人看
        launcher_mods_note_change();
        [P17Bridge.shared call:@"report" params:nil completion:^(NSDictionary<NSString *, id> *r, NSString *error) {
            NSArray *lines = error ? nil : r[@"lines"];
            if ([lines isKindOfClass:NSArray.class] && lines.count && self.view.window && !self.presentedViewController)
                launcher_show_text(self, P17L(@"下载报告", @"Download report"), [lines componentsJoinedByString:@"\n"]);
        }];
    }
    self.wasBusy = self.busy;
    [self updateButtons];
    [self showStatus];
    // 只在列表真变了时重载（下载中每一下进度都算），免得滚动时跳
    NSMutableArray<NSString *> *signature = [NSMutableArray array];
    for (NSDictionary<NSString *, id> *item in self.items)
        [signature addObject:[NSString stringWithFormat:@"%@|%@|%@|%.1f|%d|%@", P17Str(item[@"id"]), P17Str(item[@"title"]),
                              P17Str(item[@"state"]), [item[@"progress"] doubleValue], [item[@"selected"] boolValue], P17Str(item[@"error"])]];
    NSString *joined = [signature componentsJoinedByString:@";"];
    if (![joined isEqualToString:self.itemsSignature]) {
        self.itemsSignature = joined;
        [self.list reloadData];
    }
}

- (void)layoutSteamCard
{
    NSString *state = self.state;
    BOOL signedOut = [state isEqualToString:@"SignedOut"];
    BOOL needCode = [state isEqualToString:@"NeedCode"];
    BOOL waiting = [state isEqualToString:@"WaitingApproval"];
    BOOL online = [state isEqualToString:@"Online"];
    NSString *title = @"Steam";
    if ([state isEqualToString:@"Off"]) title = P17L(@"未连接 Steam", @"Not connected to Steam");
    else if ([state isEqualToString:@"Connecting"]) title = P17L(@"正在连接 Steam……", @"Connecting to Steam…");
    else if (signedOut) title = P17L(@"登录 Steam", @"Sign in to Steam");
    else if ([state isEqualToString:@"Authenticating"]) title = P17L(@"正在验证……", @"Authenticating…");
    else if (needCode) title = P17L(@"需要验证码", @"Verification code needed");
    else if (waiting) title = P17L(@"等待确认", @"Waiting for confirmation");
    else if ([state isEqualToString:@"LoggingOn"]) title = P17L(@"正在登录……", @"Signing in…");
    else if (online) title = self.account.length ? [NSString stringWithFormat:P17L(@"已登录：%@", @"Signed in: %@"), self.account] : P17L(@"已登录", @"Signed in");
    _stateLabel.text = title;
    NSString *message = self.message;
    if (needCode && self.codePrompt.length)
        message = self.codePrompt;
    else if (signedOut && message.length == 0)
        message = P17L(@"用 Steam 手机 App 扫码，或在下面输入账号名和密码。密码只用这一次、不保存；记住的是 Steam 发的登录令牌（在 app 私有目录，「退出登录」会删掉）。",
                       @"Scan with the Steam mobile app, or enter the account name and password below. The password is used once and not saved; what is remembered is Steam's sign-in token (in the app's private folder, deleted by Sign out).");
    else if (waiting && message.length == 0)
        message = P17L(@"在 Steam 手机 App 里确认这次登录（Steam → 通知）。",
                       @"Confirm this sign-in in the Steam mobile app (Steam → Notifications).");
    _messageLabel.text = message;
    _messageLabel.hidden = message.length == 0;
    _qrView.hidden = !((signedOut || waiting) && self.qr.length > 0);
    _formStack.hidden = !signedOut;
    _codeStack.hidden = !needCode;
    _connectButton.hidden = ![state isEqualToString:@"Off"];
    _signOutButton.hidden = !self.remembered;
    _playingRow.hidden = !self.remembered;
    if (!_playingSwitch.tracking)
        _playingSwitch.on = self.playing;
    [self sizeHeader];
}

- (void)updateButtons
{
    UIButtonConfiguration *searchConfig = _searchButton.configuration;
    searchConfig.title = self.searchRequest ? P17L(@"取消", @"Cancel") : P17L(@"搜索", @"Search");
    _searchButton.configuration = searchConfig;
    _searchButton.enabled = YES;
    if (self.searchRequest)
        [_searchSpinner startAnimating];
    else
        [_searchSpinner stopAnimating];
    UIButtonConfiguration *config = _downloadButton.configuration;
    config.title = self.busy ? P17L(@"下载中……", @"Downloading…") : [NSString stringWithFormat:P17L(@"下载 / 更新选中（%ld）", @"Download / update selected (%ld)"), (long)self.chosen];
    _downloadButton.configuration = config;
    _downloadButton.enabled = self.chosen > 0 && !self.busy;
    _cancelButton.hidden = !self.busy;
    _cancelButton.enabled = self.busy;
    config = _selectButton.configuration;
    config.title = self.chosen > 0 ? P17L(@"全不选", @"Deselect all") : P17L(@"全选", @"Select all");
    _selectButton.configuration = config;
    _selectButton.enabled = !self.busy;
}

- (void)showStatus
{
    NSString *text = self.managedStatus.length ? self.managedStatus
                                               : (self.localNote.length ? self.localNote : (self.bridgeError.length
                                                     ? [NSString stringWithFormat:P17L(@"桥出错：%@（会自动重试）", @"Bridge error: %@ (will retry automatically)"), self.bridgeError]
                                                     : P17DefaultHint()));
    _statusLabel.text = text;
    [self sizeHeader];
}

// 搜索结果的状态：下载列表里已经装好的算已安装
- (NSString *)stateOfResult:(NSDictionary<NSString *, id> *)one
{
    NSString *identifier = P17Str(one[@"id"]);
    for (NSDictionary<NSString *, id> *item in self.items) {
        if ([P17Str(item[@"id"]) isEqualToString:identifier]) {
            NSInteger state = [item[@"state"] integerValue];
            if (state == 1 || state == 7)
                return P17L(@"已安装", @"Installed");
            if (state == 2)
                return P17L(@"有更新", @"Update available");
            if (state == 3)
                return P17L(@"已安装（版本未知）", @"Installed (version unknown)");
        }
    }
    return P17ResultState(P17Str(one[@"state"]));
}

- (BOOL)resultSelected:(NSDictionary<NSString *, id> *)one
{
    NSString *identifier = P17Str(one[@"id"]);
    for (NSDictionary<NSString *, id> *item in self.items)
        if ([P17Str(item[@"id"]) isEqualToString:identifier])
            return [item[@"selected"] boolValue];
    return NO;
}

- (BOOL)resultInstalled:(NSDictionary<NSString *, id> *)one
{
    NSString *identifier = P17Str(one[@"id"]);
    for (NSDictionary<NSString *, id> *item in self.items) {
        if ([P17Str(item[@"id"]) isEqualToString:identifier]) {
            NSInteger state = [item[@"state"] integerValue];
            return state == 1 || state == 3 || state == 7;
        }
    }
    NSString *state = P17Str(one[@"state"]);
    return [state isEqualToString:@"Installed"] || [state isEqualToString:@"Untracked"];
}

// 长按看完整信息；点行仍是老语义：加入下载列表。
- (void)showResultDetail:(NSDictionary<NSString *, id> *)one
{
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    [parts addObject:P17Str(one[@"desc"])];
    long long size = [one[@"size"] longLongValue];
    if (size > 0)
        [parts addObject:[P17L(@"大小：", @"Size: ") stringByAppendingString:P17Size(size)]];
    NSString *updated = P17Date([one[@"updated"] longLongValue]);
    if (updated.length)
        [parts addObject:[P17L(@"更新：", @"Updated: ") stringByAppendingString:updated]];
    long long subs = [one[@"subs"] longLongValue];
    if (subs > 0)
        [parts addObject:[NSString stringWithFormat:P17L(@"订阅：%lld", @"Subscribers: %lld"), subs]];
    NSString *required = P17Str(one[@"required"]);
    if (required.length)
        [parts addObject:[P17L(@"依赖 ID：", @"Required IDs: ") stringByAppendingString:required]];
    [parts addObject:[P17L(@"创意工坊 ID：", @"Workshop ID: ") stringByAppendingString:P17Str(one[@"id"])]];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:P17Str(one[@"title"])
                                                                    message:[parts componentsJoinedByString:@"\n\n"]
                                                             preferredStyle:UIAlertControllerStyleAlert];
    if (![self resultInstalled:one]) {
        [alert addAction:[UIAlertAction actionWithTitle:P17L(@"加入下载列表", @"Add to download list") style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            (void)a;
            [self resultTapped:one];
        }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:P17L(@"关闭", @"Close") style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)listLongPressed:(UILongPressGestureRecognizer *)gesture
{
    if (gesture.state != UIGestureRecognizerStateBegan)
        return;
    NSIndexPath *path = [_list indexPathForRowAtPoint:[gesture locationInView:_list]];
    if (path.section == P17SecResults && path.row < (NSInteger)self.results.count)
        [self showResultDetail:self.results[(NSUInteger)path.row]];
}

// ---- 表 ----

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView
{
    (void)tableView;
    if (!P17Bridge.shared.ready)
        return 0;
    // Two stable sections: UIKit rejects a silent 1 -> 2 section change as an invalid update.
    return 2;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    (void)tableView;
    if (section == P17SecResults)
        return self.results.count == 0
            ? (self.searchRequest ? 4 : 1)
            : (NSInteger)self.results.count + (self.searchRequest || self.moreResults ? 1 : 0);
    return self.items.count ? (NSInteger)self.items.count : 1;
}

- (CGFloat)tableView:(UITableView *)tableView heightForHeaderInSection:(NSInteger)section
{
    (void)tableView; (void)section;
    return 34;
}

- (UIView *)tableView:(UITableView *)tableView viewForHeaderInSection:(NSInteger)section
{
    UILabel *label = launcher_label(13, UIFontWeightSemibold, UIColor.secondaryLabelColor);
    if (section == P17SecResults)
        label.text = self.searchRequest ? P17L(@"正在搜索工坊……", @"Searching the Workshop…")
        : !self.searched
            ? P17L(@"工坊结果", @"Workshop results")
        : self.searchText.length
            ? [NSString stringWithFormat:P17L(@"搜索「%@」的结果（%lu）", @"Results for “%@” (%lu)"), self.searchText, (unsigned long)self.results.count]
            : [NSString stringWithFormat:P17L(@"订阅最多的 mod（%lu）", @"Most subscribed mods (%lu)"), (unsigned long)self.results.count];
    else
        label.text = [NSString stringWithFormat:P17L(@"下载列表（%lu）", @"Download list (%lu)"), (unsigned long)self.items.count];
    UIView *view = [UIView new];
    view.backgroundColor = UIColor.clearColor;
    label.frame = CGRectMake(20, 6, tableView.bounds.size.width - 40, 24);
    [view addSubview:label];
    return view;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    if (indexPath.section == P17SecResults) {
        NSUInteger row = (NSUInteger)indexPath.row;
        if (row >= self.results.count) {
            if (self.searchRequest && self.results.count == 0) {
                return [tableView dequeueReusableCellWithIdentifier:@"skeleton" forIndexPath:indexPath];
            }
            UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"plain" forIndexPath:indexPath];
            cell.backgroundColor = UIColor.clearColor;
            if (self.searchRequest) {
                UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc]
                    initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
                spinner.color = port17_accent();
                [spinner startAnimating];
                cell.accessoryView = spinner;
                cell.textLabel.text = P17L(@"正在读取工坊结果……", @"Reading Workshop results…");
                cell.textLabel.textColor = UIColor.secondaryLabelColor;
            } else {
                cell.accessoryView = nil;
                if (self.results.count == 0) {
                    cell.textLabel.text = P17L(@"点「搜索」查看工坊结果。", @"Tap Search to show Workshop results.");
                    cell.textLabel.textColor = UIColor.secondaryLabelColor;
                } else {
                    cell.accessoryView = nil;
                    cell.textLabel.text = P17L(@"更多结果……", @"More results…");
                    cell.textLabel.textColor = port17_accent();
                }
            }
            cell.accessoryType = UITableViewCellAccessoryNone;
            return cell;
        }
        NSDictionary<NSString *, id> *one = self.results[row];
        P17ItemCell *cell = [tableView dequeueReusableCellWithIdentifier:@"item" forIndexPath:indexPath];
        cell.title.text = P17Str(one[@"title"]);
        NSMutableArray<NSString *> *parts = [NSMutableArray array];
        [parts addObject:[self stateOfResult:one]];
        long long size = [one[@"size"] longLongValue];
        if (size > 0)
            [parts addObject:P17Size(size)];
        NSString *updated = P17Date([one[@"updated"] longLongValue]);
        if (updated.length)
            [parts addObject:[P17L(@"更新于 ", @"Updated ") stringByAppendingString:updated]];
        long long subs = [one[@"subs"] longLongValue];
        if (subs > 0)
            [parts addObject:[NSString stringWithFormat:P17L(@"%lld 人订阅", @"%lld subscribers"), subs]];
        NSString *desc = P17Str(one[@"desc"]);
        if (desc.length)
            [parts addObject:desc];
        cell.subtitle.text = [parts componentsJoinedByString:@" · "];
        cell.badge.text = nil;
        cell.accessoryType = [self resultSelected:one] ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
        [cell showPreview:P17Str(one[@"preview"])];
        return cell;
    }
    if (self.items.count == 0) {
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"plain" forIndexPath:indexPath];
        cell.backgroundColor = UIColor.clearColor;
            cell.textLabel.text = P17L(@"还没有条目：搜索后点一条结果，或点「我的订阅」 / 「检查更新」。",
                                       @"No entries yet: search, tap a result, or use My subscriptions / Check updates.");
        cell.textLabel.textColor = UIColor.secondaryLabelColor;
        cell.textLabel.numberOfLines = 0;
        cell.accessoryType = UITableViewCellAccessoryNone;
        return cell;
    }
    NSDictionary<NSString *, id> *item = self.items[(NSUInteger)indexPath.row];
    P17ItemCell *cell = [tableView dequeueReusableCellWithIdentifier:@"item" forIndexPath:indexPath];
    cell.title.text = P17Str(item[@"title"]);
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if ([item[@"collection"] boolValue])
        [parts addObject:P17L(@"合集（里面的 mod 已各自列出）", @"Collection (its mods are listed separately)")];
    long long size = [item[@"size"] longLongValue];
    if (size > 0)
        [parts addObject:P17Size(size)];
    if ([item[@"requiredBy"] longLongValue] > 0)
        [parts addObject:[NSString stringWithFormat:P17L(@"另一个 mod（%@）需要它", @"Required by another mod (%@)"), P17Str(item[@"requiredBy"])]];
    cell.subtitle.text = [parts componentsJoinedByString:@" · "];
    cell.badge.text = P17StateText(item);
    NSInteger state = [item[@"state"] integerValue];
    cell.badge.textColor = state == 8 ? UIColor.systemRedColor : (state == 7 || state == 1) ? UIColor.systemGreenColor : port17_accent();
    cell.accessoryType = [item[@"selected"] boolValue] ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    [cell showPreview:nil];
    if (state == 4 || state == 5 || state == 6) {
        cell.progress.hidden = NO;
        cell.progress.progress = state == 4 ? 0 : state == 6 ? 1 : (float)[item[@"progress"] doubleValue];
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    [self.view endEditing:YES];
    if (indexPath.section == P17SecResults) {
        NSUInteger row = (NSUInteger)indexPath.row;
        if (row >= self.results.count) {
            if (!self.searchRequest && !self.moreResults)
                return;
            [self searchTapped:nil page:self.page + 1 append:YES];
            return;
        }
        [self resultTapped:self.results[row]];
        return;
    }
    if (self.items.count == 0)
        return;
    NSDictionary<NSString *, id> *item = self.items[(NSUInteger)indexPath.row];
    if ([item[@"collection"] boolValue])
        return;
    NSString *op = [item[@"selected"] boolValue] ? @"unselect" : @"select";
    [P17Bridge.shared call:op params:@{@"ids": @[item[@"id"] ?: @""]} completion:^(NSDictionary<NSString *, id> *reply, NSString *error) {
        if (!error)
            [self applyItems:reply];
    }];
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath
{
    (void)tableView;
    if (indexPath.section != P17SecList || self.items.count == 0)
        return nil;
    NSDictionary<NSString *, id> *item = self.items[(NSUInteger)indexPath.row];
    NSInteger state = [item[@"state"] integerValue];
    __weak P17SteamPageVC *ws = self;
    NSString *identifier = P17Str(item[@"id"]);
    if (state == 4 || state == 5 || state == 6) {
        UIContextualAction *cancel = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive
                                                                             title:P17L(@"取消", @"Cancel")
                                                                           handler:^(UIContextualAction *action, UIView *view, void (^done)(BOOL)) {
            (void)action; (void)view;
            [P17Bridge.shared call:@"cancelItem" params:@{@"id": identifier} completion:^(NSDictionary<NSString *, id> *reply, NSString *error) {
                if (!error)
                    [ws applyItems:reply];
            }];
            done(YES);
        }];
        return [UISwipeActionsConfiguration configurationWithActions:@[cancel]];
    }
    if (state == 8) {
        UIContextualAction *retry = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
                                                                            title:P17L(@"重试", @"Retry")
                                                                          handler:^(UIContextualAction *action, UIView *view, void (^done)(BOOL)) {
            (void)action; (void)view;
            [P17Bridge.shared call:@"retry" params:@{@"id": identifier} completion:^(NSDictionary<NSString *, id> *reply, NSString *error) {
                if (!error)
                    [ws applyItems:reply];
            }];
            done(YES);
        }];
        retry.backgroundColor = port17_accent();
        return [UISwipeActionsConfiguration configurationWithActions:@[retry]];
    }
    return nil;
}

- (void)cancelDownloadTapped:(UIButton *)sender
{
    (void)sender;
    boot_log(@"创意工坊：取消整批下载");
    [P17Bridge.shared call:@"cancelDownloads" params:nil completion:^(NSDictionary<NSString *, id> *reply, NSString *error) {
        if (!error)
            [self applyItems:reply];
    }];
}

// ---- 输入框：回车走到下一步 ----

- (BOOL)textFieldShouldReturn:(UITextField *)field
{
    if (field == _accountField) {
        [_passwordField becomeFirstResponder];
    } else if (field == _passwordField) {
        [self signInTapped:nil];
    } else if (field == _codeField) {
        [self codeTapped:nil];
    } else if (field == _searchField) {
        [self searchTapped:nil page:1 append:NO];
    }
    return YES;
}

// ---- Steam ----

- (void)connectTapped:(UIButton *)sender
{
    (void)sender;
    boot_log(@"创意工坊：连接 Steam");
    [P17Bridge.shared call:@"start" params:nil completion:^(NSDictionary<NSString *, id> *reply, NSString *error) {
        if (error || ![reply[@"ok"] boolValue])
            self.localNote = error ?: P17Str(reply[@"error"]);
        else
            [self applyStatus:reply];
        [self showStatus];
    }];
}

- (void)signInTapped:(UIButton *)sender
{
    (void)sender;
    NSString *account = [_accountField.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSString *password = _passwordField.text;
    if (account.length == 0 || password.length == 0) {
        launcher_alert(self, P17L(@"还没填完", @"Not all fields are filled"), P17L(@"账号名和密码都要填。", @"Both the account name and password are required."));
        return;
    }
    [self.view endEditing:YES];
    boot_log(@"创意工坊：用账号密码登录");
    // 密码只进这一次请求；发出去就把输入框清掉
    [P17Bridge.shared call:@"signin" params:@{@"account": account, @"password": password}
                 completion:^(NSDictionary<NSString *, id> *reply, NSString *error) {
        if (error || ![reply[@"ok"] boolValue])
            self.localNote = error ?: P17Str(reply[@"error"]);
        else
            [self applyStatus:reply];
        [self showStatus];
    }];
    _passwordField.text = @"";
}

- (void)codeTapped:(UIButton *)sender
{
    (void)sender;
    NSString *code = [_codeField.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (code.length == 0)
        return;
    [self.view endEditing:YES];
    boot_log([NSString stringWithFormat:@"创意工坊：提交验证码（%lu 位）", (unsigned long)code.length]);
    [P17Bridge.shared call:@"code" params:@{@"code": code} completion:^(NSDictionary<NSString *, id> *reply, NSString *error) {
        if (error || ![reply[@"ok"] boolValue])
            self.localNote = error ?: P17Str(reply[@"error"]);
        else
            [self applyStatus:reply];
        [self showStatus];
    }];
    _codeField.text = @"";
}

- (void)signOutTapped:(UIButton *)sender
{
    (void)sender;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:P17L(@"退出 Steam 登录？", @"Sign out of Steam?")
                                                                    message:P17L(@"记住的登录令牌会删掉（下次要重新登录）；已下载的 mod 不受影响。",
                                                                                 @"The remembered sign-in token is deleted (you must sign in again next time); downloaded mods are unaffected.")
                                                             preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:P17L(@"退出", @"Sign out") style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        (void)a;
        boot_log(@"创意工坊：退出登录");
        [P17Bridge.shared call:@"signout" params:nil completion:^(NSDictionary<NSString *, id> *reply, NSString *error) {
            if (!error)
                [self applyStatus:reply];
        }];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:P17L(@"取消", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)playingChanged
{
    BOOL on = _playingSwitch.on;
    boot_log(on ? @"创意工坊：在 Steam 上计时——开" : @"创意工坊：在 Steam 上计时——关");
    [P17Bridge.shared call:@"playing" params:@{@"on": @(on)} completion:^(NSDictionary<NSString *, id> *reply, NSString *error) {
        if (!error)
            [self applyStatus:reply];
    }];
}

// ---- 工坊 ----

- (void)searchTapped:(UIButton *)sender page:(NSInteger)page append:(BOOL)append
{
    (void)sender;
    if (self.searchRequest) {
        [P17Bridge.shared call:@"cancelSearch" params:nil completion:^(NSDictionary<NSString *, id> *reply, NSString *error) {
            [self applySearchReply:reply error:error generation:self.searchGeneration];
        }];
        return;
    }
    if (append == NO)
        [self.view endEditing:YES];
    NSString *text = [_searchField.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!append) {
        self.page = 1;
        self.searchText = text;
        self.results = @[];
        self.moreResults = NO;
        self.searched = YES;
    } else {
        text = self.searchText ?: @"";
    }
    self.searchGeneration++;
    NSInteger generation = self.searchGeneration;
    self.searchRequest = YES;
    self.localNote = P17L(@"正在搜索工坊……", @"Searching the Workshop…");
    [self updateButtons];
    self.searched = YES;
    [self.list reloadData];
    [self showStatus];
    [P17Bridge.shared call:@"search" params:@{@"text": text, @"page": @(page), @"append": @(append)}
                 completion:^(NSDictionary<NSString *, id> *reply, NSString *error) {
        [self applySearchReply:reply error:error generation:generation];
    }];
}

// search / searchStatus 的共同出口：searching=true 只是任务还在跑；结果只认本轮 generation。
- (void)applySearchReply:(NSDictionary<NSString *, id> *)reply error:(NSString *)error generation:(NSInteger)generation
{
    if (generation != self.searchGeneration)
        return;
    if (error || ![reply[@"ok"] boolValue]) {
        self.searchRequest = NO;
        self.moreResults = NO;
        self.localNote = [NSString stringWithFormat:P17L(@"搜索失败：%@", @"Search failed: %@"), error ?: P17Str(reply[@"error"])];
        [self updateButtons];
        [self.list reloadData];
        [self showStatus];
        return;
    }
    if ([reply[@"searching"] boolValue]) {
        self.localNote = P17L(@"正在搜索工坊……", @"Searching the Workshop…");
        [self showStatus];
        return;
    }
    NSArray *found = reply[@"results"];
    if (![found isKindOfClass:NSArray.class]) {
        [self applySearchReply:nil error:P17L(@"托管侧没有回结果列表", @"The managed side returned no result list") generation:generation];
        return;
    }
    self.searchRequest = NO;
    BOOL append = [reply[@"append"] boolValue];
    self.page = [reply[@"page"] integerValue] ?: (append ? self.page : 1);
    self.results = append ? [self.results arrayByAddingObjectsFromArray:found] : found;
    self.moreResults = found.count >= 30;
    [self updateButtons];
    [self.list reloadData];
    self.localNote = append ? nil : (found.count ? nil : P17L(@"没有搜到。换个关键词试试；留空点「搜索」是订阅最多的 mod。",
                                                             @"No results. Try different keywords; searching with no query lists the most subscribed mods."));
    [self showStatus];
}

- (void)resultTapped:(NSDictionary<NSString *, id> *)one
{
    NSString *state = [self stateOfResult:one];
    if ([state isEqualToString:P17L(@"已安装", @"Installed")] ||
        [state isEqualToString:P17L(@"已安装（版本未知）", @"Installed (version unknown)")]) {
        self.localNote = P17L(@"这个 mod 已经装着了。要查它有没有新版本，点「检查更新」。",
                              @"This mod is already installed. To check for a newer version, tap Check updates.");
        [self showStatus];
        return;
    }
    self.localNote = P17L(@"正在读取这个 mod 的信息……", @"Reading this mod's details…");
    [self showStatus];
    [P17Bridge.shared call:@"add" params:@{@"text": P17Str(one[@"id"])} completion:^(NSDictionary<NSString *, id> *reply, NSString *error) {
        if (error || ![reply[@"ok"] boolValue]) {
            self.localNote = [NSString stringWithFormat:P17L(@"没加上：%@", @"Could not add: %@"), error ?: P17Str(reply[@"error"])];
            [self showStatus];
            return;
        }
        self.managedStatus = @"";
        [self applyItems:reply];
        self.localNote = [NSString stringWithFormat:P17L(@"「%@」已加进下载列表并勾选，点「下载 / 更新选中」。",
                                                         @"%@ was added to the download list and ticked. Tap Download / update selected."), P17Str(one[@"title"])];
        [self showStatus];
    }];
}

- (void)subsTapped:(UIButton *)sender
{
    (void)sender;
    [self loadSubscriptions:sender automatic:NO];
}

// 有记住的登录时自动做一次；下载列表不清空，订阅条目并进去，0.4.83 起不替玩家勾选。
- (void)loadSubscriptions:(UIButton *)sender automatic:(BOOL)automatic
{
    (void)sender;
    if (self.subscriptionsRequest || self.busy)
        return;
    if (automatic)
        P17Bridge.shared.subscriptionsSent = YES;
    boot_log(@"创意工坊：读取我的订阅");
    self.localNote = P17L(@"正在读取订阅……（订阅多的话要一会儿）", @"Reading subscriptions… (this can take a while with many subscriptions)");
    [self showStatus];
    self.subscriptionsRequest = YES;
    [P17Bridge.shared call:@"subscriptions" params:nil completion:^(NSDictionary<NSString *, id> *reply, NSString *error) {
        self.subscriptionsRequest = NO;
        self.managedStatus = @"";
        if (error || ![reply[@"ok"] boolValue]) {
            self.localNote = [NSString stringWithFormat:P17L(@"没读到订阅：%@（要先登录 Steam）", @"Could not read subscriptions: %@ (sign in to Steam first)"),
                             error ?: P17Str(reply[@"error"])];
            if (automatic) {
                // A transient list failure used to restart itself every poll. Steam is demonstrably usable here;
                // show the public list once instead and leave retries to the explicit button.
                P17Bridge.shared.subscriptionsSent = YES;
                if (!self.searchRequest)
                    [self searchTapped:nil page:1 append:NO];
            }
            [self showStatus];
            return;
        }
        self.localNote = nil;
        [self applyItems:reply];
        [self showStatus];
    }];
}

- (void)checkTapped:(UIButton *)sender
{
    (void)sender;
    boot_log(@"创意工坊：检查已装 mod 的更新");
    self.localNote = P17L(@"正在检查已装的工坊 mod……", @"Checking installed Workshop mods…");
    [self showStatus];
    [P17Bridge.shared call:@"installed" params:nil completion:^(NSDictionary<NSString *, id> *reply, NSString *error) {
        self.managedStatus = @"";
        if (error || ![reply[@"ok"] boolValue]) {
            self.localNote = [NSString stringWithFormat:P17L(@"没检查成：%@", @"Could not check updates: %@"), error ?: P17Str(reply[@"error"])];
            [self showStatus];
            return;
        }
        self.localNote = nil;
        [self applyItems:reply];
        [self showStatus];
    }];
}

- (void)selectTapped:(UIButton *)sender
{
    (void)sender;
    NSString *op = self.chosen > 0 ? @"selectNone" : @"selectAll";
    [P17Bridge.shared call:op params:nil completion:^(NSDictionary<NSString *, id> *reply, NSString *error) {
        if (!error)
            [self applyItems:reply];
    }];
}

- (void)downloadTapped:(UIButton *)sender
{
    (void)sender;
    if (self.chosen == 0 || self.busy)
        return;
    boot_log([NSString stringWithFormat:@"创意工坊：下载 / 更新 %ld 个", (long)self.chosen]);
    self.localNote = nil;
    self.managedStatus = @"";
    [P17Bridge.shared call:@"download" params:nil completion:^(NSDictionary<NSString *, id> *reply, NSString *error) {
        if (!error)
            [self applyItems:reply];
    }];
}

@end

// ---- 首页用的 Steam 实况 ----

NSString *launcher_steam_live_status(UIColor **colorOut)
{
    P17Bridge *bridge = P17Bridge.shared;
    NSDictionary<NSString *, id> *status = bridge.lastStatus;
    NSString *state = P17Str(status[@"state"]);
    NSString *account = P17Str(status[@"account"]);
    BOOL remembered = [status[@"remembered"] boolValue];
    UIColor *color = UIColor.systemGreenColor;
    NSString *text;
    if (!bridge.ready) {
        color = remembered ? port17_accent() : nil;
        text = remembered ? P17L(@"已记住登录（引擎运行时未接上）", @"Sign-in remembered (engine runtime not connected)")
                          : P17L(@"未登录", @"Signed out");
    } else if ([state isEqualToString:@"Online"]) {
        text = account.length ? [NSString stringWithFormat:P17L(@"已登录：%@", @"Signed in: %@"), account]
                              : P17L(@"已登录", @"Signed in");
    } else if ([state isEqualToString:@"Connecting"] || [state isEqualToString:@"Authenticating"]
               || [state isEqualToString:@"LoggingOn"]) {
        color = port17_accent();
        text = P17L(@"正在连接 Steam……", @"Connecting to Steam…");
    } else if ([state isEqualToString:@"NeedCode"] || [state isEqualToString:@"WaitingApproval"]) {
        color = port17_accent();
        text = P17L(@"需要 Steam App 确认", @"Steam App confirmation needed");
    } else if ([state isEqualToString:@"SignedOut"]) {
        color = nil;
        text = P17L(@"未登录（去创意工坊页登录）", @"Signed out (sign in on the Workshop tab)");
    } else {
        color = remembered ? port17_accent() : nil;
        text = remembered ? P17L(@"正在用记住的登录连接……", @"Connecting with the remembered sign-in…")
                          : P17L(@"未登录", @"Signed out");
    }
    if (colorOut)
        *colorOut = color;
    return text;
}

void launcher_steam_start_background(void)
{
    [P17Bridge.shared startStatusPolling];
}
