# 启动器优先（0.4.73，2026-12-25；0.4.75 场景闸定稿；0.4.76 四页；0.4.77 英文 / 中文；0.4.78 转交 focus）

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
   前后台回调从头到尾都是它的。`port17-engine-first.on` 在 = 不上弦（老路）。0.4.76 起转交之前先经
   `launcher_bridge_prepare_handover` 让托管侧收尾（见「创意工坊」）。
5. 引擎返回（失败 / 退出）→ `run_engine` 返回 → 宿主的 `UIApplicationMain` 落回启动器（这条
   "引擎 → 启动器"的双 `UIApplicationMain` 顺序 0.3.6 起真机验证过）。`port17_launcher_note_engine_done`
   让「启动游戏」只指引重开（CoreCLR 单实例），并关掉启动器桥。

**0.4.75 真机裁决：过**（日志 `test_work/releases/0.4.75/日志/`）：`[scene gate] 开闸`（01:19:26.860）→
`[scene gate] 已装上（距开闸 1125.4 ms）` → `viewDidLoad（启动器）` → `启动器优先：引擎的场景到了（UIKit 直接连给
WaylithSceneDelegate）`（01:19:28.062）；等了 26 秒才点「启动游戏」→ `scene 转交引擎（把 willConnect 补发给…）`
→ `MoltenVK loaded` → 44–85 fps，`the game is quitting` 是玩家自己退的。清单 0 / ① / ② 过；③–⑦ 那一轮没测。

宿主自己的 `SceneDelegate` 仍留着引擎分支：若某台设备的持久化会话存的还是它的名字（0.4.66 及之前的设备），
UIKit 会把场景连给它——同样出启动器，点「启动游戏」走 `handOverToEngine`（`alloc/init` 一个引擎 delegate、
`scene.delegate` 换过去、直接调引擎的原 IMP；宿主强持有它，`UIScene.delegate` 是 weak）。两条路都通。

等待态下 `LauncherVC` 不接 GLFW 垫片、不挂垫片的前后台事件、不跑三角形 / 探针 / 音频 / 库自检。
「导入游戏资源」在等待态拒绝（引擎已在内存里，换游戏要在引擎没起来的进程做）：说明原因，出路是「下次启动进诊断」；
「导出」只读文件，照常。`port17-diag.on` 语义不变：不拉引擎、不跑 setup，直接到纯诊断界面
（三角形 / 探针 / 音频 / 库自检只在那里还有）。

退路：文件 app → Port17 → Documents 下建空文件 `port17-engine-first.on`，下次启动不给场景闸上弦，
UIKit 照 5041 的原样把 scene 直接连给引擎（0.4.72 及之前 "打开即进引擎" 的老路）。真机上启动器优先出问题时
不用等新包。

## 0.4.76：四页（启动 / Mod / 创意工坊 / 工具）

用户裁决（2026-12-26）：0.4.75 起 JIT 会话里也进得了启动器了，开发测试阶段的按钮没用了，去掉；启动器要能做
**Mod 管理、Steam 登录、创意工坊 mod 的拉取**。GitHub 上查了同类实现再定的做法：工坊搜索走 Steamworks 的
`IPublishedFileService/QueryFiles`（`EPublishedFileQueryType` 9 = 按订阅数排、12 = 文本搜索），与 RimSort 的
`app/utils/steam/webapi/wrapper.py` 同一套参数；只读条目详情的无密钥路
（`ISteamRemoteStorage/GetPublishedFileDetails`，steam-workshop-browser 那类项目用的）不够——下载要 depot，
所以登录与下载仍走 SteamKit2（已有的 `workshop/`）。

启动器拆成五个文件（`host/app/`，页面之间的接口在 `launcher_internal.h`，`main.m` 只用 `launcher.h`）：

| 页 | 文件 | 内容 |
|---|---|---|
| 容器 | `launcher_home.m` | 头部（图标 / 状态角标 / 标题 / 页签）+ 页面区；「启动游戏」的转交在这里 |
| 启动 | `launcher_home.m` | 六张状态卡片 + 「启动游戏」+ 四个入口（Mod 管理 / 创意工坊 / 导入游戏资源 / 工具） |
| Mod | `launcher_mods.m` | 开关、拖动排序、RimSort 式自动排序、恢复默认、详情、移到废纸篓——**原生** |
| 创意工坊 | `launcher_steam.m` | Steam 登录（扫码 / 账号密码 + Steam Guard）、工坊搜索、订阅、检查更新、下载——经**启动器桥**调托管 |
| 工具 | `launcher_tools.m` | 导入游戏资源、导出存档与日志、查看日志、JIT 脚本、语言、两个开关（启动器优先 / 下次启动进诊断） |
| 地基 | `launcher.m` | 日志地面真相与钩子、状态行入口、标志文件、小件（玻璃卡 / 按钮 / 输入框 / 提示） |

