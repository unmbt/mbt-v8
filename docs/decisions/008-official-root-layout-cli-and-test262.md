# ADR-008: 官方根包目录结构、独立原生 CLI、`test262` 工作区成员与三平台打包 CI

- **状态**：`Accepted`
- **日期**：2026-12-25
- **关联文档**：[`docs/architecture/system-overview.md`](../architecture/system-overview.md)、[`test262/README.md`](../../test262/README.md)、[`.github/workflows/ci.yml`](../../.github/workflows/ci.yml)

---

## 1. 背景与动机

1. **对齐 MoonBit 官方推荐目录结构（`moon new` / `moonbit-agent-guide`）**：此前模块在 `moon.mod` 中配置 `source = "src"`，导致根库包、文档测试（`README.mbt.md`）与 `cmd/main` 可执行包难以遵循官方 `moon new` 拓扑。
2. **引入 TC39 Test262 规范一致性测试套件**：参考 `unmbt/quickjs`（`moonbit-quickjs`）的工作区隔离方案，将 `test262/` 作为独立 `moon.work` 工作区成员，使库消费者免于拉取任何 Test262 代码或依赖。
3. **三平台原生二进制打包与端到端 CI 验证**：在 Linux x64、macOS arm64、Windows x64 三大系统上自动构建并打包独立原生可执行文件（`mbt-v8` 与 `mbt-v8-test262`），并用打包产物实跑 TypeScript/ESM 冒烟测试、TC39 Test262 子集与 ASan 门禁。

## 2. 架构决策

1. **根包上提至仓库根目录**：
   - 移除 `moon.mod` 中的 `source = "src"`，将 `moon.pkg`、`pkg.generated.mbti`、`v8_shim_entry.cc` 及全部 `*.mbt` 源文件移至仓库根目录；`v8_shim_entry.cc` 直接 `#include "csrc/v8_shim.cc"`。
   - 新增 `README.mbt.md`（可执行 `mbt check` 文档测试），随 `moon test --target native` 自动验证。
2. **官方 CLI 可执行包 `cmd/main/`**：
   - 新增 `cmd/main/moon.pkg`（`pkgtype(kind: "executable")`）与 `cmd/main/main.mbt`，产出跨平台原生二进制 `mbt-v8` / `mbt-v8.exe`，支持 JS/TS 内联与文件执行、多文件 `.ts` ESM + 顶层 `await`、`--timeout` 与 `--max-heap`。
3. **独立工作区成员 `test262/`（`moon.work`）**：
   - 新增根目录 `moon.work`（`members = [".", "test262"]`）与子模块 `test262/`（`unmbt/v8_test262` + `test262/cmd/main`）。
   - 纯标准库 `moonbitlang/core/async/fs` 实现（零额外第三方依赖），支持 `Isolate` 池化复用 + 每用例独立 `Context` 隔离 Realm、`compile_code_cache` 纯解析期校验、ESM 相对路径预加载与 V8 13.1 特性过滤。
   - 同步修复 `csrc/shim_esm.cc` 中 `export * as default from ...`（null-prototype Module Namespace 对象）调用 `ToString` 抛出 `TypeError` 的边界缺陷。
4. **全包链接配置同步与三系统 CI**：
   - `scripts/fetch_v8.mbtx --configure` 一次性同步 `moon.pkg`、`cmd/main/moon.pkg`、`test262/moon.pkg` 与 `test262/cmd/main/moon.pkg` 的 `link.native` 平台配置（含全四平台 SHA-256 校验）。
   - `.github/workflows/ci.yml` 在 `ubuntu-24.04` / `macos-15` / `windows-2022` 上执行：格式/类型检查、Debug/Release 单元测试、构建并打包原生二进制产物（`.tar.gz`/`.zip`）、通过 `scripts/ci_ts_smoke.mbtx` 对打包二进制跑 7 项 JS/TS/ESM/沙箱冒烟测试、用打包的 `mbt-v8-test262` 实跑 TC39 Test262 子集以及全工作区 ASan 门禁。

## 3. 验证结果

- 本地 Windows x64 MSVC 14.44 实测：
  - `moon fmt --check`、`moon info`、`moon check --deny-warn --target native`：0 警告、0 错误。
  - 全工作区单元测试（`unmbt/v8` 53 项含 `README.mbt.md` + `unmbt/v8_test262` 4 项）：Debug / Release / MSVC ASan 全部通过。
  - 打包二进制 `scripts/ci_ts_smoke.mbtx`：7/7 通过（含多文件 `.ts` ESM + 顶层 `await` + 非擦除 `enum` 报错 + 超时中止）。
  - 打包二进制 `mbt-v8-test262` 实跑官方 `tc39/test262` 7 大子集：**2,721 passed, 0 failed, 335 skipped（总计 3,056 项，耗时 4.4s）**。
