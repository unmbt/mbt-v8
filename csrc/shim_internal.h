#pragma once

#include <algorithm>
#include <atomic>
#include <chrono>
#include <climits>
#include <condition_variable>
#include <cstdint>
#include <cstring>
#include <deque>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <unordered_map>
#include <utility>
#include <vector>

#include "libplatform/libplatform.h"
#include "v8.h"

#include "v8_shim.h"

namespace mbt_v8 {

inline std::once_flag g_v8_init_flag;
inline std::unique_ptr<v8::Platform> g_v8_platform;
inline std::atomic<mbt_v8_host_dispatch_fn> g_host_dispatcher{nullptr};
inline std::atomic<mbt_v8_value_host_dispatch_fn> g_value_host_dispatcher{nullptr};
inline std::atomic<mbt_v8_isolate_cleanup_fn> g_isolate_cleanup{nullptr};
inline std::atomic<mbt_v8_context_cleanup_fn> g_context_cleanup{nullptr};
inline std::atomic<mbt_v8_esm_resolve_fn> g_esm_resolver{nullptr};
inline std::atomic<mbt_v8_timer_event_fn> g_timer_callback{nullptr};

// Striped locks protecting MbtIsolateHandle::{core, released} against races
// between cross-thread terminate_execution() and dispose() (C2 fix).
inline std::mutex g_isolate_handle_locks[64];

inline std::mutex &isolate_handle_lock(const void *h) {
  const size_t idx = (reinterpret_cast<uintptr_t>(h) >> 6) & 63u;
  return g_isolate_handle_locks[idx];
}

// Self-verifying envelope for V8 Heap Snapshots so corrupted/wrong-version
// snapshots raise InvalidArgument instead of triggering V8 FATAL CHECK abort.
// Note (U6): FNV-1a detects accidental corruption and version mismatch only;
// it is NOT cryptographic authentication. Untrusted snapshots must be signed
// at the host layer (e.g. HMAC/Ed25519).
inline constexpr char kSnapshotMagic[8] = {'M', 'B', 'T', 'V', '8', 'S', 'N', 'P'};

inline constexpr size_t kMaxErrorFieldBytes = 16u * 1024u * 1024u;

inline std::atomic<int32_t> g_live_isolates{0};
inline std::atomic<int32_t> g_live_contexts{0};
inline std::atomic<int32_t> g_live_values{0};
inline std::atomic<int32_t> g_live_buffers{0};

inline uint64_t fnv1a_64(const uint8_t *data, size_t len) {
  uint64_t h = 14695981039346656037ULL;
  for (size_t i = 0; i < len; ++i) {
    h ^= static_cast<uint64_t>(data[i]);
    h *= 1099511628211ULL;
  }
  return h;
}

inline void write_u32_le(uint8_t *dst, uint32_t val) {
  dst[0] = static_cast<uint8_t>(val & 0xFFu);
  dst[1] = static_cast<uint8_t>((val >> 8) & 0xFFu);
  dst[2] = static_cast<uint8_t>((val >> 16) & 0xFFu);
  dst[3] = static_cast<uint8_t>((val >> 24) & 0xFFu);
}

inline uint32_t read_u32_le_ptr(const uint8_t *src) {
  return static_cast<uint32_t>(src[0]) |
         (static_cast<uint32_t>(src[1]) << 8) |
         (static_cast<uint32_t>(src[2]) << 16) |
         (static_cast<uint32_t>(src[3]) << 24);
}

inline void write_u64_le(uint8_t *dst, uint64_t val) {
  for (int i = 0; i < 8; ++i) {
    dst[i] = static_cast<uint8_t>((val >> (i * 8)) & 0xFFu);
  }
}

inline uint64_t read_u64_le_ptr(const uint8_t *src) {
  uint64_t v = 0;
  for (int i = 0; i < 8; ++i) {
    v |= static_cast<uint64_t>(src[i]) << (i * 8);
  }
  return v;
}

inline moonbit_bytes_t make_bytes_from_ptr(const char *data, size_t len) {
  const size_t safe_len =
      len > static_cast<size_t>(INT32_MAX) ? static_cast<size_t>(INT32_MAX) : len;
  moonbit_bytes_t out = moonbit_make_bytes(static_cast<int32_t>(safe_len), 0);
  if (safe_len > 0 && data != nullptr) {
    std::memcpy(out, data, safe_len);
  }
  return out;
}

inline moonbit_bytes_t make_bytes_from_cstr(const char *str) {
  if (str == nullptr) {
    return moonbit_make_bytes(0, 0);
  }
  return make_bytes_from_ptr(str, std::strlen(str));
}

inline void replace_bytes_ref(moonbit_bytes_t *out_ref, moonbit_bytes_t next_bytes) {
  if (out_ref == nullptr) {
    moonbit_decref(next_bytes);
    return;
  }
  if (*out_ref != nullptr) {
    moonbit_decref(*out_ref);
  }
  *out_ref = next_bytes;
}

inline void replace_string_ref(moonbit_string_t *out_ref, moonbit_string_t next_str) {
  if (out_ref == nullptr) {
    moonbit_decref(next_str);
    return;
  }
  if (*out_ref != nullptr) {
    moonbit_decref(*out_ref);
  }
  *out_ref = next_str;
}

inline void replace_obj_ref(void **out_ref, void *next_obj) {
  if (out_ref == nullptr) {
    moonbit_decref(next_obj);
    return;
  }
  if (*out_ref != nullptr) {
    moonbit_decref(*out_ref);
  }
  *out_ref = next_obj;
}

inline moonbit_string_t make_moonbit_string_from_v8(
    v8::Isolate *isolate,
    v8::Local<v8::String> str) {
  const int len = str.IsEmpty() ? 0 : str->Length();
  moonbit_string_t out = moonbit_make_string_raw(len);
  if (len > 0) {
    str->Write(
        isolate, 0, static_cast<uint32_t>(len), out,
        v8::String::WriteFlags::kNone);
  }
  return out;
}

inline v8::MaybeLocal<v8::String> make_v8_string_from_moonbit(
    v8::Isolate *isolate,
    moonbit_string_t str) {
  const int32_t len = str != nullptr ? Moonbit_array_length(str) : 0;
  if (len <= 0) {
    return v8::String::Empty(isolate);
  }
  return v8::String::NewFromTwoByte(
      isolate, str, v8::NewStringType::kNormal, len);
}

// Binary error frame layout (docs/spec/c-abi-contract.md):
// [line: int32 LE (4B)][column: int32 LE (4B)]
// [msg_len: uint32 LE (4B)][msg_utf8: msg_len B]
// [stack_len: uint32 LE (4B)][stack_utf8: stack_len B]
inline void write_error_frame(
    moonbit_bytes_t *out_err,
    int32_t line,
    int32_t column,
    const std::string &msg,
    const std::string &stack) {
  const uint32_t msg_len = static_cast<uint32_t>(
      std::min<size_t>(msg.size(), kMaxErrorFieldBytes));
  const uint32_t stack_len = static_cast<uint32_t>(
      std::min<size_t>(stack.size(), kMaxErrorFieldBytes));
  const size_t total =
      16u + static_cast<size_t>(msg_len) + static_cast<size_t>(stack_len);
  moonbit_bytes_t buf = moonbit_make_bytes(static_cast<int32_t>(total), 0);
  write_u32_le(buf + 0, static_cast<uint32_t>(line));
  write_u32_le(buf + 4, static_cast<uint32_t>(column));
  write_u32_le(buf + 8, msg_len);
  if (msg_len > 0) {
    std::memcpy(buf + 12, msg.data(), msg_len);
  }
  write_u32_le(buf + 12 + msg_len, stack_len);
  if (stack_len > 0) {
    std::memcpy(buf + 16 + msg_len, stack.data(), stack_len);
  }
  replace_bytes_ref(out_err, buf);
}

inline std::string v8_value_to_std_string(
    v8::Isolate *isolate,
    v8::Local<v8::Value> val) {
  if (val.IsEmpty()) {
    return "";
  }
  v8::String::Utf8Value utf8(isolate, val);
  if (*utf8 == nullptr) {
    return "";
  }
  return std::string(*utf8, static_cast<size_t>(utf8.length()));
}

// H1 fix: Only inspect `.name` on genuine JS native Error objects (never invoke
// untrusted user getters on arbitrary thrown objects like `{ get name() { while(true){} } }`).
inline bool is_syntax_error_exception(
    v8::Isolate *isolate,
    v8::Local<v8::Context> context,
    v8::Local<v8::Value> exception,
    const std::string &message) {
  if (message.rfind("SyntaxError:", 0) == 0 ||
      message.rfind("Uncaught SyntaxError:", 0) == 0) {
    return true;
  }
  if (!exception.IsEmpty() && exception->IsNativeError() && exception->IsObject()) {
    v8::Local<v8::Object> obj = exception.As<v8::Object>();
    v8::Local<v8::String> name_key =
        v8::String::NewFromUtf8Literal(isolate, "name");
    v8::Local<v8::Value> name_val;
    if (obj->GetRealNamedProperty(context, name_key).ToLocal(&name_val) &&
        !name_val.IsEmpty() && name_val->IsString()) {
      if (v8_value_to_std_string(isolate, name_val) == "SyntaxError") {
        return true;
      }
    }
  }
  return false;
}

inline int32_t classify_v8_value(v8::Local<v8::Value> val) {
  if (val.IsEmpty() || val->IsUndefined()) return MBT_V8_VAL_UNDEFINED;
  if (val->IsNull()) return MBT_V8_VAL_NULL;
  if (val->IsBoolean()) return MBT_V8_VAL_BOOLEAN;
  if (val->IsNumber()) return MBT_V8_VAL_NUMBER;
  if (val->IsBigInt()) return MBT_V8_VAL_BIGINT;
  if (val->IsString()) return MBT_V8_VAL_STRING;
  if (val->IsSymbol()) return MBT_V8_VAL_SYMBOL;
  if (val->IsFunction()) return MBT_V8_VAL_FUNCTION;
  if (val->IsArray()) return MBT_V8_VAL_ARRAY;
  if (val->IsUint8Array()) return MBT_V8_VAL_UINT8_ARRAY;
  if (val->IsObject()) return MBT_V8_VAL_OBJECT;
  return MBT_V8_VAL_UNDEFINED;
}

// Wraps V8's default sandbox-compatible ArrayBuffer::Allocator and enforces
// an optional byte ceiling so untrusted scripts allocating huge TypedArrays
// receive a catchable RangeError instead of OOM-killing the host process.
// Note (M4): Resizable ArrayBuffer virtual reservations and WebAssembly.Memory
// allocate through V8's PageAllocator rather than ArrayBuffer::Allocator.
class BoundedArrayBufferAllocator final : public v8::ArrayBuffer::Allocator {
 public:
  explicit BoundedArrayBufferAllocator(size_t max_bytes)
      : inner_(v8::ArrayBuffer::Allocator::NewDefaultAllocator()),
        max_bytes_(max_bytes) {}

