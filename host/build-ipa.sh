#!/usr/bin/env bash
# 组装 M2 宿主 IPA（Port17Host）：CAMetalLayer + 触摸采集 + 软键盘桥的 UIKit 宿主，
# GLFW 垫片（libglfw.dylib）与 Vulkan 前向层（libvulkan.dylib → MoltenVK.framework），
# Vulkan 三角形验证（glslang 现编 SPIR-V），外加 M1 的 .NET 探针诊断件（官方运行时包）。
# 前置：build-moltenvk/（host/fetch-moltenvk.sh）、runtime-out-official/（scripts/fetch-official-runtime.sh）、
# glslangValidator（brew install glslang）。产物 build-m2/port17host-m2.ipa。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build-m2/Port17Host.app"
MVK="$ROOT/build-moltenvk"
SDK="iphoneos"
TARGET="arm64-apple-ios15.0"
INC="$MVK/include"

rm -rf "$ROOT/build-m2"
mkdir -p "$APP"

[ -f "$MVK/.fetched" ] || { echo "::error::MoltenVK 未就位，先跑 host/fetch-moltenvk.sh"; exit 1; }
command -v glslangValidator >/dev/null || { echo "::error::glslangValidator 不在（brew install glslang）"; exit 1; }
# 运行时套来源（JIT 线复活：默认 = 自建混合套 runtime-out-hybrid/，m2-host 用
# scripts/fetch-hybrid-runtime.sh 从 m1-probe 的 Release 资产取；本地没跑过
# runtime 构建时也可 PORT17_RUNTIME_DIR=runtime-out-official 回官方套出解释器包）。
RT_DIR="${PORT17_RUNTIME_DIR:-$ROOT/runtime-out-hybrid}"
[ -e "$RT_DIR/libcoreclr.dylib" ] || { echo "::error::运行时包未就位（$RT_DIR；scripts/fetch-hybrid-runtime.sh，或 PORT17_RUNTIME_DIR 指别处）"; exit 1; }

# 1) 着色器：GLSL -> SPIR-V（目标环境 vulkan1.1——引擎的地板，MoltenVK 1.4 之上照跑）
for s in vert frag; do
    glslangValidator -V --target-env vulkan1.1 -o "$APP/triangle.$s.spv" \
        "$ROOT/host/app/shaders/triangle.$s"
