# 游戏版本升级规程（Steam 1.7.x 出新 build 时怎么同步启动器）

- 玩家侧（怎么把新游戏文件弄进手机）在 [GAME-IMPORT.md](GAME-IMPORT.md)；本文只写**开发侧**：Steam 更新后，把 iOS 启动器（托管层 + 包）同步到新 build。
- 每轮升级照例在 [PLAN.md](PLAN.md) 记一条轮次（面差、动作、哈希、验证读数）；本文是操作规程。**0.4.59（1.7.5021 → 1.7.5028 rev893，2026-12-04）是完整范本**，下面的命令全部跑通过。
- 版本事实的单一出处：Steam 目录的 `Version.txt`（如 `1.7.5028 rev893`）。启动器钉的版本 = `prebuilt/BuiltFor.cs`（生成件、gitignored，`scripts/build-portlayers.py` 从 `Version.txt` 写出），不要手改。

## 0. 三个先决问题（答案决定这轮的规模）

动手前按顺序回答：

1. **原生库变没变？** 对新旧游戏目录的全部 `.dll` 逐文件 SHA256（§1 脚本）。Brutal.* / imgui / imgui_freetype / waylithaudio / freetype / zlib / slang* / stb / vma / K4os 等一个都没变 → **`host/**` 完全不用动**：原生 P/Invoke 面（[ENGINE-NATIVE-CONTRACT.md](ENGINE-NATIVE-CONTRACT.md)）与 imgui 平铺面（`host/native/imgui_c.cpp`）都按"逐字节相同"免检。0.4.59 就是这种最省形态。
   - 原生库真变了 → **另立轮次**：对照 ENGINE-NATIVE-CONTRACT 逐表核对导出面；imgui 变了还要重走平铺 C 面生成（PLAN M2 段"ImGui/FreeType 进包"的三条输入 + 尺寸校验）。不要把原生面和托管同步混在一轮。
2. **fork 运行时变没变？** 读新 `RimWorld.runtimeconfig.json`：`includedFrameworks` 的 tag（如 `10.0.15-waylithclr.dev`）与 `WaylithClr.*` configProperties 清单。tag 换线或清单多了键 → `hooks/WaylithClr.cs` 替身面要跟进，按 [WAYLITHCLR-VERIFY-PLAN.md](WAYLITHCLR-VERIFY-PLAN.md) 全表复检；只变 build 号 → 免检。
3. **setup 契约点还在不在？** 不用读码，§4 的实跑直接给答案（命中数与日志形状）。

## 1. 事实收集

```powershell
# Steam 侧：版本、buildid、更新完成否（StateFlags=4 才是完）
Get-Content 'D:\SteamLibrary\steamapps\common\RimWorld\Version.txt'
Select-String '"buildid"|"LastUpdated"|"StateFlags"' D:\SteamLibrary\steamapps\appmanifest_294100.acf

# 面差：新旧目录逐文件比对。旧副本 = 本机 gitignored 的 game-steam/，保持上一版原样别动
$old = 'game-steam'; $new = 'D:\SteamLibrary\steamapps\common\RimWorld'
Get-ChildItem $old -Filter *.dll | ForEach-Object {
    $o = (Get-FileHash "$old\$($_.Name)" -Algorithm SHA256).Hash
    $p = Join-Path $new $_.Name
    if (-not (Test-Path $p)) { "{0}  MISSING" -f $_.Name; return }
    if ($o -ne (Get-FileHash $p -Algorithm SHA256).Hash) {
        "{0}  CHANGED  {1} -> {2}" -f $_.Name, (Get-Item "$old\$($_.Name)").Length, (Get-Item $p).Length
    }
}
```

把 CHANGED 清单（含大小）抄进 PLAN 轮次记录。注意：游戏程序集把 build 编进了 AssemblyVersion（如 `Assembly-CSharp` `1.7.9833.26819`），托管层的 AssemblyRef 版本戳会跟着变——这是预期项，不是引擎 API 变化。

**内容面也要看一眼（5028 的教训）**：上面的脚本只比根目录 `.dll`。再查三样，变了抄进 PLAN：`Assets.zip` 的大小与 zip 内顶层目录（5028 把 `Rendering/` 并进了 `Assets.zip`——宿主 `engine.c` 的就绪检查清单要跟着改，见 0.4.64）；`Data/` 的目录集与总大小；游戏根目录的目录集（5028 新增根级 `Mods/`、`vulkan/`——打包时都不拷，前者会顶掉玩家手机 mod，后者是桌面原生件）。

