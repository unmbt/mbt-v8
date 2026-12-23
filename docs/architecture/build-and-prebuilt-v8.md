# 预编译 `libv8_monolith` 与多平台构建指南

> **Phase 0 最高优先级任务**：先跑通预编译 `libv8_monolith` 拉取、ABI 宏对齐与最小 `v8_version()` 链接，再写任何业务 API。绝不让用户或本地开发机从源码编译 V8。

---

## 1. 预编译产物策略

### 两阶段产物来源

1. **快速验证期（Phase 0 本地打通）**：
   - 从社区成熟的开源预编译 `libv8_monolith` Release（如 `v8go` / 独立 `v8-monolith` 预编译仓库）拉取匹配当前本机平台的单文件静态库与 `include/` 头文件，快速打通 `moon run --target native` 打印 `v8_version()`。
2. **正式分发期（稳定可控）**：
   - 维护独立 GitHub Actions Release 流水线（仓库内提供 `scripts/build_v8_ci.yml` 模板），按固定 V8 版本号产出统一构建选项的标准压缩包：
     - `v8-<version>-darwin-arm64.tar.gz`
     - `v8-<version>-linux-x64.tar.gz`
     - `v8-<version>-win32-x64.zip`
   - 每个压缩包内含标准结构：
     ```text
     v8-<version>-<os>-<arch>/
     ├── include/            # v8.h, libplatform/libplatform.h, v8-version.h, ...
     ├── lib/
     │   └── libv8_monolith.a   (Windows: v8_monolith.lib)
     └── build_meta.json     # 精确记录 gn args（指针压缩/沙箱/libc++/V8 版本），用于校验 ABI 宏
     ```

### 自动化拉取脚本（`scripts/fetch_v8.mjs`）

职责规范：
1. 自动检测 `process.platform` + `process.arch`（并支持 `MBT_V8_PLATFORM`、`MBT_V8_CACHE_DIR`、`MBT_V8_LOCAL_ARCHIVE` 离线覆盖环境变量）；
2. 读取版本与 SHA-256 校验清单（锁定 V8 版本，禁止拉取飘忽的 `latest`）；
3. 下载至本地缓存目录，**强制校验 SHA-256**，校验失败立即删除损坏文件并以非零码退出；
4. 解压至 `third_party/v8/` 并依据 `build_meta.json` 校验或生成当前平台的编译/链接标志提示。

---

## 2. 关键编译选项与 ABI 宏对齐（防链接崩溃与 Segfault）

这是接入预编译 V8 时最容易踩坑的两条生死线，必须在 `build_v8_ci.yml` 与 `moon.pkg` 中严格双向锁定：

### 2.1 C++ 标准库对齐（`use_custom_libcxx = false`）

- V8 默认 GN 配置会启用自带的 `buildtools/third_party/libc++`（符号命名空间常为 `std::__Cr::*`），而宿主系统的 Clang/GCC/MSVC 默认链接系统 `libc++`（`std::__1::*`）、`libstdc++`（`std::__cxx11::*`）或 MSVC CRT。
- 若两者不对齐，链接期必然报成百上千条 `undefined reference to std::__Cr::...` 错误！
- **强制规范**：预编译 V8 统一固定以下核心 GN 参数：
  ```gn
  is_debug = false
  v8_monolithic = true
  v8_use_external_startup_data = false
  use_custom_libcxx = false
  treat_warnings_as_errors = false
  ```
- 若快速验证期借用第三方已启用 `use_custom_libcxx = true` 的产物，则必须在 `build_meta.json` 显式标注并同步匹配头文件/链接参数（正式版强烈禁止此不一致）。

### 2.2 指针压缩与沙箱宏对齐（防运行时直接 Segfault）

V8 头文件大量依赖编译期宏决定 `v8::Isolate` / `v8::Value` / `v8::internal::Address` 的结构体布局与位宽：
- `V8_COMPRESS_POINTERS`
- `V8_COMPRESS_POINTERS_IN_SHARED_CAGE`（按具体 V8 构建配置）
- `V8_31BIT_SMIS_ON_64BIT_ARCH`
- `V8_ENABLE_SANDBOX`

**如果 `libv8_monolith` 编译时开启了上述宏，而编译 `v8_shim.cc` 时漏传任意一个宏，编译期不会报错，但运行期第一次进入 V8 就会直接 Segfault！**
- **强制防御**：在 `v8_shim.cc` 启动校验或 Phase 0 探针中核对 `build_meta.json` 导出的宏清单；`v8_shim.cc` 内可通过 `v8::V8::GetVersion()` 与基础 `Isolate::New()` 测试即时暴露宏错配。