  void *Allocate(size_t length) override {
    if (!reserve(length)) {
      return nullptr;
    }
    void *ptr = inner_->Allocate(length);
    if (ptr == nullptr && length > 0) {
      unreserve(length);
    }
    return ptr;
  }

  void *AllocateUninitialized(size_t length) override {
    if (!reserve(length)) {
      return nullptr;
    }
    void *ptr = inner_->AllocateUninitialized(length);
    if (ptr == nullptr && length > 0) {
      unreserve(length);
    }
    return ptr;
  }

  void Free(void *data, size_t length) override {
    inner_->Free(data, length);
    if (data != nullptr && length > 0) {
      unreserve(length);
    }
  }

  size_t MaxAllocationSize() const override {
    const size_t inner_max = inner_->MaxAllocationSize();
    return max_bytes_ > 0 ? std::min(inner_max, max_bytes_) : inner_max;
  }

  v8::PageAllocator *GetPageAllocator() override {
    return inner_->GetPageAllocator();
  }

  bool can_allocate(size_t length) const {
    if (max_bytes_ == 0 || length == 0) {
      return true;
    }
    const size_t cur = allocated_.load(std::memory_order_acquire);
    return length <= max_bytes_ && cur <= max_bytes_ - length;
  }

 private:
  bool reserve(size_t length) {
    if (max_bytes_ == 0 || length == 0) {
      return true;
    }
    size_t cur = allocated_.load(std::memory_order_relaxed);
    for (;;) {
      if (length > max_bytes_ || cur > max_bytes_ - length) {
        return false;
      }
      if (allocated_.compare_exchange_weak(
              cur, cur + length, std::memory_order_acq_rel,
              std::memory_order_relaxed)) {
        return true;
      }
    }
  }

