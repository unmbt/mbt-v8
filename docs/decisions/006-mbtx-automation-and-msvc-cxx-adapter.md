# ADR-006：使用纯 MoonBit `.mbtx` 替代 Node.js 自动化脚本与 Windows MSVC C++20 Stub 适配器

- 状态：Accepted
- 日期：2026-12-24
- 关联：`REQ-V8-BUILD-01`、`REQ-V8-BUILD-02`（补充 [ADR-002](002-prebuilt-monolith-and-abi-alignment.md)）

## 背景

1. ADR-002 原计划使用 `node scripts/fetch_v8.mjs` 拉取并校验预编译 `libv8_monolith`，但这会为纯 MoonBit 项目引入额外的 Node.js 运行时依赖，也与 MoonBit 1.0 RC 推荐的 `.mbtx` 脚本自动化规范不一致。
2. 在 Windows x64（MSVC `cl.exe`）实机验证 Phase 0 时发现两项关键事实：
   - MoonBit 工具链在 `stub-cc = "cl.exe"` 时会自动附加 `/std:c11`（面向 C stub），而 V8 13.x 头文件强制要求 C++20 且校验 `__cplusplus >= 202002L`；在 `cl.exe` 上同时传递 `/std:c11` 与 `/std:c++20` 会直接触发 `D8016` 错误。
   - 开源预编译包（如 `kuoruan/libv8` `v13.1.201.22`）的 Windows `v8_monolith.lib` 使用 `use_custom_libcxx = false`、静态 CRT（`/MT`，与 MoonBit Native 默认 `/MT` 完全对齐）且 `v8_enable_pointer_compression = false`。

## 决策

1. **采用纯 MoonBit `.mbtx` 实现预编译库拉取与平台配置同步（`scripts/fetch_v8.mbtx`）**：
   - 使用 `moonx scripts/fetch_v8.mbtx`（内置纯 MoonBit SHA-256 校验，无需 Node.js 与 OS 专用哈希工具）；
   - 自动标准化 `third_party/v8/{include,lib,build_meta.json}` 目录结构，从 `gn-args.txt` 解析真实 ABI 宏写入 `build_meta.json`；
   - 支持 `--configure` 根据 `build_meta.json` 与当前 OS 自动生成对齐的 `src/moon.pkg`（含 `defines` 宏同步）。
2. **Windows MSVC C++20 `native-stub` 通过极简 `.mbtx` 适配器规避 `/std:c11` 冲突**：
   - 将所有参数翻译逻辑收敛在 `scripts/cxx_stub.mbtx`（补齐 `/std:c++20 /Zc:__cplusplus /EHsc /MT /bigobj`，过滤 GCC 专属标志与冲突的 `/std:c11`）与 `scripts/ar_stub.mbtx`（将 `ar` 调用转译为 `lib.exe /OUT:`）；
   - `scripts/win/cxx.cmd` 与 `scripts/win/ar.cmd` 仅保留 1 行 `@moonx` 启动入口，供 `moon` 直接调用；
   - macOS 与 Linux 继续直接配置 `stub-cc = "clang++"`（无任何包装层）。

## 后果

- 开发者仅需安装 MoonBit 工具链（`moon` / `moonx`）与系统 C++20 编译器，不再依赖 Node.js；
- Windows x64（MSVC）、macOS arm64、Linux x64 三平台均可通过 `moonx scripts/fetch_v8.mbtx --configure` 一键对齐 `build_meta.json` 与 `src/moon.pkg`；
- 在本机 Windows x64（MSVC 14.42）上已通过 Debug 与 Release 双模式 `v8_version()` 与 `mbt_v8_abi_probe()`（真实创建 Isolate/Context 并求值 `1 + 2 == 3`）实测验收。
