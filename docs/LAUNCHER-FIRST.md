# 启动器优先（0.4.73，2026-12-25）

## 结论

单 app，启动器是第一屏：app 打开先到启动器，看本次的 JIT 竞技场 / Mod 启用列表 / Steam 登录，
点「启动游戏」才进引擎。不做两个 app（iOS 跨 app 共享文件要 App Group + 同一 Team ID，
LiveContainer 下更麻烦），也不停 run loop 去跑第二次 `UIApplicationMain`（UIKit 对它的态度未知）。

这是对 0.4.0 "启动器降为非引擎状态前门、游戏就绪冷启动自动进引擎" 的新思路，不是对它的修补：
引擎在主线程起、等 scene 这一条不变，变的只是 scene 什么时候交给它。

## 做法

引擎的 IOS 后端在主线程调自己的 `UIApplicationMain`，然后等它的 `WaylithSceneDelegate` 收到
`willConnect`（七跑铁证：不转交 = 引擎永远等 `StartApplication`，没有超时；5041 反编译复核：
`RunCore` → `UIApplicationMain`，`HandleSceneConnected` 纯被动，没有任何等待超时）。

**0.4.73 / 0.4.74 两轮真机裁决纠正了原稿的前提，闸的位置定了两次。** 原稿以为 Info.plist 的 scene
manifest 把场景交给宿主的 `SceneDelegate`——不对：`UIApplicationSceneManifest` 是空字典，引擎模式下 UIKit 把
场景直接连给引擎自己的 `WaylithSceneDelegate`，宿主 `SceneDelegate` 的 `willConnect` 一次都没被调（0.4.73：
JIT 会话直接进主菜单）。0.4.74 把引擎 App Delegate 的 `application:configurationForConnectingSceneSession:options:`
换成宿主的，装上了却没被调（有「已装上」、没有「已截下」）：UIKit 只在**新建场景**时问 App Delegate（Apple 文档
"shortly before creating a new scene"），已有会话恢复时直接用持久化的配置，delegate 类名是上次存的
`WaylithSceneDelegate`。0.4.66 及之前之所以落到宿主的 `SceneDelegate` 上，也是因为那时的持久化会话存的是它，
与 5014 / 5041 的代码无关。所以 0.4.75 起闸装在必经之路——`WaylithSceneDelegate` 的
`scene:willConnectToSession:options:`：

1. `main.m` 的启动判定照旧：竞技场先拿，游戏就绪且已改写就主线程 `run_engine`（引擎的
   `UIApplicationMain` 仍是进程里第一次也是唯一一次）；`run_engine` 之前给**场景闸**上弦
   （`port17_scene_gate_arm`：后台线程盯 `WaylithSceneDelegate` 类的注册，100 µs 一轮）。
2. 引擎的 `RunCore` 第一句就注册这个类，再调 `UIApplicationMain`；类一出现，闸就把它 `willConnect` 的 IMP
   换成宿主的（objc4 的 `method_setImplementation` 会清方法缓存，UIKit 之前做没做过 `respondsToSelector` 不影响）。
   UIKit 首次初始化与 `didFinishLaunching` 排在场景连接之前，0.4.74 真机量到类注册后约 45 ms 才连场景；
   没截到（竞态）= 引擎直接拿场景，与 0.4.72 相同。一次性：原 IMP 当场装回，之后的重连直接给引擎。
3. UIKit 连场景时调到的是宿主的 hook（`self` 是它自己创建的 `WaylithSceneDelegate` 实例）：在同一个 scene
   上建启动器窗口（`LauncherVC`，`engineWaiting = YES`），挂前后台观察者、关熄屏，把
   `(self, scene, session, options)` 存起来。
4. 玩家点「启动游戏」：`LauncherVC.startHandler` → `port17_engine_gate_release`：启动器窗口隐藏、持后台断言、
   起主 runloop 心跳，把 `willConnect` 原样补发给那个引擎 delegate 实例，引擎开始装载；场景的断连 / 重连 /
   前后台回调从头到尾都是它的。`port17-engine-first.on` 在 = 不上弦（老路）。
5. 引擎返回（失败 / 退出）→ `run_engine` 返回 → 宿主的 `UIApplicationMain` 落回启动器（这条
   "引擎 → 启动器"的双 `UIApplicationMain` 顺序 0.3.6 起真机验证过）。`port17_launcher_note_engine_done`
   让「启动游戏」只指引重开（CoreCLR 单实例）。

宿主自己的 `SceneDelegate` 仍留着引擎分支：若某台设备的持久化会话存的还是它的名字（0.4.66 及之前的设备），
UIKit 会把场景连给它——同样出启动器，点「启动游戏」走 `handOverToEngine`（`alloc/init` 一个引擎 delegate、
`scene.delegate` 换过去、直接调引擎的原 IMP；宿主强持有它，`UIScene.delegate` 是 weak）。两条路都通。

等待态下 `LauncherVC` 不接 GLFW 垫片、不挂垫片的前后台事件、不跑三角形 / 探针 / 音频 / 库自检，
「更新游戏」「导出」也拒绝（引擎已在内存里，换游戏要在引擎没起来的进程做）：日志说明原因，
出路是「下次诊断」。`port17-diag.on` 语义不变：不拉引擎、不跑 setup、直接启动器，导入导出与
诊断探针都在那里。