去掉的按钮：三角形、.NET 探针、键盘、音频、库自检（它们的 `.c` 件还在，纯诊断界面用）。

## 0.4.77：启动器语言与文案更名

用户裁决（2026-12-26）：启动器要支持英文并能在界面里切换；「更新游戏」的表述不对，改成「导入游戏资源」。

- `P17L(zh, en)` 是唯一的 UI 文案入口：代码里成对写死两种语言，避免再加一套 `.strings` 映射。语言存
  `NSUserDefaults` 的 `port17.launcher.language`（`zh` / `en`）；没有选择时跟设备主语言。
- 工具页加「语言 / Language」分段控件（`中文 / English`）。切换后保存语言、广播
  `Port17LauncherLanguageChanged`，容器把当前页保持住并重建四页；页签、副标题、状态卡、按钮、表单、
  确认弹窗、Mod 报告和工坊状态都在新语言下重新计算。
- 诊断 / 启动日志不进 `P17L`：它们是排查线索，保留中文（本轮语言切换本身有一条双语落盘行）。
- 创意工坊桥仍发 `lang` 操作（`zh=true/false`）。页面重建后第一次轮询会重新发送，所以托管侧的
  Steam / 工坊消息跟启动器语言一致。
- 原生 `launcher_switch_row` 从只接受 `UISwitch` 放宽为 `UIControl`，语言分段控件复用同一张玻璃卡。

## 0.4.78：转交后的引擎窗口 focus

0.4.77 真机冻结的根因不在启动器 UI，而在场景转交让引擎错过了 iOS 的 Active 生命周期：UIKit 先把 app 报到
Active，随后玩家点「启动游戏」才补发 `willConnect`、引擎才建自己的 `IOSWindow`；引擎的 `MoveFocus` 挂在
`Lifecycle.Active` 上，这时不会再跑，所以窗口一直 `IsFocused=false`。装载期还能跑（`Root.Start` 先设
`Application.runInBackground=true`），但 `Root.Update` 第 3 帧后的 `Prefs.Apply()` 把它设回玩家偏好（默认
false）。此后 `EngineApplication.RunFrame` 每次先跑 `PrePollEvents`（触控层的心跳还在），见到窗口无焦点就直接
return，不再进入 `OnUpdate` / 音频更新——主菜单是一张静态图。0.4.77 的日志形态正是：触控事件继续进来、
`machine frame` 继续 +600，而 `wa_update` 的引擎帧停在 127，60 秒后被帧停摆看门狗 abort。

修法在 `mobile/Touch.cs` 的 `Frame()`：引擎窗口可见但未 focused 时，用反射调它的 `ReportFocus(true)`，只补
一次并落 `[mobile] ios focus fix` 一行。正常前台/后台切换仍交给引擎的生命周期；这只是在转交链错过 Active 时的
一次补偿。版本 0.4.78；`PortMobile.dll` 变，宿主除版本号外不动。

### Mod 管理（原生，不依赖 CoreCLR）

为什么是原生：非 JIT 启动没有竞技场、进程里没有 CoreCLR；而 `ModsConfig.xml` 和 `About.xml` 只是文件，
启动器读得写得，引擎装载时才读它们（等待态下游戏的 Mod 页还没装载，两边不会同时写）。

- **扫描**：与游戏自己的 `ModLister.RebuildModList` 同口径——`game/Data/*`（官方）与 `game/Mods/*` 的**直接
  子目录**里带 `About/About.xml` 的（文件名不分大小写地找，同 `GenFile.ResolveCaseInsensitiveFilePath`）。
  同一个 packageId 有两个目录时游戏只认排在前面的那个，后一个列在「游戏不认的目录」里。Mods/ 下没有自己
  About.xml、但子目录里有 mod 的，当容器记一句提醒（游戏不认嵌套）；两样都没有的当杂物不提。
