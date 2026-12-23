# ADR-004：跨 FFI 数据编解码演进（UTF-8 MVP → UTF-16 直通与 `BackingStore` 零拷贝）

- 状态：Accepted
- 日期：2026-12-23
- 关联：`REQ-V8-CORE-02`、`REQ-V8-HOST-01`、`REQ-V8-PERF-01`

## 背景

MoonBit 内部 `String` 采用 UTF-16LE 编码，而外部文件、网络字节流、`ts-strip::strip_utf8` 以及通用 C API 通常采用 UTF-8 `Bytes`。同时，V8 引擎内部对非纯 Latin-1 字符串同样使用 Two-Byte（UTF-16）表示。

如果在 MVP 阶段就同时维护 UTF-8、UTF-16 和 `v8::BackingStore` 零拷贝三套复杂 FFI 通道，会显著拉长 Phase 0~2 的验证周期并扩大内存安全审查面；反之，如果只停留在 UTF-8，未来在高频 `String` 交互与大二进制缓冲区场景下会白白损失 MoonBit 与 V8 同为 UTF-16 的天然性能红利。

## 决策

采取清晰的两阶段数据通道演进策略：

1. **MVP 阶段（Phase 0 ~ Phase 3）：统一 UTF-8 `Bytes` + `#borrow`**
   - MoonBit `String` 经 `@utf8.encode` 转为 `Bytes` 后配合 `#borrow` 传入 C++（**严禁**误用 `String::to_bytes()` 传入 UTF-16LE）；
   - C++ 侧严格使用 `Moonbit_array_length(src)` 读取精确长度传给 `v8::String::NewFromUtf8`，返回值通过 `moonbit_make_bytes` 分配回传；
   - 与 `ts-strip::strip_utf8(Bytes)` 天然零转码对接。
2. **性能进阶阶段（Phase 4）：UTF-16 直通与 `BackingStore` 零拷贝**
   - 新增 UTF-16 直通路径：将 MoonBit `String`（`moonbit_string_t` = `const uint16_t*` + `Moonbit_array_length(s)`）直接喂给 `v8::String::NewFromTwoByte`，彻底省去 UTF-8 ↔ UTF-16 往返转码；
   - 新增基于 `v8::BackingStore` 的大 `Uint8Array` / `ArrayBuffer` 零拷贝或低拷贝桥接路径，并同样经 ASan 严格验证所有权与生命周期。

## 后果

- Phase 0 ~ 3 保持极简、统一、零转码陷阱的单一 `Bytes` FFI 模型，快速达成高可靠与 ASan 零错误；
- Phase 4 在不破坏既有公开 API 的前提下无痛解锁 V8 专属的 UTF-16 直通与大二进制性能红利。
