# `unmbt/v8_builder` — 跨平台 `libv8_monolith` 构建与打包器

`v8-builder` 是位于当前 `moon.work` 工作区内的纯 MoonBit 子模块（`private = true`，已在 `.moonignore` 中排除，不会随主库 `unmbt/v8` 发包到 mooncakes.io）。

它用于**完全替代传统的 `.sh` / `.bat` 双份打包脚本**，通过同一套跨平台 MoonBit 代码完成三平台（Linux x64、macOS arm64、Windows x64）预编译 `libv8_monolith` 静态库的拉取、补丁、GN 参数生成与校验、Ninja 编译、C++20 冒烟验证和归档发布。

## 1. 默认版本与编译特性

当前默认锁定 **V8 `15.9.128.73`**（对齐 Chrome 159 Stable），并默认开启现代 ECMAScript 特性（暂不做 full/lite 拆分，保持单一高兼容基线）：

| 配置项 | 默认值 | 说明 |
| :--- | :--- | :--- |
| `v8_monolithic` | `true` | 单静态库输出（`libv8_monolith.a` / `v8_monolith.lib`） |
| `v8_use_external_startup_data` | `false` | 启动快照直接内嵌进静态库 |
| `use_custom_libcxx` | `false` | **强制系统 C++ STL ABI**（对齐 `AGENTS.md` 红线 #5） |
| `v8_enable_i18n_support` | `true` | 开启完整 `Intl` 与正则 Unicode 属性 `\p{...}` |
| `icu_use_data_file` | `false` | **ICU 数据直接内嵌进静态库**，运行时无需伴随 `icudtl.dat` 单文件 |
| `enable_rust` + `v8_enable_temporal_support` | `true` | 通过 Chromium 内置 Rust 工具链编译 `temporal_rs`，默认启用 **`Temporal`** API（编译进静态库后下游用户侧仍**零 Rust 依赖**） |
| `v8_enable_webassembly` | `true` | 开启 WebAssembly 支持 |
| `v8_enable_pointer_compression` | `true` | 开启 32 位指针压缩与 31-bit Smi（`build_meta.json` 自动输出对应宏） |
| `v8_enable_sandbox` | `false` | 关闭 V8 Sandbox，减少宿主虚拟地址空间约束 |
| `v8_enable_partition_alloc` | `false` | 关闭 PartitionAlloc，规避 glibc/musl 及 Xcode SDK 符号冲突 |

> **ABI 宏强一致性检查**：`gen` 阶段执行 `gn gen` 后会自动抓取 `gn args out/release --list`，经 `verify_gn_args_list` 校验关键开关未被上游默认值静默覆盖；`package` 阶段根据真实生效的 `gn-args.txt` 生成标准 `build_meta.json`。

## 2. 命令行用法

`v8-builder` 不依赖 `libv8_monolith`，在任何装有 MoonBit 的机器上均可秒级编译运行：

```bash
# 运行全部单元测试（GN 参数生成、ABI 漂移检测、补丁幂等性、SHA-256）
moon test --target native -v v8-builder

# 预览目标平台的 args.gn 与 build_meta.json（无需下载 V8 源码）
moon run --target native v8-builder/cmd/main -- print-args --target linux-x64
moon run --target native v8-builder/cmd/main -- print-args --target darwin-arm64
moon run --target native v8-builder/cmd/main -- print-args --target win32-x64

# 干跑全流程，打印每个阶段将执行的外部命令
moon run --target native v8-builder/cmd/main -- all --dry-run

# 分阶段执行（适合本地断点调试）
moon run --target native v8-builder/cmd/main -- fetch   --version 15.9.128.73 --depot-tools /path/to/depot_tools
moon run --target native v8-builder/cmd/main -- patch   --target win32-x64
moon run --target native v8-builder/cmd/main -- gen     --target win32-x64 --depot-tools /path/to/depot_tools
moon run --target native v8-builder/cmd/main -- compile --target win32-x64 --depot-tools /path/to/depot_tools
moon run --target native v8-builder/cmd/main -- package --target win32-x64
moon run --target native v8-builder/cmd/main -- smoke   --target win32-x64 --stage-dir dist/v8/v8-15.9.128.73-win32-x64
```

### 常用参数