  void unreserve(size_t length) {
    if (max_bytes_ == 0 || length == 0) {
      return;
    }
    size_t cur = allocated_.load(std::memory_order_relaxed);
    for (;;) {
      const size_t next = cur >= length ? cur - length : 0u;
      if (allocated_.compare_exchange_weak(
              cur, next, std::memory_order_acq_rel,
              std::memory_order_relaxed)) {
        return;
      }
    }
  }

  std::unique_ptr<v8::ArrayBuffer::Allocator> inner_;
  size_t max_bytes_;
  std::atomic<size_t> allocated_{0};
};

struct MbtContextCore;

struct MbtIsolateCore {
  v8::Isolate *isolate = nullptr;
  v8::ArrayBuffer::Allocator *allocator = nullptr;
  BoundedArrayBufferAllocator *bounded_allocator = nullptr;
  std::vector<char> snapshot_storage;
  v8::StartupData snapshot_blob{nullptr, 0};
  std::atomic<int32_t> ref_count{1};
  std::atomic<bool> disposed{false};
  std::atomic<bool> oom_triggered{false};
  std::atomic<bool> timeout_triggered{false};
  std::atomic<bool> terminate_requested{false};
  std::atomic<int32_t> eval_depth{0};
  std::mutex termination_mu;
  size_t max_heap_bytes = 0;
  int32_t isolate_id = 0;

