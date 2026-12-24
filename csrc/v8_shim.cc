#include <atomic>
#include <climits>
#include <cstdint>
#include <cstring>
#include <deque>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

#include "libplatform/libplatform.h"
#include "v8.h"

#include "v8_shim.h"

namespace {

std::once_flag g_v8_init_flag;
std::unique_ptr<v8::Platform> g_v8_platform;
std::atomic<mbt_v8_host_dispatch_fn> g_host_dispatcher{nullptr};
std::atomic<mbt_v8_isolate_cleanup_fn> g_isolate_cleanup{nullptr};
std::atomic<mbt_v8_context_cleanup_fn> g_context_cleanup{nullptr};
std::atomic<mbt_v8_esm_resolve_fn> g_esm_resolver{nullptr};

// Self-verifying envelope for V8 Heap Snapshots so corrupted/wrong-version
// snapshots raise InvalidArgument instead of triggering V8 FATAL CHECK abort.
constexpr char kSnapshotMagic[8] = {'M', 'B', 'T', 'V', '8', 'S', 'N', 'P'};

uint64_t fnv1a_64(const uint8_t *data, size_t len) {
  uint64_t h = 14695981039346656037ULL;
  for (size_t i = 0; i < len; ++i) {
    h ^= static_cast<uint64_t>(data[i]);
    h *= 1099511628211ULL;
  }
  return h;
}

void write_u64_le(uint8_t *dst, uint64_t val) {
  for (int i = 0; i < 8; ++i) {
    dst[i] = static_cast<uint8_t>((val >> (i * 8)) & 0xFFu);
  }
}

uint64_t read_u64_le_ptr(const uint8_t *src) {
  uint64_t v = 0;
  for (int i = 0; i < 8; ++i) {
    v |= static_cast<uint64_t>(src[i]) << (i * 8);
  }
  return v;
}
std::atomic<int32_t> g_live_isolates{0};
std::atomic<int32_t> g_live_contexts{0};
std::atomic<int32_t> g_live_values{0};
std::atomic<int32_t> g_live_buffers{0};

uint32_t read_u32_le_ptr(const uint8_t *src) {
  return static_cast<uint32_t>(src[0]) |
         (static_cast<uint32_t>(src[1]) << 8) |
         (static_cast<uint32_t>(src[2]) << 16) |
         (static_cast<uint32_t>(src[3]) << 24);
}

moonbit_bytes_t make_bytes_from_ptr(const char *data, size_t len) {
  moonbit_bytes_t out = moonbit_make_bytes(static_cast<int32_t>(len), 0);
  if (len > 0 && data != nullptr) {
    std::memcpy(out, data, len);
  }
  return out;
}

moonbit_bytes_t make_bytes_from_cstr(const char *str) {
  if (str == nullptr) {
    return moonbit_make_bytes(0, 0);
  }
  return make_bytes_from_ptr(str, std::strlen(str));
}

void write_u32_le(uint8_t *dst, uint32_t val) {
  dst[0] = static_cast<uint8_t>(val & 0xFFu);
  dst[1] = static_cast<uint8_t>((val >> 8) & 0xFFu);
  dst[2] = static_cast<uint8_t>((val >> 16) & 0xFFu);
  dst[3] = static_cast<uint8_t>((val >> 24) & 0xFFu);
}

void replace_bytes_ref(moonbit_bytes_t *out_ref, moonbit_bytes_t next_bytes) {
  if (out_ref == nullptr) {
    moonbit_decref(next_bytes);
    return;
  }
  if (*out_ref != nullptr) {
    moonbit_decref(*out_ref);
  }
  *out_ref = next_bytes;
}

void replace_string_ref(moonbit_string_t *out_ref, moonbit_string_t next_str) {
  if (out_ref == nullptr) {
    moonbit_decref(next_str);
    return;
  }
  if (*out_ref != nullptr) {
    moonbit_decref(*out_ref);
  }
  *out_ref = next_str;
}

moonbit_string_t make_moonbit_string_from_v8(
    v8::Isolate *isolate,
    v8::Local<v8::String> str) {
  const int len = str.IsEmpty() ? 0 : str->Length();
  moonbit_string_t out = moonbit_make_string_raw(len);
  if (len > 0) {
    str->Write(isolate, out, 0, len, v8::String::NO_NULL_TERMINATION);
  }
  return out;
}

v8::MaybeLocal<v8::String> make_v8_string_from_moonbit(
    v8::Isolate *isolate,
    moonbit_string_t str) {
  const int32_t len = str != nullptr ? Moonbit_array_length(str) : 0;
  if (len <= 0) {
    return v8::String::Empty(isolate);
  }
  return v8::String::NewFromTwoByte(
      isolate, str, v8::NewStringType::kNormal, len);
}

void replace_obj_ref(void **out_ref, void *next_obj) {
  if (out_ref == nullptr) {
    moonbit_decref(next_obj);
    return;
  }
  if (*out_ref != nullptr) {
    moonbit_decref(*out_ref);
  }
  *out_ref = next_obj;
}

// Binary error frame layout (docs/spec/c-abi-contract.md):
// [line: int32 LE (4B)][column: int32 LE (4B)]
// [msg_len: uint32 LE (4B)][msg_utf8: msg_len B]
// [stack_len: uint32 LE (4B)][stack_utf8: stack_len B]
void write_error_frame(
    moonbit_bytes_t *out_err,
    int32_t line,
    int32_t column,
    const std::string &msg,
    const std::string &stack) {
  const uint32_t msg_len = static_cast<uint32_t>(msg.size());
  const uint32_t stack_len = static_cast<uint32_t>(stack.size());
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

std::string v8_value_to_std_string(v8::Isolate *isolate, v8::Local<v8::Value> val) {
  if (val.IsEmpty()) {
    return "";
  }
  v8::String::Utf8Value utf8(isolate, val);
  if (*utf8 == nullptr) {
    return "";
  }
  return std::string(*utf8, static_cast<size_t>(utf8.length()));
}

bool is_syntax_error_exception(
    v8::Isolate *isolate,
    v8::Local<v8::Context> context,
    v8::Local<v8::Value> exception,
    const std::string &message) {
  if (!exception.IsEmpty() && exception->IsObject()) {
    v8::Local<v8::Object> obj = exception.As<v8::Object>();
    v8::Local<v8::String> name_key =
        v8::String::NewFromUtf8Literal(isolate, "name");
    v8::Local<v8::Value> name_val;
    if (obj->Get(context, name_key).ToLocal(&name_val) && name_val->IsString()) {
      if (v8_value_to_std_string(isolate, name_val) == "SyntaxError") {
        return true;
      }
    }
  }
  return message.rfind("SyntaxError:", 0) == 0 ||
         message.rfind("Uncaught SyntaxError:", 0) == 0;
}

mbt_v8_status_t write_try_catch_error(
    v8::Isolate *isolate,
    v8::Local<v8::Context> context,
    v8::TryCatch &try_catch,
    mbt_v8_status_t default_status,
    moonbit_bytes_t *out_err) {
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
  if (msg_text.empty()) {
    msg_text = "Unknown V8 error";
  }

  v8::Local<v8::Value> stack_val;
  if (try_catch.StackTrace(context).ToLocal(&stack_val) && !stack_val.IsEmpty()) {
    stack_text = v8_value_to_std_string(isolate, stack_val);
  }

  mbt_v8_status_t status = default_status;
  if (default_status == MBT_V8_ERR_RUNTIME &&
      is_syntax_error_exception(isolate, context, exception, msg_text)) {
    status = MBT_V8_ERR_SYNTAX;
  }

  write_error_frame(out_err, line, column, msg_text, stack_text);
  return status;
}

int32_t classify_v8_value(v8::Local<v8::Value> val) {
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

struct MbtIsolateCore {
  v8::Isolate *isolate = nullptr;
  v8::ArrayBuffer::Allocator *allocator = nullptr;
  std::vector<char> snapshot_storage;
  v8::StartupData snapshot_blob{nullptr, 0};
  std::atomic<int32_t> ref_count{1};
  std::atomic<bool> disposed{false};
  int32_t isolate_id = 0;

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
      g_live_isolates.fetch_sub(1, std::memory_order_relaxed);
      delete this;
    }
  }
};

struct CorePin {
  MbtIsolateCore *core;
  explicit CorePin(MbtIsolateCore *c) : core(c) {
    if (core != nullptr) {
      core->retain();
    }
  }
  ~CorePin() {
    if (core != nullptr) {
      core->release();
    }
  }
  CorePin(const CorePin &) = delete;
  CorePin &operator=(const CorePin &) = delete;
};

struct MbtIsolateHandle {
  MbtIsolateCore *core;
  bool released;
};

struct MbtContextHandle {
  MbtIsolateCore *core;
  v8::Global<v8::Context> *global_ctx;
  int32_t context_id;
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

void mbt_isolate_finalizer(void *ptr) {
  mbt_v8_isolate_dispose(ptr);
}

void mbt_context_finalizer(void *ptr) {
  mbt_v8_context_dispose(ptr);
}

void mbt_value_finalizer(void *ptr) {
  mbt_v8_value_dispose(ptr);
}

void mbt_buffer_finalizer(void *ptr) {
  mbt_v8_buffer_dispose(ptr);
}

size_t effective_buffer_length(const MbtBufferHandle *buf_h) {
  if (buf_h == nullptr || buf_h->released || buf_h->backing_store == nullptr ||
      !(*buf_h->backing_store)) {
    return 0u;
  }
  const size_t store_len = (*buf_h->backing_store)->ByteLength();
  if (buf_h->byte_offset >= store_len) {
    return 0u;
  }
  const size_t avail = store_len - buf_h->byte_offset;
  return buf_h->byte_length < avail ? buf_h->byte_length : avail;
}

bool validate_context_and_value(
    void *context_handle,
    void *value_handle,
    MbtContextHandle **out_ctx_h,
    MbtValueHandle **out_val_h,
    moonbit_bytes_t *out_err,
    mbt_v8_status_t *out_status) {
  auto *ctx_h = static_cast<MbtContextHandle *>(context_handle);
  if (ctx_h == nullptr || ctx_h->released || ctx_h->core == nullptr ||
      ctx_h->global_ctx == nullptr || ctx_h->global_ctx->IsEmpty()) {
    write_error_frame(out_err, -1, -1, "Context has been disposed", "");
    *out_status = MBT_V8_ERR_ISOLATE_DISPOSED;
    return false;
  }
  if (ctx_h->core->disposed.load(std::memory_order_acquire)) {
    write_error_frame(out_err, -1, -1, "Isolate has been disposed", "");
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
  if (val_h->core != ctx_h->core) {
    write_error_frame(out_err, -1, -1,
                      "V8Value belongs to a different Isolate", "");
    *out_status = MBT_V8_ERR_INVALID_ARG;
    return false;
  }

  *out_ctx_h = ctx_h;
  *out_val_h = val_h;
  return true;
}

// V8 host function callback trampoline (Slot Table + FuncRef).
// Args frame: [argc: uint32 LE] followed by argc * ([len: uint32 LE][utf8 bytes])
// Reply frame: [0x00][utf8 result] for Ok, [0x01][utf8 error message] for Err
void v8_host_callback_trampoline(
    const v8::FunctionCallbackInfo<v8::Value> &info) {
  v8::Isolate *isolate = info.GetIsolate();
  v8::HandleScope handle_scope(isolate);
  v8::Local<v8::Context> context = isolate->GetCurrentContext();

  auto *core = static_cast<MbtIsolateCore *>(isolate->GetData(0));
  if (core == nullptr || core->disposed.load(std::memory_order_acquire)) {
    isolate->ThrowException(v8::Exception::Error(
        v8::String::NewFromUtf8Literal(isolate, "Isolate has been disposed")));
    return;
  }

  mbt_v8_host_dispatch_fn dispatcher =
      g_host_dispatcher.load(std::memory_order_acquire);
  if (dispatcher == nullptr) {
    isolate->ThrowException(v8::Exception::Error(
        v8::String::NewFromUtf8Literal(isolate, "Host dispatcher not initialized")));
    return;
  }

  // info.Data() packs (int64_t(context_id) << 32) | uint32_t(slot_id) in a BigInt
  int32_t context_id = -1;
  int32_t slot_id = -1;
  if (info.Data()->IsBigInt()) {
    bool lossless = false;
    const uint64_t packed = info.Data().As<v8::BigInt>()->Uint64Value(&lossless);
    context_id = static_cast<int32_t>(packed >> 32);
    slot_id = static_cast<int32_t>(packed & 0xFFFFFFFFULL);
  }
  const int argc = info.Length();

  std::vector<std::string> encoded_args;
  encoded_args.reserve(static_cast<size_t>(argc));
  size_t total_len = 4u;  // argc uint32 LE
  for (int i = 0; i < argc; ++i) {
    v8::Local<v8::String> arg_str;
    if (!info[i]->ToString(context).ToLocal(&arg_str)) {
      // JS exception already scheduled by ToString()
      return;
    }
    v8::String::Utf8Value utf8(isolate, arg_str);
    const char *raw = *utf8 != nullptr ? *utf8 : "";
    const size_t len = utf8.length() >= 0 ? static_cast<size_t>(utf8.length()) : 0u;
    encoded_args.emplace_back(raw, len);
    total_len += 4u + len;
  }

  moonbit_bytes_t args_bytes =
      moonbit_make_bytes(static_cast<int32_t>(total_len), 0);
  write_u32_le(args_bytes, static_cast<uint32_t>(argc));
  size_t cursor = 4u;
  for (const std::string &s : encoded_args) {
    write_u32_le(args_bytes + cursor, static_cast<uint32_t>(s.size()));
    cursor += 4u;
    if (!s.empty()) {
      std::memcpy(args_bytes + cursor, s.data(), s.size());
      cursor += s.size();
    }
  }

  // MoonBit's native calling convention borrows function parameters (caller owns
  // args_bytes and must decref after return). Reply is returned with RC=1 (owned by C++).
  moonbit_bytes_t reply = dispatcher(context_id, slot_id, args_bytes);
  moonbit_decref(args_bytes);
  if (reply == nullptr) {
    isolate->ThrowException(v8::Exception::Error(
        v8::String::NewFromUtf8Literal(isolate, "Host callback returned null")));
    return;
  }

  const int32_t reply_len = Moonbit_array_length(reply);
  const uint8_t tag = reply_len > 0 ? reply[0] : 1u;
  std::string payload;
  if (reply_len > 1) {
    payload.assign(reinterpret_cast<const char *>(reply + 1),
                   static_cast<size_t>(reply_len - 1));
  }
  moonbit_decref(reply);

  v8::Local<v8::String> payload_str;
  if (!v8::String::NewFromUtf8(
           isolate, payload.data(), v8::NewStringType::kNormal,
           static_cast<int>(payload.size()))
           .ToLocal(&payload_str)) {
    isolate->ThrowException(v8::Exception::Error(
        v8::String::NewFromUtf8Literal(isolate, "Failed to decode host reply")));
    return;
  }

  if (tag == 0u) {
    info.GetReturnValue().Set(payload_str);
  } else {
    isolate->ThrowException(v8::Exception::Error(payload_str));
  }
}

struct EsmEvalState {
  std::unordered_map<std::string, v8::Global<v8::Module>> modules;
  // Multimap keyed by Module::GetIdentityHash() with exact Global<Module>* check
  // to eliminate 31-bit identity hash collisions.
  std::unordered_multimap<int, std::pair<const v8::Global<v8::Module> *, std::string>>
      hash_to_specifier;
  // Keyed by "referrer\0requested" -> resolved_id
  std::unordered_map<std::string, std::string> resolved_edges;

  void reset_all() {
    for (auto &kv : modules) {
      kv.second.Reset();
    }
    modules.clear();
    hash_to_specifier.clear();
    resolved_edges.clear();
  }
};

thread_local EsmEvalState *g_active_esm_state = nullptr;

struct EsmStateGuard {
  EsmEvalState *prev;
  EsmEvalState *curr;
  explicit EsmStateGuard(EsmEvalState *state)
      : prev(g_active_esm_state), curr(state) {
    g_active_esm_state = state;
  }
  ~EsmStateGuard() {
    if (curr != nullptr) {
      curr->reset_all();
    }
    g_active_esm_state = prev;
  }
};

std::string make_edge_key(const std::string &referrer,
                          const std::string &requested) {
  std::string key;
  key.reserve(referrer.size() + 1 + requested.size());
  key.append(referrer);
  key.push_back('\0');
  key.append(requested);
  return key;
}

v8::MaybeLocal<v8::Module> v8_esm_resolve_callback(
    v8::Local<v8::Context> context,
    v8::Local<v8::String> specifier,
    v8::Local<v8::FixedArray> /*import_attributes*/,
    v8::Local<v8::Module> referrer) {
  v8::Isolate *isolate = context->GetIsolate();
  EsmEvalState *state = g_active_esm_state;
  if (state == nullptr) {
    isolate->ThrowException(v8::Exception::Error(
        v8::String::NewFromUtf8Literal(isolate, "No active ESM evaluation state")));
    return v8::MaybeLocal<v8::Module>();
  }
  const std::string req_spec = v8_value_to_std_string(isolate, specifier);
  std::string ref_spec;
  auto range = state->hash_to_specifier.equal_range(referrer->GetIdentityHash());
  for (auto it = range.first; it != range.second; ++it) {
    if (it->second.first != nullptr &&
        !it->second.first->IsEmpty() &&
        it->second.first->Get(isolate) == referrer) {
      ref_spec = it->second.second;
      break;
    }
  }
  auto edge_it = state->resolved_edges.find(make_edge_key(ref_spec, req_spec));
  if (edge_it == state->resolved_edges.end()) {
    std::string msg = "Unresolved module specifier: " + req_spec;
    v8::Local<v8::String> msg_str;
    if (v8::String::NewFromUtf8(isolate, msg.data(), v8::NewStringType::kNormal,
                                static_cast<int>(msg.size()))
            .ToLocal(&msg_str)) {
      isolate->ThrowException(v8::Exception::Error(msg_str));
    }
    return v8::MaybeLocal<v8::Module>();
  }
  auto mod_it = state->modules.find(edge_it->second);
  if (mod_it == state->modules.end() || mod_it->second.IsEmpty()) {
    isolate->ThrowException(v8::Exception::Error(
        v8::String::NewFromUtf8Literal(isolate, "Module missing from cache")));
    return v8::MaybeLocal<v8::Module>();
  }
  return mod_it->second.Get(isolate);
}

void write_exception_value_error(
    v8::Isolate *isolate,
    v8::Local<v8::Context> context,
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

  if (!exception.IsEmpty() && exception->IsObject()) {
    v8::Local<v8::Object> obj = exception.As<v8::Object>();
    v8::Local<v8::Value> stack_val;
    if (obj->Get(context, v8::String::NewFromUtf8Literal(isolate, "stack"))
            .ToLocal(&stack_val) &&
        !stack_val.IsEmpty() && stack_val->IsString()) {
      stack_text = v8_value_to_std_string(isolate, stack_val);
    }
  }
  if (msg_text.empty()) {
    msg_text = v8_value_to_std_string(isolate, exception);
  }
  if (msg_text.empty()) {
    msg_text = "Unhandled module exception";
  }
  write_error_frame(out_err, line, column, msg_text, stack_text);
}

}  // namespace

extern "C" {

MOONBIT_FFI_EXPORT
moonbit_bytes_t mbt_v8_version(void) {
  return make_bytes_from_cstr(v8::V8::GetVersion());
}

MOONBIT_FFI_EXPORT
void mbt_v8_platform_init(void) {
  std::call_once(g_v8_init_flag, []() {
    g_v8_platform = v8::platform::NewDefaultPlatform();
    v8::V8::InitializePlatform(g_v8_platform.get());
    v8::V8::Initialize();
  });
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_abi_probe(void) {
  mbt_v8_platform_init();

  v8::Isolate::CreateParams create_params;
  create_params.array_buffer_allocator =
      v8::ArrayBuffer::Allocator::NewDefaultAllocator();
  v8::Isolate *isolate = v8::Isolate::New(create_params);
  if (isolate == nullptr) {
    delete create_params.array_buffer_allocator;
    return MBT_V8_ERR_INTERNAL;
  }

  int32_t status = MBT_V8_ERR_INTERNAL;
  {
    v8::Locker locker(isolate);
    v8::Isolate::Scope isolate_scope(isolate);
    v8::HandleScope handle_scope(isolate);
    v8::Local<v8::Context> context = v8::Context::New(isolate);
    v8::Context::Scope context_scope(context);
    v8::TryCatch try_catch(isolate);

    v8::Local<v8::String> source =
        v8::String::NewFromUtf8Literal(isolate, "1 + 2");
    v8::Local<v8::Script> script;
    if (v8::Script::Compile(context, source).ToLocal(&script)) {
      v8::Local<v8::Value> result;
      if (script->Run(context).ToLocal(&result) && !try_catch.HasCaught()) {
        int32_t value = 0;
        if (result->Int32Value(context).To(&value) && value == 3) {
          status = MBT_V8_OK;
        }
      }
    }
  }

  isolate->Dispose();
  delete create_params.array_buffer_allocator;
  return status;
}

MOONBIT_FFI_EXPORT
void *mbt_v8_isolate_placeholder(void) {
  auto *h = static_cast<MbtIsolateHandle *>(
      moonbit_make_external_object(mbt_isolate_finalizer, sizeof(MbtIsolateHandle)));
  h->core = nullptr;
  h->released = true;
  return h;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_isolate_new(
    int32_t isolate_id,
    moonbit_bytes_t snapshot_or_empty,
    void **out_isolate,
    moonbit_bytes_t *out_err) {
  mbt_v8_platform_init();

  auto *core = new MbtIsolateCore();
  core->isolate_id = isolate_id;
  core->allocator = v8::ArrayBuffer::Allocator::NewDefaultAllocator();

  v8::Isolate::CreateParams create_params;
  create_params.array_buffer_allocator = core->allocator;

  const int32_t snap_len =
      snapshot_or_empty != nullptr ? Moonbit_array_length(snapshot_or_empty) : 0;
  if (snap_len > 0) {
    // Verify self-authenticating snapshot envelope:
    // [magic: 8B][ver_len: u32 LE][ver: ver_len B][blob_len: u32 LE][fnv64: 8B][raw_blob]
    const uint8_t *raw = snapshot_or_empty;
    bool valid = false;
    size_t blob_offset = 0u;
    size_t blob_size = 0u;
    if (snap_len >= 24 && std::memcmp(raw, kSnapshotMagic, 8) == 0) {
      const uint32_t ver_len = read_u32_le_ptr(raw + 8);
      if (ver_len <= static_cast<uint32_t>(snap_len - 24)) {
        const std::string snap_ver(reinterpret_cast<const char *>(raw + 12), ver_len);
        const char *cur_ver = v8::V8::GetVersion();
        const size_t blen_off = 12u + ver_len;
        const uint32_t blen = read_u32_le_ptr(raw + blen_off);
        const uint64_t expected_hash = read_u64_le_ptr(raw + blen_off + 4u);
        blob_offset = blen_off + 12u;
        blob_size = static_cast<size_t>(blen);
        if (cur_ver != nullptr && snap_ver == cur_ver &&
            blob_size > 0 &&
            blob_offset + blob_size == static_cast<size_t>(snap_len) &&
            fnv1a_64(raw + blob_offset, blob_size) == expected_hash) {
          valid = true;
        }
      }
    }
    if (!valid) {
      delete core->allocator;
      core->allocator = nullptr;
      delete core;
      write_error_frame(
          out_err, -1, -1,
          "Invalid, corrupted, or version-mismatched V8 heap snapshot", "");
      return MBT_V8_ERR_INVALID_ARG;
    }
    core->snapshot_storage.resize(blob_size);
    std::memcpy(core->snapshot_storage.data(), raw + blob_offset, blob_size);
    core->snapshot_blob.data = core->snapshot_storage.data();
    core->snapshot_blob.raw_size = static_cast<int>(blob_size);
    create_params.snapshot_blob = &core->snapshot_blob;
  }

  v8::Isolate *isolate = v8::Isolate::New(create_params);
  if (isolate == nullptr) {
    delete core->allocator;
    core->allocator = nullptr;
    delete core;
    write_error_frame(out_err, -1, -1, "Failed to create V8 Isolate", "");
    return MBT_V8_ERR_INTERNAL;
  }
  core->isolate = isolate;
  isolate->SetData(0, core);
  g_live_isolates.fetch_add(1, std::memory_order_relaxed);

  auto *h = static_cast<MbtIsolateHandle *>(
      moonbit_make_external_object(mbt_isolate_finalizer, sizeof(MbtIsolateHandle)));
  h->core = core;
  h->released = false;
  replace_obj_ref(out_isolate, h);
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
void mbt_v8_isolate_dispose(void *isolate_handle) {
  auto *h = static_cast<MbtIsolateHandle *>(isolate_handle);
  if (h == nullptr || h->released) {
    return;
  }
  h->released = true;
  MbtIsolateCore *core = h->core;
  h->core = nullptr;
  if (core != nullptr) {
    const int32_t isolate_id = core->isolate_id;
    core->disposed.store(true, std::memory_order_release);
    mbt_v8_isolate_cleanup_fn cleanup =
        g_isolate_cleanup.load(std::memory_order_acquire);
    if (cleanup != nullptr) {
      cleanup(isolate_id);
    }
    core->release();
  }
}

MOONBIT_FFI_EXPORT
void *mbt_v8_context_placeholder(void) {
  auto *h = static_cast<MbtContextHandle *>(
      moonbit_make_external_object(mbt_context_finalizer, sizeof(MbtContextHandle)));
  h->core = nullptr;
  h->global_ctx = nullptr;
  h->context_id = 0;
  h->released = true;
  return h;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_new(
    void *isolate_handle,
    int32_t context_id,
    void **out_context,
    moonbit_bytes_t *out_err) {
  auto *iso_h = static_cast<MbtIsolateHandle *>(isolate_handle);
  if (iso_h == nullptr || iso_h->released || iso_h->core == nullptr ||
      iso_h->core->disposed.load(std::memory_order_acquire)) {
    write_error_frame(out_err, -1, -1, "Isolate has been disposed", "");
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }

  MbtIsolateCore *core = iso_h->core;
  CorePin core_pin(core);
  v8::Isolate *isolate = core->isolate;

  v8::Global<v8::Context> *global_ctx = nullptr;
  {
    v8::Locker locker(isolate);
    v8::Isolate::Scope isolate_scope(isolate);
    v8::HandleScope handle_scope(isolate);
    v8::TryCatch try_catch(isolate);

    v8::Local<v8::Context> local_ctx = v8::Context::New(isolate);
    if (local_ctx.IsEmpty() || try_catch.HasCaught()) {
      if (try_catch.HasCaught()) {
        write_error_frame(
            out_err, -1, -1,
            v8_value_to_std_string(isolate, try_catch.Exception()), "");
        return MBT_V8_ERR_RUNTIME;
      }
      write_error_frame(out_err, -1, -1, "Failed to create V8 Context", "");
      return MBT_V8_ERR_INTERNAL;
    }
    global_ctx = new v8::Global<v8::Context>(isolate, local_ctx);
  }

  core->retain();
  g_live_contexts.fetch_add(1, std::memory_order_relaxed);
  auto *ctx_h = static_cast<MbtContextHandle *>(
      moonbit_make_external_object(mbt_context_finalizer, sizeof(MbtContextHandle)));
  ctx_h->core = core;
  ctx_h->global_ctx = global_ctx;
  ctx_h->context_id = context_id;
  ctx_h->released = false;
  replace_obj_ref(out_context, ctx_h);
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
void mbt_v8_context_dispose(void *context_handle) {
  auto *ctx_h = static_cast<MbtContextHandle *>(context_handle);
  if (ctx_h == nullptr || ctx_h->released) {
    return;
  }
  ctx_h->released = true;
  const int32_t context_id = ctx_h->context_id;
  MbtIsolateCore *core = ctx_h->core;
  v8::Global<v8::Context> *global_ctx = ctx_h->global_ctx;
  ctx_h->core = nullptr;
  ctx_h->global_ctx = nullptr;
  ctx_h->context_id = 0;

  mbt_v8_context_cleanup_fn ctx_cleanup =
      g_context_cleanup.load(std::memory_order_acquire);
  if (ctx_cleanup != nullptr && context_id != 0) {
    ctx_cleanup(context_id);
  }

  if (global_ctx != nullptr) {
    if (core != nullptr && core->isolate != nullptr) {
      v8::Locker locker(core->isolate);
      global_ctx->Reset();
    }
    delete global_ctx;
    g_live_contexts.fetch_sub(1, std::memory_order_relaxed);
  }
  if (core != nullptr) {
    core->release();
  }
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_eval_utf8(
    void *context_handle,
    moonbit_bytes_t code_utf8,
    moonbit_bytes_t filename_utf8,
    moonbit_bytes_t *out_result_utf8,
    moonbit_bytes_t *out_err) {
  auto *ctx_h = static_cast<MbtContextHandle *>(context_handle);
  if (ctx_h == nullptr || ctx_h->released || ctx_h->core == nullptr ||
      ctx_h->global_ctx == nullptr || ctx_h->global_ctx->IsEmpty()) {
    write_error_frame(out_err, -1, -1, "Context has been disposed", "");
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }
  if (ctx_h->core->disposed.load(std::memory_order_acquire)) {
    write_error_frame(out_err, -1, -1, "Isolate has been disposed", "");
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }

  CorePin core_pin(ctx_h->core);
  v8::Isolate *isolate = ctx_h->core->isolate;
  v8::Locker locker(isolate);
  v8::Isolate::Scope isolate_scope(isolate);
  v8::HandleScope handle_scope(isolate);
  v8::Local<v8::Context> context = ctx_h->global_ctx->Get(isolate);
  v8::Context::Scope context_scope(context);
  v8::TryCatch try_catch(isolate);

  const int32_t code_len =
      code_utf8 != nullptr ? Moonbit_array_length(code_utf8) : 0;
  v8::Local<v8::String> source;
  if (!v8::String::NewFromUtf8(
           isolate, reinterpret_cast<const char *>(code_utf8),
           v8::NewStringType::kNormal, code_len)
           .ToLocal(&source)) {
    return write_try_catch_error(isolate, context, try_catch,
                                 MBT_V8_ERR_INVALID_ARG, out_err);
  }

  const int32_t fname_len =
      filename_utf8 != nullptr ? Moonbit_array_length(filename_utf8) : 0;
  v8::Local<v8::String> fname;
  if (!v8::String::NewFromUtf8(
           isolate, reinterpret_cast<const char *>(filename_utf8),
           v8::NewStringType::kNormal, fname_len)
           .ToLocal(&fname)) {
    return write_try_catch_error(isolate, context, try_catch,
                                 MBT_V8_ERR_INVALID_ARG, out_err);
  }

  v8::ScriptOrigin origin(fname);
  v8::Local<v8::Script> script;
  if (!v8::Script::Compile(context, source, &origin).ToLocal(&script)) {
    return write_try_catch_error(isolate, context, try_catch,
                                 MBT_V8_ERR_SYNTAX, out_err);
  }

  v8::Local<v8::Value> result;
  if (!script->Run(context).ToLocal(&result)) {
    return write_try_catch_error(isolate, context, try_catch,
                                 MBT_V8_ERR_RUNTIME, out_err);
  }

  v8::Local<v8::String> result_str;
  if (!result->ToString(context).ToLocal(&result_str)) {
    return write_try_catch_error(isolate, context, try_catch,
                                 MBT_V8_ERR_RUNTIME, out_err);
  }

  v8::String::Utf8Value utf8(isolate, result_str);
  const char *raw_str = *utf8 != nullptr ? *utf8 : "";
  const size_t raw_len =
      utf8.length() >= 0 ? static_cast<size_t>(utf8.length()) : 0u;
  replace_bytes_ref(out_result_utf8, make_bytes_from_ptr(raw_str, raw_len));
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
void mbt_v8_set_host_dispatcher(mbt_v8_host_dispatch_fn dispatcher) {
  g_host_dispatcher.store(dispatcher, std::memory_order_release);
}

MOONBIT_FFI_EXPORT
void mbt_v8_set_isolate_cleanup(mbt_v8_isolate_cleanup_fn cleanup) {
  g_isolate_cleanup.store(cleanup, std::memory_order_release);
}

MOONBIT_FFI_EXPORT
void mbt_v8_set_context_cleanup(mbt_v8_context_cleanup_fn cleanup) {
  g_context_cleanup.store(cleanup, std::memory_order_release);
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_register_fn(
    void *context_handle,
    moonbit_bytes_t name_utf8,
    int32_t slot_id,
    moonbit_bytes_t *out_err) {
  auto *ctx_h = static_cast<MbtContextHandle *>(context_handle);
  if (ctx_h == nullptr || ctx_h->released || ctx_h->core == nullptr ||
      ctx_h->global_ctx == nullptr || ctx_h->global_ctx->IsEmpty()) {
    write_error_frame(out_err, -1, -1, "Context has been disposed", "");
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }
  if (ctx_h->core->disposed.load(std::memory_order_acquire)) {
    write_error_frame(out_err, -1, -1, "Isolate has been disposed", "");
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }

  CorePin core_pin(ctx_h->core);
  v8::Isolate *isolate = ctx_h->core->isolate;
  v8::Locker locker(isolate);
  v8::Isolate::Scope isolate_scope(isolate);
  v8::HandleScope handle_scope(isolate);
  v8::Local<v8::Context> context = ctx_h->global_ctx->Get(isolate);
  v8::Context::Scope context_scope(context);
  v8::TryCatch try_catch(isolate);

  const int32_t name_len =
      name_utf8 != nullptr ? Moonbit_array_length(name_utf8) : 0;
  if (name_len <= 0) {
    write_error_frame(out_err, -1, -1, "Host function name must not be empty", "");
    return MBT_V8_ERR_INVALID_ARG;
  }

  v8::Local<v8::String> fn_name;
  if (!v8::String::NewFromUtf8(
           isolate, reinterpret_cast<const char *>(name_utf8),
           v8::NewStringType::kNormal, name_len)
           .ToLocal(&fn_name)) {
    return write_try_catch_error(isolate, context, try_catch,
                                 MBT_V8_ERR_INVALID_ARG, out_err);
  }

  const uint64_t packed =
      (static_cast<uint64_t>(static_cast<uint32_t>(ctx_h->context_id)) << 32) |
      static_cast<uint64_t>(static_cast<uint32_t>(slot_id));
  v8::Local<v8::BigInt> slot_val = v8::BigInt::NewFromUnsigned(isolate, packed);
  v8::Local<v8::FunctionTemplate> tmpl =
      v8::FunctionTemplate::New(isolate, v8_host_callback_trampoline, slot_val);
  v8::Local<v8::Function> fn;
  if (!tmpl->GetFunction(context).ToLocal(&fn)) {
    return write_try_catch_error(isolate, context, try_catch,
                                 MBT_V8_ERR_RUNTIME, out_err);
  }
  fn->SetName(fn_name);

  bool ok = false;
  if (!context->Global()->Set(context, fn_name, fn).To(&ok) || !ok) {
    return write_try_catch_error(isolate, context, try_catch,
                                 MBT_V8_ERR_RUNTIME, out_err);
  }
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
void *mbt_v8_value_placeholder(void) {
  auto *h = static_cast<MbtValueHandle *>(
      moonbit_make_external_object(mbt_value_finalizer, sizeof(MbtValueHandle)));
  h->core = nullptr;
  h->global_val = nullptr;
  h->type_tag = MBT_V8_VAL_UNDEFINED;
  h->released = true;
  return h;
}

MOONBIT_FFI_EXPORT
void mbt_v8_value_dispose(void *value_handle) {
  auto *val_h = static_cast<MbtValueHandle *>(value_handle);
  if (val_h == nullptr || val_h->released) {
    return;
  }
  val_h->released = true;
  val_h->type_tag = MBT_V8_VAL_UNDEFINED;
  MbtIsolateCore *core = val_h->core;
  v8::Global<v8::Value> *global_val = val_h->global_val;
  val_h->core = nullptr;
  val_h->global_val = nullptr;

  if (global_val != nullptr) {
    if (core != nullptr && core->isolate != nullptr) {
      v8::Locker locker(core->isolate);
      global_val->Reset();
    }
    delete global_val;
    g_live_values.fetch_sub(1, std::memory_order_relaxed);
  }
  if (core != nullptr) {
    core->release();
  }
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_type_tag(void *value_handle) {
  auto *val_h = static_cast<MbtValueHandle *>(value_handle);
  if (val_h == nullptr || val_h->released) {
    return MBT_V8_VAL_UNDEFINED;
  }
  return val_h->type_tag;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_to_json(
    void *context_handle,
    void *value_handle,
    moonbit_bytes_t *out_json_utf8,
    moonbit_bytes_t *out_err) {
  MbtContextHandle *ctx_h = nullptr;
  MbtValueHandle *val_h = nullptr;
  mbt_v8_status_t err_status = MBT_V8_OK;
  if (!validate_context_and_value(context_handle, value_handle, &ctx_h, &val_h,
                                  out_err, &err_status)) {
    return err_status;
  }

  CorePin core_pin(ctx_h->core);
  v8::Isolate *isolate = ctx_h->core->isolate;
  v8::Locker locker(isolate);
  v8::Isolate::Scope isolate_scope(isolate);
  v8::HandleScope handle_scope(isolate);
  v8::Local<v8::Context> context = ctx_h->global_ctx->Get(isolate);
  v8::Context::Scope context_scope(context);
  v8::TryCatch try_catch(isolate);

  v8::Local<v8::Value> val = val_h->global_val->Get(isolate);
  v8::Local<v8::String> json_str;
  if (!v8::JSON::Stringify(context, val).ToLocal(&json_str)) {
    if (try_catch.HasCaught()) {
      return write_try_catch_error(isolate, context, try_catch,
                                   MBT_V8_ERR_RUNTIME, out_err);
    }
    write_error_frame(out_err, -1, -1,
                      "Value cannot be serialized to JSON", "");
    return MBT_V8_ERR_INVALID_ARG;
  }

  v8::String::Utf8Value utf8(isolate, json_str);
  const char *raw = *utf8 != nullptr ? *utf8 : "";
  const size_t len = utf8.length() >= 0 ? static_cast<size_t>(utf8.length()) : 0u;
  replace_bytes_ref(out_json_utf8, make_bytes_from_ptr(raw, len));
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_to_double(
    void *context_handle,
    void *value_handle,
    double *out_double,
    moonbit_bytes_t *out_err) {
  MbtContextHandle *ctx_h = nullptr;
  MbtValueHandle *val_h = nullptr;
  mbt_v8_status_t err_status = MBT_V8_OK;
  if (!validate_context_and_value(context_handle, value_handle, &ctx_h, &val_h,
                                  out_err, &err_status)) {
    return err_status;
  }

  CorePin core_pin(ctx_h->core);
  v8::Isolate *isolate = ctx_h->core->isolate;
  v8::Locker locker(isolate);
  v8::Isolate::Scope isolate_scope(isolate);
  v8::HandleScope handle_scope(isolate);
  v8::Local<v8::Context> context = ctx_h->global_ctx->Get(isolate);
  v8::Context::Scope context_scope(context);
  v8::TryCatch try_catch(isolate);

  v8::Local<v8::Value> val = val_h->global_val->Get(isolate);
  double num = 0.0;
  if (!val->NumberValue(context).To(&num)) {
    return write_try_catch_error(isolate, context, try_catch,
                                 MBT_V8_ERR_RUNTIME, out_err);
  }
  if (out_double != nullptr) {
    *out_double = num;
  }
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_to_bool(
    void *context_handle,
    void *value_handle,
    int32_t *out_bool,
    moonbit_bytes_t *out_err) {
  MbtContextHandle *ctx_h = nullptr;
  MbtValueHandle *val_h = nullptr;
  mbt_v8_status_t err_status = MBT_V8_OK;
  if (!validate_context_and_value(context_handle, value_handle, &ctx_h, &val_h,
                                  out_err, &err_status)) {
    return err_status;
  }

  CorePin core_pin(ctx_h->core);
  v8::Isolate *isolate = ctx_h->core->isolate;
  v8::Locker locker(isolate);
  v8::Isolate::Scope isolate_scope(isolate);
  v8::HandleScope handle_scope(isolate);
  v8::Local<v8::Context> context = ctx_h->global_ctx->Get(isolate);
  v8::Context::Scope context_scope(context);

  v8::Local<v8::Value> val = val_h->global_val->Get(isolate);
  if (out_bool != nullptr) {
    *out_bool = val->BooleanValue(isolate) ? 1 : 0;
  }
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_to_bytes(
    void *context_handle,
    void *value_handle,
    moonbit_bytes_t *out_bytes,
    moonbit_bytes_t *out_err) {
  MbtContextHandle *ctx_h = nullptr;
  MbtValueHandle *val_h = nullptr;
  mbt_v8_status_t err_status = MBT_V8_OK;
  if (!validate_context_and_value(context_handle, value_handle, &ctx_h, &val_h,
                                  out_err, &err_status)) {
    return err_status;
  }

  CorePin core_pin(ctx_h->core);
  v8::Isolate *isolate = ctx_h->core->isolate;
  v8::Locker locker(isolate);
  v8::Isolate::Scope isolate_scope(isolate);
  v8::HandleScope handle_scope(isolate);
  v8::Local<v8::Context> context = ctx_h->global_ctx->Get(isolate);
  v8::Context::Scope context_scope(context);

  v8::Local<v8::Value> val = val_h->global_val->Get(isolate);
  if (val->IsArrayBufferView()) {
    v8::Local<v8::ArrayBufferView> view = val.As<v8::ArrayBufferView>();
    const size_t len = view->ByteLength();
    if (len > static_cast<size_t>(INT32_MAX)) {
      write_error_frame(out_err, -1, -1, "Buffer exceeds Int32 byte length limit", "");
      return MBT_V8_ERR_INVALID_ARG;
    }
    if (view->HasBuffer()) {
      v8::Local<v8::ArrayBuffer> ab = view->Buffer();
      if (!ab->IsSharedArrayBuffer() && ab->WasDetached()) {
        write_error_frame(out_err, -1, -1, "ArrayBuffer has been detached", "");
        return MBT_V8_ERR_INVALID_ARG;
      }
    }
    moonbit_bytes_t buf = moonbit_make_bytes_raw(static_cast<int32_t>(len));
    if (len > 0) {
      view->CopyContents(buf, len);
    }
    replace_bytes_ref(out_bytes, buf);
    return MBT_V8_OK;
  }
  if (val->IsArrayBuffer()) {
    v8::Local<v8::ArrayBuffer> ab = val.As<v8::ArrayBuffer>();
    if (ab->WasDetached()) {
      write_error_frame(out_err, -1, -1, "ArrayBuffer has been detached", "");
      return MBT_V8_ERR_INVALID_ARG;
    }
    const size_t len = ab->ByteLength();
    if (len > static_cast<size_t>(INT32_MAX)) {
      write_error_frame(out_err, -1, -1, "Buffer exceeds Int32 byte length limit", "");
      return MBT_V8_ERR_INVALID_ARG;
    }
    moonbit_bytes_t buf = moonbit_make_bytes_raw(static_cast<int32_t>(len));
    if (len > 0 && ab->Data() != nullptr) {
      std::memcpy(buf, ab->Data(), len);
    }
    replace_bytes_ref(out_bytes, buf);
    return MBT_V8_OK;
  }
  if (val->IsSharedArrayBuffer()) {
    v8::Local<v8::SharedArrayBuffer> sab = val.As<v8::SharedArrayBuffer>();
    const size_t len = sab->ByteLength();
    if (len > static_cast<size_t>(INT32_MAX)) {
      write_error_frame(out_err, -1, -1, "Buffer exceeds Int32 byte length limit", "");
      return MBT_V8_ERR_INVALID_ARG;
    }
    moonbit_bytes_t buf = moonbit_make_bytes_raw(static_cast<int32_t>(len));
    if (len > 0 && sab->Data() != nullptr) {
      std::memcpy(buf, sab->Data(), len);
    }
    replace_bytes_ref(out_bytes, buf);
    return MBT_V8_OK;
  }
  if (val->IsString()) {
    v8::String::Utf8Value utf8(isolate, val.As<v8::String>());
    const char *raw = *utf8 != nullptr ? *utf8 : "";
    const size_t len = utf8.length() >= 0 ? static_cast<size_t>(utf8.length()) : 0u;
    replace_bytes_ref(out_bytes, make_bytes_from_ptr(raw, len));
    return MBT_V8_OK;
  }

  write_error_frame(
      out_err, -1, -1,
      "Expected Uint8Array, ArrayBufferView, ArrayBuffer, or String", "");
  return MBT_V8_ERR_INVALID_ARG;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_live_isolates(void) {
  return g_live_isolates.load(std::memory_order_acquire);
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_live_contexts(void) {
  return g_live_contexts.load(std::memory_order_acquire);
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_live_values(void) {
  return g_live_values.load(std::memory_order_acquire);
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_live_buffers(void) {
  return g_live_buffers.load(std::memory_order_acquire);
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_compile_code_cache(
    void *isolate_handle,
    moonbit_bytes_t js_source_utf8,
    int32_t eager,
    moonbit_bytes_t *out_cache,
    moonbit_bytes_t *out_err) {
  auto *iso_h = static_cast<MbtIsolateHandle *>(isolate_handle);
  if (iso_h == nullptr || iso_h->released || iso_h->core == nullptr ||
      iso_h->core->disposed.load(std::memory_order_acquire)) {
    write_error_frame(out_err, -1, -1, "Isolate has been disposed", "");
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }

  CorePin core_pin(iso_h->core);
  v8::Isolate *isolate = iso_h->core->isolate;
  v8::Locker locker(isolate);
  v8::Isolate::Scope isolate_scope(isolate);
  v8::HandleScope handle_scope(isolate);
  v8::Local<v8::Context> context = v8::Context::New(isolate);
  v8::Context::Scope context_scope(context);
  v8::TryCatch try_catch(isolate);

  const int32_t code_len =
      js_source_utf8 != nullptr ? Moonbit_array_length(js_source_utf8) : 0;
  v8::Local<v8::String> source_str;
  if (!v8::String::NewFromUtf8(
           isolate, reinterpret_cast<const char *>(js_source_utf8),
           v8::NewStringType::kNormal, code_len)
           .ToLocal(&source_str)) {
    return write_try_catch_error(isolate, context, try_catch,
                                 MBT_V8_ERR_INVALID_ARG, out_err);
  }

  v8::ScriptCompiler::Source source(source_str);
  const v8::ScriptCompiler::CompileOptions opts =
      eager != 0 ? v8::ScriptCompiler::kEagerCompile
                 : v8::ScriptCompiler::kNoCompileOptions;

  v8::Local<v8::UnboundScript> unbound;
  if (!v8::ScriptCompiler::CompileUnboundScript(isolate, &source, opts)
           .ToLocal(&unbound)) {
    return write_try_catch_error(isolate, context, try_catch,
                                 MBT_V8_ERR_SYNTAX, out_err);
  }

  std::unique_ptr<v8::ScriptCompiler::CachedData> cached(
      v8::ScriptCompiler::CreateCodeCache(unbound));
  if (!cached || cached->data == nullptr || cached->length <= 0) {
    write_error_frame(out_err, -1, -1, "Failed to serialize V8 code cache", "");
    return MBT_V8_ERR_INTERNAL;
  }

  replace_bytes_ref(
      out_cache,
      make_bytes_from_ptr(reinterpret_cast<const char *>(cached->data),
                          static_cast<size_t>(cached->length)));
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_eval_with_code_cache(
    void *context_handle,
    moonbit_bytes_t source_or_placeholder,
    moonbit_bytes_t cache_bytes,
    moonbit_bytes_t filename_utf8,
    moonbit_bytes_t *out_result_utf8,
    moonbit_bytes_t *out_err) {
  auto *ctx_h = static_cast<MbtContextHandle *>(context_handle);
  if (ctx_h == nullptr || ctx_h->released || ctx_h->core == nullptr ||
      ctx_h->global_ctx == nullptr || ctx_h->global_ctx->IsEmpty()) {
    write_error_frame(out_err, -1, -1, "Context has been disposed", "");
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }
  if (ctx_h->core->disposed.load(std::memory_order_acquire)) {
    write_error_frame(out_err, -1, -1, "Isolate has been disposed", "");
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }

  const int32_t cache_len =
      cache_bytes != nullptr ? Moonbit_array_length(cache_bytes) : 0;
  if (cache_len <= 0) {
    write_error_frame(out_err, -1, -1, "V8 code cache is empty", "");
    return MBT_V8_ERR_CODE_CACHE_REJECTED;
  }

  CorePin core_pin(ctx_h->core);
  v8::Isolate *isolate = ctx_h->core->isolate;
  v8::Locker locker(isolate);
  v8::Isolate::Scope isolate_scope(isolate);
  v8::HandleScope handle_scope(isolate);
  v8::Local<v8::Context> context = ctx_h->global_ctx->Get(isolate);
  v8::Context::Scope context_scope(context);
  v8::TryCatch try_catch(isolate);

  const int32_t code_len =
      source_or_placeholder != nullptr ? Moonbit_array_length(source_or_placeholder) : 0;
  v8::Local<v8::String> source_str;
  if (!v8::String::NewFromUtf8(
           isolate, reinterpret_cast<const char *>(source_or_placeholder),
           v8::NewStringType::kNormal, code_len)
           .ToLocal(&source_str)) {
    return write_try_catch_error(isolate, context, try_catch,
                                 MBT_V8_ERR_INVALID_ARG, out_err);
  }

  const int32_t fname_len =
      filename_utf8 != nullptr ? Moonbit_array_length(filename_utf8) : 0;
  v8::Local<v8::String> fname;
  if (!v8::String::NewFromUtf8(
           isolate, reinterpret_cast<const char *>(filename_utf8),
           v8::NewStringType::kNormal, fname_len)
           .ToLocal(&fname)) {
    return write_try_catch_error(isolate, context, try_catch,
                                 MBT_V8_ERR_INVALID_ARG, out_err);
  }

  v8::ScriptOrigin origin(fname);
  auto *cached_data = new v8::ScriptCompiler::CachedData(
      cache_bytes, cache_len, v8::ScriptCompiler::CachedData::BufferNotOwned);
  v8::ScriptCompiler::Source source(source_str, origin, cached_data);

  v8::Local<v8::Script> script;
  const bool compiled =
      v8::ScriptCompiler::Compile(context, &source,
                                  v8::ScriptCompiler::kConsumeCodeCache)
          .ToLocal(&script);

  // Red Line #6: ALWAYS check rejected flag before executing!
  // Never silently execute a whitespace placeholder returning undefined.
  if (source.GetCachedData() != nullptr && source.GetCachedData()->rejected) {
    write_error_frame(
        out_err, -1, -1,
        "V8 code cache rejected (version, flags, or source length mismatch)",
        "");
    return MBT_V8_ERR_CODE_CACHE_REJECTED;
  }

  if (!compiled) {
    return write_try_catch_error(isolate, context, try_catch,
                                 MBT_V8_ERR_SYNTAX, out_err);
  }

  v8::Local<v8::Value> result;
  if (!script->Run(context).ToLocal(&result)) {
    return write_try_catch_error(isolate, context, try_catch,
                                 MBT_V8_ERR_RUNTIME, out_err);
  }

  v8::Local<v8::String> result_str;
  if (!result->ToString(context).ToLocal(&result_str)) {
    return write_try_catch_error(isolate, context, try_catch,
                                 MBT_V8_ERR_RUNTIME, out_err);
  }

  v8::String::Utf8Value utf8(isolate, result_str);
  const char *raw_str = *utf8 != nullptr ? *utf8 : "";
  const size_t raw_len =
      utf8.length() >= 0 ? static_cast<size_t>(utf8.length()) : 0u;
  replace_bytes_ref(out_result_utf8, make_bytes_from_ptr(raw_str, raw_len));
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_create_snapshot(
    moonbit_bytes_t bootstrap_js_utf8,
    moonbit_bytes_t *out_snapshot,
    moonbit_bytes_t *out_err) {
  mbt_v8_platform_init();

  // Declare allocator BEFORE SnapshotCreator so ~SnapshotCreator() runs first.
  std::unique_ptr<v8::ArrayBuffer::Allocator> allocator(
      v8::ArrayBuffer::Allocator::NewDefaultAllocator());
  v8::Isolate::CreateParams params;
  params.array_buffer_allocator = allocator.get();

  v8::SnapshotCreator creator(params);
  v8::Isolate *isolate = creator.GetIsolate();

  mbt_v8_status_t bootstrap_status = MBT_V8_OK;
  {
    v8::HandleScope handle_scope(isolate);
    v8::Local<v8::Context> context = v8::Context::New(isolate);
    if (context.IsEmpty()) {
      write_error_frame(out_err, -1, -1, "Failed to create snapshot context", "");
      return MBT_V8_ERR_INTERNAL;
    }

    const int32_t code_len =
        bootstrap_js_utf8 != nullptr ? Moonbit_array_length(bootstrap_js_utf8) : 0;
    if (code_len > 0) {
      v8::Context::Scope context_scope(context);
      v8::TryCatch try_catch(isolate);

      v8::Local<v8::String> source;
      if (!v8::String::NewFromUtf8(
               isolate, reinterpret_cast<const char *>(bootstrap_js_utf8),
               v8::NewStringType::kNormal, code_len)
               .ToLocal(&source)) {
        bootstrap_status = write_try_catch_error(
            isolate, context, try_catch, MBT_V8_ERR_INVALID_ARG, out_err);
      } else {
        v8::ScriptOrigin origin(
            v8::String::NewFromUtf8Literal(isolate, "<snapshot>"));
        v8::Local<v8::Script> script;
        if (!v8::Script::Compile(context, source, &origin).ToLocal(&script)) {
          bootstrap_status = write_try_catch_error(
              isolate, context, try_catch, MBT_V8_ERR_SYNTAX, out_err);
        } else {
          v8::Local<v8::Value> res;
          if (!script->Run(context).ToLocal(&res)) {
            bootstrap_status = write_try_catch_error(
                isolate, context, try_catch, MBT_V8_ERR_RUNTIME, out_err);
          }
        }
      }
    }

    if (bootstrap_status == MBT_V8_OK) {
      creator.SetDefaultContext(context);
    }
  }

  if (bootstrap_status != MBT_V8_OK) {
    return bootstrap_status;
  }

  // CreateBlob MUST be called outside any HandleScope.
  v8::StartupData blob =
      creator.CreateBlob(v8::SnapshotCreator::FunctionCodeHandling::kKeep);
  if (blob.data == nullptr || blob.raw_size <= 0) {
    write_error_frame(out_err, -1, -1, "Failed to serialize V8 heap snapshot", "");
    return MBT_V8_ERR_INTERNAL;
  }

  const char *ver_cstr = v8::V8::GetVersion();
  const std::string ver_str = ver_cstr != nullptr ? ver_cstr : "";
  const uint32_t ver_len = static_cast<uint32_t>(ver_str.size());
  const uint32_t blob_len = static_cast<uint32_t>(blob.raw_size);
  const uint64_t hash = fnv1a_64(
      reinterpret_cast<const uint8_t *>(blob.data),
      static_cast<size_t>(blob.raw_size));
  const size_t total =
      24u + static_cast<size_t>(ver_len) + static_cast<size_t>(blob_len);
  moonbit_bytes_t snap_bytes = moonbit_make_bytes_raw(static_cast<int32_t>(total));
  std::memcpy(snap_bytes, kSnapshotMagic, 8u);
  write_u32_le(snap_bytes + 8u, ver_len);
  if (ver_len > 0) {
    std::memcpy(snap_bytes + 12u, ver_str.data(), ver_len);
  }
  const size_t blen_off = 12u + ver_len;
  write_u32_le(snap_bytes + blen_off, blob_len);
  write_u64_le(snap_bytes + blen_off + 4u, hash);
  std::memcpy(snap_bytes + blen_off + 12u, blob.data, blob_len);
  delete[] blob.data;
  replace_bytes_ref(out_snapshot, snap_bytes);
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
void mbt_v8_set_esm_resolver(mbt_v8_esm_resolve_fn resolver) {
  g_esm_resolver.store(resolver, std::memory_order_release);
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_eval_esm(
    void *context_handle,
    moonbit_bytes_t entry_specifier_utf8,
    moonbit_bytes_t entry_source_utf8,
    int32_t resolver_slot_id,
    moonbit_bytes_t *out_result_utf8,
    moonbit_bytes_t *out_err) {
  auto *ctx_h = static_cast<MbtContextHandle *>(context_handle);
  if (ctx_h == nullptr || ctx_h->released || ctx_h->core == nullptr ||
      ctx_h->global_ctx == nullptr || ctx_h->global_ctx->IsEmpty()) {
    write_error_frame(out_err, -1, -1, "Context has been disposed", "");
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }
  if (ctx_h->core->disposed.load(std::memory_order_acquire)) {
    write_error_frame(out_err, -1, -1, "Isolate has been disposed", "");
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }

  MbtIsolateCore *core = ctx_h->core;
  CorePin core_pin(core);
  v8::Isolate *isolate = core->isolate;
  v8::Locker locker(isolate);
  v8::Isolate::Scope isolate_scope(isolate);
  v8::HandleScope handle_scope(isolate);
  v8::Local<v8::Context> context = ctx_h->global_ctx->Get(isolate);
  v8::Context::Scope context_scope(context);
  v8::TryCatch try_catch(isolate);

  const int32_t entry_spec_len =
      entry_specifier_utf8 != nullptr ? Moonbit_array_length(entry_specifier_utf8) : 0;
  const std::string entry_spec(
      reinterpret_cast<const char *>(entry_specifier_utf8),
      static_cast<size_t>(entry_spec_len));

  const int32_t entry_src_len =
      entry_source_utf8 != nullptr ? Moonbit_array_length(entry_source_utf8) : 0;

  auto compile_module_from_bytes = [&](const std::string &spec_str,
                                       const char *src_ptr,
                                       int32_t src_len,
                                       v8::Local<v8::Module> *out_mod) -> mbt_v8_status_t {
    v8::Local<v8::String> name_str;
    if (!v8::String::NewFromUtf8(isolate, spec_str.data(),
                                 v8::NewStringType::kNormal,
                                 static_cast<int>(spec_str.size()))
             .ToLocal(&name_str)) {
      return write_try_catch_error(isolate, context, try_catch,
                                   MBT_V8_ERR_INVALID_ARG, out_err);
    }
    v8::Local<v8::String> src_str;
    if (!v8::String::NewFromUtf8(isolate, src_ptr, v8::NewStringType::kNormal,
                                 src_len)
             .ToLocal(&src_str)) {
      return write_try_catch_error(isolate, context, try_catch,
                                   MBT_V8_ERR_INVALID_ARG, out_err);
    }
    v8::ScriptOrigin origin(
        name_str, 0, 0, false, -1, v8::Local<v8::Value>(), false, false,
        /*is_module=*/true);
    v8::ScriptCompiler::Source source(src_str, origin);
    if (!v8::ScriptCompiler::CompileModule(isolate, &source).ToLocal(out_mod)) {
      return write_try_catch_error(isolate, context, try_catch,
                                   MBT_V8_ERR_SYNTAX, out_err);
    }
    return MBT_V8_OK;
  };

  EsmEvalState state;
  EsmStateGuard guard(&state);

  v8::Local<v8::Module> entry_mod;
  mbt_v8_status_t status = compile_module_from_bytes(
      entry_spec, reinterpret_cast<const char *>(entry_source_utf8),
      entry_src_len, &entry_mod);
  if (status != MBT_V8_OK) {
    return status;
  }

  auto [entry_it, _entry_ins] =
      state.modules.emplace(entry_spec, v8::Global<v8::Module>(isolate, entry_mod));
  state.hash_to_specifier.emplace(
      entry_mod->GetIdentityHash(),
      std::make_pair(&entry_it->second, entry_spec));

  // BFS pre-resolution & compilation of all static imports (handles diamonds & cycles cleanly)
  std::deque<std::string> queue;
  queue.push_back(entry_spec);

  mbt_v8_esm_resolve_fn resolver =
      g_esm_resolver.load(std::memory_order_acquire);

  while (!queue.empty()) {
    std::string cur_spec = queue.front();
    queue.pop_front();

    auto it = state.modules.find(cur_spec);
    if (it == state.modules.end()) continue;
    v8::Local<v8::Module> cur_mod = it->second.Get(isolate);
    v8::Local<v8::FixedArray> requests = cur_mod->GetModuleRequests();
    const int req_count = requests->Length();

    for (int i = 0; i < req_count; ++i) {
      v8::Local<v8::ModuleRequest> req =
          requests->Get(context, i).As<v8::ModuleRequest>();
      const std::string req_spec =
          v8_value_to_std_string(isolate, req->GetSpecifier());
      const std::string edge_key = make_edge_key(cur_spec, req_spec);
      if (state.resolved_edges.find(edge_key) != state.resolved_edges.end()) {
        continue;
      }

      if (resolver == nullptr) {
        write_error_frame(out_err, -1, -1, "ESM resolver not initialized", "");
        return MBT_V8_ERR_MODULE;
      }

      moonbit_bytes_t ref_bytes =
          make_bytes_from_ptr(cur_spec.data(), cur_spec.size());
      moonbit_bytes_t req_bytes =
          make_bytes_from_ptr(req_spec.data(), req_spec.size());
      moonbit_bytes_t reply =
          resolver(core->isolate_id, resolver_slot_id, ref_bytes, req_bytes);
      // MoonBit borrows parameters; C++ owns ref_bytes, req_bytes, and reply.
      moonbit_decref(ref_bytes);
      moonbit_decref(req_bytes);

      if (reply == nullptr) {
        write_error_frame(out_err, -1, -1, "ESM resolver returned null", "");
        return MBT_V8_ERR_MODULE;
      }

      const int32_t reply_len = Moonbit_array_length(reply);
      if (reply_len < 1) {
        moonbit_decref(reply);
        write_error_frame(out_err, -1, -1, "Malformed ESM resolver reply", "");
        return MBT_V8_ERR_MODULE;
      }

      const uint8_t tag = reply[0];
      if (tag != 0u) {
        // Error frame: [0x01][status: i32 LE][line: i32 LE][col: i32 LE][msg_len: u32 LE][msg]
        mbt_v8_status_t err_code = MBT_V8_ERR_MODULE;
        int32_t err_line = -1;
        int32_t err_col = -1;
        std::string err_msg = "Failed to resolve module: " + req_spec;
        if (reply_len >= 17) {
          err_code = static_cast<mbt_v8_status_t>(
              static_cast<int32_t>(read_u32_le_ptr(reply + 1)));
          err_line = static_cast<int32_t>(read_u32_le_ptr(reply + 5));
          err_col = static_cast<int32_t>(read_u32_le_ptr(reply + 9));
          uint32_t mlen = read_u32_le_ptr(reply + 13);
          if (17 + static_cast<int64_t>(mlen) <= reply_len) {
            err_msg.assign(reinterpret_cast<const char *>(reply + 17), mlen);
          }
        }
        moonbit_decref(reply);
        write_error_frame(out_err, err_line, err_col, err_msg, "");
        return err_code;
      }

      // Ok frame: [0x00][id_len: u32 LE][id][src_len: u32 LE][src]
      if (reply_len < 9) {
        moonbit_decref(reply);
        write_error_frame(out_err, -1, -1, "Truncated ESM resolver reply", "");
        return MBT_V8_ERR_MODULE;
      }
      const uint32_t id_len = read_u32_le_ptr(reply + 1);
      if (5 + static_cast<int64_t>(id_len) + 4 > reply_len) {
        moonbit_decref(reply);
        write_error_frame(out_err, -1, -1, "Malformed ESM resolved_id frame", "");
        return MBT_V8_ERR_MODULE;
      }
      const std::string resolved_id(
          reinterpret_cast<const char *>(reply + 5), id_len);
      const size_t src_len_off = 5u + id_len;
      const uint32_t src_len = read_u32_le_ptr(reply + src_len_off);
      if (src_len_off + 4u + src_len > static_cast<size_t>(reply_len)) {
        moonbit_decref(reply);
        write_error_frame(out_err, -1, -1, "Malformed ESM source frame", "");
        return MBT_V8_ERR_MODULE;
      }
      const std::string dep_src(
          reinterpret_cast<const char *>(reply + src_len_off + 4u), src_len);
      moonbit_decref(reply);

      state.resolved_edges[edge_key] = resolved_id;

      if (state.modules.find(resolved_id) == state.modules.end()) {
        v8::Local<v8::Module> dep_mod;
        mbt_v8_status_t dep_status = compile_module_from_bytes(
            resolved_id, dep_src.data(), static_cast<int32_t>(dep_src.size()),
            &dep_mod);
        if (dep_status != MBT_V8_OK) {
          return dep_status;
        }
        auto [dep_it, _dep_ins] =
            state.modules.emplace(resolved_id,
                                  v8::Global<v8::Module>(isolate, dep_mod));
        state.hash_to_specifier.emplace(
            dep_mod->GetIdentityHash(),
            std::make_pair(&dep_it->second, resolved_id));
        queue.push_back(resolved_id);
      }
    }
  }

  // Instantiate the module graph
  bool instantiated = false;
  if (!entry_mod->InstantiateModule(context, v8_esm_resolve_callback)
           .To(&instantiated) ||
      !instantiated) {
    if (try_catch.HasCaught()) {
      return write_try_catch_error(isolate, context, try_catch,
                                   MBT_V8_ERR_MODULE, out_err);
    }
    write_error_frame(out_err, -1, -1, "Failed to instantiate ES module", "");
    return MBT_V8_ERR_MODULE;
  }

  // Evaluate the entry module (returns a Promise in V8 13.1)
  v8::Local<v8::Value> eval_val;
  if (!entry_mod->Evaluate(context).ToLocal(&eval_val)) {
    return write_try_catch_error(isolate, context, try_catch,
                                 MBT_V8_ERR_RUNTIME, out_err);
  }

  isolate->PerformMicrotaskCheckpoint();

  if (eval_val->IsPromise()) {
    v8::Local<v8::Promise> promise = eval_val.As<v8::Promise>();
    if (promise->State() == v8::Promise::kRejected) {
      v8::Local<v8::Value> exc = promise->Result();
      promise->MarkAsHandled();
      write_exception_value_error(isolate, context, exc, out_err);
      return MBT_V8_ERR_RUNTIME;
    }
    if (promise->State() == v8::Promise::kPending) {
      write_error_frame(
          out_err, -1, -1,
          "Top-level await module did not settle synchronously", "");
      return MBT_V8_ERR_MODULE;
    }
    eval_val = promise->Result();
  }

  // Extract a meaningful string result:
  // 1) `default` export on entry module namespace if present
  // 2) non-undefined completion value
  // 3) JSON representation of named exports if any exist
  // 4) "undefined"
  v8::Local<v8::Value> out_val = eval_val;
  v8::Local<v8::Value> ns_val = entry_mod->GetModuleNamespace();
  if (!ns_val.IsEmpty() && ns_val->IsObject()) {
    v8::Local<v8::Object> ns_obj = ns_val.As<v8::Object>();
    v8::Local<v8::String> def_key =
        v8::String::NewFromUtf8Literal(isolate, "default");
    bool has_default = false;
    if (ns_obj->HasOwnProperty(context, def_key).To(&has_default) &&
        has_default) {
      v8::Local<v8::Value> def_val;
      if (!ns_obj->Get(context, def_key).ToLocal(&def_val)) {
        if (try_catch.HasCaught()) {
          return write_try_catch_error(isolate, context, try_catch,
                                       MBT_V8_ERR_RUNTIME, out_err);
        }
      } else {
        out_val = def_val;
      }
    } else if (out_val.IsEmpty() || out_val->IsUndefined()) {
      v8::Local<v8::Array> own_names;
      if (ns_obj->GetOwnPropertyNames(context).ToLocal(&own_names) &&
          own_names->Length() > 0) {
        v8::Local<v8::String> json_str;
        if (v8::JSON::Stringify(context, ns_obj).ToLocal(&json_str)) {
          out_val = json_str;
        }
      }
    }
  }

  v8::Local<v8::String> result_str;
  if (!out_val->ToString(context).ToLocal(&result_str)) {
    return write_try_catch_error(isolate, context, try_catch,
                                 MBT_V8_ERR_RUNTIME, out_err);
  }
  v8::String::Utf8Value utf8(isolate, result_str);
  const char *raw_str = *utf8 != nullptr ? *utf8 : "";
  const size_t raw_len =
      utf8.length() >= 0 ? static_cast<size_t>(utf8.length()) : 0u;
  replace_bytes_ref(out_result_utf8, make_bytes_from_ptr(raw_str, raw_len));
  return MBT_V8_OK;
}

// ---------------------------------------------------------------------------
// Phase 4: UTF-16 Direct Fast-Path, BackingStore V8Buffer, Microtasks & Promises
// ---------------------------------------------------------------------------

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_eval_utf16(
    void *context_handle,
    moonbit_string_t code_utf16,
    moonbit_string_t filename_utf16,
    moonbit_string_t *out_result_utf16,
    moonbit_bytes_t *out_err) {
  auto *ctx_h = static_cast<MbtContextHandle *>(context_handle);
  if (ctx_h == nullptr || ctx_h->released || ctx_h->core == nullptr ||
      ctx_h->global_ctx == nullptr || ctx_h->global_ctx->IsEmpty()) {
    write_error_frame(out_err, -1, -1, "Context has been disposed", "");
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }
  if (ctx_h->core->disposed.load(std::memory_order_acquire)) {
    write_error_frame(out_err, -1, -1, "Isolate has been disposed", "");
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }

  CorePin core_pin(ctx_h->core);
  v8::Isolate *isolate = ctx_h->core->isolate;
  v8::Locker locker(isolate);
  v8::Isolate::Scope isolate_scope(isolate);
  v8::HandleScope handle_scope(isolate);
  v8::Local<v8::Context> context = ctx_h->global_ctx->Get(isolate);
  v8::Context::Scope context_scope(context);
  v8::TryCatch try_catch(isolate);

  v8::Local<v8::String> source;
  if (!make_v8_string_from_moonbit(isolate, code_utf16).ToLocal(&source)) {
    return write_try_catch_error(isolate, context, try_catch,
                                 MBT_V8_ERR_INVALID_ARG, out_err);
  }

  v8::Local<v8::String> fname;
  if (!make_v8_string_from_moonbit(isolate, filename_utf16).ToLocal(&fname)) {
    return write_try_catch_error(isolate, context, try_catch,
                                 MBT_V8_ERR_INVALID_ARG, out_err);
  }

  v8::ScriptOrigin origin(fname);
  v8::Local<v8::Script> script;
  if (!v8::Script::Compile(context, source, &origin).ToLocal(&script)) {
    return write_try_catch_error(isolate, context, try_catch,
                                 MBT_V8_ERR_SYNTAX, out_err);
  }

  v8::Local<v8::Value> result;
  if (!script->Run(context).ToLocal(&result)) {
    return write_try_catch_error(isolate, context, try_catch,
                                 MBT_V8_ERR_RUNTIME, out_err);
  }

  v8::Local<v8::String> result_str;
  if (!result->ToString(context).ToLocal(&result_str)) {
    return write_try_catch_error(isolate, context, try_catch,
                                 MBT_V8_ERR_RUNTIME, out_err);
  }

  replace_string_ref(out_result_utf16,
                     make_moonbit_string_from_v8(isolate, result_str));
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_eval_value_utf16(
    void *context_handle,
    moonbit_string_t code_utf16,
    moonbit_string_t filename_utf16,
    void **out_value,
    moonbit_bytes_t *out_err) {
  auto *ctx_h = static_cast<MbtContextHandle *>(context_handle);
  if (ctx_h == nullptr || ctx_h->released || ctx_h->core == nullptr ||
      ctx_h->global_ctx == nullptr || ctx_h->global_ctx->IsEmpty()) {
    write_error_frame(out_err, -1, -1, "Context has been disposed", "");
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }
  if (ctx_h->core->disposed.load(std::memory_order_acquire)) {
    write_error_frame(out_err, -1, -1, "Isolate has been disposed", "");
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }

  MbtIsolateCore *core = ctx_h->core;
  CorePin core_pin(core);
  v8::Isolate *isolate = core->isolate;
  v8::Global<v8::Value> *global_val = nullptr;
  int32_t type_tag = MBT_V8_VAL_UNDEFINED;

  {
    v8::Locker locker(isolate);
    v8::Isolate::Scope isolate_scope(isolate);
    v8::HandleScope handle_scope(isolate);
    v8::Local<v8::Context> context = ctx_h->global_ctx->Get(isolate);
    v8::Context::Scope context_scope(context);
    v8::TryCatch try_catch(isolate);

    v8::Local<v8::String> source;
    if (!make_v8_string_from_moonbit(isolate, code_utf16).ToLocal(&source)) {
      return write_try_catch_error(isolate, context, try_catch,
                                   MBT_V8_ERR_INVALID_ARG, out_err);
    }

    v8::Local<v8::String> fname;
    if (!make_v8_string_from_moonbit(isolate, filename_utf16).ToLocal(&fname)) {
      return write_try_catch_error(isolate, context, try_catch,
                                   MBT_V8_ERR_INVALID_ARG, out_err);
    }

    v8::ScriptOrigin origin(fname);
    v8::Local<v8::Script> script;
    if (!v8::Script::Compile(context, source, &origin).ToLocal(&script)) {
      return write_try_catch_error(isolate, context, try_catch,
                                   MBT_V8_ERR_SYNTAX, out_err);
    }

    v8::Local<v8::Value> result;
    if (!script->Run(context).ToLocal(&result)) {
      return write_try_catch_error(isolate, context, try_catch,
                                   MBT_V8_ERR_RUNTIME, out_err);
    }

    type_tag = classify_v8_value(result);
    global_val = new v8::Global<v8::Value>(isolate, result);
  }

  core->retain();
  g_live_values.fetch_add(1, std::memory_order_relaxed);
  auto *val_h = static_cast<MbtValueHandle *>(
      moonbit_make_external_object(mbt_value_finalizer, sizeof(MbtValueHandle)));
  val_h->core = core;
  val_h->global_val = global_val;
  val_h->type_tag = type_tag;
  val_h->released = false;
  replace_obj_ref(out_value, val_h);
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_to_utf16(
    void *context_handle,
    void *value_handle,
    moonbit_string_t *out_utf16,
    moonbit_bytes_t *out_err) {
  MbtContextHandle *ctx_h = nullptr;
  MbtValueHandle *val_h = nullptr;
  mbt_v8_status_t err_status = MBT_V8_OK;
  if (!validate_context_and_value(context_handle, value_handle, &ctx_h, &val_h,
                                  out_err, &err_status)) {
    return err_status;
  }

  CorePin core_pin(ctx_h->core);
  v8::Isolate *isolate = ctx_h->core->isolate;
  v8::Locker locker(isolate);
  v8::Isolate::Scope isolate_scope(isolate);
  v8::HandleScope handle_scope(isolate);
  v8::Local<v8::Context> context = ctx_h->global_ctx->Get(isolate);
  v8::Context::Scope context_scope(context);
  v8::TryCatch try_catch(isolate);

  v8::Local<v8::Value> val = val_h->global_val->Get(isolate);
  v8::Local<v8::String> str;
  if (!val->ToString(context).ToLocal(&str)) {
    return write_try_catch_error(isolate, context, try_catch,
                                 MBT_V8_ERR_RUNTIME, out_err);
  }
  replace_string_ref(out_utf16, make_moonbit_string_from_v8(isolate, str));
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
void *mbt_v8_buffer_placeholder(void) {
  auto *h = static_cast<MbtBufferHandle *>(
      moonbit_make_external_object(mbt_buffer_finalizer, sizeof(MbtBufferHandle)));
  h->core = nullptr;
  h->backing_store = nullptr;
  h->byte_offset = 0u;
  h->byte_length = 0u;
  h->released = true;
  return h;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_buffer_new(
    void *isolate_handle,
    int32_t byte_length,
    void **out_buffer,
    moonbit_bytes_t *out_err) {
  auto *iso_h = static_cast<MbtIsolateHandle *>(isolate_handle);
  if (iso_h == nullptr || iso_h->released || iso_h->core == nullptr ||
      iso_h->core->disposed.load(std::memory_order_acquire)) {
    write_error_frame(out_err, -1, -1, "Isolate has been disposed", "");
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }
  if (byte_length < 0) {
    write_error_frame(out_err, -1, -1, "Buffer byte_length must be >= 0", "");
    return MBT_V8_ERR_INVALID_ARG;
  }

  MbtIsolateCore *core = iso_h->core;
  CorePin core_pin(core);
  v8::Isolate *isolate = core->isolate;
  std::shared_ptr<v8::BackingStore> bs;
  {
    v8::Locker locker(isolate);
    v8::Isolate::Scope isolate_scope(isolate);
    bs = v8::ArrayBuffer::NewBackingStore(
        isolate, static_cast<size_t>(byte_length),
        v8::BackingStoreInitializationMode::kZeroInitialized);
  }
  if (!bs) {
    write_error_frame(out_err, -1, -1, "Failed to allocate V8 BackingStore", "");
    return MBT_V8_ERR_INTERNAL;
  }

  core->retain();
  g_live_buffers.fetch_add(1, std::memory_order_relaxed);
  auto *buf_h = static_cast<MbtBufferHandle *>(
      moonbit_make_external_object(mbt_buffer_finalizer, sizeof(MbtBufferHandle)));
  buf_h->core = core;
  buf_h->backing_store = new std::shared_ptr<v8::BackingStore>(std::move(bs));
  buf_h->byte_offset = 0u;
  buf_h->byte_length = static_cast<size_t>(byte_length);
  buf_h->released = false;
  replace_obj_ref(out_buffer, buf_h);
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_buffer_from_bytes(
    void *isolate_handle,
    moonbit_bytes_t src_bytes,
    void **out_buffer,
    moonbit_bytes_t *out_err) {
  auto *iso_h = static_cast<MbtIsolateHandle *>(isolate_handle);
  if (iso_h == nullptr || iso_h->released || iso_h->core == nullptr ||
      iso_h->core->disposed.load(std::memory_order_acquire)) {
    write_error_frame(out_err, -1, -1, "Isolate has been disposed", "");
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }

  const int32_t len = src_bytes != nullptr ? Moonbit_array_length(src_bytes) : 0;
  MbtIsolateCore *core = iso_h->core;
  CorePin core_pin(core);
  v8::Isolate *isolate = core->isolate;
  std::shared_ptr<v8::BackingStore> bs;
  {
    v8::Locker locker(isolate);
    v8::Isolate::Scope isolate_scope(isolate);
    bs = v8::ArrayBuffer::NewBackingStore(
        isolate, static_cast<size_t>(len),
        v8::BackingStoreInitializationMode::kUninitialized);
  }
  if (!bs) {
    write_error_frame(out_err, -1, -1, "Failed to allocate V8 BackingStore", "");
    return MBT_V8_ERR_INTERNAL;
  }
  if (len > 0 && bs->Data() != nullptr) {
    std::memcpy(bs->Data(), src_bytes, static_cast<size_t>(len));
  }

  core->retain();
  g_live_buffers.fetch_add(1, std::memory_order_relaxed);
  auto *buf_h = static_cast<MbtBufferHandle *>(
      moonbit_make_external_object(mbt_buffer_finalizer, sizeof(MbtBufferHandle)));
  buf_h->core = core;
  buf_h->backing_store = new std::shared_ptr<v8::BackingStore>(std::move(bs));
  buf_h->byte_offset = 0u;
  buf_h->byte_length = static_cast<size_t>(len);
  buf_h->released = false;
  replace_obj_ref(out_buffer, buf_h);
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_to_buffer(
    void *context_handle,
    void *value_handle,
    void **out_buffer,
    moonbit_bytes_t *out_err) {
  MbtContextHandle *ctx_h = nullptr;
  MbtValueHandle *val_h = nullptr;
  mbt_v8_status_t err_status = MBT_V8_OK;
  if (!validate_context_and_value(context_handle, value_handle, &ctx_h, &val_h,
                                  out_err, &err_status)) {
    return err_status;
  }

  MbtIsolateCore *core = ctx_h->core;
  CorePin core_pin(core);
  v8::Isolate *isolate = core->isolate;
  std::shared_ptr<v8::BackingStore> bs;
  size_t byte_offset = 0u;
  size_t byte_length = 0u;

  {
    v8::Locker locker(isolate);
    v8::Isolate::Scope isolate_scope(isolate);
    v8::HandleScope handle_scope(isolate);
    v8::Local<v8::Context> context = ctx_h->global_ctx->Get(isolate);
    v8::Context::Scope context_scope(context);

    v8::Local<v8::Value> val = val_h->global_val->Get(isolate);
    if (val->IsArrayBufferView()) {
      v8::Local<v8::ArrayBufferView> view = val.As<v8::ArrayBufferView>();
      v8::Local<v8::ArrayBuffer> ab = view->Buffer();
      if (!ab->IsSharedArrayBuffer() && ab->WasDetached()) {
        write_error_frame(out_err, -1, -1, "ArrayBuffer has been detached", "");
        return MBT_V8_ERR_INVALID_ARG;
      }
      bs = ab->IsSharedArrayBuffer()
               ? ab.As<v8::SharedArrayBuffer>()->GetBackingStore()
               : ab->GetBackingStore();
      byte_offset = view->ByteOffset();
      byte_length = view->ByteLength();
    } else if (val->IsArrayBuffer()) {
      v8::Local<v8::ArrayBuffer> ab = val.As<v8::ArrayBuffer>();
      if (ab->WasDetached()) {
        write_error_frame(out_err, -1, -1, "ArrayBuffer has been detached", "");
        return MBT_V8_ERR_INVALID_ARG;
      }
      bs = ab->GetBackingStore();
      byte_offset = 0u;
      byte_length = ab->ByteLength();
    } else if (val->IsSharedArrayBuffer()) {
      v8::Local<v8::SharedArrayBuffer> sab = val.As<v8::SharedArrayBuffer>();
      bs = sab->GetBackingStore();
      byte_offset = 0u;
      byte_length = sab->ByteLength();
    } else {
      write_error_frame(
          out_err, -1, -1,
          "Expected Uint8Array, ArrayBufferView, ArrayBuffer, or SharedArrayBuffer",
          "");
      return MBT_V8_ERR_INVALID_ARG;
    }
    if (byte_length > static_cast<size_t>(INT32_MAX)) {
      write_error_frame(out_err, -1, -1, "Buffer exceeds Int32 byte length limit", "");
      return MBT_V8_ERR_INVALID_ARG;
    }
  }

  if (!bs) {
    write_error_frame(out_err, -1, -1, "Failed to obtain V8 BackingStore", "");
    return MBT_V8_ERR_INTERNAL;
  }

  core->retain();
  g_live_buffers.fetch_add(1, std::memory_order_relaxed);
  auto *buf_h = static_cast<MbtBufferHandle *>(
      moonbit_make_external_object(mbt_buffer_finalizer, sizeof(MbtBufferHandle)));
  buf_h->core = core;
  buf_h->backing_store = new std::shared_ptr<v8::BackingStore>(std::move(bs));
  buf_h->byte_offset = byte_offset;
  buf_h->byte_length = byte_length;
  buf_h->released = false;
  replace_obj_ref(out_buffer, buf_h);
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_buffer_attach_global(
    void *context_handle,
    void *buffer_handle,
    moonbit_bytes_t name_utf8,
    moonbit_bytes_t *out_err) {
  auto *ctx_h = static_cast<MbtContextHandle *>(context_handle);
  if (ctx_h == nullptr || ctx_h->released || ctx_h->core == nullptr ||
      ctx_h->global_ctx == nullptr || ctx_h->global_ctx->IsEmpty()) {
    write_error_frame(out_err, -1, -1, "Context has been disposed", "");
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }
  if (ctx_h->core->disposed.load(std::memory_order_acquire)) {
    write_error_frame(out_err, -1, -1, "Isolate has been disposed", "");
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }

  auto *buf_h = static_cast<MbtBufferHandle *>(buffer_handle);
  if (buf_h == nullptr || buf_h->released || buf_h->core == nullptr ||
      buf_h->backing_store == nullptr || !(*buf_h->backing_store)) {
    write_error_frame(out_err, -1, -1, "V8Buffer has been disposed", "");
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }
  if (buf_h->core != ctx_h->core) {
    write_error_frame(out_err, -1, -1,
                      "V8Buffer belongs to a different Isolate", "");
    return MBT_V8_ERR_INVALID_ARG;
  }

  const int32_t name_len =
      name_utf8 != nullptr ? Moonbit_array_length(name_utf8) : 0;
  if (name_len <= 0) {
    write_error_frame(out_err, -1, -1, "Global buffer name must not be empty", "");
    return MBT_V8_ERR_INVALID_ARG;
  }

  CorePin core_pin(ctx_h->core);
  v8::Isolate *isolate = ctx_h->core->isolate;
  v8::Locker locker(isolate);
  v8::Isolate::Scope isolate_scope(isolate);
  v8::HandleScope handle_scope(isolate);
  v8::Local<v8::Context> context = ctx_h->global_ctx->Get(isolate);
  v8::Context::Scope context_scope(context);
  v8::TryCatch try_catch(isolate);

  v8::Local<v8::String> prop_name;
  if (!v8::String::NewFromUtf8(
           isolate, reinterpret_cast<const char *>(name_utf8),
           v8::NewStringType::kNormal, name_len)
           .ToLocal(&prop_name)) {
    return write_try_catch_error(isolate, context, try_catch,
                                 MBT_V8_ERR_INVALID_ARG, out_err);
  }

  const size_t eff_len = effective_buffer_length(buf_h);
  v8::Local<v8::ArrayBuffer> ab =
      v8::ArrayBuffer::New(isolate, *buf_h->backing_store);
  v8::Local<v8::Uint8Array> u8 =
      v8::Uint8Array::New(ab, buf_h->byte_offset, eff_len);

  bool ok = false;
  if (!context->Global()->Set(context, prop_name, u8).To(&ok) || !ok) {
    return write_try_catch_error(isolate, context, try_catch,
                                 MBT_V8_ERR_RUNTIME, out_err);
  }
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_buffer_byte_length(void *buffer_handle) {
  auto *buf_h = static_cast<MbtBufferHandle *>(buffer_handle);
  const size_t len = effective_buffer_length(buf_h);
  return len > static_cast<size_t>(INT32_MAX) ? INT32_MAX
                                              : static_cast<int32_t>(len);
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_buffer_read_bytes(
    void *buffer_handle,
    int32_t offset,
    int32_t length,
    moonbit_bytes_t *out_bytes,
    moonbit_bytes_t *out_err) {
  auto *buf_h = static_cast<MbtBufferHandle *>(buffer_handle);
  if (buf_h == nullptr || buf_h->released || buf_h->backing_store == nullptr ||
      !(*buf_h->backing_store)) {
    write_error_frame(out_err, -1, -1, "V8Buffer has been disposed", "");
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }
  const size_t eff_len = effective_buffer_length(buf_h);
  if (offset < 0 || length < 0 ||
      static_cast<size_t>(offset) > eff_len ||
      static_cast<size_t>(length) > eff_len - static_cast<size_t>(offset)) {
    write_error_frame(out_err, -1, -1, "V8Buffer read out of bounds", "");
    return MBT_V8_ERR_INVALID_ARG;
  }

  moonbit_bytes_t out = moonbit_make_bytes_raw(length);
  if (length > 0 && (*buf_h->backing_store)->Data() != nullptr) {
    const uint8_t *base =
        static_cast<const uint8_t *>((*buf_h->backing_store)->Data());
    std::memcpy(out, base + buf_h->byte_offset + static_cast<size_t>(offset),
                static_cast<size_t>(length));
  }
  replace_bytes_ref(out_bytes, out);
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_buffer_write_bytes(
    void *buffer_handle,
    int32_t offset,
    moonbit_bytes_t src_bytes,
    moonbit_bytes_t *out_err) {
  auto *buf_h = static_cast<MbtBufferHandle *>(buffer_handle);
  if (buf_h == nullptr || buf_h->released || buf_h->backing_store == nullptr ||
      !(*buf_h->backing_store)) {
    write_error_frame(out_err, -1, -1, "V8Buffer has been disposed", "");
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }
  const size_t eff_len = effective_buffer_length(buf_h);
  const int32_t src_len =
      src_bytes != nullptr ? Moonbit_array_length(src_bytes) : 0;
  if (offset < 0 || static_cast<size_t>(offset) > eff_len ||
      static_cast<size_t>(src_len) > eff_len - static_cast<size_t>(offset)) {
    write_error_frame(out_err, -1, -1, "V8Buffer write out of bounds", "");
    return MBT_V8_ERR_INVALID_ARG;
  }

  if (src_len > 0 && (*buf_h->backing_store)->Data() != nullptr) {
    uint8_t *base = static_cast<uint8_t *>((*buf_h->backing_store)->Data());
    std::memcpy(base + buf_h->byte_offset + static_cast<size_t>(offset),
                src_bytes, static_cast<size_t>(src_len));
  }
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_buffer_get_byte(
    void *buffer_handle,
    int32_t index,
    int32_t *out_byte,
    moonbit_bytes_t *out_err) {
  auto *buf_h = static_cast<MbtBufferHandle *>(buffer_handle);
  if (buf_h == nullptr || buf_h->released || buf_h->backing_store == nullptr ||
      !(*buf_h->backing_store)) {
    write_error_frame(out_err, -1, -1, "V8Buffer has been disposed", "");
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }
  const size_t eff_len = effective_buffer_length(buf_h);
  if (index < 0 || static_cast<size_t>(index) >= eff_len) {
    write_error_frame(out_err, -1, -1, "V8Buffer index out of bounds", "");
    return MBT_V8_ERR_INVALID_ARG;
  }
  const uint8_t *base =
      static_cast<const uint8_t *>((*buf_h->backing_store)->Data());
  if (out_byte != nullptr) {
    *out_byte = static_cast<int32_t>(
        base[buf_h->byte_offset + static_cast<size_t>(index)]);
  }
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_buffer_set_byte(
    void *buffer_handle,
    int32_t index,
    int32_t byte_val,
    moonbit_bytes_t *out_err) {
  auto *buf_h = static_cast<MbtBufferHandle *>(buffer_handle);
  if (buf_h == nullptr || buf_h->released || buf_h->backing_store == nullptr ||
      !(*buf_h->backing_store)) {
    write_error_frame(out_err, -1, -1, "V8Buffer has been disposed", "");
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }
  const size_t eff_len = effective_buffer_length(buf_h);
  if (index < 0 || static_cast<size_t>(index) >= eff_len) {
    write_error_frame(out_err, -1, -1, "V8Buffer index out of bounds", "");
    return MBT_V8_ERR_INVALID_ARG;
  }
  uint8_t *base = static_cast<uint8_t *>((*buf_h->backing_store)->Data());
  base[buf_h->byte_offset + static_cast<size_t>(index)] =
      static_cast<uint8_t>(byte_val & 0xFF);
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
void mbt_v8_buffer_dispose(void *buffer_handle) {
  auto *buf_h = static_cast<MbtBufferHandle *>(buffer_handle);
  if (buf_h == nullptr || buf_h->released) {
    return;
  }
  buf_h->released = true;
  MbtIsolateCore *core = buf_h->core;
  std::shared_ptr<v8::BackingStore> *bs = buf_h->backing_store;
  buf_h->core = nullptr;
  buf_h->backing_store = nullptr;
  buf_h->byte_offset = 0u;
  buf_h->byte_length = 0u;

  // Release BackingStore strictly BEFORE core->release() so core->allocator is guaranteed alive.
  if (bs != nullptr) {
    delete bs;
    g_live_buffers.fetch_sub(1, std::memory_order_relaxed);
  }
  if (core != nullptr) {
    core->release();
  }
}

MOONBIT_FFI_EXPORT
void mbt_v8_isolate_perform_microtask_checkpoint(void *isolate_handle) {
  auto *iso_h = static_cast<MbtIsolateHandle *>(isolate_handle);
  if (iso_h == nullptr || iso_h->released || iso_h->core == nullptr ||
      iso_h->core->disposed.load(std::memory_order_acquire)) {
    return;
  }
  CorePin core_pin(iso_h->core);
  v8::Isolate *isolate = iso_h->core->isolate;
  v8::Locker locker(isolate);
  v8::Isolate::Scope isolate_scope(isolate);
  isolate->PerformMicrotaskCheckpoint();
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_promise_state(
    void *context_handle,
    void *value_handle,
    int32_t *out_state,
    moonbit_bytes_t *out_err) {
  MbtContextHandle *ctx_h = nullptr;
  MbtValueHandle *val_h = nullptr;
  mbt_v8_status_t err_status = MBT_V8_OK;
  if (!validate_context_and_value(context_handle, value_handle, &ctx_h, &val_h,
                                  out_err, &err_status)) {
    return err_status;
  }

  CorePin core_pin(ctx_h->core);
  v8::Isolate *isolate = ctx_h->core->isolate;
  v8::Locker locker(isolate);
  v8::Isolate::Scope isolate_scope(isolate);
  v8::HandleScope handle_scope(isolate);
  v8::Local<v8::Context> context = ctx_h->global_ctx->Get(isolate);
  v8::Context::Scope context_scope(context);

  v8::Local<v8::Value> val = val_h->global_val->Get(isolate);
  int32_t state = 0;  // 0 = not a Promise
  if (val->IsPromise()) {
    v8::Local<v8::Promise> promise = val.As<v8::Promise>();
    switch (promise->State()) {
      case v8::Promise::kPending:
        state = 1;
        break;
      case v8::Promise::kFulfilled:
        state = 2;
        break;
      case v8::Promise::kRejected:
        state = 3;
        break;
    }
  }
  if (out_state != nullptr) {
    *out_state = state;
  }
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_promise_result_utf16(
    void *context_handle,
    void *value_handle,
    moonbit_string_t *out_result_utf16,
    moonbit_bytes_t *out_err) {
  MbtContextHandle *ctx_h = nullptr;
  MbtValueHandle *val_h = nullptr;
  mbt_v8_status_t err_status = MBT_V8_OK;
  if (!validate_context_and_value(context_handle, value_handle, &ctx_h, &val_h,
                                  out_err, &err_status)) {
    return err_status;
  }

  CorePin core_pin(ctx_h->core);
  v8::Isolate *isolate = ctx_h->core->isolate;
  v8::Locker locker(isolate);
  v8::Isolate::Scope isolate_scope(isolate);
  v8::HandleScope handle_scope(isolate);
  v8::Local<v8::Context> context = ctx_h->global_ctx->Get(isolate);
  v8::Context::Scope context_scope(context);
  v8::TryCatch try_catch(isolate);

  v8::Local<v8::Value> val = val_h->global_val->Get(isolate);
  if (val->IsPromise()) {
    v8::Local<v8::Promise> promise = val.As<v8::Promise>();
    if (promise->State() == v8::Promise::kPending) {
      write_error_frame(out_err, -1, -1, "Promise is still pending", "");
      return MBT_V8_ERR_RUNTIME;
    }
    if (promise->State() == v8::Promise::kRejected) {
      v8::Local<v8::Value> exc = promise->Result();
      promise->MarkAsHandled();
      write_exception_value_error(isolate, context, exc, out_err);
      return MBT_V8_ERR_RUNTIME;
    }
    val = promise->Result();
  }

  v8::Local<v8::String> result_str;
  if (!val->ToString(context).ToLocal(&result_str)) {
    return write_try_catch_error(isolate, context, try_catch,
                                 MBT_V8_ERR_RUNTIME, out_err);
  }
  replace_string_ref(out_result_utf16,
                     make_moonbit_string_from_v8(isolate, result_str));
  return MBT_V8_OK;
}

}  // extern "C"