| 参数 | 默认值 | 说明 |
| :--- | :--- | :--- |
| `--version <ver>` | `15.9.128.73` | 要检出的 V8 tag 版本 |
| `--target <id>` | 自动探测宿主机 | `linux-x64` / `linux-arm64` / `darwin-arm64` / `darwin-x64` / `win32-x64` / `win32-arm64` |
| `--work-dir <dir>` | `.v8-build` | V8 源码与构建目录（Windows 建议设短路径如 `C:/v8b`） |
| `--out-dir <dir>` | `dist/v8` | 归档产物与校验和输出目录 |
| `--depot-tools <dir>` | 读取现有 `PATH` | 前置注入到子进程 `PATH` 的 `depot_tools` 路径 |
| `--win-sdk <ver>` | 自动探测本机最高版本 | 覆盖 Windows SDK 版本补丁目标（如 `10.0.26100.0`） |
| `--jobs <n>` | Ninja 默认并发 | 透传给 `ninja -j <n>` |
| `--dry-run` | `false` | 仅打印命令，不修改磁盘文件 |

## 3. 跨平台幂等源码补丁

所有源码补丁集中在 [patches.mbt](./patches.mbt)，采用纯 MoonBit 幂等文本转换（无需 `sed` 或易受 CRLF 影响的 `git apply`）：

1. **`win-sdk-version`**（`build/toolchain/win/setup_toolchain.py`）：  
   V8 15.3+ 上游硬编码了 `SDK_VERSION = '10.0.28000.0'`，而 GitHub Actions Windows runner 及多数本地机器实际安装的是 `10.0.26100.0` 或 `10.0.22621.0`。补丁会自动扫描 `Windows Kits/10/Include` 下已安装的最高 SDK 版本并幂等替换。
2. **`win-ntddi-version`**（`build/config/win/BUILD.gn`）：  
   V8 15.9 上游默认定义 `"NTDDI_VERSION=NTDDI_WIN11_BR"`（对应 SDK `10.0.28000.0`），在 `10.0.26100.0` SDK 中该宏未定义会导致 `fileapi.h` 编译失败。补丁按实际 SDK 版本幂等映射为 `NTDDI_WIN11_GE` / `NTDDI_WIN11_NI`。
3. **`linux-no-crel`**（`build/config/compiler/BUILD.gn`）：  
   Chromium 159 在 Linux `use_lld` 下默认开启 `-Wa,--crel,--allow-experimental-crel`，使 `.o` 文件使用实验性 ELF CREL 重定位格式，导致 Ubuntu 24.04 等发行版默认 GNU `ld` 报 `unknown architecture of input file`。补丁注释该参数，保证产出标准 ELF RELA 静态库。

> 在 CI 调试过程中如发现新的平台编译问题，直接将对应修复沉淀到 `patches.mbt` 并补充单元测试，保证每次重试完全可复现。

## 4. Rust `.rlib` 自动合入与 C++20 端到端冒烟验证

由于 Chromium GN 的 `complete_static_lib = true` 不会自动将 Rust `.rlib`（`temporal_capi`、`temporal_rs`、`icu_*` 及 Rust `core`/`alloc`/`std`）打包进 `libv8_monolith`，`package` 阶段会自动使用 Chromium 自带的 `llvm-ar`：
1. 递归收集 `out/release/obj` 与 `out/release/local_rustc_sysroot` 下的全部目标 `.rlib`（跳过 host build tools 与 `libtest`/`libproc_macro`）；
2. 解包其中的 `.o`/`.obj`（过滤 `lib.rmeta`），按全局唯一前缀重命名后经 `@rlib_objs.rsp` 合入 `libv8_monolith.{a,lib}`（Windows 同步编入极简 `mbt_win_rust_compat.obj`，桥接 Rust `std` 的 `__imp_ProcessPrng` → `BCryptGenRandom` 以及 LLVM `f16` 辅助函数 `__extendhfsf2` / `__truncsfhf2`），使最终静态库保持**单文件自包含、纯 MSVC / 系统编译器直连、下游零 Rust 工具链依赖**。

