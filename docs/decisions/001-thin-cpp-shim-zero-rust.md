# ADR-001：薄 C++20 Shim + 预编译 `libv8_monolith`，零 Rust 依赖

- 状态：Accepted
- 日期：2026-12-23
- 关联：`REQ-V8-BUILD-02`、`REQ-V8-CORE-01`、`REQ-V8-CORE-02`

## 背景

将 V8 引擎引入 MoonBit Native 生态主要有三条技术路线：

1. **方案 1（经由 Rust `rusty_v8` 桥接）**：MoonBit → C FFI → Rust staticlib → `rusty_v8` → C++ V8。虽可复用 Deno 的部分封装，但会强行引入完整 Rust/Cargo 工具链、增加两层 FFI 胶水与双重构建系统复杂度；
2. **方案 2（细粒度裸 C 绑定）**：在 C 层 1:1 暴露 `HandleScope`、`Context::Scope`、`Local<T>` 等细粒度操作，由 MoonBit 驱动。然而 V8 的栈上 RAII 对象严禁跨 FFI 逃逸，细粒度调用既极易引发悬垂句柄崩溃，又放大了跨 FFI 边界次数；
3. **薄 C++20 Shim + 预编译 `libv8_monolith`**：`MoonBit Safe API → extern "C" FFI → csrc/v8_shim.cc → libv8_monolith`。

## 决策

明确选择 **（薄 C++20 Shim）**：

1. **零 Rust 依赖**：仅使用标准 C++20 编译器与 MoonBit Native 工具链，减少跨语言构建链条与排错面；
2. **粗粒度 C ABI 收敛所有 V8 RAII 作用域**：`v8::Locker`、`v8::Isolate::Scope`、`v8::HandleScope`、`v8::Context::Scope`、`v8::TryCatch` 全部在 `v8_shim.cc` 单次调用的 C++ 栈帧内创建与析构，**绝不**向 MoonBit 暴露裸 `v8::Local<T>`；
3. **单一纯 C 头文件契约**：`csrc/v8_shim.h` 仅暴露不透明 `void*` 句柄、固定位宽整数（`int32_t` / `int64_t` / `double`）与 `moonbit.h` 托管缓冲区，杜绝 C++ 名称修饰与模板类型渗入 FFI 边界。

## 后果

- **正面**：
  - 每次 `eval`、编译字节码或宿主回调只需极少次跨 FFI 往返，开销极低；
  - V8 句柄作用域生命周期 100% 受 C++ RAII 编译器保障，显著降低内存安全风险；
  - 开发者只需 MoonBit + 系统 C++ 编译器即可构建测试，无需安装 Rust。
- **约束**：
  - C ABI 变更必须严格执行 `v8_shim.h` / `v8_shim.cc` / `src/ffi.mbt` 三处同步；
  - 必须显式对齐 `cc` / `stub-cc` 编译器，防止 MoonBit 调试模式默认 TCC 无法链接 C++ 静态库。
