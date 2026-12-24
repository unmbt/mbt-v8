# 系统架构与目录拓扑

## 1. 分层调用链路（薄 C++ Shim）

`mbt-v8` 放弃经由 `rusty_v8`（引入完整 Rust/Cargo 工具链）的间接路径，也放弃裸细粒度 C 绑定（导致跨 FFI 次数爆炸与 RAII 句柄泄露），采用**粗粒度薄 C++ Shim 直连预编译 `libv8_monolith`**：

```mermaid
flowchart TB
    subgraph MBT["MoonBit Safe API Layer (src/*.mbt)"]
        API["Isolate / Context / V8Value / V8Error / CodeCache / ESM"]
        TS["ts.mbt (Optional unmbt/ts-strip integration)"]
        HOST["host_fn.mbt (Per-Isolate Slot Table + FuncRef Trampoline)"]
        FFI["ffi.mbt (Private extern 'C' + #borrow/#owned)"]
        TS --> API
        API --> HOST
        API --> FFI
    end

    subgraph SHIM["Thin C++20 Shim Layer (csrc/v8_shim.h + v8_shim.cc)"]
        ABI["Pure C ABI Entrypoints (MOONBIT_FFI_EXPORT + extern 'C')"]
        RAII["Stack RAII Scopes (Locker / Isolate::Scope / HandleScope / Context::Scope / TryCatch)"]
        RC["Ref-Counted MbtIsolate & External Object Finalizers"]
        TRAMP["Slot-ID Host Callback Trampoline"]
        ABI --> RAII
        ABI --> RC
        RAII <--> TRAMP
    end

    subgraph V8["Prebuilt libv8_monolith Static Library"]
        ENGINE["V8 Engine (Default Platform + Ignition / Sparkplug / Maglev / TurboFan + CodeCache + Snapshot)"]
    end

    FFI <-->|"Zero-Rust C ABI"| ABI
    TRAMP -->|"FuncRef Callback (isolate_id, slot_id, args_bytes)"| HOST
    RAII --> ENGINE
    RC --> ENGINE
```

### 各层硬职责

| 层级 | 职责 | 严格边界 |
| :--- | :--- | :--- |
| **MoonBit 安全高层 API** | 提供面向用户的 `Isolate`、`Context`、`V8Value`、`V8Error`、宿主函数注册、Code Cache、Snapshot、ESM、TS 擦除与异步微任务驱动 | 绝不暴露裸指针、`extern "C"` 符号或手动引用计数操作 |
| **MoonBit 私有 FFI 层（`ffi.mbt`）** | 声明私有 `extern "C"` 绑定、显式标注 `#borrow`/`#owned`、桥接 `Ref[T]` 输出参数与 `Int32` 布尔值 | 仅作薄声明，不包含业务逻辑 |
| **薄 C++20 Shim（`v8_shim.cc`）** | 承接全部 V8 C++ API、收敛所有栈上 RAII 作用域、维护 `MbtIsolate` 原子引用计数、处理 `TryCatch` 到 `V8ErrorOut` 转换、实现 `moonbit_make_external_object` 封装与 Slot-ID 回调转发 | **所有导出函数必须 `extern "C"` + `MOONBIT_FFI_EXPORT`**；不得向 MoonBit 返回裸 `v8::Local` 或 `NULL` 外部对象 |
| **预编译 `libv8_monolith`** | 提供单文件静态链接的 V8 引擎本体与 `include/` 头文件 | 通过 `moonx scripts/fetch_v8.mbtx` 按 OS/Arch 拉取并校验 SHA-256，绝不在本地源码编译 |

---

## 2. 仓库目录结构与 `native-stub` 布局规范