打包完成后，CI 会调用 `smoke` 子命令，用**宿主机系统 C++20 编译器**（`clang++` / `cl.exe`）直接链接刚编出的 `libv8_monolith` 并运行一段独立 C++20 探针程序，一次性验证：
1. `use_custom_libcxx = false` 与系统标准库零链接冲突（Linux 链接 `-latomic`，macOS 链接 `-framework CoreFoundation`，Windows 使用 `/Zc:__cplusplus /MT` 并链接 `bcrypt.lib synchronization.lib userenv.lib ntdll.lib ws2_32.lib`）；
2. `build_meta.json` 导出的指针压缩宏与二进制 ABI 严格一致；
3. `v8::V8::InitializeICU()` 在**无外部 `icudtl.dat`** 下成功初始化，`Intl.DateTimeFormat` 正常输出；
4. `Temporal.PlainDate.from('2026-12-25').add({ days: 1 })` 正常返回 `'2026-12-26'`；
5. `WebAssembly` 全局对象可用。

## 5. GitHub Actions 调试与发版避坑指南

对应的 CI 工作流位于 [`.github/workflows/build-v8.yml`](../.github/workflows/build-v8.yml)。

### 为什么采用独立分支 `v8-builder` + 路径触发？

1. **避开 `workflow_dispatch` 的默认分支限制**：GitHub Actions UI 仅在 workflow 文件已经存在于默认分支（`master`）后才显示「Run workflow」按钮。因此在开发调试分支 `v8-builder` 上，工作流配置了：
   ```yaml
   push:
     branches: [v8-builder]
     paths:
       - "v8-builder/**"
       - ".github/workflows/build-v8.yml"
   ```
   只要向 `v8-builder` 分支推送了构建器或 workflow 改动，就会立刻自动触发三平台构建。
2. **调试期不污染正式 Release**：`v8-builder` 分支 push 触发时 `publish_release` 固定为 `false`，仅把压缩包、`.sha256`、`build_meta-*.json` 和 `gn-args.txt` 上传为 14 天保留的 **GitHub Artifacts**。
3. **自动取消陈旧调试任务，保护正式 tag**：`concurrency` 按 `github.ref` 分组，分支 push 自动取消前一次未跑完的旧构建节省 runner 时长；`refs/tags/v8-*` 正式发版永不自动取消。
4. **Linux 磁盘空间与 Windows 短路径**：
   - `ubuntu-24.04` 构建 V8 + Rust `temporal_rs` 约需 25–30 GB 磁盘空间，workflow 开场会主动清理 `/usr/share/dotnet`、Android SDK、GHC、CodeQL 等预装大目录释放空间；
   - `windows-2022` 统一把 `work_dir` 固定在 `C:/v8b`、`depot_tools` 固定在 `C:/depot_tools`，规避 Windows 260 字符路径截断。
5. **用 `gh` CLI 盯 CI 排错**：
   ```bash
   # 查看最新构建列表
   gh run list --workflow build-v8.yml --branch v8-builder --limit 5

   # 实时跟踪某个运行
   gh run watch <run-id>

   # 仅拉取失败步骤日志
   gh run view <run-id> --log-failed
   ```

### 正式发版（独立 GitHub Release）

当 `v8-builder` 分支三平台全绿并合并回 `master` 后，有两种正式发版方式：
1. **推送 `v8-*` 标签**（推荐）：
   ```bash
   git tag v8-15.9.128.73
   git push origin v8-15.9.128.73
   ```
   三平台编通并通过 `smoke` 探针后，`release` job 会自动汇总 `SHA256SUMS.txt` 并发布到 GitHub Release `v8-15.9.128.73`。
2. **在 Actions UI 手动触发** `Build Prebuilt libv8_monolith (v8-builder)`，填写 `v8_version` 并勾选 `publish_release = true`。

### 与主库 `unmbt/v8` 对接

归档内部遵循标准布局，与 [`scripts/fetch_v8.mbtx`](../scripts/fetch_v8.mbtx) 原生兼容：

```text
v8-15.9.128.73-<target>/
├── include/
├── lib/
│   └── libv8_monolith.a   (或 Windows 上的 v8_monolith.lib)
├── gn-args.txt
└── build_meta.json
```

发布后，将 `SHA256SUMS.txt` 中的摘要与下载地址回填到 `scripts/fetch_v8.mbtx` 并在 `csrc/` 适配 V8 15.9 API 即可完成主库升级。