- **读 About.xml**：`packageId`（小写、去 `_steam` 后缀作键）、`name`、`author`、`modVersion`、
  `supportedVersions`、`loadAfter` / `loadBefore` / `forceLoadAfter` / `forceLoadBefore` / `incompatibleWith` /
  `modDependencies`，以及版本化的四样（`loadAfterByVersion` / `loadBeforeByVersion` / `incompatibleWithByVersion` /
  `modDependenciesByVersion`）：有当前 major.minor 的用当前的，否则用低于当前的最高版本——与
  `ModMetaDataInternal.InitVersionedData` 一致。官方内容没有 `<name>`，用中文名（核心 / 皇权 / 文化 / 生物科技 /
  异象 / 奥德赛）。工坊来历：`.workshop` 第一行，或 `About/PublishedFileId.txt`，或目录名就是 id。
- **写 `ModsConfig.xml`**（`Documents/AppData/LocalLow/<公司>/<产品>/Config/`，公司/产品名走两层目录找，不写死）：
  `<activeMods>` 里核心必须存在，但不强制排第一；列表按玩家顺序去重。Harmony / Prepatcher 和社区规则标
  `before Core` 的 mod 可以合法排在 Core 前。`<knownExpansions>` = 文件里的 ∪ 这次扫到的官方
  内容（没记过的，游戏启动时会自己启用，见 `ModsConfig` 静态构造函数的 `IsExpansionNew`）；`<version>` 写
  `Version.txt` 第一行（游戏只看 major.minor，不符就整份重置）。文件在才改得了：第一次改之前存一份原件
  `ModsConfig.xml.orig`，以后每次存上一版 `ModsConfig.xml.bak`。开关、拖动、自动排序、恢复默认都是即改即存。
  还没进过游戏（文件不在）时这一页只报「找到 N 个 mod，还没进过游戏」。0.4.80 起：开关和恢复默认仍是
  即改即存；拖动只在内存里调序，「完成」或离开页签时一次写盘；自动排序在后台线程算好顺序后回主线程保存。
  0.4.81 起：手动排序是整行长按拖动，不依赖 UITableView 编辑模式的 `≡` 手柄；拖动跨行只改内存，松手一次写盘。
- **自动排序**：与 `mobile/ModSort.cs`（游戏内 Mod 页「自动排序」的前缀）同源的拓扑排序——规则来自 mod 自带
  的 About.xml、依赖、社区规则库（RimSort 的 `ModRules.txt`：随包一份在 .app 根，游戏里下载更新的那份在
  `Config/ModRules.txt`，谁的表头时间新用谁）、内置（Harmony / Prepatcher 在核心前，官方内容按发售顺序）；
  层：官方 + Harmony / Prepatcher 及其「之后」的闭包 → 框架与规则标 `top` 的 → 其它 → 标 `bottom` 的及其
  「之前」的闭包；规则允许时按现在的先后取，成环时报出来、保持原序。**改一边要改另一边。**0.4.80 起规则
  计算在后台线程，排序运行时按钮停用、不重扫 Mods/；结果回主线程写 `ModsConfig.xml`，再弹报告。
  **0.4.81 修正**：`setSorting:` 覆盖了 `sorting` 属性 setter，函数内写 `self.sorting` 会无限递归（0.4.80 的
  `.ips` 已证实）；属性写入必须直写 `_sorting`。
- **删除**：Mods/ 里的 mod 向左滑或点详情里的「移到废纸篓」→ 文件夹挪到 `Documents/mods-trash/<时间戳>-<目录名>`
  （文件 app 里看得到，想恢复就挪回），并从启用列表里去掉。官方内容不能删。
- **没做的**：缺失依赖只提示（详情里 ✓ / ✗，列表里「缺依赖：…」），不替玩家找下载；不读 `LoadFolders.xml`。

### 创意工坊（Steam 登录、搜索、下载）：启动器桥

Steam 与工坊都在托管侧（`workshop/`：SteamKit2 的 `Session`、`Downloads`），要 CoreCLR。引擎模式的等待态里
引擎的运行时已经起来（启动钩先于游戏 Main 跑），iOS 上 CoreCLR 又是单实例，所以不另起运行时，把入口借给启动器：

- `hooks/LauncherBridge.cs`（启动钩里 `Install()`）把两个 Cdecl 指针交给 GLFW 垫片（`glfwIosSetLauncherBridge`）：
  call 进来的是 UTF-8 JSON 请求，出去的是 UTF-8 JSON 应答（托管侧 `AllocHGlobal`，原生用完经 release 交还）。
  托管侧按名字找 `PortWorkshop.Launcher.Call`：`PortMobile.dll` 装进默认 ALC（与游戏后来装的是同一份）、
  `WorkshopLoader.StartTimeGuard` 先把 SteamKit2 对 `Process.StartTime` 的依赖打上补丁（iOS 上它本来会抛）、
  再经 `WorkshopLoader.Entry` 装工坊——**与游戏内窗口共用同一份 `Session` / `Downloads`**，启动器里开着的会话和
  列表，进游戏后窗口接着用。
