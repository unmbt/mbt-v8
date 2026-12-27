#include "shim_internal.h"

namespace mbt_v8 {

namespace {

struct ActiveHostCallFrame {
  MbtContextCore *ctx_core = nullptr;
  const v8::FunctionCallbackInfo<v8::Value> *value_info = nullptr;
  v8::Global<v8::Value> return_val;
  std::string return_err;
  bool has_return = false;
  bool has_error = false;
};

thread_local ActiveHostCallFrame *g_active_host_frame = nullptr;

struct HostFrameGuard {
  ActiveHostCallFrame *prev;
  ActiveHostCallFrame *curr;
  explicit HostFrameGuard(ActiveHostCallFrame *frame)
      : prev(g_active_host_frame), curr(frame) {
    g_active_host_frame = frame;
  }
  ~HostFrameGuard() {
    if (curr != nullptr) {
      curr->return_val.Reset();
    }
    g_active_host_frame = prev;
  }
};

// V8 string-based host function callback trampoline (register_fn / register_ctx_fn).
// Args frame: [argc: uint32 LE] followed by argc * ([len: uint32 LE][utf8 bytes])
// Reply frame: [0x00][utf8 result] for Ok, [0x01][utf8 error message] for Err
v8::Local<v8::Value> make_js_exception_from_host_error(
    v8::Isolate *isolate,
    const std::string &raw_msg);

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

  int32_t context_id = -1;
  int32_t slot_id = -1;
  v8::Local<v8::Data> cb_data = info.DataV2();
  if (!cb_data.IsEmpty() && cb_data->IsValue()) {
    v8::Local<v8::Value> cb_val = cb_data.As<v8::Value>();
    if (cb_val->IsBigInt()) {
      bool lossless = false;
      const uint64_t packed = cb_val.As<v8::BigInt>()->Uint64Value(&lossless);
      context_id = static_cast<int32_t>(packed >> 32);
      slot_id = static_cast<int32_t>(packed & 0xFFFFFFFFULL);
    }
  }
  const int argc = info.Length();

  // V8-P0-3: Per-Isolate configurable ceiling (default 16 MiB, scaled with max_heap_mb).
  // Reject oversized argc in O(1) before allocating vector storage on the C++ heap.
  const size_t max_frame_bytes = core->max_host_args_bytes;
  if (argc > 0 &&
      (max_frame_bytes < 4u ||
       static_cast<size_t>(argc) > (max_frame_bytes - 4u) / 4u)) {
    isolate->ThrowException(v8::Exception::RangeError(
        v8::String::NewFromUtf8Literal(
            isolate, "Host callback arguments exceed maximum frame size")));
    return;
  }

