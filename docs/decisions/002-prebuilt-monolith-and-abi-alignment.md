# ADR-002：预编译 `libv8_monolith` 分发策略与编译宏/C++ 标准库对齐

- 状态：Accepted
- 日期：2026-12-23
- 关联：`REQ-V8-BUILD-01`、`REQ-V8-BUILD-02`

## 背景

V8 源码仓库体量庞大（完整同步 `depot_tools` 与依赖超过数 GB），单机从源码全量编译耗时 20~60 分钟以上，且极易受网络、Python/GN/Ninja 版本和系统 SDK 干扰。若把源码编译 V8 放入本地开发或下游 `moon build` 流程，将导致项目完全无法落地。

同时，静态链接预编译 `libv8_monolith` 存在两个极其隐蔽的 ABI 陷阱：
1. V8 默认启用自带 `libc++`（`use_custom_libcxx = true`），导致 `std::__Cr::*` 符号与宿主系统标准库冲突；
2. 指针压缩（`V8_COMPRESS_POINTERS`）与沙箱（`V8_ENABLE_SANDBOX`）等编译宏若与预编译静态库不一致，编译期可通过但运行期会直接 Segfault。

## 决策

1. **禁止本地从源码编译 V8，全面采用预编译 `libv8_monolith`**：
   - Phase 0 快速验证期可先拉取成熟开源预编译 Release 跑通本机平台的 `v8_version()` 链路；
   - 正式期通过独立 GitHub Actions Release 流水线（`scripts/build_v8_ci.yml`）按锁定 V8 版本产出 `darwin-arm64`、`linux-x64`、`win32-x64` 三平台标准包；
   - 通过 `scripts/fetch_v8.mjs` 自动检测平台、下载、强制 SHA-256 校验并解压到 `third_party/v8/`（`.gitignore` 忽略）。
2. **强制统一核心 GN 构建选项与元数据校验**：
   - 预编译 V8 统一设 `v8_monolithic = true`、`v8_use_external_startup_data = false`、`use_custom_libcxx = false`（使用系统 `libc++` / `libstdc++` / MSVC CRT）；
   - 每个预编译压缩包附带 `build_meta.json`，记录精确 V8 版本与宏清单，供构建与 Phase 0 校验对齐。
3. **采用现代 `moon.mod` / `moon.pkg` 配置**：
   - `moon.mod` 声明 `preferred_target = "native"` 与 `supported_targets = "native"`；
   - `src/moon.pkg` 使用现代 `options("native-stub": [...], link: { "native": { ... } })` 写法，显式对齐 `cc` 与 `stub-cc`，严禁退回废弃的 `moon.pkg.json`。

## 后果

- 开发者与 AI Agent 本地搭建环境从“小时级”降至“秒级下载校验”；
- 从源头根除 `std::__Cr` 链接风暴与宏错位导致的隐性 Segfault；
- 需要长期维护一份精简、可复现的 V8 版本清单与三平台 SHA-256 校验表。
