# 分阶段执行路线图与验收门禁

`mbt-v8` 严格按 **Phase 0 → Phase 4** 串行推进。**每阶段必须 100% 通过自动化验收门禁才能进入下一阶段**，尤其是 Phase 2 的 ASan 压测为不可逾越的硬阻断关卡。

---

## 阶段总览

| 阶段 | 核心交付文件 | 覆盖需求 ID | 自动化验收门禁（必须全绿才进下一阶段） |
| :--- | :--- | :--- | :--- |
| **Phase 0：预编译 V8 与最小链接通路** | `moon.mod`、`src/moon.pkg`、`scripts/fetch_v8.mbtx`、`scripts/build_v8_ci.yml`、最小 `csrc/v8_shim.{h,cc}`、`src/ffi.mbt`、`src/platform.mbt` | `REQ-V8-BUILD-01..02` | `moonx scripts/fetch_v8.mbtx --configure` 拉取并校验成功；`moon test --target native` 成功验证 V8 版本号与 ABI 探针，无链接警告、无符号缺失、无崩溃 |
| **Phase 1：基础执行与异常映射** | `src/error.mbt`、`src/platform.mbt`、`src/isolate.mbt`、`tests/basic_test.mbt` | `REQ-V8-CORE-01..02` | 通过基础求值、语法错误、运行时抛错（精确校验 `line`/`column` 与堆栈）、多 `Isolate` 串行与交替创建/销毁、已 `dispose` 后调用报错测试 |
| **Phase 2：双 GC 句柄、宿主回调与 ASan 压测** | `src/value.mbt`、`src/host_fn.mbt`、`tests/memory_stress_test.mbt` | `REQ-V8-MEM-01..02`, `REQ-V8-HOST-01` | 开启 **AddressSanitizer（`-fsanitize=address` + `MOONBIT_ALLOCATOR=system` + `detect_leaks=1`）** 跑 **10,000 次 `eval` + Host 回调 + 故意乱序 GC 回收压测**，实现 **0 UAF、0 内存泄漏** |
| **Phase 3：字节码、快照、ESM 与 `ts-strip` 集成** | `src/cache.mbt`、`src/module.mbt`、`src/ts.mbt`、`tests/bytecode_ts_test.mbt` | `REQ-V8-CACHE-01..02`, `REQ-V8-ESM-01` | 脱源码 `kEagerCompile` 字节码执行通过；Heap Snapshot 冷启动通过；多文件 `.ts` ESM `import` 执行通过；`.ts` 报错堆栈行号精确指向原 `.ts` 行号 |
| **Phase 4：性能与异步进阶** | UTF-16 直通、`BackingStore` 零拷贝、`PerformMicrotaskCheckpoint` + `moonbitlang/core/async` 集成与 Benchmark | `REQ-V8-PERF-01..02` | `Promise` / `setTimeout` / `async-await` 协作驱动通过；UTF-16 代理对与大二进制零拷贝通过 ASan；产出 FFI 吞吐与冷启动 Benchmark 报告 |

---

## 各阶段详细验收细则

### Phase 0：基础设施与链接零风险验证

1. 跑通 `moonx scripts/fetch_v8.mbtx --configure` 拉取本机平台预编译 `libv8_monolith` + `include/`，验证 SHA-256 校验与幂等缓存命中；
2. 核对 `build_meta.json` 中的 `use_custom_libcxx`、`V8_COMPRESS_POINTERS`、`V8_ENABLE_SANDBOX` 宏，并与 `src/moon.pkg` 的 `stub-cc` / `stub-cc-flags` / `cc-link-flags` 严格对齐；
3. 编写最小 `mbt_v8_version()`，运行 `moon check --deny-warn --target native` 与 `moon test --target native`，确认打印出有效版本号字符串（如 `12.x.x`）。

### Phase 1：`Platform` + `Isolate` + `Context` + `eval_js` + `V8Error`

1. 完成 `std::call_once` 保护的 `mbt_v8_platform_init()`；
2. 完成带原子引用计数骨架的 `MbtIsolate` 与 `MbtContext` 外部对象封装；
3. 完成 `mbt_v8_context_eval_utf8` 与 `TryCatch` → 二进制错误帧 → `V8Error` 完整映射；
4. **必测清单（`tests/basic_test.mbt`）**：
   - `1 + 2 * 3`、Unicode 字符串（含中文与 Emoji）、大字符串（> 64 KB）；
   - 多行脚本第 5 行第 7 列故意语法错误 → 断言 `SyntaxError(line=5, ...)`；
   - 多行脚本第 4 行 `throw new Error("boom")` → 断言 `RuntimeError(message~, stack~, line=4, ...)` 且 `stack` 包含 `filename` 与行号；
   - 连续创建/销毁 20 个 `Isolate`，以及两个 `Isolate` 交叉求值验证全局状态完全隔离；
   - `iso.dispose()` 重复调用两次安全，且 dispose 后再 `ctx.eval_js(...)` 返回 `V8Error::IsolateDisposed`。