done
ls -la "$APP"/*.spv

# 2) GLFW 垫片（UIKit/CAMetalLayer 后端；非 ARC——垫片持有的 view/layer 由宿主保活）。
#    install_name 必须钉 @rpath：默认值是构建机的绝对路径，宿主链接后记下的是那个路径，
#    设备上 dyld 找不到就直接拒载（CI 上链接却全绿，这类错只有 install_name 能防）。
xcrun -sdk "$SDK" clang \
    -target "$TARGET" \
    -shared -fvisibility=default \
    -Wl,-install_name,@rpath/libglfw.dylib \
    -I "$INC" \
    -framework UIKit -framework Foundation -framework QuartzCore -framework UniformTypeIdentifiers -lz -liconv \
    -o "$APP/libglfw.dylib" \
    "$ROOT/host/glfw/glfw_ios.m" "$ROOT/host/app/unzip.c"

# MonoMod's CoreBaseRuntime opens a clrjit library and calls getJit. Our hybrid
# runtime links the JIT into libcoreclr.dylib, so this shim resolves the static
# symbol from libcoreclr's Mach-O symbol table and exposes the same JIT object.
xcrun -sdk "$SDK" clang \
    -target "$TARGET" \
    -dynamiclib -O2 -fvisibility=hidden \
    -Wl,-install_name,@rpath/libport17jit.dylib \
    -o "$APP/libport17jit.dylib" \
    "$ROOT/host/native/port17jit.c"
if ! nm -gU "$APP/libport17jit.dylib" | grep ' T _getJit$' > /dev/null; then
    echo "::error::libport17jit.dylib 没有导出 _getJit（MonoMod 会死在 Could not open clrjit library）"; exit 1
fi

# 3) Vulkan 前向层（libvulkan.dylib → 同目录 MoltenVK.framework；宿主按路径 dlopen，
#    install_name 同样钉住只为整洁）。libvulkan.1.dylib 是同一前向的第二副本：引擎的
#    MacOS 家族路径（OS 探测补丁后 iOS 走它）在 EngineApplication 里 NativeLibrary.
#    Load("vulkan.1")，Darwin 解析序是 vulkan.1.dylib / libvulkan.1.dylib。
xcrun -sdk "$SDK" clang \
    -target "$TARGET" \
    -shared -fvisibility=default \
    -Wl,-install_name,@rpath/libvulkan.dylib \
    -I "$INC" \
    -o "$APP/libvulkan.dylib" \
    "$ROOT/host/vulkan/vulkan_ios.c"
xcrun -sdk "$SDK" clang \
    -target "$TARGET" \
    -shared -fvisibility=default \
    -Wl,-install_name,@rpath/libvulkan.1.dylib \
    -I "$INC" \
    -o "$APP/libvulkan.1.dylib" \
    "$ROOT/host/vulkan/vulkan_ios.c"

# 4) MoltenVK 官方 framework（原样放 .app 根；install name 是 @rpath/…，宿主带 @executable_path）
cp -R "$MVK/framework/MoltenVK.framework" "$APP/"

# 4.5) 引擎原生库（M2 后半）：音频（waylithaudio/CoreAudio）、VMA、stb。
#      依赖源码由 host/fetch-native-deps.sh 备好（版本与 sha 沿用安卓仓库的钉）。
NDEPS="$ROOT/build-native-deps"
[ -f "$NDEPS/.fetched" ] || { echo "::error::原生库依赖未就位，先跑 host/fetch-native-deps.sh"; exit 1; }

# waylithaudio：引擎的 miniaudio 壳（host/audio，安卓版等义移植），CoreAudio 后端。
# -x objective-c：miniaudio 0.11.22 的 iOS 路径引 AVFoundation 头（AVAudioSession），
# 纯 C 编译见到 ObjC 头就炸——按 ObjC 编译（源码本身是 C，两种模式都吃）。
xcrun -sdk "$SDK" clang \
    -target "$TARGET" \
    -x objective-c \
    -shared -O2 -fvisibility=default -Wno-unused-function -Wno-unused-variable \
    -Wl,-install_name,@rpath/libwaylithaudio.dylib \
    -I "$NDEPS/miniaudio" \
    -framework CoreAudio -framework AudioToolbox -framework AVFoundation -framework Foundation \
    -o "$APP/libwaylithaudio.dylib" \
    "$ROOT/host/audio/waylithaudio.c" -lm

# vma：Vulkan Memory Allocator 3.3.0 的 C API（host/native/vma.cpp，填充 libvulkan 的函数指针）
xcrun -sdk "$SDK" clang++ \
    -target "$TARGET" \
    -std=c++17 -O2 -shared -fvisibility=default \
    -Wl,-install_name,@rpath/libvma.dylib \
    -I "$NDEPS/VulkanMemoryAllocator-3.3.0/include" -I "$INC" \
    -o "$APP/libvma.dylib" \
    "$ROOT/host/native/vma.cpp"

# stb：stb_image + stb_image_write 的导出面（host/native/stb.c）
xcrun -sdk "$SDK" clang \
    -target "$TARGET" \
    -O2 -shared -fvisibility=default \
    -Wl,-install_name,@rpath/libstb.dylib \
    -I "$NDEPS" \
    -o "$APP/libstb.dylib" \
    "$ROOT/host/native/stb.c" -lm

# gli：DDS/KTX/KMG 纹理库的 C 面（header-only + glm，单编译单元）
xcrun -sdk "$SDK" clang++ \
    -target "$TARGET" \
    -std=c++17 -O2 -shared -fvisibility=default -Wno-unused-parameter \
    -Wl,-install_name,@rpath/libgli.dylib \
    -I "$NDEPS/gli-master" -I "$NDEPS/glm-1.0.1" \
    -DGLM_ENABLE_EXPERIMENTAL -DGLM_FORCE_SILENT_WARNINGS \
    -o "$APP/libgli.dylib" \
    "$ROOT/host/native/gli_c.cpp"

# ktx：Khronos libktx 4.4.0 的读+转码子集 + Brutal 的入口名（<函数>1），文件清单与宏照安卓
KTX="$NDEPS/KTX-Software-4.4.0"
KDEFS="-DLIBKTX -DKTX_FEATURE_KTX1 -DKTX_FEATURE_KTX2 -DKTX_OMIT_VULKAN=1 -DSUPPORT_SOFTWARE_ETC_UNPACK=1 -DBASISD_SUPPORT_FXT1=0"
KINC="-I $KTX/include -I $KTX/lib -I $KTX/utils -I $KTX/other_include -I $KTX/external -I $KTX/external/basisu/transcoder -I $KTX/external/basisu/zstd -I $KTX/external/dfdutils -I $INC"
KOBJ="$ROOT/build-m2/ktx"
rm -rf "$KOBJ"
mkdir -p "$KOBJ"
for f in lib/checkheader.c lib/filestream.c lib/hashlist.c lib/info.c lib/memstream.c lib/strings.c lib/swap.c lib/texture.c lib/texture1.c lib/texture2.c lib/vkformat_check.c lib/vkformat_check_variant.c lib/vkformat_str.c lib/vkformat_typesize.c \
         external/dfdutils/createdfd.c external/dfdutils/colourspaces.c external/dfdutils/interpretdfd.c external/dfdutils/printdfd.c external/dfdutils/queries.c external/dfdutils/vk2dfd.c external/basisu/zstd/zstd.c; do
    xcrun -sdk "$SDK" clang -target "$TARGET" -std=c11 -O2 -fPIC -w $KDEFS $KINC \
        -c "$KTX/$f" -o "$KOBJ/$(echo "$f" | tr '/' '_').o"
done
for f in lib/basis_transcode.cpp lib/miniz_wrapper.cpp external/basisu/transcoder/basisu_transcoder.cpp lib/etcunpack.cxx external/etcdec/etcdec.cxx; do
    xcrun -sdk "$SDK" clang++ -target "$TARGET" -std=c++17 -O2 -fPIC -w $KDEFS $KINC \
        -c "$KTX/$f" -o "$KOBJ/$(echo "$f" | tr '/' '_').o"
done
xcrun -sdk "$SDK" clang -target "$TARGET" -std=c11 -O2 -fPIC -w $KDEFS $KINC \
    -c "$ROOT/host/native/ktx_c.c" -o "$KOBJ/ktx_c.o"
xcrun -sdk "$SDK" clang++ -target "$TARGET" -shared -fvisibility=default \
    -Wl,-install_name,@rpath/libKtx.dylib \
    -o "$APP/libKtx.dylib" "$KOBJ"/*.o -lm

# astc：ARM astcenc 5.7.0，NEON（arm64 全系），隐藏可见性只露 shim 的入口
xcrun -sdk "$SDK" clang++ \
    -target "$TARGET" \
    -std=c++17 -O3 -shared -fvisibility=hidden \
    -DASTCENC_NEON=1 -DASTCENC_SSE=0 -DASTCENC_AVX=0 -DASTCENC_SVE=0 -DASTCENC_POPCNT=0 -DASTCENC_F16C=0 -DASTCENC_NO_INVARIANCE=1 \
    -Wl,-install_name,@rpath/libportastc.dylib \
    -I "$NDEPS/astc-encoder-5.7.0/Source" \
    -o "$APP/libportastc.dylib" \
    "$ROOT/host/native/astc_shim.cpp" "$NDEPS/astc-encoder-5.7.0/Source"/astcenc_*.cpp -lm

# 4.8) Slang 2026.19（PC 版游戏的着色器编译器版本，着色器缓存键与 build tag 绑定）：三件库 + 代理。
#      产物由 host/fetch-slang.sh + host/build-slang.sh 备好（两段式：宿主 generators → iOS arm64）。
SLANG="$ROOT/build-slang/out"
[ -f "$ROOT/build-slang/.built-v1" ] || { echo "::error::Slang 未就位（host/fetch-slang.sh + host/build-slang.sh）"; exit 1; }
for f in libslang-compiler.dylib libslang-glslang-2026.19.so libslang-glsl-module-2026.19.so; do
    [ -f "$SLANG/$f" ] || { echo "::error::build-slang/out 缺 $f"; exit 1; }
    cp "$SLANG/$f" "$APP/"
done
# Slang 的 cmake 给的 install_name 可能是构建机绝对路径：统一钉成 @rpath（代理链接与设备装载都靠它）。
for f in libslang-compiler.dylib libslang-glslang-2026.19.so libslang-glsl-module-2026.19.so; do
    install_name_tool -id "@rpath/$f" "$APP/$f"
done
# 代理（host/native/slang_proxy.c）：锚点函数取 Slang 入口的地址，链接器为解析这个未定义符号挂上
# libslang-compiler.dylib——dlsym 顺着依赖搜索，引擎 P/Invoke "slang" 即落进 Slang。
xcrun -sdk "$SDK" clang \
    -target "$TARGET" \
    -shared \
    -Wl,-install_name,@rpath/libslang.dylib \
    -L "$APP" -lslang-compiler \
    -o "$APP/libslang.dylib" \
    "$ROOT/host/native/slang_proxy.c"
# slang 装载修复（必须开）：iOS 的 dyld 对 dlopen 链上的库不套用主程序的 LC_RPATH、
# 也没有可执行文件目录兜底（主程序自己的依赖才有），代理的 @rpath/libslang-compiler.dylib
# 只会试 .app/Frameworks/ 就放弃。十四跑（m2-engine-17）实证这条路必须有：世界视图的
# 着色器变体【没有预编译】，运行时编译失败连 magenta 兜底都编不出来（"Failed to compile
# built-in shader 'Magenta.vert'"）→ 渲染线程故障 → FailFast。十五/十六跑曾出现装载期
# ~30-45 秒主队列卡死（帧停 740、进程活）——死点待定位，看门狗（waylithaudio 心跳线程，
# 前台 45 秒帧停摆 → abort → .NET 崩溃报告全线程栈）就是为它准备的：要么这轮直接玩通，
# 要么留一份栈转储点名死锁位置。注意新工具链把 LC_RPATH 写成 0x8000001c 带位变体，
# otool 认、手解 Mach-O 要掩码。
install_name_tool -change @rpath/libslang-compiler.dylib @loader_path/libslang-compiler.dylib "$APP/libslang.dylib"
add_rpath_unless() {  # <文件> <路径>：已带同名 rpath 时 -add_rpath 会报重复并死构建，先查
    otool -l "$1" | grep -q "path $2" || install_name_tool -add_rpath "$2" "$1"
}
for f in libslang.dylib libslang-compiler.dylib libslang-glslang-2026.19.so libslang-glsl-module-2026.19.so; do
    add_rpath_unless "$APP/$f" @executable_path
    add_rpath_unless "$APP/$f" @loader_path
done
# 防回归：装载命令必须已是 @loader_path 形态
if ! otool -l "$APP/libslang.dylib" | grep -A 2 LC_LOAD_DYLIB | grep -q "@loader_path/libslang-compiler.dylib"; then
    echo "::error::libslang.dylib 的依赖还不是 @loader_path/libslang-compiler.dylib"
    exit 1
fi

# 4.9) ImGui（Dear ImGui 1.92.2 docking + 平铺 C 面 imgui_c.cpp）与其 FreeType 加载器。
#      安卓版的两个补丁（上游 1.92.3 的字体图矩槽复用修复、FreeType 字形加载的线程锁）打在副本上。
IMGUI="$NDEPS/imgui-1.92.2-docking"
IMGUI_BUILD="$ROOT/build-m2/imgui-src"
rm -rf "$IMGUI_BUILD"
cp -R "$IMGUI" "$IMGUI_BUILD"
for p in "$ROOT/host/native/rect-generation.patch" "$ROOT/host/native/thread-lock.patch"; do
    patch -s -p1 -d "$IMGUI_BUILD" < "$p"
done
# -mms-bitfields 不是 x86 专用：它强制 MSVC 的位域布局规则，托管侧（按 PC 的 imgui.dll 布局编译的
# Brutal.ImGui）的结构体尺寸才能对上——iOS 默认的 Itanium 规则下 ImGuiContext/ImGuiStackLevelInfo
# 等位域结构差 8 字节（CI 实测 + 桩头本地双跑对照坐实；安卓版一直带着这面旗，删它是我上一轮的错判）。
IMGUI_DEFS="-DIMGUI_DISABLE_OBSOLETE_FUNCTIONS -DIMGUI_USE_WCHAR32 -DNDEBUG -mms-bitfields"
# imgui_draw.cpp 的字体装载换成 port_fonts.cpp 的映射版（ImFileLoadToMemory → PortFontFileLoad）
xcrun -sdk "$SDK" clang++ -target "$TARGET" -std=c++17 -O2 -fPIC $IMGUI_DEFS \
    -DImFileLoadToMemory=PortFontFileLoad -I "$IMGUI_BUILD" \
    -c -o "$ROOT/build-m2/imgui_draw.o" "$IMGUI_BUILD/imgui_draw.cpp"
# darwin 符号变换：生成件的 1146 个导出别名是 __asm__("名")——Mach-O 上原样落符号（不带下划线），
# 而 dlsym/NativeLibrary 查找时自动补 _，两边对不上（安卓的 ELF 两边都是裸名所以没事）。
# 编译用副本给别名补下划线，生成件本身保持与安卓同源。
sed 's/__asm__("/__asm__("_/' "$ROOT/host/native/imgui_c.cpp" > "$ROOT/build-m2/imgui_c_darwin.cpp"
xcrun -sdk "$SDK" clang++ -target "$TARGET" -std=c++17 -O2 -shared -fvisibility=default \
    -Wl,-install_name,@rpath/libimgui.dylib \
    $IMGUI_DEFS -I "$IMGUI_BUILD" \
    -o "$APP/libimgui.dylib" \
    "$IMGUI_BUILD/imgui.cpp" "$ROOT/build-m2/imgui_draw.o" \
    "$IMGUI_BUILD/imgui_tables.cpp" "$IMGUI_BUILD/imgui_widgets.cpp" "$IMGUI_BUILD/imgui_demo.cpp" \
    "$ROOT/host/native/port_fonts.cpp" "$ROOT/build-m2/imgui_c_darwin.cpp"
# 别名落位验证：引擎按这些名字解析，缺一个就是白编。注意不用 grep -q——它命中即退出会让 nm
# 吃 SIGPIPE，在 set -o pipefail 下把"找到了"误判成失败（真凶复盘：本地 llvm-nm 确认符号全在，
# CI 的报错是 grep -q 提前退出 + pipefail 的组合误报）。grep 读完整个输入，nm 自然结束。
if ! nm -gU "$APP/libimgui.dylib" | grep ' _AcceptDragDropPayload$' > /dev/null; then
    echo "::error::libimgui 里没有 _AcceptDragDropPayload（asm 别名的下划线变换没生效）"; exit 1
fi
echo "imgui 别名抽查：_AcceptDragDropPayload 在位"

# FreeType 2.13.3 静态库 + imgui_freetype（引擎的 FreeType 字形加载器）
FT="$NDEPS/freetype-VER-2-13-3"
FTOBJ="$ROOT/build-m2/freetype"
rm -rf "$FTOBJ"
mkdir -p "$FTOBJ"
FT_SOURCES="src/base/ftsystem.c src/base/ftinit.c src/base/ftdebug.c src/base/ftbase.c src/base/ftbbox.c src/base/ftglyph.c src/base/ftbdf.c src/base/ftbitmap.c src/base/ftcid.c src/base/ftfstype.c src/base/ftgasp.c src/base/ftgxval.c src/base/ftmm.c src/base/ftotval.c src/base/ftpatent.c src/base/ftpfr.c src/base/ftstroke.c src/base/ftsynth.c src/base/fttype1.c src/base/ftwinfnt.c src/truetype/truetype.c src/cff/cff.c src/sfnt/sfnt.c src/psaux/psaux.c src/psnames/psnames.c src/pshinter/pshinter.c src/autofit/autofit.c src/smooth/smooth.c src/raster/raster.c src/sdf/sdf.c src/type1/type1.c src/cid/type1cid.c src/type42/type42.c src/pfr/pfr.c src/winfonts/winfnt.c src/pcf/pcf.c src/bdf/bdf.c src/gzip/ftgzip.c src/lzw/ftlzw.c src/svg/svg.c"
for f in $FT_SOURCES; do
    xcrun -sdk "$SDK" clang -target "$TARGET" -O2 -fPIC -DFT2_BUILD_LIBRARY \
        -I "$FT/include" -w -c "$FT/$f" -o "$FTOBJ/$(basename "$f" .c).o"
done
xcrun -sdk "$SDK" ar rcs "$FTOBJ/libfreetype.a" "$FTOBJ"/*.o
xcrun -sdk "$SDK" clang++ -target "$TARGET" -std=c++17 -O2 -shared -fvisibility=default \
    -Wl,-install_name,@rpath/libimgui_freetype.dylib \
    $IMGUI_DEFS \
    -I "$IMGUI_BUILD" -I "$FT/include" \
    -o "$APP/libimgui_freetype.dylib" \
    "$IMGUI_BUILD/misc/freetype/imgui_freetype.cpp" "$ROOT/host/native/imgui_freetype_c.cpp" \
    "$FTOBJ/libfreetype.a" -L "$APP" -limgui

# 4.95) Windows 库替身：shell32（启动器 Bootstrap 的 Windows 兜底分支 P/Invoke
#      SHGetKnownFolderPath，失败返回让它走自己的 fallback 路径）与 steam_api64
#      （Steam 永不在，全 API 报"不在"，安卓同款）。文件名精确：dlopen 在 Darwin
#      上不去 ".dll" 后缀，runtime 试的名字就是 "libshell32.dll"——bundle 里这个
#      文件必须叫这个名（无 .dylib）。
xcrun -sdk "$SDK" clang \
    -target "$TARGET" \
    -shared -fvisibility=default \
    -Wl,-install_name,@rpath/libshell32.dll \
    -o "$APP/libshell32.dll" \
    "$ROOT/host/stubs/shell32.c"
xcrun -sdk "$SDK" clang \
    -target "$TARGET" \
    -shared -fvisibility=default \
    -Wl,-install_name,@rpath/libsteam_api64.dylib \
    -o "$APP/libsteam_api64.dylib" \
    "$ROOT/host/stubs/steam_api64.c"

# 4.98) 设备内 setup 件（安卓 SetupService 的 iOS 对应物）：Port17Setup.dll（setup/，
#      Cecil 统一三道补丁 + 机器类型）与它的 Mono.Cecil 依赖进 bundle——宿主在游戏
#      目录没有改写戳时先用本进程的 CoreCLR 跑它（iOS 无 fork），完成提示重开进引擎。
dotnet build "$ROOT/setup/Port17Setup.csproj" -c Release -o "$ROOT/build-m2/setup"
cp "$ROOT/build-m2/setup/Port17Setup.dll" "$ROOT/build-m2/setup/Mono.Cecil.dll" "$APP/"

# 4.99) PortHooks.dll：完整版（安卓 hooks/ 全量：StartupHook/PortPlatform/ModPrepHost/
#      HarmonyCompat/InlineWatch/MonoModArch/... + WaylithClr 替身）。引擎的 WaylithClr.*
#      引用改道到它（setup v8 RetargetWaylithClr）；UIRoot_Entry.Init 的钩点（setup v9
#      插入）回调它的 OnEntryUIInit 拉起 PortMobile 触控层——两层与安卓同源，glfwAndroid*
#      接口契约零改动。CI 无游戏文件（红线）不出这个件：Windows 本地跑
#      scripts/build-portlayers.py（PortMobile 引用 relaxed 游戏副本），产物入仓 prebuilt/，
#      这里拷进 .app 根（TPA 平铺；PortMobile.dll 同根，StartupHook 在
#      AppContext.BaseDirectory 找它）。
[ -f "$ROOT/prebuilt/PortHooks.dll" ] || { echo "::error::prebuilt/PortHooks.dll 缺（本地跑 scripts/build-portlayers.py）"; exit 1; }
[ -f "$ROOT/prebuilt/PortMobile.dll" ] || { echo "::error::prebuilt/PortMobile.dll 缺（本地跑 scripts/build-portlayers.py）"; exit 1; }
cp "$ROOT/prebuilt/PortHooks.dll" "$ROOT/prebuilt/PortMobile.dll" "$APP/"

# 4.99) 随包的中文字体（0.4.35）。iOS 18 起系统没有可用的中文回退字体文件：/System/Library/Fonts/Core/PingFang.ttc
#      被删，PingFangUI.ttc 住在私有框架里且字形是 FreeType 画不出的 hvgl 表；0.4.34 真机四个目录里 STHeiti/Songti/
#      Arial Unicode 也一个没有。引擎的 Linux 族名分支在 iOS 上什么都找不到 → 中文全方框。Noto Sans SC（OFL，
#      host/app/fonts/LICENSE-OFL.txt）放 bundle 根，hooks/IosFonts 按 PortHooks.dll 的所在目录取它作简中第一候选。
FONT="$ROOT/host/app/fonts/NotoSansSC-Regular.otf"
[ -f "$FONT" ] || { echo "::error::host/app/fonts/NotoSansSC-Regular.otf 缺"; exit 1; }
cp "$FONT" "$APP/"

# The outline emoji font after all engine fallbacks (AndroidFonts.TryAddEmoji). Same pinned Google Fonts
# file the Android build uses; OFL text already ships beside the Chinese font.
EMOJI="$APP/NotoEmoji.ttf"
curl -fsSL --retry 3 \
    "https://raw.githubusercontent.com/google/fonts/b979dba422e445492b0eb9951ac52ee0b4d648c3/ofl/notoemoji/NotoEmoji%5Bwght%5D.ttf" \
    -o "$EMOJI"
echo "de6c18832938afc99caf132b39d6a30a19bac7f2e812e28db2535b4608d27551  $EMOJI" | shasum -a 256 -c -
cp "$ROOT/host/app/fonts/LICENSE-OFL.txt" "$APP/NotoEmoji-OFL.txt"

# RimSort's community load order rules (ModSort refreshes later, but a shipped copy makes the first mod
# page useful offline too). The converter is the Android repository's, copied unchanged.
command -v node >/dev/null || { echo "::error::node 缺（host/modrules/build.js 需要）"; exit 1; }
node "$ROOT/host/modrules/build.js"
[ -s "$ROOT/host/modrules/ModRules.txt" ] || { echo "::error::ModRules.txt 未生成"; exit 1; }
cp "$ROOT/host/modrules/ModRules.txt" "$APP/"

# 4.991) Steam Workshop downloader: PortWorkshop is built locally against the game (prebuilt, like
# PortMobile); its pinned NuGet dependencies are extracted into workshop/ for the private ALC.
WORKSHOP="$APP/workshop"
mkdir -p "$WORKSHOP"
[ -f "$ROOT/prebuilt/PortWorkshop.dll" ] || { echo "::error::prebuilt/PortWorkshop.dll 缺（本地编 workshop/）"; exit 1; }
cp "$ROOT/prebuilt/PortWorkshop.dll" "$ROOT/workshop/LICENSES.txt" "$WORKSHOP/"
fetch_workshop_dll() {  # <package id> <version> <sha256> <path in nupkg> <output dll>
    local id="$1" version="$2" want="$3" path="$4" out="$WORKSHOP/$5"
    local pkg="$ROOT/build-m2/workshop-pkg/$id.$version.nupkg"
    mkdir -p "$(dirname "$pkg")"
    curl -fsSL --retry 3 "https://api.nuget.org/v3-flatcontainer/$id/$version/$id.$version.nupkg" -o "$pkg"
    echo "$want  $pkg" | shasum -a 256 -c -
    unzip -p "$pkg" "$path" > "$out"
    [ -s "$out" ] || { echo "::error::workshop 依赖 $out 没提取到"; exit 1; }
}
fetch_workshop_dll steamkit2 3.4.0 cd90b5ac507c4eba3ee3439b62b8a5dab17d687dc51dfc81202b69f6c8643153 "lib/net10.0/SteamKit2.dll" SteamKit2.dll
fetch_workshop_dll protobuf-net 3.2.56 2a3c111f21b07e54038d56ae753f8d8d19df1a11dbe02a427e7f611d58b123e1 "lib/net8.0/protobuf-net.dll" protobuf-net.dll
fetch_workshop_dll protobuf-net.core 3.2.56 355bcbade0afbef9d2fecd2cc8be7f2f7991a577acc0fec4ef50ba58ff5fd837 "lib/net8.0/protobuf-net.Core.dll" protobuf-net.Core.dll
fetch_workshop_dll zstdsharp.port 0.8.7 5acb834d93afdd382213c355fd35db29130706c64a81607c88374a2abf4ebc0a "lib/net8.0/ZstdSharp.dll" ZstdSharp.dll
fetch_workshop_dll qrcoder 1.8.1 d3fe5c80c742b6a2ef8a31734c06600e2d674806a97f36f4af97b0d2871de309 "lib/net6.0/QRCoder.dll" QRCoder.dll
for f in SteamKit2.dll protobuf-net.dll protobuf-net.Core.dll ZstdSharp.dll QRCoder.dll PortWorkshop.dll; do
    [ -s "$WORKSHOP/$f" ] || { echo "::error::workshop/$f 缺"; exit 1; }
done

# 4.995) PortMobile 的 Harmony detour 依赖不是玩家的 Harmony mod：安卓在 staging 时把
#      改写过的 0Harmony.dll 放进游戏目录，iOS 必须由 bundle 自带同一依赖。这里放
#      prebuilt 里已经过 HarmonyCompatRewrites 的 1.7 0Harmony；玩家自己的 Harmony
#      mod 也会被 StartupHook 统一改用它。
[ -f "$ROOT/prebuilt/0Harmony.dll" ] || { echo "::error::prebuilt/0Harmony.dll 缺（本地跑 scripts/patch-harmony）"; exit 1; }
cp "$ROOT/prebuilt/0Harmony.dll" "$APP/"

# 0.4.36：LiveContainer 覆盖安装的 0.4.35 日志显示设备件哈希是 624CA7A0…，而 IPA 件是 DE6F41C8…；
#      LC_UUID 不变 → LiveContainer 确实重签/改写了 re-platform 后的 macOS 件，然后内核拒了重签结果。
#      不再拿 macOS 件改平台：直接从 MonoMod 0.4.35 所用的 Harmony 3.0 rc.7 子模块提交（14b9f28）
#      下载两个 arm64 exhelper 源文件，按 iOS 15 目标编 dylib。哈希钉住上游内容，第 7 步统一签名。
MM_COMMIT=14b9f28a04f9281fb032cb1d1e2339305b734869
MM_SRC="$ROOT/build-m2/monomod-exhelper-src"
mkdir -p "$MM_SRC"
fetch_mm_source() {  # <file> <sha256>
    local file="$1" want="$2"
    curl -fsSL "https://raw.githubusercontent.com/MonoMod/MonoMod/$MM_COMMIT/src/MonoMod.Core/Platforms/Architectures/arm64/$file" \
        -o "$MM_SRC/$file"
    echo "$want  $MM_SRC/$file" | shasum -a 256 -c -
}
fetch_mm_source "asm.i" "f3c362e88a7bb48b387089fe4b6f3e844c0326006de4063f4305d6426aeac17d"
fetch_mm_source "exhelper_linux_macos_arm64.S" "ab0a50f21e205d60601de98cb82434d6d68c759339ad9fe5bb24025ea17acff1"
fetch_mm_source "helper_macos_arm64.cpp" "6036b859bab3e87ea7364210010be1643fb4d922cba870b2d40803a8ce993ed8"
mv "$MM_SRC/exhelper_linux_macos_arm64.S" "$MM_SRC/exhelper.S"
sed -e 's/\.build_version macos, 12, 0 sdk_version 12, 0/.build_version ios, 15, 0 sdk_version 15, 0/' \
    "$MM_SRC/asm.i" > "$MM_SRC/asm-ios.i"
mv "$MM_SRC/asm-ios.i" "$MM_SRC/asm.i"
# iOS has no pthread JIT W^X toggle; the host already provides the executable/RW arena pair. The EH
# code is unchanged. Neutralizing these calls leaves the hook config installed and memcpy untouched.
sed -e 's/pthread_jit_write_protect_supported_np()/false/g' \
    -e 's/pthread_jit_write_protect_np([^)]*);/;/g' \
    "$MM_SRC/helper_macos_arm64.cpp" > "$MM_SRC/helper_ios_arm64.cpp"
xcrun -sdk "$SDK" clang++ \
    -target "$TARGET" \
    -std=c++20 -O2 -dynamiclib -fvisibility=default \
    -Wl,-install_name,@rpath/exhelper_macos_arm64.dylib \
    -I "$MM_SRC" \
    -o "$APP/exhelper_macos_arm64.dylib" \
    "$MM_SRC/helper_ios_arm64.cpp" "$MM_SRC/exhelper.S"
nm -gU "$APP/exhelper_macos_arm64.dylib" | grep -q ' T _mmch_jit_hook_config$' \
    || { echo "::error::exhelper 没有导出 _mmch_jit_hook_config"; exit 1; }
nm -gU "$APP/exhelper_macos_arm64.dylib" | grep -q ' T _mmch_jit_memcpy$' \
    || { echo "::error::exhelper 没有导出 _mmch_jit_memcpy"; exit 1; }
otool -l "$APP/exhelper_macos_arm64.dylib" | grep -A3 LC_BUILD_VERSION | grep -q -E "platform (2|IOS)" \
    || { echo "::error::exhelper 编译后仍不是 iOS："; otool -l "$APP/exhelper_macos_arm64.dylib" | grep -A3 LC_BUILD_VERSION; exit 1; }
echo "exhelper_macos_arm64.dylib: compiled from MonoMod $MM_COMMIT for iOS 15.0 (unsigned until step 7; MonoMod's JIT exception catcher)"
# MonoMod 的内存分配器/别名写入/JIT vtable 交换都住在这个程序集里（patch-harmony 把
# 0Harmony 的改写点全部 import 自它）；0Harmony.dll 对它有程序集引用，必须与 0Harmony 同在 bundle 根（TPA 平铺）。
[ -f "$ROOT/prebuilt/Port17MonoModArena.dll" ] || { echo "::error::prebuilt/Port17MonoModArena.dll 缺（先 patch-harmony prepare，再 dotnet build scripts/monomod-arena）"; exit 1; }
cp "$ROOT/prebuilt/Port17MonoModArena.dll" "$APP/"

# 5) 宿主可执行（M2 骨架 + 三角形 + 音频/原生库自检 + .NET 探针诊断件 + 引擎装载件
#    + zip 自动安装件 + setup 运行件 + jetsam 内存账本件；解压用系统 libz 的 raw inflate）
#    启动器 0.4.76 起分文件：launcher.m（日志地基 + 小件）、launcher_home.m（容器 + 启动页）、
#    launcher_mods.m（Mod 管理，原生读写 ModsConfig.xml）、launcher_steam.m（创意工坊 + 启动器桥；
#    二维码用 CoreImage）、launcher_tools.m（工具页 + 日志页）。
xcrun -sdk "$SDK" clang \
    -target "$TARGET" \
    -fobjc-arc -DPORT17_INTERP=1 \
    -I "$ROOT/host/app" -I "$INC" \
    -Wl,-rpath,@executable_path \
    -L "$APP" -lglfw -lvulkan -lwaylithaudio -lz -liconv \
    -framework UIKit -framework Foundation -framework QuartzCore -framework CoreGraphics -framework CoreImage -framework Metal -framework CoreFoundation \
    -framework UniformTypeIdentifiers \
    -o "$APP/Port17Host" \
    "$ROOT/host/app/main.m" "$ROOT/host/app/host.c" "$ROOT/host/app/engine.c" "$ROOT/host/app/setup.c" "$ROOT/host/app/unzip.c" "$ROOT/host/app/triangle.c" "$ROOT/host/app/audio_test.c" "$ROOT/host/app/libs_check.c" "$ROOT/host/app/jit26.c" "$ROOT/host/app/memory.m" "$ROOT/host/app/logs.m" "$ROOT/host/app/status.c" \
    "$ROOT/host/app/launcher.m" "$ROOT/host/app/launcher_home.m" "$ROOT/host/app/launcher_mods.m" "$ROOT/host/app/launcher_steam.m" "$ROOT/host/app/launcher_tools.m"
cp "$ROOT/host/app/Info.plist" "$APP/"
# 正规军零件（与能在文件 app 出文件夹的参照包对齐）：PkgInfo + 图标（host/app/icons/
# 里的正式图标由 rimworld_icon.jpg 经 System.Drawing 转出；scripts/gen-icon.py 只在
# 图标缺失时手工跑一次生成纯色占位，构建不再覆盖）。
printf 'APPL????' > "$APP/PkgInfo"
cp "$ROOT/host/app/icons/icon-120.png" "$APP/AppIcon60x60@2x.png"
cp "$ROOT/host/app/icons/icon-152.png" "$APP/AppIcon76x76@2x~ipad.png"
cp "$ROOT/host/app/icons/icon-167.png" "$APP/AppIcon83.5x83.5@2x~ipad.png"
cp "$ROOT/host/app/icons/icon-180.png" "$APP/AppIcon60x60@3x.png"
cp "$ROOT/host/app/icons/icon-1024.png" "$ROOT/build-m2/AppIcon1024.png"

# 6) .NET 探针诊断件（M1 全套：官方运行时 + Hello，平铺 .app 根——CoreLib 同目录原则）
dotnet build "$ROOT/probe/hello/hello.csproj" -c Release -o "$ROOT/build-m2/hello"
cp "$RT_DIR"/*.dylib "$APP/"
cp "$RT_DIR"/*.dll "$APP/"
[ -e "$APP/libclrinterpreter.dylib" ] || echo "::warning::混合套里没有 libclrinterpreter.dylib——解释器会话起不来（fetch 到旧资产？）"
# 6.05) mscorlib facade 换官方件：collect 从构建产物抓到的 mscorlib.dll 是
#     ReferenceAssembly（引用程序集不可执行，0x80131058）——自建 CoreCLR 没有
#     mscorlib 实现，只产 ref。而 Framework 风格的 mod 程序集（创意工坊
#     HarmonyMod/0Harmony 3.0 即是）引用 mscorlib 4.0.0.0，TPA 精确命中这个毒文件
#     → HarmonyLib.HarmonySharedState cctor BadImageFormatException → Harmony.Patch
#     → PortMobile 手机层启动即死 → 触控全部退化为单击（m4-touch-8 真机裁决）。
#     官方 ios runtime pack 的 mscorlib facade（同 4.0.0.0 身份，可执行；ReadyToRun
#     关闭时走 JIT）入仓 prebuilt/mscorlib.dll，这里原位覆盖。
#     The prebuilt copy also forwards System.Runtime.CompilerServices.Unsafe, which mods built for
#     Mono take from mscorlib (Adaptive Storage Framework); scripts/forward-unsafe makes it.
[ -f "$ROOT/prebuilt/mscorlib.dll" ] && cp "$ROOT/prebuilt/mscorlib.dll" "$APP/mscorlib.dll"
cp "$ROOT/build-m2/hello/Hello.dll" "$APP/"

# 6.06) System.dll / System.Data.dll 同 6.05 是 ReferenceAssembly：collect 对不自建的库
#     一律抓引用程序集（0.4.41 包内 System.dll 38,912 / System.Data.dll 13,312 字节，
#     scripts/check-facades.py 判定）。mod 绑到 `System, Version=4.0.0.0` 就 BadImageFormat
#     Exception「Reference assemblies cannot be loaded for execution」（0.4.41 真机：带中文名
#     mod 开新世界，人物生成与选理念预设页连续报错）。官方 ios runtime pack 的同名可执行
#     facade（与包内 mscorlib 同源）入仓 prebuilt/，这里原位覆盖。
for facade in System System.Data; do
	[ -f "$ROOT/prebuilt/$facade.dll" ] && cp "$ROOT/prebuilt/$facade.dll" "$APP/$facade.dll"
done
#     自检：.app 根与 workshop/ 里再出现引用程序集就让构建红掉，而不是又一个真机回合。
python3 "$ROOT/scripts/check-facades.py" "$APP" "$APP/workshop"

# 6.07) System.IO.FileSystem.Watcher.dll：iOS 运行时的这个存根每个成员都抛 PlatformNotSupported
#     Exception；CameraPlus 在根 Start() 里 new 一个 FileSystemWatcher 就把开局拦下（0.4.41/0.4.42
#     真机）。scripts/build-portlayers.py 末步用 scripts/unstub-watcher 把存根改写成“从不报告
#     变化”的实现，入仓 prebuilt/，这里原位覆盖。缺了就红：没有它，手机上同一个 mod 集照旧开局报错。
[ -f "$ROOT/prebuilt/System.IO.FileSystem.Watcher.dll" ] \
	|| { echo "::error::prebuilt/System.IO.FileSystem.Watcher.dll 缺（本地跑 python scripts/build-portlayers.py）"; exit 1; }
cp "$ROOT/prebuilt/System.IO.FileSystem.Watcher.dll" "$APP/System.IO.FileSystem.Watcher.dll"

# 6.08) StikDebug 启动脚本随包：JIT 路线每次启动都要在 StikDebug 里跑 rw17-jit26.js，以前
#       只能从电脑隔空投送。脚本进 bundle 的 stikdebug/（只读，永远跟包一致）；启动器启动时
#       同步到 Documents/stikdebug/（文件 app 可见）并提供「JIT 脚本」分享按钮（launcher.m 同步，launcher_tools.m 的「工具」页分享）。
#       *.js 全带、不写死文件名；rw17-jit26.js 缺了就红——没有它 JIT 包在设备上拉不起来。
STIK="$ROOT/probe/stikdebug"
[ -f "$STIK/rw17-jit26.js" ] \
	|| { echo "::error::probe/stikdebug/rw17-jit26.js 缺（JIT26 应答脚本，没有它包不可用）"; exit 1; }
mkdir -p "$APP/stikdebug"
cp "$STIK"/*.js "$APP/stikdebug/"
ls -la "$APP/stikdebug"

# 6.081) LiveContainer 一键 JIT：把当前 rw17-jit26.js 的 base64 写进 app bundle 根的
#       LCAppInfo.plist（isJITNeeded + jitLaunchScriptJs）。LC 在安装/启动时读这个 plist，
#       「Launch with JIT」直接把脚本经 stikjit://enable-jit?...&script-data=... 交给
#       StikDebug，玩家不用手动分享脚本；运行时 launcher.m 还会按内容比对刷新（脚本升级
#       后仍以 bundle 为准）。base64 去掉换行——URL 的 script-data 不接受换行。
LC_B64="$(base64 < "$STIK/rw17-jit26.js" | tr -d '\n')"
[ -n "$LC_B64" ] || { echo "::error::rw17-jit26.js 的 base64 为空"; exit 1; }
cat > "$APP/LCAppInfo.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>isJITNeeded</key>
	<true/>
	<key>jitLaunchScriptJs</key>
	<string>$LC_B64</string>
</dict>
</plist>
EOF
plutil -lint "$APP/LCAppInfo.plist" \
	|| { echo "::error::LCAppInfo.plist 不是合法 plist"; exit 1; }
grep -qF "$LC_B64" "$APP/LCAppInfo.plist" \
	|| { echo "::error::LCAppInfo.plist 的 jitLaunchScriptJs 与脚本不一致"; exit 1; }
echo "LCAppInfo.plist: LiveContainer one-tap JIT configured (jitLaunchScriptJs $(printf '%s' "$LC_B64" | wc -c | tr -d ' ') chars)"

# 6.5) 出包自检：install_name 必须是 @rpath（默认值是构建机绝对路径，设备上 dyld 拒载而 CI 全绿）；
#      所有自建 dylib 的依赖行里出现构建机路径的，自动 -change 成 @rpath/<basename>（同目录即能解析），
#      改不动的直接失败，不让坏包出门。
fixup_dylib() {  # <dylib 路径>
    local lib="$1" deps dep base
    deps="$(otool -L "$lib" | tail -n +2 | grep -oE '/Users/[^ ]*\.dylib' || true)"
    for dep in $deps; do
        base="$(basename "$dep")"
        if [ -e "$APP/$base" ]; then
            install_name_tool -change "$dep" "@rpath/$base" "$lib"
            echo "install_name_tool -change $lib: $base -> @rpath"
        else
            echo "::error::$lib 依赖 $dep（构建机路径，且 bundle 里没有 $base）"
            exit 1
        fi
    done
}
for lib in "$APP"/*.dylib "$APP"/libslang-glslang-*.so "$APP"/libslang-glsl-module-*.so "$APP/libshell32.dll"; do
    fixup_dylib "$lib"
done
for lib in libglfw.dylib libvulkan.dylib libslang.dylib libslang-compiler.dylib; do
    NAME="$(otool -D "$APP/$lib" | tail -1)"
    echo "otool -D $lib: ${NAME}"
    case "$NAME" in
        @rpath/*) ;;
        *) echo "::error::$lib 的 install_name 是 ${NAME}（应为 @rpath/…）"; exit 1 ;;
    esac
done
echo "---- otool -L Port17Host ----"
otool -L "$APP/Port17Host"
# 首行是输入文件自己的完整路径（构建机路径），依赖从第二行起——只查依赖行。
if otool -L "$APP/Port17Host" | tail -n +2 | grep -q "runner/work"; then
    echo "::error::宿主依赖里有构建机绝对路径"; exit 1
fi

# 7) ad-hoc 签名：先内嵌文件与 framework，后 bundle（顺序不能反）
ENT="$ROOT/host/app/entitlements.plist"
for f in "$APP"/*.dylib "$APP"/libslang-glslang-*.so "$APP"/libslang-glsl-module-*.so "$APP/libshell32.dll" "$APP/MoltenVK.framework/MoltenVK" "$APP/Port17Host"; do
    codesign --force --sign - --timestamp=none --entitlements "$ENT" "$f"
done
codesign --force --sign - --timestamp=none --entitlements "$ENT" "$APP/MoltenVK.framework"
codesign --force --sign - --timestamp=none --entitlements "$ENT" "$APP"
# exhelper 的签名必须是最后一条 load command（其他 dylib 的形态）且可校验。
# 0.4.33 以为安装器按这个形态重签；0.4.34 真机证明不是——用户用 LiveContainer 覆盖安装，形态对了内核仍拒。校验留着当卫生检查。
LASTCMD=$(otool -l "$APP/exhelper_macos_arm64.dylib" | grep -E '^[[:space:]]+cmd ' | tail -1)
echo "$LASTCMD" | grep -q LC_CODE_SIGNATURE || { echo "::error::exhelper 的 LC_CODE_SIGNATURE 不是最后一条 load command：$LASTCMD"; exit 1; }
codesign --verify "$APP/exhelper_macos_arm64.dylib" || { echo "::error::exhelper 签名校验失败"; exit 1; }
echo "exhelper_macos_arm64.dylib: signed, LC_CODE_SIGNATURE last, verified"

# 8) IPA
cd "$ROOT/build-m2"
[ -f "Port17Host.app/NotoSansSC-Regular.otf" ] && [ "$(stat -f%z Port17Host.app/NotoSansSC-Regular.otf)" -gt 8000000 ] \
    || { echo "::error::bundle 里的 NotoSansSC-Regular.otf 缺或大小不对"; exit 1; }
# 随包的 StikDebug 脚本必须在 bundle 里且与仓库文件逐字节相同；sha256 打进日志，PLAN.md 的落位记录拿它比对。
[ -f Port17Host.app/stikdebug/rw17-jit26.js ] && cmp -s Port17Host.app/stikdebug/rw17-jit26.js "$ROOT/probe/stikdebug/rw17-jit26.js" \
	|| { echo "::error::stikdebug/rw17-jit26.js 不在包里或与仓库文件不同"; exit 1; }
echo "stikdebug/rw17-jit26.js sha256: $(shasum -a 256 Port17Host.app/stikdebug/rw17-jit26.js | cut -d' ' -f1)"
# LiveContainer 一键 JIT 的 LCAppInfo.plist 必须随包，且 jitLaunchScriptJs 与仓库脚本逐字节对应
# （base64 重新算一遍比对，不信任 6.081 的中间变量）。
LC_B64_IPA="$(base64 < "$ROOT/probe/stikdebug/rw17-jit26.js" | tr -d '\n')"
[ -f Port17Host.app/LCAppInfo.plist ] && grep -qF "$LC_B64_IPA" Port17Host.app/LCAppInfo.plist \
	|| { echo "::error::LCAppInfo.plist 不在包里或 jitLaunchScriptJs 与仓库脚本不同"; exit 1; }
echo "LCAppInfo.plist: jitLaunchScriptJs $(printf '%s' "$LC_B64_IPA" | wc -c | tr -d ' ') chars, sha256(base64) $(printf '%s' "$LC_B64_IPA" | shasum -a 256 | cut -d' ' -f1)"
mkdir Payload
cp -R Port17Host.app Payload/
zip -qry port17host-m2.ipa Payload
echo "OK: $ROOT/build-m2/port17host-m2.ipa"
