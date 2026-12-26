# 游戏文件导入（M2 收官：引擎最小画面）

> 本文是**玩家侧**。开发侧（Steam 出新 build 后把启动器同步过去）见 [GAME-VERSION-UPGRADE.md](GAME-VERSION-UPGRADE.md)。

**两种玩法，任选**：

- **A. Steam 原件直接拷（推荐，安卓同款体验）**：把 Steam 游戏文件夹里 `Assets.zip`、
  `Version.txt`、`Data/`、`Rendering/` 和 63 个游戏程序集（清单见下）拖进 Port17 的
  Documents 下一个 `game` 文件夹（或者整个打成一个 zip 拖进去自动解压——**无需在 PC 上
  跑任何补丁脚本**）。开 app 后**自动在设备内改写游戏文件**（setup，约半分钟，日志滚动
  `[setup] …`），完成后提示重开 app，再开即引擎模式。机器类型、OS 探测、iOS 硬墙改写
  全部由 app 自己做（setup/Port17Setup.dll，Mono.Cecil）——安卓 SetupService 的对应物。
- **B. PC 侧打包**：`python scripts/pack-game-zip.py` 自动串全部补丁出 `port17-game.zip`
  （设备端零改写直接跑；调试新补丁时用这条）。

**进设备的口子（0.2.6 起，任选其一）**：

- **app 内「导入游戏资源」按钮（不依赖 Files 文件夹，0.4.61 前叫「导入 zip」，0.4.61–0.4.76 叫「更新游戏」；0.4.76 起在启动器的
  「工具」页，启动页也有入口）**：点「导入游戏资源」→ 系统文件选择器里挑 `port17-game.zip`（iCloud/隔空投送到手的/别的 app 文件夹
  都行）→ 拷成 `Documents/port17-game.zip` 后立即安装。Files 里看不到 Port17 文件夹时这是正路。
- **「打开方式 → Port17」**：文件 app 里点 `port17` 开头的 zip → 分享 → 打开方式 →
  Port17，冷启动收件自动安装（`Documents/Inbox`）。
- **Files 文件夹直拷**：`On My iPad/Port17/Documents` 直接放 zip（文件夹可见时）。

导出：诊断界面「导出」按钮把存档+偏好（`Documents/AppData` 打包成
`port17-saves-backup.zip`）和 `port17-ui.log`、`port17-workshop.log`（0.4.43 起的创意工坊流水）送上分享面板（隔空投送/存储到文件/微信）。

目录约定（两种玩法安装后的形态）：

```
Documents/
  port17-game.zip          ← 你拷进来的安装包（装完自动删掉，Documents 不留副本；0.4.61 前装完改名 .installed 留着）
  game/                    ← 宿主解压安装出来的游戏目录
    RimWorld.dll           等游戏程序集（见下）
    Assets.zip
    Version.txt
    Data/                  Core + 各 DLC 目录
    Rendering/             Shaders/
    args.txt               可选：命令行，每行一个参数（默认只有 -NoCrashDialog）
    runtime.env            可选：NAME=value 每行一个，在宿主内建环境变量之后设置（NAME= 单独出现=取消）
    runtime.properties     可选：key=value 每行一个，CoreCLR 属性（可覆盖内建默认）
    PortHooks.dll          M3 之后放这里（STARTUP_HOOKS 自动生效）
  port17-ui.log            ← 宿主 / 启动器日志（在 Documents 根）
  coreclr-stderr.log       ← 游戏与运行时的 stderr，只留最后一次运行
  engine-trace.log         ← 引擎硬打点
  port17-status.txt        ← 引擎状态卡片（jit_arena 等）
  port17-workshop.log      ← 创意工坊流水（0.4.43 起）：开窗、登录方式、下载与安装耗时；不写账号名和 token
  port17-bridge-invalid.json ← 0.4.85 起：启动器桥收到的最后一份无法解析的 JSON 原文（诊断用）
```

zip 安装语义：`Documents/game` 已有而新 zip 又到 = **换新版**（旧 game 轮换出局：装好即删，
不保留 `game.previous`——mod 等玩家数据先并进新版）；解压失败自动清理半成品并回落诊断界面。

### 导入游戏资源（启动器页直装，0.4.61 起）

不用回电脑：普通打开 Port17（**不跑 StikDebug**——不进游戏的那一页就是启动器），到「工具」页点
**导入游戏资源**（即原来的「导入 zip」/「更新游戏」，同一件事：选一个游戏包 zip → 拷成
`Documents/port17-game.zip` → 立即安装）。电脑上更新 RimWorld 后重新打包，隔空投送/网盘
传到手机都行。装好后提示重启：完全关闭 Port17 再打开，app 自动解压安装（**旧版不保留**：
装好即删，mod 和旋钮先并进新版），**存档与创意工坊登录不受影响，已装的 mod（`game/Mods`）和设备端旋钮
（`port17-perf.txt` / `args.txt` / `runtime.env` / `runtime.properties`）会保留**；新版没有
改写戳会自动跑设备内 setup（约半分钟，完成自动关闭），再打开即进新版。装错了想回退：从 PC
重新打包拷旧版再走一遍「导入游戏资源」（旧版目录不再保留，没有就地回退）。「打开方式 → Port17」与 Files
直拷两条老路照旧可用（同一份安装语义）。

