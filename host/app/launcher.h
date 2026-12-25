// UI 模块边界（launcher*.m 实现，main.m 调）：日志地面真相、日志钩子安装、启动器容器与它的页面。
// main.m 保留生命周期与启动决策（引擎模式 / setup / 诊断保持）；界面全部在 launcher*.m。
//
// 0.4.76 起启动器是四页的容器（启动 / Mod / 创意工坊 / 工具）：
//   launcher.m         日志地基 + 小件（main.m 的日志 / 状态行入口都在这）
//   launcher_home.m    容器（页签）+ 启动页（状态卡片 + 「启动游戏」）
//   launcher_mods.m    Mod 管理（原生：扫 About.xml、读写 ModsConfig.xml、RimSort 式自动排序）
//   launcher_steam.m   Steam 登录 + 创意工坊（经 glfw 的启动器桥调托管 PortWorkshop）+ 启动器桥的原生这头
//   launcher_tools.m   工具页（导入游戏资源 / 导出 / 日志 / JIT 脚本 / 语言 / 两个开关）+ 日志页 / 长文本页
// 页面之间的接口在 launcher_internal.h；本头只有 main.m 要的。
#ifndef PORT17_LAUNCHER_H
#define PORT17_LAUNCHER_H

#import <UIKit/UIKit.h>

// 启动器的根控制器（SceneDelegate 建；引擎模式的场景闸也建）。
//
// 启动器优先（0.4.73）：游戏就绪时引擎照旧在主线程跑（它的 UIApplicationMain 是进程里唯一的一次），
// 但场景先交给启动器窗口，引擎在后台等场景；玩家点「启动游戏」才转交。engineWaiting = 本控制器是在这种
// 状态下建的；startHandler 由场景闸 / SceneDelegate 填（转交场景）；引擎结束后再落的启动器不设。
@interface LauncherVC : UIViewController
@property (nonatomic) BOOL engineWaiting;
@property (copy, nonatomic) void (^startHandler)(void);
@end

// 持久日志：Documents/port17-ui.log（任意线程）。main.m 的启动/生命周期打点沿用原名。
void boot_log(NSString *line);

// 上屏 + 落盘（任意线程）。host_log 的 sink 主体，[port17-status] 行在这里被识别并转状态仓 + 卡片刷新。
void append_log(const char *msg);

// 引擎模式下宿主 UIKit 未起时就要收日志：main() 早期装 host_log sink 与
// libvulkan / libwaylithaudio / libvma 的日志钩子（一次）。
void port17_ui_install_sinks(void);

// 诊断保持开关的文件路径（main() 的启动判定与工具页的开关共用）。
NSString *port17_diag_hold_path(void);

// 退路开关：文件在 = 场景直接转交引擎（0.4.72 及之前的"打开即进引擎"）。
// 启动器优先真机出问题时，文件 app 里建这个文件即可回到老路，不用等新包。
NSString *port17_engine_first_path(void);

// [port17-status] 行入口（append_log 的前缀钩子转发；外部也可直接喂）。
// 格式 "[port17-status] key=value"——managed 侧 PortMobile.Entry 的约定。
void port17_launcher_status_line(const char *line);

// setup 用掉本进程 CoreCLR 后由 main() 打标记：「启动游戏」据此指引重开 app，
// 不去撞 CoreCLR 单实例的 0x80131022。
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