  std::mutex contexts_mu;
  std::unordered_map<int32_t, MbtContextCore *> contexts;

  void retain() {
    ref_count.fetch_add(1, std::memory_order_relaxed);
  }

  void release() {
    if (ref_count.fetch_sub(1, std::memory_order_acq_rel) == 1) {
      if (isolate != nullptr) {
        isolate->Dispose();
        isolate = nullptr;
      }
      delete allocator;
      allocator = nullptr;
      bounded_allocator = nullptr;
      g_live_isolates.fetch_sub(1, std::memory_order_relaxed);
      delete this;
    }
  }
};

// Native C++ timer entry stored on MbtContextCore (H2 fix: zero JS Map /
// Function.prototype.call exposure, zero JS executed on timer clear).
struct MbtTimerEntry {
  v8::Global<v8::Function> cb;
  std::vector<v8::Global<v8::Value>> args;
  bool is_interval = false;

  void reset() {
    cb.Reset();
    for (auto &a : args) {
      a.Reset();
    }
    args.clear();
  }
};

struct MbtPendingDynImport {
  v8::Global<v8::Promise::Resolver> resolver;
  v8::Global<v8::Module> module;

  void reset() {
    resolver.Reset();
    module.Reset();
  }
};

struct MbtContextCore {
  MbtIsolateCore *iso_core = nullptr;
  v8::Global<v8::Context> global_ctx;
  std::unordered_map<int32_t, MbtTimerEntry> timers;
  int32_t next_timer_id = 1;
  int32_t module_resolver_slot_id = 0;
  int32_t active_esm_slot_id = 0;
  int32_t dynamic_import_depth = 0;
  int32_t next_dyn_import_id = 1;
  std::unordered_map<int32_t, MbtPendingDynImport> pending_dyn_imports;
  std::unordered_map<std::string, v8::Global<v8::Module>> dynamic_modules;
  std::unordered_multimap<int, std::pair<const v8::Global<v8::Module> *, std::string>>
      dynamic_module_hashes;
  std::unordered_map<std::string, std::string> dynamic_resolved_edges;
  std::atomic<int32_t> ref_count{1};
  std::atomic<bool> disposed{false};
  bool timer_bridge_installed = false;
  int32_t context_id = 0;

  void retain() {
    ref_count.fetch_add(1, std::memory_order_relaxed);
  }

  bool try_retain() {
    int32_t cur = ref_count.load(std::memory_order_acquire);
    while (cur > 0) {
      if (ref_count.compare_exchange_weak(
              cur, cur + 1, std::memory_order_acq_rel,
              std::memory_order_acquire)) {
        return true;
      }
    }
    return false;
  }

