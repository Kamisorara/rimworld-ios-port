// 启动器内部边界：launcher.m（日志地基 + 小件）、launcher_home.m（容器 + 启动页）、launcher_mods.m（Mod 管理）、
// launcher_steam.m（Steam 登录 + 创意工坊 + 启动器桥）、launcher_tools.m（工具页 + 日志页）共用。main.m 只用 launcher.h。
#ifndef PORT17_LAUNCHER_INTERNAL_H
#define PORT17_LAUNCHER_INTERNAL_H

#import "launcher.h"
#import "../glfw/glfw_ios.h"

@class LauncherVC;

// ---- 小件（launcher.m）----
UIColor *port17_accent(void);                                            // 品牌色（琥珀金）
UILabel *launcher_label(CGFloat size, UIFontWeight weight, UIColor *color);
UIVisualEffectView *port17_glass(CGFloat radius);                        // 毛玻璃底（iOS 26 液态玻璃）
UIVisualEffectView *launcher_card(UIView *inner);                        // 玻璃卡片，inner 铺满它的 contentView（带内边距）
UIButton *launcher_button(NSString *title, BOOL primary, void (^tap)(UIButton *button));   // 胶囊按钮
UIButton *launcher_small_button(NSString *title, void (^tap)(UIButton *button));           // 次级小胶囊
UITextField *launcher_field(NSString *placeholder, BOOL secure);          // 单行输入框（圆角深底）
UIStackView *launcher_stack(NSArray<UIView *> *views, UILayoutConstraintAxis axis, CGFloat spacing);
// 页面的滚动底：content 居中窄列（最宽 maxWidth），铺满 vc.view。
UIScrollView *launcher_page_scroll(UIViewController *vc, UIView *content, CGFloat maxWidth);
void launcher_alert(UIViewController *vc, NSString *title, NSString *message);
UIView *launcher_switch_row(NSString *title, NSString *detail, UIControl *control); // 一行开关 / 分段控件，玻璃卡
void launcher_show_text(UIViewController *vc, NSString *title, NSString *text);    // 长文本全屏看（排序 / 下载报告）
NSString *port17_home(void);                                             // NSHomeDirectory()
NSString *port17_docs_dir(void);                                         // Documents
NSString *port17_game_dir(void);                                         // Documents/game（找不到 nil）
NSString *port17_game_version_line(void);                                // Version.txt 第一行（找不到 nil）
// 启动器 UI 是不是中文。默认跟设备主语言；工具页可以改成 English / 中文，选择会持久化。
BOOL port17_ui_chinese(void);
// 可见文案在代码里成对写死：P17L(@"启动", @"Start")。诊断日志保持原文，不丢排查线索。
NSString *launcher_text(NSString *chinese, NSString *english);
NSString *launcher_language_code(void);       // "zh" / "en"
void launcher_set_language(NSString *code);   // 保存并广播 Port17LauncherLanguageChanged
#define P17L(zh, en) launcher_text(zh, en)
// 本轮日志全文（第一次取时把已落盘的尾巴读进来）。
NSString *launcher_log_text(void);
void launcher_sync_stikdebug_scripts(void);     // 随包 stikdebug/*.js → Documents/stikdebug/（launcher.m）
BOOL launcher_engine_done(void);                   // 引擎在本进程跑完了（run_engine 返回）
BOOL launcher_clr_spent_by_setup(void);            // setup 用掉了本进程的运行时

// 容器与启动页（launcher_home.m）：页面经这些方法回到容器（engineWaiting / startHandler 是 launcher.h 里的公开属性）
@interface LauncherVC (LauncherInternal)
- (void)showPage:(NSUInteger)index;      // 0 启动 / 1 Mod / 2 创意工坊 / 3 工具
- (void)startGame:(UIButton *)sender;    // 「启动游戏」：能走就转交场景，不能就把原因说清
- (void)refreshBadge;                    // 图标角标（启动页刷卡片时调）
- (NSUInteger)currentPage;
@end
void launcher_home_refresh(void);        // 刷启动页的状态卡片（页不在时什么都不做）
NSString *launcher_steam_account(void);  // Steam 记住的登录账号（launcher_steam.m 读私有文件；没有 nil）
void launcher_cloud_call(NSString *op, NSDictionary<NSString *, id> *params,
                         void (^done)(NSDictionary<NSString *, id> *reply, NSString *error));
// 首页要的是实况：正在连接 / 需确认 / 已登录 / 未登录。colorOut 可以传 nil。
NSString *launcher_steam_live_status(UIColor **colorOut);
// 容器出现后启动 1 秒轮询；有记住的登录时也会自动连接。
void launcher_steam_start_background(void);

// 工具页留的口子：启动页的「导入游戏资源」切到工具页后直接弹系统文件选择器（没建工具页时只切页）。
extern void (^launcher_open_import_request)(void);

// 页面构造（各文件实现）
UIViewController *launcher_make_home_page(LauncherVC *root);
UIViewController *launcher_make_mods_page(LauncherVC *root);
UIViewController *launcher_make_steam_page(LauncherVC *root);
UIViewController *launcher_make_tools_page(LauncherVC *root);

// ---- Mod 管理（launcher_mods.m）----
NSString *port17_mods_config_path(void);            // Config/ModsConfig.xml（找不到 nil）
// 启动页「Mod」卡的正文：已启用 / 未启用 / 启用了却没目录（官方内容不算缺）。游戏不在时 activeOut 记 -1。
NSString *launcher_mods_summary(int *activeOut, int *inactiveOut, int *missingOut);
void launcher_mods_note_change(void);               // 工坊往 Mods/ 装了东西：Mod 页下次出现时重扫

// ---- 启动器桥（launcher_steam.m）----
// 场景转交引擎之前调：让托管侧收尾（关 Steam 会话、撤回语言覆盖），然后关桥。有下载正在写 Mods/ 时回 NO
//（这时不能启动）。完成后在主线程回调；桥不在（非引擎模式 / 启动钩没报到）直接回 YES。
void launcher_bridge_prepare_handover(void (^done)(BOOL ok));

#endif
