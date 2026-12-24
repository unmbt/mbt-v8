# `mbt-v8` SDD 开发文档总览

> 状态：**`Spec Ready`（规格冻结待实现 — Phase 0 ~ Phase 4 按门禁串行推进）**
>
> `mbt-v8`（模块名 `unmbt/v8`）是面向 **MoonBit Native 后端**的高性能 V8 JavaScript 引擎绑定，采用**薄 C++ Shim（`v8_shim.cc`）+ 预编译 `libv8_monolith` 静态库**架构，**零 Rust 工具链依赖**。支持完整 V8 JIT、安全双 GC 生命周期管理、MoonBit 宿主函数回调、V8 Code Cache 字节码（含 `kEagerCompile` 脱源码运行）、Heap Snapshot 冷启动加速、ESM 模块加载以及可选集成 [`unmbt/ts-strip`](../../ts-strip/docs/README.md) 实现原生 `.ts` 执行。

## 阅读顺序

1. [SDD 规约与 AI 协同守则](sdd.md)：需求追踪规则、C++/MoonBit 不可变红线、三处 ABI 同步铁律、ASan 强门禁与 AI Vibe Coding 协同守则。
2. [项目定位、硬边界与需求规格矩阵](spec/requirements.md)：定位、平台矩阵、Non-Goals 与全量 `REQ-V8-*` 需求追踪表。
3. [系统架构与目录拓扑](architecture/system-overview.md)：`MoonBit Safe API → extern "C" → Thin C++ Shim → libv8_monolith` 调用链路、目录结构与 `moon.mod` / `moon.pkg` 配置规范。
4. [双 GC 内存安全与回调模型](architecture/memory-and-gc-model.md)：`Platform` 单例、`MbtIsolate` 原子引用计数防 UAF、`moonbit_make_external_object` Finalizer、Slot Table + `FuncRef` Trampoline 宿主回调与重入安全模型。
5. [预编译 `libv8_monolith` 与多平台构建指南](architecture/build-and-prebuilt-v8.md)：预编译产物拉取与 CI 构建方案、三大平台链接清单（macOS / Linux / Windows）、指针压缩/沙箱/`libc++` ABI 宏对齐、`native-stub` 路径规则与 ASan 压测配置。
6. [C ABI 底层契约](spec/c-abi-contract.md)：`v8_shim.h` / `v8_shim.cc` / `ffi.mbt` 签名规范、MoonBit `Bool`/`Bytes`/`String`/`Ref[T]` 类型映射规则、`V8ErrorOut` 异常编解码与零拷贝演进。
7. [高层 MoonBit API 契约](spec/moonbit-api-contract.md)：`init_v8`、`Isolate`、`Context`、`V8Value`、`V8Error`、`register_fn`、`Code Cache`、`Heap Snapshot`、`ESM`、`eval_ts` 与异步微任务 `declare` 签名。
8. [分阶段执行路线图与验收门禁](spec/roadmap-and-acceptance.md)：Phase 0 ~ Phase 4 交付切片、10,000 次乱序 GC ASan 压测规范与 Benchmark 基线。
9. [架构决策记录（ADR）](decisions/README.md)：关键架构选型（ADR-001 ~ ADR-006）。
10. [Phase 4 对抗审核、架构审视与后续优化清单](reviews/phase4-adversarial-audit.md)：已修复漏洞（V1–V7）、未修复问题（U1–U10）、架构评价与优化路线。

## 目录结构

```text
docs/
├── README.md                                          # 本导航文档
├── sdd.md                                             # SDD 规约、硬红线与 AI Vibe Coding 守则
├── architecture/
│   ├── system-overview.md                             # 薄 C++ Shim 分层架构与仓库/包拓扑
│   ├── memory-and-gc-model.md                         # 双 GC 严格隔离、引用计数与回调 Trampoline
│   └── build-and-prebuilt-v8.md                       # 预编译 libv8_monolith、三平台链接与 ASan 指南
├── spec/
│   ├── requirements.md                                # 硬边界、平台支持、Non-Goals 与 REQ-V8-* 矩阵
│   ├── c-abi-contract.md                              # v8_shim.h / v8_shim.cc / ffi.mbt C ABI 契约
│   ├── moonbit-api-contract.md                        # 高层 MoonBit 安全 API declare 契约
│   └── roadmap-and-acceptance.md                      # Phase 0 ~ 4 路线图与自动化验收门禁
└── decisions/
    ├── README.md                                      # ADR 索引
    ├── 001-thin-cpp-shim-zero-rust.md                 # 薄 C++ Shim + 零 Rust 依赖
    ├── 002-prebuilt-monolith-and-abi-alignment.md     # 预编译 libv8_monolith 与编译宏/C++ 标准库对齐
    ├── 003-dual-gc-refcount-and-slot-trampoline.md    # MbtIsolate 引用计数 + Slot Table / FuncRef Trampoline
    ├── 004-utf8-mvp-to-utf16-direct-fastpath.md       # UTF-8 Bytes MVP 到 UTF-16 直通与 BackingStore 零拷贝
    └── 005-ts-strip-integration-and-code-cache.md     # 集成 ts-strip 与 Code Cache / Heap Snapshot 边界
```

## 平台与目标矩阵

本模块仅面向 **MoonBit `native` 后端**（`preferred_target = "native"`，`supported_targets = "native"`）：

| 平台 | 架构 | 工具链 / C++ 标准库 | 预编译 `libv8_monolith` 计划 |
| :--- | :--- | :--- | :--- |
| macOS | `arm64`（Apple Silicon） | Apple Clang / 系统 `libc++` | Phase 0 优先 / CI 产出 |
| Linux | `x86_64`（glibc） | Clang / GCC / 系统 `libstdc++` 或统一 Clang | Phase 0 优先 / CI 产出 |
| Windows | `x86_64`（MSVC） | MSVC `cl.exe` / 动态或静态 CRT 对齐 | CI 产出 + 链接适配 |

## 状态标记

| 标记 | 含义 |
| :--- | :--- |
| `Proposed` | 已提出，细节或跨平台探针待实测 |
| `Accepted` | 契约已冻结，可进入对应 Phase 实现 |
| `Implemented` | 已实现并具备可复现的测试 / ASan 门禁证据 |
| `Deferred` | 明确延后至后续阶段（如 Phase 4 性能与异步进阶） |
| `Rejected` | 明确不纳入范围（Non-Goal，如源码期本地编译 V8、引入 Rust 桥接层） |

## 当前工具链基线

- **MoonBit 工具链**：`moon 0.1.20261126` / `moonc v1.0.0-rc1+`
- **清单格式**：现代 `moon.mod` + `moon.pkg`（`pkgtype(kind: "library")`、`supported_targets = "native"`、`options("native-stub": [...], link: { "native": { ... } })`）
- **标准异步包（Phase 4）**：`moonbitlang/core/async`（MoonBit v1.0 RC 内置标准库异步包）
- **可选前端包（Phase 3）**：`unmbt/ts-strip`（纯 MoonBit Type Stripping 库，先期独立开发验收）