## 2. 编译材料刷新

- **`game-stage-relaxed/`**（gitignored；PortMobile 的编译引用，= 安卓 staged 游戏同款）：
  1. 旧份整个备份进 `build/`（可复核）；
  2. 从 Steam 新目录拷 10 个：`Assembly-CSharp`、`UnityStubs`、`Waylith`、`Waylith.UnityCompat`、`Brutal.Core.Common`、`Brutal.Core.Numerics`、`Brutal.Vulkan`、`Brutal.Vulkan.Abstractions`、`Brutal.Vulkan.Vma`、`System.IO.Hashing`；
  3. `python scripts/run-relax.py game-stage-relaxed`（全文件摘 initonly）。**新拷文件可能报 `UnauthorizedAccessException`——杀软扫新文件的瞬时锁，隔几秒重跑一遍即可**（幂等；报 `0` 的就是已摘完）。
- **工坊 Harmony**：查 `HARMONY_DLL`（默认 `D:\SteamLibrary\steamapps\workshop\content\294100\2009463077\1.7\Assemblies\0Harmony.dll`）的时间戳/哈希。没变 → `prebuilt/0Harmony.dll` 不重出；变了 → 重跑 `scripts/patch-harmony` 生成 + smoke。
- `Version.txt` 不用手动管：build-portlayers 读它写 `BuiltFor.cs`。

## 3. 重编托管层与差异归属

```powershell
python scripts/build-portlayers.py *> build\portlayers-build-<版本>.log
```

判读（从强到弱）：

- **`PortHooks.dll` 逐字节不变**（SHA256 同上一轮）：hooks 引用的引擎符号面没动——兼容性最强的静态证据，抄进 PLAN。
- **`PortMobile.dll` / `PortWorkshop.dll` 大小不变、内容变**：把差异归属清楚——
  1. `python scripts/metadiff.py <old> <new>`：差异字节落在哪。`#US`/`#Blob` 各一字节 = 字符串常量（BuiltFor）；`#~` 的 AssemblyRef 行 = 游戏程序集版本戳；`#GUID` = MVID；PE 头 = 校验和。**四个都是预期项**。
  2. `dotnet run -c Release --project scripts/mdtables-diff -- <old> <new>`：元数据表逐行 diff。预期**只有 AssemblyRef 的版本行**；出现 TypeRef/MemberRef/MethodDef 行 = 引擎 API 面真变了，停下逐行读。
  3. 同引用环境反编译终验：两份 dll 各放一个目录，**目录里再放同一套其余 dll（尤其 `0Harmony.dll`）**——ilspycmd 解析不了引用时会喷大量噪音假差异（0.4.59 踩过）。`git diff --no-index` 两份反编译，预期只剩版本串。
- **大小变了**：游戏 API 面变了，不是版本同步，回 PLAN 立项分析。
- `System.IO.FileSystem.Watcher.dll` 只随运行时走（存根没变就是同一份）；watcher 的 unstub + smoke 在 build-portlayers 末步自动跑。

## 4. 设备端 setup 实跑（PC 上就能做，等价于手机首启的改写环节）

```powershell
dotnet build setup -c Release
# 副本：拿上一轮 setup 测试副本的文件名集合当清单（63 个；也可 scripts/copy-list.py 重新生成）
# 新旧各建一份，各跑两遍——第二遍验幂等（应全 "already/跳过"）
dotnet setup\bin\Release\net8.0\Port17Setup.dll <副本目录> prebuilt
```

判读：

- 日志与旧版副本**逐行一致**（Compare-Object 去掉时间戳前缀后比），唯一允许的差异 = `Assembly-CSharp: PortMobile 支撑 N 处` 的计数自然增长。拆账：把新的 `Assembly-CSharp.dll` + `UnityStubs.dll` 单独放一目录跑 `python scripts/run-relax.py`，数 initonly 字段数，新旧相减即差值来源；钩/改道/豁免计数应完全一致。
- 全部 `→ … ×N` 行照旧命中 = setup 契约点在新版存活；哪行抛 `不在——版本变了？` = 那条补丁要重定位（读反编译找新形状）。
- `Waylith.dll 写回 IOException` 是 **PC 杀软扫描锁**（Save() 有重试 + Copy 兜底），两版同样出现就不用管；设备端无杀软环节。
- 再建一份带 `0Harmony.dll`（工坊原件）的副本跑一遍：`Harmony 兼容改写 N 处` 计数应与旧版同源副本一致。