- 原生（`launcher_steam.m` 的 `P17Bridge`）：请求在自己的串行队列上发（不在主线程，托管那边可能等网络），
  应答回主线程；同一时刻只有一个请求在跑，跑着的时候不轮询。轮询 0.6 秒一轮，`status` 与 `items` 交替。
  0.4.80 起：第一次 `status` 看到「已记住登录」就自动发 `start`；在线后自动发一次 `subscriptions`。订阅、
  已装检查和搜索结果的详情读取在托管侧起后台任务，`items` 轮询继续看进度，不再让桥调用等到读完。
  0.4.83 起：搜索也是同一个形态——`search` 只把 Steam 的 QueryFiles 挪进托管后台任务并立即回「搜索中」，
  原生 0.6 秒轮询 `searchStatus`；20 秒没有应答算失败，玩家可发 `cancelSearch`。串行桥不再被一页结果堵住，
  Steam 登录态和下载进度也照常推进。
  0.4.84 起：工坊表固定「结果 + 下载列表」两个 section，未搜索时也能看下载列表；结果结构变化只 `reloadData`，
  避免 UIKit 对 1→2 section 的无效更新。托管 JSON 会转义全部非 ASCII 并替换坏代理项，严格 JSON 不会再整批拒收。
  0.4.85 起：桥收到仍解析不了的回复会先做一次 ASCII JSON 降级解析；再失败就把原文留在
  `Documents/port17-bridge-invalid.json`，日志里记长度与解析错误。自动订阅失败不循环重试，而是先用空搜索
  列出订阅最多的 mod；工坊日志也记录实际载入的 PortWorkshop MVID / location，防止旧程序集混入时靠猜。
  0.4.81 起：首页容器出现也会启动 1 秒 `status` 轮询，最近一次实况供首页卡使用；有记住的登录时首页就自动连接，
  不是等到创意工坊页才连。
- 转交之前 `launcher_bridge_prepare_handover`：发 `close`——托管侧撤回语言覆盖、断开 Steam（记住的登录留着），
  然后 `glfwIosLauncherClose()`；有下载正在写 `Mods/` 时托管侧留着会话、回 `busy`，这时「启动游戏」说明原因
  不启动。
- **安全**：账号名和令牌不进日志（原生只读 `login` 文件第一行给卡片显示）；密码只进那一次 `signin` 请求的
  JSON，发出去就清输入框；令牌本身在 app 私有目录（`Library/Application Support/Port17/steam/`）。
- **非 JIT 启动**：没有运行时、没有桥，这一页只出一张说明卡（Mod 管理不依赖它）。

`PortWorkshop.Launcher.Call` 的操作（请求 = `{"op":…}` 加字段；应答 `{"ok":true,…}` 或 `{"ok":false,"error":…}`）：

| op | 请求字段 | 做什么 |
|---|---|---|
| `lang` | `zh` | 启动器的语言（启动器全中文，只用来让托管侧回中文的话） |
| `status` / `start` | — | 会话状态 / 连接 Steam。应答：`state`（Off / Connecting / SignedOut / Authenticating / NeedCode / WaitingApproval / LoggingOn / Online）、`account`、`message`、`codePrompt`、`qr`、`playing`、`remembered`、`busy`、`status`、`chosen` |
| `signin` | `account`、`password` | 账号密码登录（Steam Guard 接着要验证码或 App 确认） |
| `code` | `code` | 提交 Steam Guard 验证码 |
| `signout` | — | 退出登录（删记住的令牌） |
| `playing` | `on` | 「在 Steam 上计时」开关 |
| `items` | — | 下载列表：`items[{id,title,size,updated,manifest,state,progress,error,selected,collection,requiredBy}]`、`busy`、`status`、`download{active,progress,downloaded,total,speed,eta,index,count}` |
| `add` | `text` | 后台读取并勾选条目详情（搜到的一条），立刻回当前列表 |
| `subscriptions` / `installed` | — | 后台读我的订阅 / 已装的工坊 mod，立刻回当前列表；0.4.83 起订阅不清勾，「检查更新」仍只把有更新项勾上 |
| `select` / `unselect` / `selectAll` / `selectNone` | `ids` | 勾选；`selectAll` 只选未装 / 过期 / 版本未知项，不把已最新项再排进队列 |
| `download` / `cancelDownloads` | — | 下载 / 更新勾选的；取消整批（正在写入的当前项收尾或中断后标记已取消） |
| `cancelItem` / `retry` | `id` | 取消排队项（取消正在下载项会停整批）；单独重试失败项 |
| `search` | `text`、`page`、`append` | 启动工坊搜索（空 = 订阅最多），立刻回 `searching=true`；原生接着轮询 `searchStatus`。完成应答一页 30 条：`results[{id,title,desc,size,updated,preview,subs,state,required}]` |
| `searchStatus` | — | 查上一条 `search`：还在跑回 `searching=true`；完成回 `query/page/append/results`；失败 / 取消回 `ok=false` |
| `cancelSearch` | — | 作废当前搜索；晚回的旧 Steam 应答按 token 丢弃 |
| `report` | — | 上一批下载的结果（`lines`） |
| `close` | — | 转交前的收尾；应答 `busy` |