## 在 PC 上准备（玩法 B；玩法 A 不需要任何 PC 步骤）

1. **放游戏文件**：`game-staging/`（gitignored）放上面清单的内容——从 Steam 目录
   （如 `D:\SteamLibrary\steamapps\common\RimWorld`，需 1.7.x）拷 `Assets.zip`、
   `Version.txt`、`Data/`、`Rendering/`（1.7.5028 起没有这个目录了——渲染着色器并进了
   `Assets.zip`，有就拷、没有就是新布局）和 63 个游戏程序集（清单见下）。
   **游戏目录里的 `Mods/` 绝不能拷进来**：安装语义是"两边都有的以新包为准"，包里带
   Mods 会顶掉手机上玩家自己的 mod（保留清单只在"新包没有"时才挪）。
2. **打包**：`python scripts/pack-game-zip.py`——打包前自动串两道补丁（都幂等）：
   `patch-os-detect.py`（OS 探测字节补丁，详见下节）+ `patch-platform`（Cecil 平台改写，
   安卓 patch 管线的 iOS 雏形，iOS 硬墙逐条记在 scripts/patch-platform/Program.cs 的改写表），
   产出仓库根的 `port17-game.zip`（0.98 GB → 约 0.78 GB；已压缩内容按 stored 存，设备端解压快）。
   设备内 setup（setup/Setup.cs）与这两个 PC 工具是同一副改写表的两个宿主——新硬墙
   两边同步加条目。

拷贝取舍：`Assets.zip`（339 MB）、`Version.txt`、`Data/` 整个（642 MB，Core 必需，
各 DLC 有则全带）、`Rendering/`、63 个 `.dll`。**框架副本不用拷**（app 自带 .NET 11
运行时），**Windows 原生 dll 不用拷**（iOS 用 app 自带的同名 .dylib）。偷懒法：游戏
目录里所有 `.dll` 全拷也无害（框架副本进不了 TPA、原生 dll 不会被装载），但 exe /
steam_api64* / *.vdf / *.html / 说明 txt 不必拷。

### 63 个游戏程序集清单

本体（4）：`Assembly-CSharp.dll`、`RimWorld.dll`、`RimWorldWaylith.PrepatcherCompat.dll`、`UnityStubs.dll`

Waylith 引擎（6）：`Waylith.dll`、`Waylith.AssetBake.dll`、`Waylith.Injection.dll`、`Waylith.UnityCompat.dll`、`Waylith.VideoDecode.dll`、`Waylith.Windowing.dll`

Brutal 底层（22）：`Brutal.Core.Collections/Common/Logging/Maths/Memory/Numerics/Package/Strings.dll`、`Brutal.FreeType.dll`、`Brutal.Gli.dll`、`Brutal.Gltf.dll`、`Brutal.ImGui.dll`、`Brutal.Interop.dll`、`Brutal.Ktx.dll`、`Brutal.Localization.dll`、`Brutal.Slang.dll`、`Brutal.Stb.dll`、`Brutal.Texture.dll`、`Brutal.Vulkan.Abstractions.dll`、`Brutal.Vulkan.Vma.dll`、`Brutal.Vulkan.dll`、`Brutal.ZLib.dll`

Steam（1）：`com.rlabrecque.steamworks.net.dll`

第三方托管库（30）：`AssetRipper.TextureDecoder.dll`、`AssetsTools.NET.dll`、`AssetsTools.NET.Texture.dll`、`CommunityToolkit.HighPerformance.dll`、`Fmod5Sharp.dll`、`ISharpZipLib.dll`、`IndexRange.dll`、`K4os.Compression.LZ4.dll`、`K4os.Compression.LZ4.Streams.dll`、`K4os.Hash.xxHash.dll`、`Microsoft.Bcl.Memory.dll`、`Microsoft.Extensions.Configuration.dll`、`Microsoft.Extensions.Configuration.Binder.dll`、`Microsoft.Extensions.DependencyInjection.dll`、`Microsoft.Extensions.Logging.dll`、`Microsoft.Extensions.Logging.Configuration.dll`、`Microsoft.Extensions.Logging.Console.dll`、`Microsoft.Extensions.ObjectPool.dll`、`Microsoft.Extensions.Options.ConfigurationExtensions.dll`、`NAudio.Core.dll`、`OggVorbisEncoder.dll`、`PsdSharp.dll`、`System.Configuration.ConfigurationManager.dll`、`System.Diagnostics.EventLog.dll`、`System.Diagnostics.EventLog.Messages.dll`、`System.IO.Hashing.dll`、`System.Security.Cryptography.ProtectedData.dll`、`System.Security.Permissions.dll`、`System.Windows.Extensions.dll`、`ZstdSharp.dll`