```text
mbt-v8/
├── moon.mod                      # preferred_target = "native", supported_targets = "native"
├── AGENTS.md                     # AI 编码协同守则（对齐 docs/sdd.md）
├── README.md
├── README.zh.md
├── docs/                         # 本 SDD 文档体系
├── scripts/
│   ├── fetch_v8.mbtx             # 纯 MoonBit 脚本：按 OS/Arch 自动下载、校验 SHA-256、解压并对齐 src/moon.pkg
│   ├── cxx_stub.mbtx             # Windows MSVC C++20 stub 编译适配器（/std:c++20 /Zc:__cplusplus /MT）
│   ├── ar_stub.mbtx              # Windows MSVC 归档适配器（ar -> lib.exe）
│   ├── win/                      # Windows 1 行 @moonx 启动入口（cxx.cmd / ar.cmd）
│   └── build_v8_ci.yml           # GitHub Actions 模板：产出三平台标准 libv8_monolith Release
├── third_party/
│   └── v8/                       # .gitignore 忽略；由 fetch_v8.mjs 落盘 include/ 与 lib/libv8_monolith.*
├── csrc/
│   ├── v8_shim.h                 # 纯 C ABI 声明（不透明句柄指针、基础整数类型、V8ErrorOut）
│   └── v8_shim.cc                # C++20 实现：包装 V8 API + moonbit.h 胶水
├── src/
│   ├── moon.pkg                  # 现代包配置：native-stub、stub-cc、stub-cc-flags、cc-link-flags
│   ├── v8_shim_entry.cc          # （按需）1 行薄桥接 `#include "../csrc/v8_shim.cc"`，满足 native-stub 位于包目录约束
│   ├── ffi.mbt                   # 私有 extern "C" 声明与 #borrow/#owned 标注
│   ├── error.mbt                 # V8Error（message / stack / line / column / category）
│   ├── platform.mbt              # V8 全局 Platform 单例初始化与版本查询
│   ├── isolate.mbt               # Isolate / Context 生命周期与基础 eval_js API
│   ├── value.mbt                 # V8Value 句柄与基础类型 / JSON / Bytes 编解码
│   ├── host_fn.mbt               # MoonBit 宿主函数注册表（Slot Table + FuncRef Trampoline）
│   ├── cache.mbt                 # Code Cache（字节码编译/执行）与 Heap Snapshot
│   ├── module.mbt                # ESM 模块加载器（CompileModule / InstantiateModule）
│   └── ts.mbt                    # 集成 unmbt/ts-strip 提供 eval_ts 与 .ts ESM 加载
└── tests/
    ├── basic_test.mbt            # 基础求值、语法/运行时错误行号堆栈、多 Isolate 生命周期
    ├── memory_stress_test.mbt    # 配合 ASan 跑 10,000 次高频创建/销毁/回调/乱序 GC 压测
    └── bytecode_ts_test.mbt      # Code Cache 脱源码执行、Heap Snapshot、ESM 与 .ts 执行验证
```

> **关键工程提醒（`native-stub` 路径规则）**：
> MoonBit `moon.pkg` 的 `"native-stub"` 要求列出的 C/C++ 源文件位于当前 `moon.pkg` 所在目录（或其直接子目录，不建议写 `../` 越界路径）。
> - 若 `moon.mod` 设置 `source = "src"`（使 `src/` 为根包），可在 `src/` 内放置一行桥接文件 `src/v8_shim_entry.cc`（仅含 `#include "../csrc/v8_shim.cc"`）并在 `src/moon.pkg` 写 `"native-stub": ["v8_shim_entry.cc"]`；或将 `moon.pkg` 置于仓库根目录以直接声明 `"native-stub": ["csrc/v8_shim.cc"]`。
> - 该路径方案必须在 **Phase 0** 首条链路（`v8_version()`）中实机验证并锁定。

---

## 3. 现代 `moon.mod` 与 `moon.pkg` 基线

```moonbit
// moon.mod
name = "unmbt/v8"
version = "0.1.0"
source = "src"
license = "Apache-2.0"
preferred_target = "native"
supported_targets = "native"
description = "High-performance V8 JavaScript engine bindings for MoonBit Native via thin C++ shim"

import {
  // Phase 3 接入：
  // "unmbt/ts-strip@0.1.0",
}
```

```moonbit
// src/moon.pkg（示例结构，具体平台宏与链接参数由 Phase 0 按 OS 固化）
pkgtype(kind: "library")
supported_targets = "native"

import {
  "moonbitlang/core/encoding/utf8",
}

options(
  "native-stub": [ "v8_shim_entry.cc" ],
  link: {
    "native": {
      // 显式对齐 cc 与 stub-cc，避免默认 TCC 与 C++ 静态库冲突
      "cc": "clang++",
      "stub-cc": "clang++",
      "stub-cc-flags": "-std=c++20 -DV8_COMPRESS_POINTERS -DV8_ENABLE_SANDBOX -Ithird_party/v8/include",
      "cc-link-flags": "-Lthird_party/v8/lib -lv8_monolith -lc++",
    },
  },
)
```

> 跨平台差异（Linux `-lstdc++ -lpthread -ldl`、macOS `-lc++`、Windows MSVC `/std:c++20` + `winmm.lib dbghelp.lib shlwapi.lib advapi32.lib`）与自动化配置生成策略详见 [build-and-prebuilt-v8.md](build-and-prebuilt-v8.md)。
