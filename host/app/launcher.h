// UI/诊断模块边界（launcher.m 实现，main.m 调）：日志地面真相、日志钩子安装、
// 启动器控制器与它的诊断动作。main.m 保留生命周期与启动决策（引擎模式 / setup /
// 诊断保持），界面与按钮全部在这里。
#ifndef PORT17_LAUNCHER_H
#define PORT17_LAUNCHER_H

#import <UIKit/UIKit.h>

// 诊断 scene 的根控制器（SceneDelegate 建）。
//
// 启动器优先（0.4.73）：游戏就绪时引擎照旧在主线程跑（它的 UIApplicationMain 是进程里唯一的一次），
// 但 SceneDelegate 收到场景后先把本控制器盖上去，引擎在后台等场景；玩家点「启动游戏」才转交。
// engineWaiting = 本控制器是在这种状态下建的：不接 GLFW 垫片、不跑诊断探针，startHandler 由
// SceneDelegate 填（转交场景）；引擎结束后再落的启动器（非等待态）两者都不设。
@interface LauncherVC : UIViewController <UIDocumentPickerDelegate>
@property (nonatomic) BOOL engineWaiting;
@property (copy, nonatomic) void (^startHandler)(void);
@end

// 持久日志：Documents/port17-ui.log（任意线程）。main.m 的启动/生命周期打点沿用原名。
void boot_log(NSString *line);

// 上屏 + 落盘（任意线程；UITextView 在主队列刷）。host_log 的 sink 主体，
// [port17-status] 行在这里被识别并转状态仓 + 卡片刷新。
void append_log(const char *msg);

// 引擎模式下宿主 UIKit 未起时就要收日志：main() 早期装 host_log sink 与
// libvulkan / libwaylithaudio / libvma 的日志钩子（一次）。
void port17_ui_install_sinks(void);

// 诊断保持开关的文件路径（main() 的启动判定与启动器的切换按钮共用）。
NSString *port17_diag_hold_path(void);

// 退路开关：文件在 = SceneDelegate 收到场景立即转交引擎（0.4.72 及之前的"打开即进引擎"）。
// 启动器优先真机出问题时，文件 app 里建这个文件即可回到老路，不用等新包。
NSString *port17_engine_first_path(void);

// [port17-status] 行入口（append_log 的前缀钩子转发；外部也可直接喂）。
// 格式 "[port17-status] key=value"——managed 侧 PortMobile.Entry 的约定。
void port17_launcher_status_line(const char *line);

// setup 用掉本进程 CoreCLR 后由 main() 打标记：启动器的引擎按钮据此指引
// 重开 app，不去撞 CoreCLR 单实例的 0x80131022。
void port17_launcher_note_clr_spent(void);

// 引擎在本进程跑完（run_engine 返回）后由 main() 打标记：之后落的启动器里「启动游戏」
// 只能指引重开 app（CoreCLR 单实例）。
void port17_launcher_note_engine_done(void);

// 引擎会话进行中（启动器的大线程跑 run_engine 期间为真）。SceneDelegate 的后台
// 断言按它决定要不要持有（引擎渲染进宿主 CAMetalLayer，GPU 后台窗口保护照旧）。
BOOL port17_launcher_engine_running(void);

// LiveContainer 一键 JIT：把随包 rw17-jit26.js 的 base64 写进 guest app bundle 根的
// LCAppInfo.plist（jitLaunchScriptJs + isJITNeeded=YES）。LC 的「Launch with JIT」会把这个
// base64 经 stikjit://enable-jit?...&script-data=... 交给 StikDebug，玩家不用再手动分享脚本。
// 只在 LC 环境动手；非 LC 只落状态 lc_jit=not_lc，不写文件。返回需要上屏的说明
// （nil = 非 LC / 已是最新，不重复刷日志）；状态同时落 port17-status.txt 的 lc_jit。
NSString *port17_livecontainer_configure_jit(NSString *bundlePath, NSString *scriptPath);

#endif