搜索结果点一条 = 加进列表并勾选；长按 = 详情（描述、大小、更新时间、订阅数、依赖和 ID），详情里也能加入。
「我的订阅」只刷新清单，不替玩家把几十个 mod 全部勾上。搜索时按钮变「取消」，旁边转 spinner；首屏出骨架行，
追加页出加载行；预览图加载时有 spinner、失败有占位图。下载中条目的预览图上叠真实进度，工坊卡有总进度条和
速度 / 剩余时间；滑动下载行可取消排队项 / 取消整批 / 重试失败项。「下载 / 更新选中（n）」开始下载，收工弹报告
并让 Mod 页重扫（新 mod 在「未启用」里，要自己在 Mod 页开）。二维码用 CoreImage 的 `CIQRCodeGenerator`（`build-ipa.sh` 链接
`-framework CoreImage`）：生成器一个码块出一个像素，再整数倍最近邻放大到白底位图上、四周留 4 个码块——
直接对 CIImage 做缩放是线性插值，放大十几倍后码块的边全是渐变，手机扫得慢甚至扫不出。

### 卡片在引擎前读什么（全是文件，不碰 CoreCLR）

| 卡 | 来源 | 说明 |
|---|---|---|
| JIT（本次启动） | `jit_arena` 状态（`main()` 开头拿竞技场时写）+ `port17_jit26_cs_debugged()` 实时 | `granted` 绿点；`skipped（无调试器 / 诊断保持 / 游戏不在）` 说明本次进不了引擎。等待态加一行「引擎已就位，等「启动游戏」」。`jit_effective`（JIT 是否真生效）挪到「上次引擎会话」 |
| 游戏文件 | `port17_find_game` + `port17-setup.v13.stamp` + `setup_last` | 就位 / 已改写 / 未改写 / 不在 |
| Mod（已启用） | `ModsConfig.xml` 的 `<activeMods>` + `Data/*`、`Mods/*` 的 `About/About.xml`（0.4.76 起由 Mod 页的 `P17ModStore` 供数，只在 `Mods/` 或 `ModsConfig.xml` 动过、工坊装过东西时重扫） | 已启用数（含官方内容）、未启用数、启用了却没目录的数（`ludeon.*` 不算）；`mods_last` 的「上次加载 N」作对照 |
| Steam | `P17Bridge.lastStatus`（后台 `status` 轮询）；`steam/login` 只在未接桥时提示“已记住” | 报当前实况：正在连接 / 需 Steam App 确认 / 已登录：账号 / 未登录；不把记住的凭据当作在线 |
| 上次引擎会话 | `session_last`（退而 `coreclr_last`）+ `jit_effective` | 同 0.4.72 |
| LC 一键 JIT | `lc_jit` | 同 0.4.72 |

## 真机裁决清单（0.4.76 + 0.4.77 + 0.4.78；0.4.81 补整行拖动 / 首页实况 / setSorting 递归）

0. 启动器仍是第一屏，页签四个（启动 / Mod / 创意工坊 / 工具），没有三角形 / 探针 / 键盘 / 音频 / 库；
   「启动游戏」照 0.4.75 转交。