  std::vector<std::string> encoded_args;
  encoded_args.reserve(static_cast<size_t>(argc));
  size_t total_len = 4u;  // argc uint32 LE
  for (int i = 0; i < argc; ++i) {
    v8::Local<v8::String> arg_str;
    if (!info[i]->ToString(context).ToLocal(&arg_str)) {
      return;
    }
    // Every UTF-16 code unit encodes to >= 1 UTF-8 byte; check Length() before
    // constructing Utf8Value so giant ConsString ropes cannot spike C++ memory.
    const size_t min_utf8_len = static_cast<size_t>(arg_str->Length());
    if (max_frame_bytes < 4u ||
        min_utf8_len > max_frame_bytes - 4u ||
        total_len > max_frame_bytes - 4u - min_utf8_len) {
      isolate->ThrowException(v8::Exception::RangeError(
          v8::String::NewFromUtf8Literal(
              isolate, "Host callback arguments exceed maximum frame size")));
      return;
    }
    v8::String::Utf8Value utf8(isolate, arg_str);
    const char *raw = *utf8 != nullptr ? *utf8 : "";
    const size_t len = *utf8 != nullptr ? static_cast<size_t>(utf8.length()) : 0u;
    if (len > max_frame_bytes - 4u ||
        total_len > max_frame_bytes - 4u - len) {
      isolate->ThrowException(v8::Exception::RangeError(
          v8::String::NewFromUtf8Literal(
              isolate, "Host callback arguments exceed maximum frame size")));
      return;
    }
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

  MbtContextCore *ctx_core = lookup_and_retain_context(core, context_id);
  ActiveHostCallFrame frame;
  frame.ctx_core = ctx_core;
  moonbit_bytes_t reply = nullptr;
  {
    HostFrameGuard frame_guard(&frame);
    // MoonBit's native calling convention borrows function parameters (caller owns
    // args_bytes and must decref after return). Reply is returned with RC=1 (owned by C++).
    reply = dispatcher(context_id, slot_id, args_bytes);
  }
  if (ctx_core != nullptr) {
    ctx_core->release();
  }
  moonbit_decref(args_bytes);

  if (isolate->IsExecutionTerminating() ||
      core->terminate_requested.load(std::memory_order_acquire) ||
      core->oom_triggered.load(std::memory_order_acquire) ||
      core->timeout_triggered.load(std::memory_order_acquire)) {
    if (reply != nullptr) {
      moonbit_decref(reply);
    }
    return;
  }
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

  if (tag == 0u) {
    v8::Local<v8::String> payload_str;
    if (!v8::String::NewFromUtf8(
             isolate, payload.data(), v8::NewStringType::kNormal,
             static_cast<int>(payload.size()))
             .ToLocal(&payload_str)) {
      isolate->ThrowException(v8::Exception::Error(
          v8::String::NewFromUtf8Literal(isolate, "Failed to decode host reply")));
      return;
    }
    info.GetReturnValue().Set(payload_str);
  } else {
    // V8-P1-2: Match register_value_fn error subclass propagation & M1 anti-spoofing.
    isolate->ThrowException(make_js_exception_from_host_error(isolate, payload));
  }
}

v8::Local<v8::Value> make_js_exception_from_host_error(
    v8::Isolate *isolate,
    const std::string &raw_msg) {
  auto make_str = [&](const std::string &s) -> v8::Local<v8::String> {
    v8::Local<v8::String> out;
    if (v8::String::NewFromUtf8(
            isolate, s.data(), v8::NewStringType::kNormal,
            static_cast<int>(s.size()))
            .ToLocal(&out)) {
      return out;
    }
    return v8::String::NewFromUtf8Literal(isolate, "Host callback error");
  };

  // M1 fix: Only strip anchored V8Error::Show prefixes at offset 0 (prevents
  // substring spoofing via untrusted "): " text) and strip the matched JS error
  // class prefix so `.toString()` is not double-prefixed ("TypeError: TypeError: ...").
  const size_t nl = raw_msg.find('\n');
  const std::string first_line =
      nl == std::string::npos ? raw_msg : raw_msg.substr(0, nl);

  bool force_syntax = false;
  bool allow_class_dispatch = false;
  std::string body = first_line;

  auto strip_loc_prefix = [&](const char *prefix) -> bool {
    const size_t plen = std::strlen(prefix);
    if (first_line.rfind(prefix, 0) != 0) {
      return false;
    }
    const size_t close = first_line.find("): ", plen);
    if (close == std::string::npos) {
      return false;
    }
    // Verify location header only contains digits, '-', and ':'
    for (size_t i = plen; i < close; ++i) {
      const char c = first_line[i];
      if (!((c >= '0' && c <= '9') || c == '-' || c == ':')) {
        return false;
      }
    }
    body = first_line.substr(close + 3u);
    return true;
  };

  if (strip_loc_prefix("SyntaxError(")) {
    force_syntax = true;
    allow_class_dispatch = true;
  } else if (strip_loc_prefix("RuntimeError(") ||
             strip_loc_prefix("ModuleError(")) {
    allow_class_dispatch = true;
  } else if (first_line.rfind("InvalidArgument: ", 0) == 0) {
    body = first_line.substr(17u);
    allow_class_dispatch = true;
  }

  if (body.rfind("Uncaught ", 0) == 0) {
    body = body.substr(9u);
  }

  auto strip_type_prefix = [&](const char *type_prefix,
                               std::string *out_rest) -> bool {
    const size_t plen = std::strlen(type_prefix);
    if (body.rfind(type_prefix, 0) == 0) {
      size_t start = plen;
      if (start < body.size() && body[start] == ' ') {
        start += 1u;
      }
      *out_rest = body.substr(start);
      return true;
    }
    return false;
  };

  std::string msg_rest;
  if (force_syntax) {
    if (!strip_type_prefix("SyntaxError:", &msg_rest)) {
      msg_rest = body;
    }
    return v8::Exception::SyntaxError(make_str(msg_rest));
  }
  if (allow_class_dispatch) {
    if (strip_type_prefix("SyntaxError:", &msg_rest)) {
      return v8::Exception::SyntaxError(make_str(msg_rest));
    }
    if (strip_type_prefix("TypeError:", &msg_rest)) {
      return v8::Exception::TypeError(make_str(msg_rest));
    }
    if (strip_type_prefix("ReferenceError:", &msg_rest)) {
      return v8::Exception::ReferenceError(make_str(msg_rest));
    }
    if (strip_type_prefix("RangeError:", &msg_rest)) {
      return v8::Exception::RangeError(make_str(msg_rest));
    }
  }
  return v8::Exception::Error(make_str(raw_msg));
}

// Strongly-typed V8Value host callback trampoline (register_value_fn).
// Passes only 3 primitive Int32s to MoonBit FuncRef; args & return V8Value
// are exchanged via thread_local ActiveHostCallFrame without stringification.
void v8_value_host_callback_trampoline(
    const v8::FunctionCallbackInfo<v8::Value> &info) {
  v8::Isolate *isolate = info.GetIsolate();
  v8::HandleScope handle_scope(isolate);

  auto *core = static_cast<MbtIsolateCore *>(isolate->GetData(0));
  if (core == nullptr || core->disposed.load(std::memory_order_acquire)) {
    isolate->ThrowException(v8::Exception::Error(
        v8::String::NewFromUtf8Literal(isolate, "Isolate has been disposed")));
    return;
  }

  mbt_v8_value_host_dispatch_fn dispatcher =
      g_value_host_dispatcher.load(std::memory_order_acquire);
  if (dispatcher == nullptr) {
    isolate->ThrowException(v8::Exception::Error(
        v8::String::NewFromUtf8Literal(
            isolate, "Value host dispatcher not initialized")));
    return;
  }

  int32_t context_id = -1;
  int32_t slot_id = -1;
  v8::Local<v8::Data> cb_data = info.DataV2();
  if (!cb_data.IsEmpty() && cb_data->IsValue()) {
    v8::Local<v8::Value> cb_val = cb_data.As<v8::Value>();
    if (cb_val->IsBigInt()) {
      bool lossless = false;
      const uint64_t packed = cb_val.As<v8::BigInt>()->Uint64Value(&lossless);
      context_id = static_cast<int32_t>(packed >> 32);
      slot_id = static_cast<int32_t>(packed & 0xFFFFFFFFULL);
    }
  }

  const int argc = info.Length();
  const size_t max_frame_bytes = core->max_host_args_bytes;
  const size_t max_value_args = std::min<size_t>(
      max_frame_bytes < 4u ? 0u : (max_frame_bytes - 4u) / 4u, 65536u);
  if (argc < 0 || static_cast<size_t>(argc) > max_value_args) {
    isolate->ThrowException(v8::Exception::RangeError(
        v8::String::NewFromUtf8Literal(
            isolate, "Host callback argument count exceeds maximum limit")));
    return;
  }

  MbtContextCore *ctx_core = lookup_and_retain_context(core, context_id);
  if (ctx_core == nullptr) {
    isolate->ThrowException(v8::Exception::Error(
        v8::String::NewFromUtf8Literal(isolate, "Context has been disposed")));
    return;
  }

  ActiveHostCallFrame frame;
  frame.ctx_core = ctx_core;
  frame.value_info = &info;
  {
    HostFrameGuard frame_guard(&frame);
    dispatcher(context_id, slot_id, argc);

    if (!isolate->IsExecutionTerminating() &&
        !core->terminate_requested.load(std::memory_order_acquire) &&
        !core->oom_triggered.load(std::memory_order_acquire) &&
        !core->timeout_triggered.load(std::memory_order_acquire)) {
      if (frame.has_error) {
        isolate->ThrowException(
            make_js_exception_from_host_error(isolate, frame.return_err));
      } else if (frame.has_return && !frame.return_val.IsEmpty()) {
        info.GetReturnValue().Set(frame.return_val.Get(isolate));
      } else {
        info.GetReturnValue().SetUndefined();
      }
    }
  }
  ctx_core->release();
}

int32_t register_host_fn_impl(
    void *context_handle,
    moonbit_bytes_t name_utf8,
    int32_t slot_id,
    v8::FunctionCallback cb,
    moonbit_bytes_t *out_err) {
  MbtContextCore *ctx_core = nullptr;
  if (!validate_context_handle(context_handle, &ctx_core, out_err)) {
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }

  MbtIsolateCore *core = ctx_core->iso_core;
  CorePin core_pin(core);
  ContextPin ctx_pin(ctx_core);
  v8::Isolate *isolate = core->isolate;
  v8::Locker locker(isolate);
  v8::Isolate::Scope isolate_scope(isolate);
  v8::HandleScope handle_scope(isolate);
  v8::Local<v8::Context> context = ctx_core->global_ctx.Get(isolate);
  v8::Context::Scope context_scope(context);
  v8::TryCatch try_catch(isolate);
  EvalGuard eval_guard(core, 0);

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
    return write_try_catch_error(core, isolate, context, try_catch,
                                 MBT_V8_ERR_INVALID_ARG, out_err);
  }