  void clear_all_timers_locked() {
    for (auto &kv : timers) {
      kv.second.reset();
    }
    timers.clear();
  }

  void clear_dynamic_modules_locked() {
    for (auto &kv : pending_dyn_imports) {
      kv.second.reset();
    }
    pending_dyn_imports.clear();
    for (auto &kv : dynamic_modules) {
      kv.second.Reset();
    }
    dynamic_modules.clear();
    dynamic_module_hashes.clear();
    dynamic_resolved_edges.clear();
  }

  void release() {
    if (ref_count.fetch_sub(1, std::memory_order_acq_rel) == 1) {
      if (iso_core != nullptr) {
        {
          std::lock_guard<std::mutex> lock(iso_core->contexts_mu);
          auto it = iso_core->contexts.find(context_id);
          if (it != iso_core->contexts.end() && it->second == this) {
            iso_core->contexts.erase(it);
          }
        }
        if (iso_core->isolate != nullptr) {
          v8::Locker locker(iso_core->isolate);
          clear_all_timers_locked();
          clear_dynamic_modules_locked();
          global_ctx.Reset();
        }
      }
      g_live_contexts.fetch_sub(1, std::memory_order_relaxed);
      if (iso_core != nullptr) {
        iso_core->release();
        iso_core = nullptr;
      }
      delete this;
    }
  }
};

v8::MaybeLocal<v8::Promise> v8_dynamic_import_callback(
    v8::Local<v8::Context> context,
    v8::Local<v8::Data> host_defined_options,
    v8::Local<v8::Value> resource_name,
    v8::Local<v8::String> specifier,
    v8::Local<v8::FixedArray> import_attributes);

void v8_init_import_meta_callback(
    v8::Local<v8::Context> context,
    v8::Local<v8::Module> module,
    v8::Local<v8::Object> meta);

struct CorePin {
  MbtIsolateCore *core;
  explicit CorePin(MbtIsolateCore *c) : core(c) {
    if (core != nullptr) {
      core->retain();
    }
  }
  struct AdoptTag {};
  CorePin(MbtIsolateCore *c, AdoptTag) : core(c) {}
  ~CorePin() {
    if (core != nullptr) {
      core->release();
    }
  }
  CorePin(const CorePin &) = delete;
  CorePin &operator=(const CorePin &) = delete;
};

struct ContextPin {
  MbtContextCore *ctx_core;
  explicit ContextPin(MbtContextCore *c) : ctx_core(c) {
    if (ctx_core != nullptr) {
      ctx_core->retain();
    }
  }
  ~ContextPin() {
    if (ctx_core != nullptr) {
      ctx_core->release();
    }
  }
  ContextPin(const ContextPin &) = delete;
  ContextPin &operator=(const ContextPin &) = delete;
};

struct EvalGuard;
inline thread_local EvalGuard *g_current_eval_guard = nullptr;

// Scoped evaluation guard: tracks nesting depth, runs an optional C++ watchdog
// thread for `timeout_ms > 0`, isolates inner timeouts from outer evals (M2 fix),
// and stays armed through error extraction so malicious exception getters cannot
// bypass `timeout_ms` (H1 fix).
struct EvalGuard {
  MbtIsolateCore *core;
  v8::Isolate *isolate;
  EvalGuard *prev_guard;
  std::mutex mu;
  std::condition_variable cv;
  bool finished = false;
  bool started = false;
  bool has_deadline = false;
  std::chrono::steady_clock::time_point deadline{};
  std::atomic<bool> local_timeout{false};
  std::thread watchdog;