### Phase 2：`V8Value` + `register_fn` + ASan 10,000 次压测（硬门禁）

1. 完成 `V8Value` 外部对象（持有 `v8::Global<v8::Value>` + `MbtIsolate::retain/release`）与基础编解码；
2. 完成 `HostRegistry` + `FuncRef` Trampoline + `mbt_v8_context_register_fn`；
3. **必测清单（`tests/memory_stress_test.mbt`）**：
   - **乱序销毁测试**：创建 `iso`、`ctx`、`v1..v10`，**先**显式 `iso.dispose()` 与 `ctx.dispose()`，再访问/丢弃 `v1..v10` 触发 GC Finalizer，断言零崩溃；
   - **宿主回调重入测试**：JS 调 MoonBit `fnA` → `fnA` 内调 `ctx.eval_js("fnB(41)")` → `fnB` 返回 `"42"`；
   - **异常双向穿越测试**：MoonBit 宿主函数 `raise V8Error` → JS `try { host() } catch (e) { return e.message }` 成功捕获；未捕获时再穿透回 MoonBit `catch`；
   - **10,000 次压测**：循环 10,000 轮执行 `eval_js` + `eval_value` + 宿主回调，期间定期重建/销毁 `Isolate` 与 `Context`；
4. **ASan 签收命令**：
   ```bash
   MOON_CC=/tmp/asan-cxx \
   MOONBIT_ALLOCATOR=system \
   ASAN_OPTIONS="detect_leaks=1:fast_unwind_on_malloc=0" \
   moon test --target native --release -v --target-dir _build-asan tests/memory_stress_test.mbt
   ```
   必须 0 Error、0 Leak 才允许进入 Phase 3！

### Phase 3：Code Cache + Heap Snapshot + ESM + `ts-strip`

1. 完成 `compile_code_cache`（支持 `kEagerCompile`）与 `eval_with_code_cache`（校验 `rejected` 标志）；
2. 完成 `create_snapshot`（`v8::SnapshotCreator`）与 `Isolate::new(snapshot?=...)`（妥善保有快照缓冲区内存直至 `MbtIsolate` 销毁）；
3. 完成 V8 ESM `CompileModule` / `InstantiateModule`（静态 `import` + 循环依赖）与宿主模块解析回调；
4. 引入已验收的 `unmbt/ts-strip`，实现 `Context::eval_ts`、`Context::eval_ts_utf8` 与 `.ts` ESM 自动擦除；
5. **必测清单（`tests/bytecode_ts_test.mbt`）**：
   - 脱源码执行：将 `fib(20)` 编译为 `eager=true` 缓存，再用与源码等长的空格 `Bytes` 作为 `source_or_placeholder` 执行，精确返回 `"6765"`；
   - 损坏缓存：篡改缓存字节后调用 `eval_with_code_cache` 返回 `V8Error::CodeCacheRejected`；
   - Heap Snapshot：预置大对象/函数后创建新 `Isolate` 直接调用成功，且通过 ASan 零泄漏校验；
   - 多文件 `.ts` ESM：`main.ts` `import { add } from "./math.ts"` 正确执行；在 `math.ts` 第 8 行（前置多行 `interface`）故意 `throw`，断言 V8 堆栈精确报告 `math.ts:8`！

### Phase 4：UTF-16 直通、零拷贝与异步事件循环

1. 实现 `mbt_v8_context_eval_utf16`（`v8::String::NewFromTwoByte`），覆盖 ASCII/中文/Emoji 代理对测试；
2. 实现基于 `v8::BackingStore` 的大二进制（如 10 MB `Uint8Array`）高效交换与 ASan 校验；
3. 对接 `moonbitlang/core/async` 驱动 `Promise` / `setTimeout` / `async-await` 与 `perform_microtask_checkpoint()`；
4. 运行 `moon bench --target native --release` 产出三组基线数据：
   - 裸 `Isolate` vs Heap Snapshot 冷启动耗时对比；
   - 源码执行 vs Code Cache 执行耗时对比；
   - UTF-8 路径 vs UTF-16 直通 FFI 吞吐对比。

---

## 全阶段常规验收命令

```bash
moon fmt --check
moon info
moon check --deny-warn --target native
moon test --target native -v
```