清单由 `scripts/copy-list.py <PC游戏目录> <官方 ios-arm64 运行时包 nupkg> [输出文件]` 生成
（规则 = 安卓 Setup.cs 的取舍：托管、不在运行时包里、非 .Native./DiaSymReader）。

### OS 探测补丁与平台改写（pack 脚本自动串，无需手动）

5014 引擎的原生绑定只认 Windows/Linux/macOS，iOS 上两处静态构造是硬墙：
`Brutal.Vulkan.dll` 的 Vulkan 装载链（iOS 全假 → "Failed to load Vulkan library"）与
`Brutal.Core.Common.dll` 的 Platform 家族判定（→ PlatformNotSupportedException）。
`patch-os-detect.py` 原地 5 字节/处改写（dnfile 定 token，幂等，写 `os-detect.port17` 戳）。
此外 iOS 的 .NET 构建里没有 `PosixSignalRegistration`（ProcessLifetime 注册信号即炸），
`patch-platform`（Mono.Cecil，安卓 Patch.cs 同款配方）把
`Waylith.Diagnostics.ProcessLifetime::RegisterPosixSignal` 改成 `return null`（Windows
一直走的路径；后续每个 iOS 硬墙都往这个改写表里加条目）。两者 `pack-game-zip.py`
都会自动跑；单独重跑也行：

```
python scripts/patch-os-detect.py <game文件夹>          # 或 --check 只看状态
dotnet run --project scripts/patch-platform -- <game文件夹>
```

## 传到 iPad

把 **`port17-game.zip` 这一个文件**拖进 Port17 的 Documents：

- **USB + Finder**：iPad 连线 → Finder → 设备 → 文件 → Port17 → 拖 zip 进去；
- **文件 app**：zip 经隔空投送/iCloud/网盘进 文件 app，移到「我的 iPhone/iPad →
  Port17 → Documents」。

然后开 Port17：自动安装（解压约十几秒，日志可见 `安装：…`）→ 引擎模式。

JIT 路线要的 StikDebug 脚本随 IPA 一起打包（`build-ipa.sh` 6.08 → `Port17Host.app/stikdebug/`，启动器启动时同步到 `Documents/stikdebug/`）。

**LiveContainer（推荐，一键 JIT，0.4.72 起）**：IPA 打包时已经把当前包的 `rw17-jit26.js` 以 base64 写进 app bundle 根的 `LCAppInfo.plist`（`jitLaunchScriptJs` + `isJITNeeded=YES`），LC 第一次加载 app 就带着脚本。把 Port17 IPA 装进 LiveContainer 后**先普通打开一次**（不用开 JIT；没有游戏也能进启动器）让它按内容刷新；启动器「LC 一键 JIT」卡片显示「已配置，请关闭后从 LC 重新打开」。若 LiveContainer 已经打开过，**完全关闭 LiveContainer 再打开一次**，让它重新读 app 列表（旧内存模型可能没有脚本键）。之后在 LiveContainer 里长按 Port17 → **Settings → Launch with JIT** 打开（JIT Enabler 选 StikDebug），点 Run 即可：LC 会把脚本经 `stikjit://enable-jit?...&script-data=...` 交给 StikDebug，StikDebug 按 PID attach 并跑脚本，不再需要手动分享脚本或用 StikDebug 拉起 app。脚本随包更新时，下次普通启动会自动重写 base64。

**SideStore 手动路线**：开 Port17 后在启动器「工具」页点「JIT 脚本」，分享面板里选 StikDebug 导入；或在 StikDebug 的导入入口从「文件 → 我的 iPad → Port17 → stikdebug」选 `rw17-jit26.js`。不需要电脑隔空投送。

## 启动（启动器优先，0.4.75 起真机通过；0.4.76 起启动器四页）