## 5. 验证清单（全绿才出包）

| 检查 | 命令 | 通过标准 |
|---|---|---|
| WaylithClr 替身面 | `dotnet run -c Release --project scripts/scan-waylithclr -- <setup后副本> prebuilt` | ✅ N/N 全解析，N 与基线一致（0.4.59 时点 = 103）；数字变了 = 替身面要跟，回 WAYLITHCLR-VERIFY-PLAN |
| 引用程序集 | `python scripts/check-facades.py prebuilt <副本> <带Harmony副本>` | exit 0，无 reference assembly |
| Harmony 库 | `dotnet run -c Release --project scripts/patch-harmony -- smoke prebuilt/0Harmony.dll` | exit 0 |
| watcher 存根 | build-portlayers 末步自动 | `smoke: all passed` |
| 版本提醒面 | 读 `mobile/VersionNotice.cs` | OldestWorking 一般不动；BuiltFor 升后旧游戏包收"建议更新"提醒是设计行为 |

## 6. 版本号、文档、出包

1. `host/app/Info.plist` 的 `CFBundleShortVersionString` 是唯一硬编码版本号，bump（如 0.4.58 → 0.4.59）；改完用 `[xml](Get-Content … -Raw)` 解析一遍防手滑。
2. PLAN.md 写轮次记录：面差表、动作、每件产物哈希、全部验证读数、待真机裁决清单。
3. WAYLITHCLR-VERIFY-PLAN §2 第 12 行补保鲜日期（W6）。
4. commit + push → `m2-host.yml` 自动出包（`host/**` 有改动即触发；只动托管层时 Info.plist 的 bump 保证触发）。
5. 取包与核验（照 `build/fetch-0.4.58.sh` / `build/verify-ipa-0.4.58.py` 的模式写当轮版）：

```powershell
gh run watch <run-id> --repo Kamisorara/rimworld-ios-port --exit-status
gh run download <run-id> -n port17host-m2-ipa -D test_work\releases\<版本>\port17host-m2-ipa
python build\verify-ipa-<版本>.py    # 逐条目与上一版 IPA 比对
Expand-Archive <ipa> test_work\releases\<版本>\check\
python scripts\check-facades.py test_work\releases\<版本>\check\Payload\Port17Host.app `
    test_work\releases\<版本>\check\Payload\Port17Host.app\workshop
```

预期差异条目（多了少了都要查清）：`Info.plist`（版本）、两个同步 DLL、runner 侧重编的 `Hello.dll` / `Port17Setup.dll` / `Port17Host`（源码未动也会因重编+签名不同）、`CodeResources`。硬标准：**包内托管件与 `prebuilt/` 逐字节相同；其余与上一版 IPA 逐字节相同**。

6. 落位记录回写 PLAN：run id、IPA SHA256 与字节数、解包读数、真机裁决清单。

## 7. 真机裁决清单（写进落位条目，等用户裁决）

默认四项（照 0.4.59）：

1. 装新包 → 长按图标「重新导入游戏」导入新游戏文件；
2. 主菜单不再弹版本提醒（VersionNotice 在 build 相等时静默）；
3. setup 日志三段 `WaylithClr → PortHooks` 计数照旧（改道总数 33），无 TypeLoadException；
4. 引擎装载、读档、触控、工坊回归，无 MissingMethodException。

注意：setup 契约点命中只证明 IL 形状还在；**新版引擎的运行期行为只能真机裁决**（0.4.59 的 `Waylith.Windowing` 涨了 120KB，就是这条注记的实例）。

## 8. 不属于本规程的

- runtime pin 升级（dotnet/runtime 换 tag）→ PLAN「运行时 pin 升级规程」+ WAYLITHCLR-VERIFY-PLAN §7 第二条；
- Ludeon 换 fork 线（1.8+）→ WAYLITHCLR-VERIFY-PLAN §7 第三条（替身血缘跟进 + 全计划重跑）；
- 玩家侧导入 / 安装 → [GAME-IMPORT.md](GAME-IMPORT.md)。