  EvalGuard(MbtIsolateCore *c, int32_t timeout_ms)
      : core(c), isolate(c->isolate), prev_guard(g_current_eval_guard) {
    g_current_eval_guard = this;
    core->eval_depth.fetch_add(1, std::memory_order_acq_rel);
    if (timeout_ms > 0) {
      const auto target_deadline =
          std::chrono::steady_clock::now() +
          std::chrono::milliseconds(timeout_ms);
      // H5 fix: Do not spawn redundant OS watchdog threads when an ancestor
      // EvalGuard on the same Isolate already enforces an equal or earlier deadline.
      bool covered_by_ancestor = false;
      for (EvalGuard *g = prev_guard; g != nullptr; g = g->prev_guard) {
        if (g->core == core && g->has_deadline &&
            g->deadline <= target_deadline) {
          covered_by_ancestor = true;
          break;
        }
      }
      if (!covered_by_ancestor) {
        has_deadline = true;
        deadline = target_deadline;
        try {
          started = true;
          watchdog = std::thread([this, timeout_ms]() {
            std::unique_lock<std::mutex> lock(mu);
            if (!cv.wait_for(lock, std::chrono::milliseconds(timeout_ms),
                             [this]() { return finished; })) {
              std::lock_guard<std::mutex> tlock(core->termination_mu);
              local_timeout.store(true, std::memory_order_release);
              core->timeout_triggered.store(true, std::memory_order_release);
              isolate->TerminateExecution();
            }
          });
        } catch (...) {
          started = false;
          has_deadline = false;
        }
      }
    }
  }

  void stop_watchdog() {
    if (started) {
      {
        std::lock_guard<std::mutex> lock(mu);
        finished = true;
      }
      cv.notify_one();
      if (watchdog.joinable()) {
        watchdog.join();
      }
      started = false;
    }
  }

  bool any_ancestor_timed_out() const {
    for (EvalGuard *g = prev_guard; g != nullptr; g = g->prev_guard) {
      if (g->core == core && g->local_timeout.load(std::memory_order_acquire)) {
        return true;
      }
    }
    return false;
  }

  ~EvalGuard() {
    stop_watchdog();
    g_current_eval_guard = prev_guard;
    const int32_t prev_depth =
        core->eval_depth.fetch_sub(1, std::memory_order_acq_rel);
    if (prev_depth == 1) {
      bool was_oom = false;
      {
        std::lock_guard<std::mutex> tlock(core->termination_mu);
        was_oom =
            core->oom_triggered.exchange(false, std::memory_order_acq_rel);
        const bool was_term =
            core->terminate_requested.exchange(false, std::memory_order_acq_rel);
        core->timeout_triggered.store(false, std::memory_order_release);
        if (was_term || was_oom ||
            local_timeout.load(std::memory_order_acquire) ||
            isolate->IsExecutionTerminating()) {
          isolate->CancelTerminateExecution();
        }
      }
      if (was_oom) {
        isolate->LowMemoryNotification();
      }
    } else if (local_timeout.load(std::memory_order_acquire)) {
      std::lock_guard<std::mutex> tlock(core->termination_mu);
      if (!any_ancestor_timed_out() &&
          !core->terminate_requested.load(std::memory_order_acquire) &&
          !core->oom_triggered.load(std::memory_order_acquire)) {
        // M2 + N3 fix: Under termination_mu, clear inner timeout without racing
        // against an outer watchdog or cross-thread terminate_execution().
        core->timeout_triggered.store(false, std::memory_order_release);
        isolate->CancelTerminateExecution();
      }
    }
  }