---

## 3. 三大平台编译与链接参数清单

> **编译器一致性原则**：MoonBit Native 调试构建默认可能选用轻量级 TCC，但 TCC 无法编译 C++20 也无法链接 C++ 静态库 `libv8_monolith`。必须在 `moon.pkg`（或通过环境变量）将 `cc` 与 `stub-cc` 显式对齐为系统 C/C++ 工具链。

| 平台 | C++ 编译器 | `stub-cc-flags`（C++20 + 宏 + 头文件） | `cc-link-flags`（静态库 + 系统库） | 平台特有注意项 |
| :--- | :--- | :--- | :--- | :--- |
| **macOS (`arm64`)** | `clang++` | `-std=c++20 -DV8_COMPRESS_POINTERS -DV8_ENABLE_SANDBOX -Ithird_party/v8/include` | `-Lthird_party/v8/lib -lv8_monolith -lc++` | 本地未签名二进制默认支持 JIT；若使用 Hardened Runtime 签名分发，必须附加 `com.apple.security.cs.allow-jit` entitlement |
| **Linux (`x86_64`)** | `clang++` / `g++` | `-std=c++20 -DV8_COMPRESS_POINTERS -DV8_ENABLE_SANDBOX -Ithird_party/v8/include` | `-Lthird_party/v8/lib -lv8_monolith -lstdc++ -lpthread -ldl -lm` | 需与预编译产物 glibc 版本及 `libstdc++` ABI（`_GLIBCXX_USE_CXX11_ABI`）对齐 |
| **Windows (`x86_64`)** | MSVC `cl.exe`（或 `clang-cl`） | `/std:c++20 /DV8_COMPRESS_POINTERS /DV8_ENABLE_SANDBOX /Ithird_party/v8/include` | `third_party/v8/lib/v8_monolith.lib winmm.lib dbghelp.lib shlwapi.lib advapi32.lib` | 注意 `/MD` vs `/MT` CRT 运行库必须与 `v8_monolith.lib` 一致；MSVC 不接受 `-I`/`-L`/`-l` 语法 |

---

## 4. `moon.pkg` 与跨平台链接配置策略

由于 GCC/Clang 与 MSVC 的编译器标志语法不兼容，建议在 Phase 0 采用清晰、可重复的工程化方式管理链接标志：
- 在 `src/moon.pkg` 中使用现代 DSL 语法（严禁使用废弃的 `moon.pkg.json`）；
- 可在 `scripts/fetch_v8.mjs` 拉取并校验完本机 `third_party/v8/` 后，同时校验 `build_meta.json` 与当前 OS 工具链，并输出/生成对应的链接配置（或配合 `moon.pkg` 平台条件 / `dev_build` 规则）；
- 保持 `third_party/v8/` 加入 `.gitignore`，不将数百 MB 的二进制静态库提交进 Git 仓库。

---

## 5. AddressSanitizer（ASan）内存安全验证（Phase 2 强制门禁）

根据 MoonBit Native FFI 最佳实践，启用 ASan 时必须同时替换 MoonBit 默认分配器为系统分配器（`MOONBIT_ALLOCATOR=system`），以便 ASan 精确追踪每一次 `moonbit_make_bytes` / `moonbit_make_external_object` 与 C++ `new`/`delete` 的分配与释放。

### Linux / macOS 验证命令

1. 创建编译包装脚本（如 `/tmp/asan-cxx`）：
   ```bash
   #!/usr/bin/env bash
   exec clang++ -fsanitize=address -fno-omit-frame-pointer -g "$@"
   ```
   （macOS 上若 Apple Clang 不支持 `detect_leaks=1`，可使用 Homebrew LLVM 的 `clang++`。）
2. 使用隔离的 `--target-dir _build-asan` 与 `--release` 执行压力测试：
   ```bash
   chmod +x /tmp/asan-cxx
   MOON_CC=/tmp/asan-cxx \
   MOONBIT_ALLOCATOR=system \
   ASAN_OPTIONS="detect_leaks=1:fast_unwind_on_malloc=0" \
   moon test --target native --release -v --target-dir _build-asan tests/memory_stress_test.mbt
   ```

### Windows（MSVC）验证思路

- 使用 MSVC `/fsanitize=address` + `MOONBIT_ALLOCATOR=system` + 独立 `--target-dir _build-asan`，确保 `clang_rt.asan_dynamic-x86_64.dll` 位于 `PATH`。
- 若本机 Windows MSVC ASan 不含 LeakSanitizer（LSan），则需在 CI Linux 跑完整 `ASAN_OPTIONS=detect_leaks=1` 门禁作为 Phase 2 最终签收证据。