退路：文件 app → Port17 → Documents 下建空文件 `port17-engine-first.on`，下次启动不给场景闸上弦，
UIKit 照 5041 的原样把 scene 直接连给引擎（0.4.72 及之前 "打开即进引擎" 的老路）。真机上启动器优先出问题时
不用等新包。

## 卡片在引擎前读什么（全是文件，不碰 CoreCLR）

| 卡 | 来源 | 说明 |
|---|---|---|
| JIT（本次启动） | `jit_arena` 状态（`main()` 开头拿竞技场时写）+ `port17_jit26_cs_debugged()` 实时 | `granted` 绿点；`skipped（无调试器 / 诊断保持 / 游戏不在）` 说明本次进不了引擎。等待态加一行「引擎已就位，等「启动游戏」」。`jit_effective`（JIT 是否真生效）挪到「上次引擎会话」 |
| 游戏文件 | `port17_find_game` + `port17-setup.v13.stamp` + `setup_last` | 就位 / 已改写 / 未改写 / 不在 |
| Mod（已启用） | `Documents/AppData/LocalLow/<公司>/<产品>/Config/ModsConfig.xml` 的 `<activeMods>` + `Documents/game/Mods/*/About/About.xml` | 已启用数（含官方内容）、未启用数、启用了却没目录的数（`ludeon.*` 不算）；`mods_last` 的「上次加载 N」作对照。公司/产品名不写死，走两层目录找 |
| Steam | `Library/Application Support/Port17/steam/login`（账号一行、refresh token 一行） | 只报「已记住登录：账号」；在不在线是游戏里 SteamKit2 连上之后的事 |
| 上次引擎会话 | `session_last`（退而 `coreclr_last`）+ `jit_effective` | 同 0.4.72 |
| LC 一键 JIT | `lc_jit` | 同 0.4.72 |

启动器这一轮对 `ModsConfig.xml` 与 `Mods/` 只读。

## 真机裁决清单（0.4.75；0.4.73 / 0.4.74 的清单①都不过——启动器压根没出现）

0. 场景闸（`port17-ui.log`）：`[scene gate] 开闸` → `CoreCLR 就绪` 之后 `[scene gate] 已装上（距开闸 … ms）`
   → `启动器优先：引擎的场景到了（UIKit 直接连给 WaylithSceneDelegate）`。有「开闸」没有「已装上」= 闸没等到
   引擎的 `WaylithSceneDelegate` 类；有「已装上」但没有「引擎的场景到了」= 装晚了，UIKit 在装上之前就连了场景
   （看「已装上」这行排在 `MoltenVK loaded` 之前还是之后）——两种都直接进引擎，形态与 0.4.74 相同。
   若场景连给了宿主自己的 `SceneDelegate`（旧设备的持久化会话），日志是 `启动器优先：引擎已就位在等场景`，同样算过。
1. JIT 会话打开（LC Launch with JIT 或 StikDebug）：先出启动器，JIT 卡「竞技场 granted｜调试器已接管」
   第二行「引擎已就位，等「启动游戏」」；Mod 卡的启用数与游戏内 Mods 页一致；Steam 卡显示账号。
2. 点「启动游戏」：启动器退场 → 日志 `scene 转交引擎` → 黑屏装载 → 主菜单。故意等一两分钟再点
   也要正常（引擎等 scene 没有超时）。
3. 等待态点「更新游戏」「导出」「.NET 探针」「三角形」「键盘」「音频」「库」：日志说明现在不做。
4. 普通打开（无 JIT）：JIT 卡竞技场 `skipped（无调试器）`，点「启动游戏」说明要从 LC / StikDebug 拉起。
5. 退路：建 `port17-engine-first.on` 后重开 → 不经启动器直接进引擎。
6. 引擎退出后落回的启动器：点「启动游戏」只指引重开。
7. `port17-diag.on` 开着：与 0.4.72 相同（纯诊断界面）。

失败形态：0.4.73 实际发生的是启动器压根没出现（scene 没经过宿主，见上面的前提纠正）。场景闸生效后
若点「启动游戏」黑屏无事发生——看 `port17-ui.log` 有没有 `scene 转交引擎` 与引擎的
`StartApplication`；装载期闪退看 `.ips`。若 UIKit 不接受延迟补发 `willConnect`，备选是把启动器
盖在引擎 `didFinishLaunching` 之后、`willConnect` 之前（更贴近引擎启动时序，侵入更大）。

## 下一步（本轮不做）

- Mod 开关、拖动排序、写 `ModsConfig.xml`（带备份）、缺失依赖提示：可先在 ObjC 做；要复用
  RimSort 规则自动排序时，把 `mobile/ModSort.cs` 的核心抽成不依赖 Verse 的程序集，走 setup 那个
  引擎前托管槽位。
- 导入 ZIP + ModPrep、工坊下载前置：ModPrep 要 Cecil、工坊要 SteamKit2，必须走引擎前托管模块；
  或者继续留在游戏内 Mod 页（现在齐全）。