  EvalGuard(const EvalGuard &) = delete;
  EvalGuard &operator=(const EvalGuard &) = delete;
};

struct MbtIsolateHandle {
  MbtIsolateCore *core;
  bool is_owner;
  bool released;
};

struct MbtContextHandle {
  MbtContextCore *ctx_core;
  bool is_owner;
  bool released;
};

struct MbtValueHandle {
  MbtIsolateCore *core;
  v8::Global<v8::Value> *global_val;
  int32_t type_tag;
  bool released;
};

struct MbtBufferHandle {
  MbtIsolateCore *core;
  std::shared_ptr<v8::BackingStore> *backing_store;
  size_t byte_offset;
  size_t byte_length;
  bool released;
};

void mbt_isolate_finalizer(void *ptr);
void mbt_context_finalizer(void *ptr);
void mbt_value_finalizer(void *ptr);
void mbt_buffer_finalizer(void *ptr);

inline MbtIsolateCore *retain_isolate_core_from_handle(MbtIsolateHandle *h) {
  if (h == nullptr) {
    return nullptr;
  }
  std::lock_guard<std::mutex> lock(isolate_handle_lock(h));
  if (h->released || h->core == nullptr) {
    return nullptr;
  }
  h->core->retain();
  return h->core;
}

inline bool is_terminated_or_requested(
    MbtIsolateCore *core,
    v8::Isolate *isolate,
    v8::TryCatch &try_catch) {
  return try_catch.HasTerminated() || isolate->IsExecutionTerminating() ||
         (core != nullptr &&
          (core->terminate_requested.load(std::memory_order_acquire) ||
           core->oom_triggered.load(std::memory_order_acquire) ||
           core->timeout_triggered.load(std::memory_order_acquire)));
}

inline mbt_v8_status_t write_termination_error(
    MbtIsolateCore *core,
    moonbit_bytes_t *out_err) {
  if (core != nullptr && core->oom_triggered.load(std::memory_order_acquire)) {
    write_error_frame(out_err, -1, -1, "JavaScript heap out of memory", "");
    return MBT_V8_ERR_OUT_OF_MEMORY;
  }
  if (core != nullptr &&
      core->timeout_triggered.load(std::memory_order_acquire)) {
    write_error_frame(out_err, -1, -1, "JavaScript execution timed out", "");
    return MBT_V8_ERR_TERMINATED;
  }
  write_error_frame(out_err, -1, -1, "JavaScript execution terminated", "");
  return MBT_V8_ERR_TERMINATED;
}

inline mbt_v8_status_t write_try_catch_error(
    MbtIsolateCore *core,
    v8::Isolate *isolate,
    v8::Local<v8::Context> context,
    v8::TryCatch &try_catch,
    mbt_v8_status_t default_status,
    moonbit_bytes_t *out_err) {
  if (is_terminated_or_requested(core, isolate, try_catch)) {
    return write_termination_error(core, out_err);
  }

  int32_t line = -1;
  int32_t column = -1;
  std::string msg_text;
  std::string stack_text;

  v8::Local<v8::Message> msg = try_catch.Message();
  if (!msg.IsEmpty()) {
    line = msg->GetLineNumber(context).FromMaybe(-1);
    int start_col = msg->GetStartColumn(context).FromMaybe(-1);
    if (start_col >= 0) {
      column = start_col + 1;  // 1-based column matching V8 stack frames
    }
    msg_text = v8_value_to_std_string(isolate, msg->Get());
  }

  v8::Local<v8::Value> exception = try_catch.Exception();
  if (msg_text.empty() && !exception.IsEmpty()) {
    msg_text = v8_value_to_std_string(isolate, exception);
  }
  if (is_terminated_or_requested(core, isolate, try_catch)) {
    return write_termination_error(core, out_err);
  }
  if (msg_text.empty()) {
    msg_text = "Unknown V8 error";
  }

  v8::Local<v8::Value> stack_val;
  if (try_catch.StackTrace(context).ToLocal(&stack_val) && !stack_val.IsEmpty()) {
    stack_text = v8_value_to_std_string(isolate, stack_val);
  }
  if (is_terminated_or_requested(core, isolate, try_catch)) {
    return write_termination_error(core, out_err);
  }

  mbt_v8_status_t status = default_status;
  if (default_status == MBT_V8_ERR_RUNTIME &&
      is_syntax_error_exception(isolate, context, exception, msg_text)) {
    status = MBT_V8_ERR_SYNTAX;
  }
  if (is_terminated_or_requested(core, isolate, try_catch)) {
    return write_termination_error(core, out_err);
  }

  write_error_frame(out_err, line, column, msg_text, stack_text);
  return status;
}

// L4 fix: Only read `.stack` on genuine native Error objects (never invoke
// malicious user getters on rejected arbitrary objects).
inline mbt_v8_status_t write_exception_value_error(
    MbtIsolateCore *core,
    v8::Isolate *isolate,
    v8::Local<v8::Context> context,
    v8::TryCatch &try_catch,
    v8::Local<v8::Value> exception,
    moonbit_bytes_t *out_err) {
  int32_t line = -1;
  int32_t column = -1;
  std::string msg_text;
  std::string stack_text;

  v8::Local<v8::Message> msg = v8::Exception::CreateMessage(isolate, exception);
  if (!msg.IsEmpty()) {
    line = msg->GetLineNumber(context).FromMaybe(-1);
    int start_col = msg->GetStartColumn(context).FromMaybe(-1);
    if (start_col >= 0) {
      column = start_col + 1;
    }
    msg_text = v8_value_to_std_string(isolate, msg->Get());
  }

  if (!exception.IsEmpty() && exception->IsNativeError() && exception->IsObject()) {
    v8::Local<v8::Object> obj = exception.As<v8::Object>();
    v8::Local<v8::Value> stack_val;
    if (obj->GetRealNamedProperty(
               context, v8::String::NewFromUtf8Literal(isolate, "stack"))
            .ToLocal(&stack_val) &&
        !stack_val.IsEmpty() && stack_val->IsString()) {
      stack_text = v8_value_to_std_string(isolate, stack_val);
    }
  }
  if (msg_text.empty()) {
    msg_text = v8_value_to_std_string(isolate, exception);
  }
  if (is_terminated_or_requested(core, isolate, try_catch)) {
    return write_termination_error(core, out_err);
  }
  if (msg_text.empty()) {
    msg_text = "Unhandled module exception";
  }
  write_error_frame(out_err, line, column, msg_text, stack_text);
  return MBT_V8_ERR_RUNTIME;
}

inline bool validate_context_handle(
    void *context_handle,
    MbtContextCore **out_ctx_core,
    moonbit_bytes_t *out_err) {
  auto *ctx_h = static_cast<MbtContextHandle *>(context_handle);
  if (ctx_h == nullptr || ctx_h->released || ctx_h->ctx_core == nullptr ||
      ctx_h->ctx_core->disposed.load(std::memory_order_acquire) ||
      ctx_h->ctx_core->global_ctx.IsEmpty()) {
    write_error_frame(out_err, -1, -1, "Context has been disposed", "");
    return false;
  }
  MbtIsolateCore *iso_core = ctx_h->ctx_core->iso_core;
  if (iso_core == nullptr || iso_core->disposed.load(std::memory_order_acquire)) {
    write_error_frame(out_err, -1, -1, "Isolate has been disposed", "");
    return false;
  }
  *out_ctx_core = ctx_h->ctx_core;
  return true;
}

inline bool validate_context_and_value(
    void *context_handle,
    void *value_handle,
    MbtContextCore **out_ctx_core,
    MbtValueHandle **out_val_h,
    moonbit_bytes_t *out_err,
    mbt_v8_status_t *out_status) {
  MbtContextCore *ctx_core = nullptr;
  if (!validate_context_handle(context_handle, &ctx_core, out_err)) {
    *out_status = MBT_V8_ERR_ISOLATE_DISPOSED;
    return false;
  }

  auto *val_h = static_cast<MbtValueHandle *>(value_handle);
  if (val_h == nullptr || val_h->released || val_h->core == nullptr ||
      val_h->global_val == nullptr || val_h->global_val->IsEmpty()) {
    write_error_frame(out_err, -1, -1, "V8Value has been disposed", "");
    *out_status = MBT_V8_ERR_ISOLATE_DISPOSED;
    return false;
  }
  if (val_h->core != ctx_core->iso_core) {
    write_error_frame(out_err, -1, -1,
                      "V8Value belongs to a different Isolate", "");
    *out_status = MBT_V8_ERR_INVALID_ARG;
    return false;
  }

  *out_ctx_core = ctx_core;
  *out_val_h = val_h;
  return true;
}

inline MbtValueHandle *make_value_handle(
    MbtIsolateCore *core,
    v8::Global<v8::Value> *global_val,
    int32_t type_tag) {
  core->retain();
  g_live_values.fetch_add(1, std::memory_order_relaxed);
  auto *val_h = static_cast<MbtValueHandle *>(
      moonbit_make_external_object(mbt_value_finalizer, sizeof(MbtValueHandle)));
  val_h->core = core;
  val_h->global_val = global_val;
  val_h->type_tag = type_tag;
  val_h->released = false;
  return val_h;
}

inline MbtContextCore *lookup_and_retain_context(
    MbtIsolateCore *iso_core,
    int32_t context_id) {
  if (iso_core == nullptr) {
    return nullptr;
  }
  std::lock_guard<std::mutex> lock(iso_core->contexts_mu);
  auto it = iso_core->contexts.find(context_id);
  if (it == iso_core->contexts.end() || it->second == nullptr) {
    return nullptr;
  }
  if (it->second->disposed.load(std::memory_order_acquire)) {
    return nullptr;
  }
  if (!it->second->try_retain()) {
    return nullptr;
  }
  return it->second;
}

}  // namespace mbt_v8
