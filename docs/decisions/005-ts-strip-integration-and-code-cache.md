# ADR-005：可选集成 `unmbt/ts-strip` 与 V8 Code Cache / Heap Snapshot 边界约定

- 状态：Accepted
- 日期：2026-12-23
- 关联：`REQ-V8-CACHE-01`、`REQ-V8-CACHE-02`、`REQ-V8-ESM-01`

## 背景

`mbt-v8` 面向现代 MoonBit Native 运行时场景，除基础 JS 求值外，还需要三项核心生产能力：
1. 直接运行 `.ts` 代码与 `.ts` ESM 模块，且报错行号精确对齐原始 `.ts` 文件；
2. 利用 V8 Code Cache 加速冷启动并支持 `kEagerCompile` 脱源码字节码执行；
3. 利用 V8 Heap Snapshot 实现毫秒级 `Isolate` 冷启动。

若在 `mbt-v8` 内部重造 TypeScript 解析器或引入外部 Node/SWC 依赖，都会破坏纯 MoonBit 与零 Rust 依赖的简洁性；同时 V8 Code Cache / Heap Snapshot 存在严格的版本与平台绑定约束，若不显式校验 `rejected` 标志或明确边界，容易引发隐蔽的脱源码执行空跑（静默执行等长空格占位符返回 `undefined`）。

## 决策

1. **拆分两包、可选集成 `unmbt/ts-strip`**：
   - TypeScript 类型擦除由独立纯 MoonBit 包 `unmbt/ts-strip` 承担（先期独立开发与黄金测试集验收）；
   - `mbt-v8` 在 Phase 3 引入 `unmbt/ts-strip`，在 `src/ts.mbt` 与 `src/module.mbt` 中走 `Bytes → strip_utf8 → V8` 零额外转码链路；
   - 依托 `ts-strip` 的 **100% 行号守恒**不变量，无需任何 SourceMap 解析即可让 V8 堆栈精确指向 `.ts` 原始行号；
   - `ts-strip` 抛出的 `StripError` 明确包装为 `V8Error::TypeScriptError(message~, line~, column~)`。
2. **Code Cache 脱源码安全守卫**：
   - `Isolate::compile_code_cache(js_source, eager?=true)` 默认启用 `v8::ScriptCompiler::kEagerCompile`，确保所有内部函数一并编译进字节码；
   - `Context::eval_with_code_cache` 执行后**强制检查** `v8::ScriptCompiler::CachedData::rejected`：一旦 V8 拒绝消费缓存（版本、架构、编译选项或源码长度不匹配），**立即 `raise V8Error::CodeCacheRejected`**，绝不静默把空白占位符当空脚本执行！
3. **Heap Snapshot 生命周期与版本边界**：
   - `Isolate::new(snapshot?=...)` 若传入自定义快照，C++ 侧 `MbtIsolate` 必须完整拷贝并持有该快照缓冲区直至 `isolate->Dispose()` 完成，防止 MoonBit GC 提前回收快照 `Bytes` 引发 UAF；
   - 在文档与 API 注释中显式声明：Code Cache 与 Heap Snapshot **强绑定 V8 版本号、CPU 架构与编译选项**，仅用于同构环境冷启动加速与本地缓存，不可跨平台或跨 V8 版本分发。

## 后果

- `ts-strip` 与 `mbt-v8` 职责边界清晰、独立迭代，避免 C++ 链接耗时拖慢纯 MoonBit 语法解析开发；
- 脱源码字节码执行具备失败显式可见性，杜绝静默返回 `undefined` 的生产隐患；
- Snapshot 缓冲区由 `MbtIsolate` 托管生命周期，天然纳入 Phase 2/3 ASan 内存安全防线。