  const uint64_t packed =
      (static_cast<uint64_t>(static_cast<uint32_t>(ctx_core->context_id)) << 32) |
      static_cast<uint64_t>(static_cast<uint32_t>(slot_id));
  v8::Local<v8::BigInt> slot_val = v8::BigInt::NewFromUnsigned(isolate, packed);
  v8::Local<v8::FunctionTemplate> tmpl =
      v8::FunctionTemplate::New(isolate, cb, slot_val);
  v8::Local<v8::Function> fn;
  if (!tmpl->GetFunction(context).ToLocal(&fn)) {
    return write_try_catch_error(core, isolate, context, try_catch,
                                 MBT_V8_ERR_RUNTIME, out_err);
  }
  fn->SetName(fn_name);

  bool ok = false;
  if (!context->Global()->Set(context, fn_name, fn).To(&ok) || !ok) {
    return write_try_catch_error(core, isolate, context, try_catch,
                                 MBT_V8_ERR_RUNTIME, out_err);
  }
  return MBT_V8_OK;
}

}  // namespace

}  // namespace mbt_v8

using namespace mbt_v8;

extern "C" {

MOONBIT_FFI_EXPORT
void mbt_v8_set_host_dispatcher(mbt_v8_host_dispatch_fn dispatcher) {
  g_host_dispatcher.store(dispatcher, std::memory_order_release);
}

MOONBIT_FFI_EXPORT
void mbt_v8_set_value_host_dispatcher(mbt_v8_value_host_dispatch_fn dispatcher) {
  g_value_host_dispatcher.store(dispatcher, std::memory_order_release);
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
  return register_host_fn_impl(
      context_handle, name_utf8, slot_id, v8_host_callback_trampoline, out_err);
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_register_value_fn(
    void *context_handle,
    moonbit_bytes_t name_utf8,
    int32_t slot_id,
    moonbit_bytes_t *out_err) {
  return register_host_fn_impl(
      context_handle, name_utf8, slot_id, v8_value_host_callback_trampoline, out_err);
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_new_value_fn(
    void *context_handle,
    moonbit_bytes_t name_utf8,
    int32_t slot_id,
    void **out_value,
    moonbit_bytes_t *out_err) {
  MbtContextCore *ctx_core = nullptr;
  if (!validate_context_handle(context_handle, &ctx_core, out_err)) {
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }

  MbtIsolateCore *core = ctx_core->iso_core;
  CorePin core_pin(core);
  ContextPin ctx_pin(ctx_core);
  v8::Isolate *isolate = core->isolate;
  v8::Global<v8::Value> *global_val = nullptr;

  {
    v8::Locker locker(isolate);
    v8::Isolate::Scope isolate_scope(isolate);
    v8::HandleScope handle_scope(isolate);
    v8::Local<v8::Context> context = ctx_core->global_ctx.Get(isolate);
    v8::Context::Scope context_scope(context);
    v8::TryCatch try_catch(isolate);
    EvalGuard eval_guard(core, 0);

    const uint64_t packed =
        (static_cast<uint64_t>(static_cast<uint32_t>(ctx_core->context_id)) << 32) |
        static_cast<uint64_t>(static_cast<uint32_t>(slot_id));
    v8::Local<v8::BigInt> slot_val =
        v8::BigInt::NewFromUnsigned(isolate, packed);
    if (slot_val.IsEmpty() ||
        is_terminated_or_requested(core, isolate, try_catch)) {
      return write_try_catch_error(core, isolate, context, try_catch,
                                   MBT_V8_ERR_RUNTIME, out_err);
    }
    v8::Local<v8::FunctionTemplate> tmpl = v8::FunctionTemplate::New(
        isolate, v8_value_host_callback_trampoline, slot_val);
    v8::Local<v8::Function> fn;
    if (tmpl.IsEmpty() || !tmpl->GetFunction(context).ToLocal(&fn) ||
        is_terminated_or_requested(core, isolate, try_catch)) {
      return write_try_catch_error(core, isolate, context, try_catch,
                                   MBT_V8_ERR_RUNTIME, out_err);
    }

    const int32_t name_len =
        name_utf8 != nullptr ? Moonbit_array_length(name_utf8) : 0;
    if (name_len > 0) {
      v8::Local<v8::String> fn_name;
      if (!v8::String::NewFromUtf8(
               isolate, reinterpret_cast<const char *>(name_utf8),
               v8::NewStringType::kNormal, name_len)
               .ToLocal(&fn_name) ||
          is_terminated_or_requested(core, isolate, try_catch)) {
        return write_try_catch_error(core, isolate, context, try_catch,
                                     MBT_V8_ERR_INVALID_ARG, out_err);
      }
      fn->SetName(fn_name);
      if (is_terminated_or_requested(core, isolate, try_catch)) {
        return write_termination_error(core, out_err);
      }
    }

    global_val = new v8::Global<v8::Value>(isolate, fn);
  }

  replace_obj_ref(out_value,
                  make_value_handle(core, global_val, MBT_V8_VAL_FUNCTION));
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_host_current_context(
    void **out_context,
    int32_t *out_isolate_id,
    int32_t *out_context_id) {
  ActiveHostCallFrame *frame = g_active_host_frame;
  if (frame == nullptr || frame->ctx_core == nullptr ||
      frame->ctx_core->iso_core == nullptr) {
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }
  MbtContextCore *ctx_core = frame->ctx_core;
  MbtIsolateCore *iso_core = ctx_core->iso_core;

  ctx_core->retain();
  auto *ctx_h = static_cast<MbtContextHandle *>(
      moonbit_make_external_object(mbt_context_finalizer, sizeof(MbtContextHandle)));
  ctx_h->ctx_core = ctx_core;
  ctx_h->is_owner = false;
  ctx_h->released = false;

  replace_obj_ref(out_context, ctx_h);
  if (out_isolate_id != nullptr) {
    *out_isolate_id = iso_core->isolate_id;
  }
  if (out_context_id != nullptr) {
    *out_context_id = ctx_core->context_id;
  }
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_host_get_arg_value(int32_t index, void **out_value) {
  ActiveHostCallFrame *frame = g_active_host_frame;
  if (frame == nullptr || frame->ctx_core == nullptr ||
      frame->ctx_core->iso_core == nullptr || frame->value_info == nullptr) {
    return MBT_V8_ERR_INVALID_ARG;
  }
  if (index < 0 || index >= frame->value_info->Length()) {
    return MBT_V8_ERR_INVALID_ARG;
  }
  MbtIsolateCore *core = frame->ctx_core->iso_core;
  v8::Isolate *isolate = core->isolate;
  v8::HandleScope handle_scope(isolate);
  v8::Local<v8::Value> arg = (*frame->value_info)[index];
  int32_t tag = classify_v8_value(arg);
  auto *global_val = new v8::Global<v8::Value>(isolate, arg);
  replace_obj_ref(out_value, make_value_handle(core, global_val, tag));
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_host_set_return_value(void *value_handle) {
  ActiveHostCallFrame *frame = g_active_host_frame;
  if (frame == nullptr || frame->ctx_core == nullptr ||
      frame->ctx_core->iso_core == nullptr) {
    return MBT_V8_ERR_INVALID_ARG;
  }
  // V8-P1-3: Explicit disposed checks on active host context and isolate.
  if (frame->ctx_core->disposed.load(std::memory_order_acquire) ||
      frame->ctx_core->iso_core->disposed.load(std::memory_order_acquire)) {
    frame->has_error = true;
    frame->has_return = false;
    frame->return_val.Reset();
    frame->return_err = "Context or Isolate has been disposed";
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }
  auto *val_h = static_cast<MbtValueHandle *>(value_handle);
  if (val_h == nullptr || val_h->released || val_h->core == nullptr ||
      val_h->global_val == nullptr || val_h->global_val->IsEmpty()) {
    frame->has_error = true;
    frame->has_return = false;
    frame->return_val.Reset();
    frame->return_err = "Host callback returned a disposed V8Value";
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }
  if (val_h->core != frame->ctx_core->iso_core) {
    frame->has_error = true;
    frame->has_return = false;
    frame->return_val.Reset();
    frame->return_err = "Host callback returned a V8Value from a different Isolate";
    return MBT_V8_ERR_INVALID_ARG;
  }
  v8::Isolate *isolate = frame->ctx_core->iso_core->isolate;
  v8::HandleScope handle_scope(isolate);
  frame->has_error = false;
  frame->return_err.clear();
  frame->return_val.Reset(isolate, val_h->global_val->Get(isolate));
  frame->has_return = true;
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
void mbt_v8_host_set_return_error(moonbit_bytes_t err_utf8) {
  ActiveHostCallFrame *frame = g_active_host_frame;
  if (frame == nullptr) {
    return;
  }
  const int32_t len = err_utf8 != nullptr ? Moonbit_array_length(err_utf8) : 0;
  frame->has_return = false;
  frame->return_val.Reset();
  frame->has_error = true;
  if (len > 0) {
    frame->return_err.assign(reinterpret_cast<const char *>(err_utf8),
                             static_cast<size_t>(len));
  } else {
    frame->return_err = "Host callback error";
  }
}

}  // extern "C"
