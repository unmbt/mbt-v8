# 架构决策记录（ADR）

本目录记录 `mbt-v8` 的核心架构选型与不可变约束。如需变更已 `Accepted` 的决策，必须新建递增编号的 ADR 替代或补充，严禁直接覆写历史 ADR 结论。

| 编号 | 决策主题 | 状态 |
| :--- | :--- | :--- |
| [ADR-001](001-thin-cpp-shim-zero-rust.md) | 薄 C++20 Shim + 预编译 `libv8_monolith`，零 Rust 依赖与粗粒度 C ABI 收敛 V8 RAII | Accepted |
| [ADR-002](002-prebuilt-monolith-and-abi-alignment.md) | 预编译 `libv8_monolith` 分发策略与 C++ 标准库/指针压缩编译宏强制对齐 | Accepted |
| [ADR-003](003-dual-gc-refcount-and-slot-trampoline.md) | 双 GC 严格隔离：`MbtIsolate` 原子引用计数防 UAF 与 Slot Table + `FuncRef` Trampoline 回调机制 | Accepted |
| [ADR-004](004-utf8-mvp-to-utf16-direct-fastpath.md) | 跨 FFI 数据编解码演进：MVP 走 UTF-8 `Bytes` + `#borrow`，Phase 4 升级 UTF-16 直通与 `BackingStore` 零拷贝 | Accepted |
| [ADR-005](005-ts-strip-integration-and-code-cache.md) | 可选集成 `unmbt/ts-strip` 支持 `.ts` / ESM 与 V8 Code Cache / Heap Snapshot 边界约定 | Accepted |
| [ADR-006](006-mbtx-automation-and-msvc-cxx-adapter.md) | 纯 MoonBit `.mbtx` 自动化脚本替代 `.mjs` 与 Windows MSVC C++20 Stub 适配器 | Accepted |
| [ADR-007](007-untrusted-sandbox-async-and-modular-shim.md) | 不可信脚本沙箱防护（超时/OOM）、生命周期人体工学、原生整数定时器桥、顶层 `await` ESM 与模块化 C++ Shim | Accepted |
| [ADR-008](008-official-root-layout-cli-and-test262.md) | 官方根包目录结构、独立原生 CLI、`test262` 工作区成员与三平台打包 CI | Accepted |