**Documents/game 里放了 RimWorld.dll 且已改写，app 打开先进启动器**（设计见
[LAUNCHER-FIRST.md](LAUNCHER-FIRST.md)）：引擎照旧在主线程起来了（它的 UIApplicationMain 是进程里
唯一的一次），但 scene 先交给启动器窗口，引擎在后台等 scene、不装载。启动器有四页：**启动**（本次的
JIT 竞技场 / 调试器、游戏文件、Mod 启用对账、Steam 记住的登录、上次会话、LC 一键 JIT 六张卡 + 「启动游戏」）、
**Mod**（开关 / 排序，见下）、**创意工坊**（Steam 登录、搜索与下载）、**工具**（导入游戏资源 / 导出 / 日志 / JIT 脚本）。
点「启动游戏」才把 scene 转交
引擎：引擎的 iOS 窗口后端（Waylith.Windowing 的 Backends.IOS，5041）要求主线程、自己建
UIWindowScene/CAMetalLayer，走 VK_EXT_metal_surface + 我们的 libvulkan→MoltenVK。预期过程：
黑屏较久（引擎装载 + Assets/Data 加载，stdout 顺序落 port17-ui.log），然后出画面。
scene 能不能先到启动器，取决于宿主的「场景闸」有没有在 UIKit 连场景之前装到引擎的 `WaylithSceneDelegate` 上（日志见下）。

退路：文件 app 里在 Port17 的 Documents 下建空文件 `port17-engine-first.on`，下次启动不给场景闸上弦，
UIKit 直接把 scene 连给引擎（0.4.72 及之前"打开即进引擎"的老路）。诊断保持（`port17-diag.on`）仍是"不拉引擎、
不跑 setup，直接到纯诊断界面"，导入导出与诊断探针都在那里做。启动器等待态里「导入游戏资源」会说明现在
不能换游戏（引擎已在内存里），导出与日志照常。

引擎返回（失败或游戏退出）自动落回启动器（本进程 CoreCLR 已用掉，「启动游戏」只会指引重开），
port17-ui.log 回放把过程摆上屏。删掉/改名 Documents/game 再开 app = 回到纯诊断界面
（三角形/探针/音频/库自检，开发测试用的那些按钮只在那里还有）。

**Mod 页（0.4.76 起，不依赖 JIT）**：列的是 `game/Data`（官方）与 `game/Mods` 里的 mod，分「已启用（加载顺序）」
「未启用」，外加「启用了却没有目录」「游戏不认的目录」两种提醒。拨右边的开关即改即存（写的就是
`Config/ModsConfig.xml`，第一次改之前留一份原件 `.orig`，之后每次留上一版 `.bak`）；「调整顺序」进拖动模式，
「完成」退出；「自动排序」按 RimSort 的社区规则库排并出报告；「恢复默认」只留核心与官方内容；点一行看详情
（packageId、依赖在不在、加载先后）；向左滑把一个 mod 移到 `Documents/mods-trash/`（想恢复就挪回 `Mods/`）。
还没进过游戏时 `ModsConfig.xml` 没生成，这一页只报「找到 N 个 mod，还没进过游戏」。

**语言（0.4.77 起）**：工具页的「语言 / Language」可切 `中文 / English`。默认跟系统语言，选择保存在
app 偏好里，切换后当前页立即重建；JIT 会话里的创意工坊页会把同一语言交给托管侧。

**创意工坊页（0.4.76 起，要 JIT 会话）**：登录 Steam 可以扫码（Steam 手机 App）或账号密码（密码只用这一次、
不保存；记住的是 Steam 发的登录令牌，在 app 私有目录，「退出登录」会删掉），要 Steam Guard 验证码时出验证码框。
搜到 mod 点一条即加入下载列表并勾选，「下载 / 更新选中（n）」开始；「我的订阅」「检查更新」列出你订阅的 /
已装的工坊 mod。下载好的 mod 在 Mod 页的「未启用」里，要自己去打开。普通打开（无 JIT）时这一页只有一张说明卡。

预期日志链（port17-ui.log）：`安装：port17-game.zip 找到…` → `安装：game 就位` →
`[scene gate] 开闸` → `引擎模式：…场景先给启动器` → `==== 引擎启动` → `初始化 CoreCLR` →
`CoreCLR 就绪` → `[scene gate] 已装上（距开闸 … ms）` → `启动器优先：引擎的场景到了…` →（点「启动游戏」）
`scene 转交引擎` → 引擎 stdout 滚动
（MoltenVK、swapchain）→ 画面。机器类型补写（`机器类型补写 N 个程序集`，首次会写
RimWorld.dll 和 com.rlabrecque.steamworks.net.dll，幂等）与 `TPA 共 N（运行时 … + 游戏 …）`
排在 `初始化 CoreCLR` 之前。

黑屏/闪退时：`Documents/port17-ui.log` 与 `Documents/coreclr-stderr.log` 拷回给开发（创意工坊的登录 / 下载问题另看 `port17-workshop.log`）
（整个 Documents 目录即可）。宿主对 Documents/game 的程序集做**原地** AMD64→ARM64
机器类型补写（纯 IL 的 2 字节标记修正，安卓 Setup.MarkArm64 同款）——介意的话重新拷
一份覆盖回来即可复原。

设备端实验旋钮（都放 Documents/game/）：`args.txt`（命令行）、`runtime.env`（环境变量）、
`runtime.properties`（CoreCLR 属性，可覆盖默认）。