1. **Mod 页**：开关与游戏内 Mods 页一致（已启用 / 未启用的数对得上）；拨一个开关 → 切到启动页再回来还在，
   文件 app 里 `Config/ModsConfig.xml` 跟着变（旁边多出 `.orig` / `.bak`）；「调整顺序」能拖，「完成」后顺序
   保持；0.4.81 是长按 mod 行出拖影、整行拖动，不出现也不要求右侧 `≡` 手柄；拖动过程中界面不卡、不逐次写盘；
   「自动排序」先显示进行中、不出主线程长卡顿，出报告（先在报告里看
   「调整了 N 个」，再回游戏内 Mods 页看顺序）；把 Harmony 拖到 Core 前、保存并进游戏后顺序不回退；
   「恢复默认」只剩核心与
   官方；点一行出详情；向左滑把一个 mod 移到废纸篓后它从列表消失、`Documents/mods-trash/` 里出现。
   进游戏后 Mods 页的顺序、启用与启动器里设的一致。
2. **创意工坊页（JIT 会话）**：日志先有 `[launcher] bridge installed`，切到这页出两张卡（没有「要引擎的
   运行时」的说明）；「登录 Steam」出二维码，Steam 手机 App 扫码确认 → 「已登录：账号」（账号密码路同理，
   要验证码时出验证码框）；退出登录后启动页 Steam 卡变「未登录」。
3. **启动器转交（0.4.78）**：主菜单不再静止；点菜单项有反应，引擎帧更新每个 15 秒窗口至少 +30。日志应有一行
   `[mobile] ios focus fix: focused the engine window after scene handover`（若窗口已被系统标成 focused 则不出现）；
   60 秒内不出现看门狗 abort。
4. 搜索：输入关键词 → 搜索按钮变「取消」并转 spinner，首屏出骨架行；完成后结果带预览图、订阅数、状态；
   点一条 → 「下载列表」里出现并打勾，「下载 / 更新选中（1）」可点 → 单项进度条、总进度条和文字状态
   → 报告 → Mod 页「未启用」里出现这个 mod；长按结果能看详情；搜索进行中再点按钮能取消。20 秒无应答出
   超时错误。「我的订阅」列出来但一个都不自动勾；「全选」不把已最新项排队；「检查更新」仍只勾有更新项。
   下载中滑动行可取消；失败滑动行可重试；取消后状态是「失败：已取消」，再点重试能重新下载。
   0.4.80 / 0.4.81：已有 `steam/login` 时，启动页先显示“正在连接”，随后变“已登录：账号”并加载订阅；日志有
   `发现记住的登录，自动连接 Steam` → Session 的 `connected` / `signing in with the remembered sign-in` /
   `signed in` → `创意工坊：读取我的订阅` → `subscriptions page ...`。
5. 下载收工后点「启动游戏」：`启动器桥：托管侧已收尾，桥关闭` → 正常进游戏；游戏内创意工坊窗口接着是登录态。
6. **普通打开（无 JIT）**：创意工坊页只有说明卡；Mod 页照常能开关排序（这是原生页不依赖运行时的验证）。
7. 等待态点「导入游戏资源」：说明现在不能换游戏；「导出」「查看日志」「JIT 脚本」照常。
8. 退路 `port17-engine-first.on`、`port17-diag.on`：与 0.4.75 相同。
9. **语言（0.4.77）**：默认跟系统；工具页切到 English 后，当前停留页与页签立即变英文；切回中文同理。
   启动页 / Mod 页 / 工具页的卡片、提示、确认弹窗、排序报告不混双语。JIT 会话里创意工坊页的
   Steam / 工坊状态也用选择的语言（日志看 `lang` 重新发过）；杀掉重开后仍记住这个选择。

失败形态：创意工坊页一直停在说明卡 = 桥没接上（看 `port17-ui.log` 有没有 `[launcher] bridge installed`、
`[launcher] the Workshop is reachable`）；有桥但「桥出错：…」= 托管侧抛了（看 `port17-workshop.log`）。
Mod 页写不了（「没保存上」）= `Config/` 还没生成或不可写。若 UIKit 不接受延迟补发 `willConnect`，备选是把
启动器盖在引擎 `didFinishLaunching` 之后、`willConnect` 之前（更贴近引擎启动时序，侵入更大）。

## 下一步（本轮不做）

- 社区规则库的联网刷新（游戏内 Mod 页打开时会做；启动器只用现成的两份）。
- 导入 ZIP + ModPrep：ModPrep 要 Cecil，留在「工具」页的原生路 + setup 那个引擎前托管槽位。
