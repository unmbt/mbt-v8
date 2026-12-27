#include "shim_internal.h"

namespace mbt_v8 {

void mbt_value_finalizer(void *ptr) {
  mbt_v8_value_dispose(ptr);
}

}  // namespace mbt_v8

using namespace mbt_v8;

extern "C" {

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_eval_utf8(
    void *context_handle,
    moonbit_bytes_t code_utf8,
    moonbit_bytes_t filename_utf8,
    int32_t timeout_ms,
    moonbit_bytes_t *out_result_utf8,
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
  // H1 fix: EvalGuard stays armed until after write_try_catch_error() finishes.
  EvalGuard eval_guard(core, timeout_ms);

  const int32_t code_len =
      code_utf8 != nullptr ? Moonbit_array_length(code_utf8) : 0;
  v8::Local<v8::String> source;
  if (!v8::String::NewFromUtf8(
           isolate, reinterpret_cast<const char *>(code_utf8),
           v8::NewStringType::kNormal, code_len)
           .ToLocal(&source)) {
    return write_try_catch_error(core, isolate, context, try_catch,
                                 MBT_V8_ERR_INVALID_ARG, out_err);
  }

  const int32_t fname_len =
      filename_utf8 != nullptr ? Moonbit_array_length(filename_utf8) : 0;
  v8::Local<v8::String> fname;
  if (!v8::String::NewFromUtf8(
           isolate, reinterpret_cast<const char *>(filename_utf8),
           v8::NewStringType::kNormal, fname_len)
           .ToLocal(&fname)) {
    return write_try_catch_error(core, isolate, context, try_catch,
                                 MBT_V8_ERR_INVALID_ARG, out_err);
  }

  v8::ScriptOrigin origin(fname);
  v8::Local<v8::Script> script;
  if (!v8::Script::Compile(context, source, &origin).ToLocal(&script) ||
      is_terminated_or_requested(core, isolate, try_catch)) {
    return write_try_catch_error(core, isolate, context, try_catch,
                                 MBT_V8_ERR_SYNTAX, out_err);
  }

  v8::Local<v8::Value> result;
  if (!script->Run(context).ToLocal(&result) ||
      is_terminated_or_requested(core, isolate, try_catch)) {
    return write_try_catch_error(core, isolate, context, try_catch,
                                 MBT_V8_ERR_RUNTIME, out_err);
  }

  v8::Local<v8::String> result_str;
  if (!result->ToString(context).ToLocal(&result_str) ||
      is_terminated_or_requested(core, isolate, try_catch)) {
    return write_try_catch_error(core, isolate, context, try_catch,
                                 MBT_V8_ERR_RUNTIME, out_err);
  }

  eval_guard.stop_watchdog();
  v8::String::Utf8Value utf8(isolate, result_str);
  const char *raw_str = *utf8 != nullptr ? *utf8 : "";
  const size_t raw_len =
      *utf8 != nullptr ? static_cast<size_t>(utf8.length()) : 0u;
  replace_bytes_ref(out_result_utf8, make_bytes_from_ptr(raw_str, raw_len));
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_eval_utf16(
    void *context_handle,
    moonbit_string_t code_utf16,
    moonbit_string_t filename_utf16,
    int32_t timeout_ms,
    moonbit_string_t *out_result_utf16,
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
  EvalGuard eval_guard(core, timeout_ms);

  v8::Local<v8::String> source;
  if (!make_v8_string_from_moonbit(isolate, code_utf16).ToLocal(&source)) {
    return write_try_catch_error(core, isolate, context, try_catch,
                                 MBT_V8_ERR_INVALID_ARG, out_err);
  }

  v8::Local<v8::String> fname;
  if (!make_v8_string_from_moonbit(isolate, filename_utf16).ToLocal(&fname)) {
    return write_try_catch_error(core, isolate, context, try_catch,
                                 MBT_V8_ERR_INVALID_ARG, out_err);
  }

  v8::ScriptOrigin origin(fname);
  v8::Local<v8::Script> script;
  if (!v8::Script::Compile(context, source, &origin).ToLocal(&script) ||
      is_terminated_or_requested(core, isolate, try_catch)) {
    return write_try_catch_error(core, isolate, context, try_catch,
                                 MBT_V8_ERR_SYNTAX, out_err);
  }

  v8::Local<v8::Value> result;
  if (!script->Run(context).ToLocal(&result) ||
      is_terminated_or_requested(core, isolate, try_catch)) {
    return write_try_catch_error(core, isolate, context, try_catch,
                                 MBT_V8_ERR_RUNTIME, out_err);
  }

  v8::Local<v8::String> result_str;
  if (!result->ToString(context).ToLocal(&result_str) ||
      is_terminated_or_requested(core, isolate, try_catch)) {
    return write_try_catch_error(core, isolate, context, try_catch,
                                 MBT_V8_ERR_RUNTIME, out_err);
  }

  eval_guard.stop_watchdog();
  replace_string_ref(out_result_utf16,
                     make_moonbit_string_from_v8(isolate, result_str));
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_eval_value_utf16(
    void *context_handle,
    moonbit_string_t code_utf16,
    moonbit_string_t filename_utf16,
    int32_t timeout_ms,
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
  int32_t type_tag = MBT_V8_VAL_UNDEFINED;

  {
    v8::Locker locker(isolate);
    v8::Isolate::Scope isolate_scope(isolate);
    v8::HandleScope handle_scope(isolate);
    v8::Local<v8::Context> context = ctx_core->global_ctx.Get(isolate);
    v8::Context::Scope context_scope(context);
    v8::TryCatch try_catch(isolate);
    EvalGuard eval_guard(core, timeout_ms);

    v8::Local<v8::String> source;
    if (!make_v8_string_from_moonbit(isolate, code_utf16).ToLocal(&source)) {
      return write_try_catch_error(core, isolate, context, try_catch,
                                   MBT_V8_ERR_INVALID_ARG, out_err);
    }

    v8::Local<v8::String> fname;
    if (!make_v8_string_from_moonbit(isolate, filename_utf16).ToLocal(&fname)) {
      return write_try_catch_error(core, isolate, context, try_catch,
                                   MBT_V8_ERR_INVALID_ARG, out_err);
    }

    v8::ScriptOrigin origin(fname);
    v8::Local<v8::Script> script;
    if (!v8::Script::Compile(context, source, &origin).ToLocal(&script) ||
        is_terminated_or_requested(core, isolate, try_catch)) {
      return write_try_catch_error(core, isolate, context, try_catch,
                                   MBT_V8_ERR_SYNTAX, out_err);
    }

    v8::Local<v8::Value> result;
    if (!script->Run(context).ToLocal(&result) ||
        is_terminated_or_requested(core, isolate, try_catch)) {
      return write_try_catch_error(core, isolate, context, try_catch,
                                   MBT_V8_ERR_RUNTIME, out_err);
    }

    eval_guard.stop_watchdog();
    type_tag = classify_v8_value(result);
    global_val = new v8::Global<v8::Value>(isolate, result);
  }

  replace_obj_ref(out_value, make_value_handle(core, global_val, type_tag));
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
int32_t mbt_v8_value_new_primitive(
    void *context_handle,
    int32_t kind,
    int32_t bool_val,
    double num_val,
    moonbit_string_t str_val,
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
  int32_t type_tag = MBT_V8_VAL_UNDEFINED;

  {
    v8::Locker locker(isolate);
    v8::Isolate::Scope isolate_scope(isolate);
    v8::HandleScope handle_scope(isolate);
    v8::Local<v8::Context> context = ctx_core->global_ctx.Get(isolate);
    v8::Context::Scope context_scope(context);
    v8::TryCatch try_catch(isolate);
    EvalGuard eval_guard(core, 0);

    v8::Local<v8::Value> val;
    switch (kind) {
      case MBT_V8_VAL_UNDEFINED:
        val = v8::Undefined(isolate);
        break;
      case MBT_V8_VAL_NULL:
        val = v8::Null(isolate);
        break;
      case MBT_V8_VAL_BOOLEAN:
        val = v8::Boolean::New(isolate, bool_val != 0);
        break;
      case MBT_V8_VAL_NUMBER:
        val = v8::Number::New(isolate, num_val);
        break;
      case MBT_V8_VAL_STRING: {
        v8::Local<v8::String> s;
        if (!make_v8_string_from_moonbit(isolate, str_val).ToLocal(&s) ||
            is_terminated_or_requested(core, isolate, try_catch)) {
          return write_try_catch_error(core, isolate, context, try_catch,
                                       MBT_V8_ERR_INVALID_ARG, out_err);
        }
        val = s;
        break;
      }
      default:
        write_error_frame(out_err, -1, -1, "Unsupported primitive value kind", "");
        return MBT_V8_ERR_INVALID_ARG;
    }

    if (val.IsEmpty() || is_terminated_or_requested(core, isolate, try_catch)) {
      return write_try_catch_error(core, isolate, context, try_catch,
                                   MBT_V8_ERR_RUNTIME, out_err);
    }

    type_tag = classify_v8_value(val);
    global_val = new v8::Global<v8::Value>(isolate, val);
  }

  replace_obj_ref(out_value, make_value_handle(core, global_val, type_tag));
  return MBT_V8_OK;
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
int32_t mbt_v8_value_to_utf16(
    void *context_handle,
    void *value_handle,
    moonbit_string_t *out_utf16,
    moonbit_bytes_t *out_err) {
  MbtContextCore *ctx_core = nullptr;
  MbtValueHandle *val_h = nullptr;
  mbt_v8_status_t err_status = MBT_V8_OK;
  if (!validate_context_and_value(context_handle, value_handle, &ctx_core, &val_h,
                                  out_err, &err_status)) {
    return err_status;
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

  v8::Local<v8::Value> val = val_h->global_val->Get(isolate);
  v8::Local<v8::String> str;
  if (!val->ToString(context).ToLocal(&str) ||
      is_terminated_or_requested(core, isolate, try_catch)) {
    return write_try_catch_error(core, isolate, context, try_catch,
                                 MBT_V8_ERR_RUNTIME, out_err);
  }
  replace_string_ref(out_utf16, make_moonbit_string_from_v8(isolate, str));
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_to_json(
    void *context_handle,
    void *value_handle,
    moonbit_bytes_t *out_json_utf8,
    moonbit_bytes_t *out_err) {
  MbtContextCore *ctx_core = nullptr;
  MbtValueHandle *val_h = nullptr;
  mbt_v8_status_t err_status = MBT_V8_OK;
  if (!validate_context_and_value(context_handle, value_handle, &ctx_core, &val_h,
                                  out_err, &err_status)) {
    return err_status;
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

  v8::Local<v8::Value> val = val_h->global_val->Get(isolate);
  v8::Local<v8::String> json_str;
  if (!v8::JSON::Stringify(context, val).ToLocal(&json_str) ||
      is_terminated_or_requested(core, isolate, try_catch)) {
    if (try_catch.HasCaught() ||
        is_terminated_or_requested(core, isolate, try_catch)) {
      return write_try_catch_error(core, isolate, context, try_catch,
                                   MBT_V8_ERR_RUNTIME, out_err);
    }
    write_error_frame(out_err, -1, -1,
                      "Value cannot be serialized to JSON", "");
    return MBT_V8_ERR_INVALID_ARG;
  }

  v8::String::Utf8Value utf8(isolate, json_str);
  const char *raw = *utf8 != nullptr ? *utf8 : "";
  const size_t len = *utf8 != nullptr ? static_cast<size_t>(utf8.length()) : 0u;
  replace_bytes_ref(out_json_utf8, make_bytes_from_ptr(raw, len));
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_to_double(
    void *context_handle,
    void *value_handle,
    double *out_double,
    moonbit_bytes_t *out_err) {
  MbtContextCore *ctx_core = nullptr;
  MbtValueHandle *val_h = nullptr;
  mbt_v8_status_t err_status = MBT_V8_OK;
  if (!validate_context_and_value(context_handle, value_handle, &ctx_core, &val_h,
                                  out_err, &err_status)) {
    return err_status;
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

  v8::Local<v8::Value> val = val_h->global_val->Get(isolate);
  double num = 0.0;
  if (!val->NumberValue(context).To(&num) ||
      is_terminated_or_requested(core, isolate, try_catch)) {
    return write_try_catch_error(core, isolate, context, try_catch,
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
  MbtContextCore *ctx_core = nullptr;
  MbtValueHandle *val_h = nullptr;
  mbt_v8_status_t err_status = MBT_V8_OK;
  if (!validate_context_and_value(context_handle, value_handle, &ctx_core, &val_h,
                                  out_err, &err_status)) {
    return err_status;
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
  MbtContextCore *ctx_core = nullptr;
  MbtValueHandle *val_h = nullptr;
  mbt_v8_status_t err_status = MBT_V8_OK;
  if (!validate_context_and_value(context_handle, value_handle, &ctx_core, &val_h,
                                  out_err, &err_status)) {
    return err_status;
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
    const size_t len = *utf8 != nullptr ? static_cast<size_t>(utf8.length()) : 0u;
    if (len > static_cast<size_t>(INT32_MAX)) {
      write_error_frame(out_err, -1, -1, "String exceeds Int32 byte length limit", "");
      return MBT_V8_ERR_INVALID_ARG;
    }
    replace_bytes_ref(out_bytes, make_bytes_from_ptr(raw, len));
    return MBT_V8_OK;
  }

  write_error_frame(
      out_err, -1, -1,
      "Expected Uint8Array, ArrayBufferView, ArrayBuffer, or String", "");
  return MBT_V8_ERR_INVALID_ARG;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_global_object(
    void *context_handle,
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
    v8::Local<v8::Object> global_obj = context->Global();
    global_val = new v8::Global<v8::Value>(isolate, global_obj);
  }

  replace_obj_ref(out_value,
                  make_value_handle(core, global_val, MBT_V8_VAL_OBJECT));
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_new_int32(
    void *context_handle,
    int32_t int_val,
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

    v8::Local<v8::Value> val = v8::Integer::New(isolate, int_val);
    if (val.IsEmpty() || is_terminated_or_requested(core, isolate, try_catch)) {
      return write_try_catch_error(core, isolate, context, try_catch,
                                   MBT_V8_ERR_RUNTIME, out_err);
    }
    global_val = new v8::Global<v8::Value>(isolate, val);
  }

  replace_obj_ref(out_value,
                  make_value_handle(core, global_val, MBT_V8_VAL_NUMBER));
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_new_object(
    void *context_handle,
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

    v8::Local<v8::Object> obj = v8::Object::New(isolate);
    if (obj.IsEmpty() || is_terminated_or_requested(core, isolate, try_catch)) {
      return write_try_catch_error(core, isolate, context, try_catch,
                                   MBT_V8_ERR_RUNTIME, out_err);
    }
    global_val = new v8::Global<v8::Value>(isolate, obj);
  }

  replace_obj_ref(out_value,
                  make_value_handle(core, global_val, MBT_V8_VAL_OBJECT));
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_new_array(
    void *context_handle,
    int32_t length,
    void **out_value,
    moonbit_bytes_t *out_err) {
  MbtContextCore *ctx_core = nullptr;
  if (!validate_context_handle(context_handle, &ctx_core, out_err)) {
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }
  if (length < 0) {
    write_error_frame(out_err, -1, -1, "Array length must be >= 0", "");
    return MBT_V8_ERR_INVALID_ARG;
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

    v8::Local<v8::Array> arr = v8::Array::New(isolate, length);
    if (arr.IsEmpty() || is_terminated_or_requested(core, isolate, try_catch)) {
      return write_try_catch_error(core, isolate, context, try_catch,
                                   MBT_V8_ERR_RUNTIME, out_err);
    }
    global_val = new v8::Global<v8::Value>(isolate, arr);
  }

  replace_obj_ref(out_value,
                  make_value_handle(core, global_val, MBT_V8_VAL_ARRAY));
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_new_uint8_array(
    void *context_handle,
    moonbit_bytes_t data,
    void **out_value,
    moonbit_bytes_t *out_err) {
  MbtContextCore *ctx_core = nullptr;
  if (!validate_context_handle(context_handle, &ctx_core, out_err)) {
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }

  const int32_t len = data != nullptr ? Moonbit_array_length(data) : 0;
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

    const size_t req_len = static_cast<size_t>(len);
    if (core->bounded_allocator != nullptr &&
        !core->bounded_allocator->can_allocate(req_len)) {
      if (req_len <= core->max_heap_bytes) {
        isolate->LowMemoryNotification();
      }
      if (!core->bounded_allocator->can_allocate(req_len)) {
        write_error_frame(
            out_err, -1, -1,
            "Uint8Array allocation exceeds Isolate max_heap_mb limit", "");
        return MBT_V8_ERR_OUT_OF_MEMORY;
      }
    }

    std::shared_ptr<v8::BackingStore> bs = v8::ArrayBuffer::NewBackingStore(
        isolate, req_len,
        len > 0 ? v8::BackingStoreInitializationMode::kUninitialized
                : v8::BackingStoreInitializationMode::kZeroInitialized,
        v8::BackingStoreOnFailureMode::kReturnNull);
    if (!bs) {
      write_error_frame(out_err, -1, -1,
                        "Failed to allocate Uint8Array BackingStore", "");
      return core->max_heap_bytes > 0 ? MBT_V8_ERR_OUT_OF_MEMORY
                                      : MBT_V8_ERR_INTERNAL;
    }
    if (len > 0 && bs->Data() != nullptr) {
      std::memcpy(bs->Data(), data, req_len);
    }

    v8::Local<v8::ArrayBuffer> ab =
        v8::ArrayBuffer::New(isolate, std::move(bs));
    if (ab.IsEmpty() || is_terminated_or_requested(core, isolate, try_catch)) {
      return write_try_catch_error(core, isolate, context, try_catch,
                                   MBT_V8_ERR_RUNTIME, out_err);
    }
    v8::Local<v8::Uint8Array> u8 = v8::Uint8Array::New(ab, 0, req_len);
    if (u8.IsEmpty() || is_terminated_or_requested(core, isolate, try_catch)) {
      return write_try_catch_error(core, isolate, context, try_catch,
                                   MBT_V8_ERR_RUNTIME, out_err);
    }
    global_val = new v8::Global<v8::Value>(isolate, u8);
  }

  replace_obj_ref(out_value,
                  make_value_handle(core, global_val, MBT_V8_VAL_UINT8_ARRAY));
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_to_int32(
    void *context_handle,
    void *value_handle,
    int32_t timeout_ms,
    int32_t *out_int32,
    moonbit_bytes_t *out_err) {
  MbtContextCore *ctx_core = nullptr;
  MbtValueHandle *val_h = nullptr;
  mbt_v8_status_t err_status = MBT_V8_OK;
  if (!validate_context_and_value(context_handle, value_handle, &ctx_core,
                                  &val_h, out_err, &err_status)) {
    return err_status;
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
  EvalGuard eval_guard(core, timeout_ms);

  v8::Local<v8::Value> val = val_h->global_val->Get(isolate);
  int32_t num = 0;
  if (!val->Int32Value(context).To(&num) ||
      is_terminated_or_requested(core, isolate, try_catch)) {
    return write_try_catch_error(core, isolate, context, try_catch,
                                 MBT_V8_ERR_RUNTIME, out_err);
  }
  eval_guard.stop_watchdog();
  if (out_int32 != nullptr) {
    *out_int32 = num;
  }
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_get_property(
    void *context_handle,
    void *obj_handle,
    moonbit_string_t key_utf16,
    int32_t timeout_ms,
    void **out_value,
    moonbit_bytes_t *out_err) {
  MbtContextCore *ctx_core = nullptr;
  MbtValueHandle *obj_h = nullptr;
  mbt_v8_status_t err_status = MBT_V8_OK;
  if (!validate_context_and_value(context_handle, obj_handle, &ctx_core, &obj_h,
                                  out_err, &err_status)) {
    return err_status;
  }

  MbtIsolateCore *core = ctx_core->iso_core;
  CorePin core_pin(core);
  ContextPin ctx_pin(ctx_core);
  v8::Isolate *isolate = core->isolate;
  v8::Global<v8::Value> *global_val = nullptr;
  int32_t type_tag = MBT_V8_VAL_UNDEFINED;

  {
    v8::Locker locker(isolate);
    v8::Isolate::Scope isolate_scope(isolate);
    v8::HandleScope handle_scope(isolate);
    v8::Local<v8::Context> context = ctx_core->global_ctx.Get(isolate);
    v8::Context::Scope context_scope(context);
    v8::TryCatch try_catch(isolate);
    EvalGuard eval_guard(core, timeout_ms);

    v8::Local<v8::Value> raw_obj = obj_h->global_val->Get(isolate);
    if (!raw_obj->IsObject()) {
      write_error_frame(out_err, -1, -1,
                        "Expected an Object value for get_property", "");
      return MBT_V8_ERR_INVALID_ARG;
    }
    v8::Local<v8::String> key_str;
    if (!make_v8_string_from_moonbit(isolate, key_utf16).ToLocal(&key_str)) {
      return write_try_catch_error(core, isolate, context, try_catch,
                                   MBT_V8_ERR_INVALID_ARG, out_err);
    }

    v8::Local<v8::Value> prop_val;
    if (!raw_obj.As<v8::Object>()->Get(context, key_str).ToLocal(&prop_val) ||
        is_terminated_or_requested(core, isolate, try_catch)) {
      return write_try_catch_error(core, isolate, context, try_catch,
                                   MBT_V8_ERR_RUNTIME, out_err);
    }

    eval_guard.stop_watchdog();
    type_tag = classify_v8_value(prop_val);
    global_val = new v8::Global<v8::Value>(isolate, prop_val);
  }

  replace_obj_ref(out_value, make_value_handle(core, global_val, type_tag));
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_set_property(
    void *context_handle,
    void *obj_handle,
    moonbit_string_t key_utf16,
    void *val_handle,
    int32_t timeout_ms,
    moonbit_bytes_t *out_err) {
  MbtContextCore *ctx_core = nullptr;
  MbtValueHandle *obj_h = nullptr;
  mbt_v8_status_t err_status = MBT_V8_OK;
  if (!validate_context_and_value(context_handle, obj_handle, &ctx_core, &obj_h,
                                  out_err, &err_status)) {
    return err_status;
  }
  MbtContextCore *val_ctx_core = nullptr;
  MbtValueHandle *val_h = nullptr;
  if (!validate_context_and_value(context_handle, val_handle, &val_ctx_core,
                                  &val_h, out_err, &err_status)) {
    return err_status;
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
  EvalGuard eval_guard(core, timeout_ms);

  v8::Local<v8::Value> raw_obj = obj_h->global_val->Get(isolate);
  if (!raw_obj->IsObject()) {
    write_error_frame(out_err, -1, -1,
                      "Expected an Object value for set_property", "");
    return MBT_V8_ERR_INVALID_ARG;
  }
  v8::Local<v8::String> key_str;
  if (!make_v8_string_from_moonbit(isolate, key_utf16).ToLocal(&key_str)) {
    return write_try_catch_error(core, isolate, context, try_catch,
                                 MBT_V8_ERR_INVALID_ARG, out_err);
  }
  v8::Local<v8::Value> val = val_h->global_val->Get(isolate);

  bool ok = false;
  if (!raw_obj.As<v8::Object>()->Set(context, key_str, val).To(&ok) ||
      is_terminated_or_requested(core, isolate, try_catch)) {
    return write_try_catch_error(core, isolate, context, try_catch,
                                 MBT_V8_ERR_RUNTIME, out_err);
  }
  eval_guard.stop_watchdog();
  if (!ok) {
    write_error_frame(out_err, -1, -1,
                      "Failed to set property on target object", "");
    return MBT_V8_ERR_RUNTIME;
  }
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_delete_property(
    void *context_handle,
    void *obj_handle,
    moonbit_string_t key_utf16,
    int32_t timeout_ms,
    int32_t *out_deleted,
    moonbit_bytes_t *out_err) {
  MbtContextCore *ctx_core = nullptr;
  MbtValueHandle *obj_h = nullptr;
  mbt_v8_status_t err_status = MBT_V8_OK;
  if (!validate_context_and_value(context_handle, obj_handle, &ctx_core, &obj_h,
                                  out_err, &err_status)) {
    return err_status;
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
  EvalGuard eval_guard(core, timeout_ms);

  v8::Local<v8::Value> raw_obj = obj_h->global_val->Get(isolate);
  if (!raw_obj->IsObject()) {
    write_error_frame(out_err, -1, -1,
                      "Expected an Object value for delete_property", "");
    return MBT_V8_ERR_INVALID_ARG;
  }
  v8::Local<v8::String> key_str;
  if (!make_v8_string_from_moonbit(isolate, key_utf16).ToLocal(&key_str)) {
    return write_try_catch_error(core, isolate, context, try_catch,
                                 MBT_V8_ERR_INVALID_ARG, out_err);
  }

  bool deleted = false;
  if (!raw_obj.As<v8::Object>()->Delete(context, key_str).To(&deleted) ||
      is_terminated_or_requested(core, isolate, try_catch)) {
    return write_try_catch_error(core, isolate, context, try_catch,
                                 MBT_V8_ERR_RUNTIME, out_err);
  }
  eval_guard.stop_watchdog();
  if (out_deleted != nullptr) {
    *out_deleted = deleted ? 1 : 0;
  }
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_get_index(
    void *context_handle,
    void *obj_handle,
    int32_t index,
    int32_t timeout_ms,
    void **out_value,
    moonbit_bytes_t *out_err) {
  MbtContextCore *ctx_core = nullptr;
  MbtValueHandle *obj_h = nullptr;
  mbt_v8_status_t err_status = MBT_V8_OK;
  if (!validate_context_and_value(context_handle, obj_handle, &ctx_core, &obj_h,
                                  out_err, &err_status)) {
    return err_status;
  }
  if (index < 0) {
    write_error_frame(out_err, -1, -1, "Index must be >= 0", "");
    return MBT_V8_ERR_INVALID_ARG;
  }

  MbtIsolateCore *core = ctx_core->iso_core;
  CorePin core_pin(core);
  ContextPin ctx_pin(ctx_core);
  v8::Isolate *isolate = core->isolate;
  v8::Global<v8::Value> *global_val = nullptr;
  int32_t type_tag = MBT_V8_VAL_UNDEFINED;

  {
    v8::Locker locker(isolate);
    v8::Isolate::Scope isolate_scope(isolate);
    v8::HandleScope handle_scope(isolate);
    v8::Local<v8::Context> context = ctx_core->global_ctx.Get(isolate);
    v8::Context::Scope context_scope(context);
    v8::TryCatch try_catch(isolate);
    EvalGuard eval_guard(core, timeout_ms);

    v8::Local<v8::Value> raw_obj = obj_h->global_val->Get(isolate);
    if (!raw_obj->IsObject()) {
      write_error_frame(out_err, -1, -1,
                        "Expected an Object value for get_index", "");
      return MBT_V8_ERR_INVALID_ARG;
    }

    v8::Local<v8::Value> elem;
    if (!raw_obj.As<v8::Object>()
             ->Get(context, static_cast<uint32_t>(index))
             .ToLocal(&elem) ||
        is_terminated_or_requested(core, isolate, try_catch)) {
      return write_try_catch_error(core, isolate, context, try_catch,
                                   MBT_V8_ERR_RUNTIME, out_err);
    }

    eval_guard.stop_watchdog();
    type_tag = classify_v8_value(elem);
    global_val = new v8::Global<v8::Value>(isolate, elem);
  }

  replace_obj_ref(out_value, make_value_handle(core, global_val, type_tag));
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_set_index(
    void *context_handle,
    void *obj_handle,
    int32_t index,
    void *val_handle,
    int32_t timeout_ms,
    moonbit_bytes_t *out_err) {
  MbtContextCore *ctx_core = nullptr;
  MbtValueHandle *obj_h = nullptr;
  mbt_v8_status_t err_status = MBT_V8_OK;
  if (!validate_context_and_value(context_handle, obj_handle, &ctx_core, &obj_h,
                                  out_err, &err_status)) {
    return err_status;
  }
  MbtContextCore *val_ctx_core = nullptr;
  MbtValueHandle *val_h = nullptr;
  if (!validate_context_and_value(context_handle, val_handle, &val_ctx_core,
                                  &val_h, out_err, &err_status)) {
    return err_status;
  }
  if (index < 0) {
    write_error_frame(out_err, -1, -1, "Index must be >= 0", "");
    return MBT_V8_ERR_INVALID_ARG;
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
  EvalGuard eval_guard(core, timeout_ms);

  v8::Local<v8::Value> raw_obj = obj_h->global_val->Get(isolate);
  if (!raw_obj->IsObject()) {
    write_error_frame(out_err, -1, -1,
                      "Expected an Object value for set_index", "");
    return MBT_V8_ERR_INVALID_ARG;
  }
  v8::Local<v8::Value> val = val_h->global_val->Get(isolate);

  bool ok = false;
  if (!raw_obj.As<v8::Object>()
           ->Set(context, static_cast<uint32_t>(index), val)
           .To(&ok) ||
      is_terminated_or_requested(core, isolate, try_catch)) {
    return write_try_catch_error(core, isolate, context, try_catch,
                                 MBT_V8_ERR_RUNTIME, out_err);
  }
  eval_guard.stop_watchdog();
  if (!ok) {
    write_error_frame(out_err, -1, -1, "Failed to set index on target object",
                      "");
    return MBT_V8_ERR_RUNTIME;
  }
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_array_length(
    void *context_handle,
    void *val_handle,
    int32_t *out_len,
    moonbit_bytes_t *out_err) {
  MbtContextCore *ctx_core = nullptr;
  MbtValueHandle *val_h = nullptr;
  mbt_v8_status_t err_status = MBT_V8_OK;
  if (!validate_context_and_value(context_handle, val_handle, &ctx_core, &val_h,
                                  out_err, &err_status)) {
    return err_status;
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

  v8::Local<v8::Value> val = val_h->global_val->Get(isolate);
  if (!val->IsArray()) {
    write_error_frame(out_err, -1, -1, "Expected a JavaScript Array", "");
    return MBT_V8_ERR_INVALID_ARG;
  }
  const uint32_t len = val.As<v8::Array>()->Length();
  if (len > static_cast<uint32_t>(INT32_MAX)) {
    write_error_frame(out_err, -1, -1, "Array length exceeds Int32 limit", "");
    return MBT_V8_ERR_INVALID_ARG;
  }
  if (out_len != nullptr) {
    *out_len = static_cast<int32_t>(len);
  }
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_call(
    void *context_handle,
    void *fn_handle,
    void *recv_handle,
    void **args_handles,
    int32_t timeout_ms,
    void **out_value,
    moonbit_bytes_t *out_err) {
  MbtContextCore *ctx_core = nullptr;
  MbtValueHandle *fn_h = nullptr;
  mbt_v8_status_t err_status = MBT_V8_OK;
  if (!validate_context_and_value(context_handle, fn_handle, &ctx_core, &fn_h,
                                  out_err, &err_status)) {
    return err_status;
  }
  MbtContextCore *recv_ctx_core = nullptr;
  MbtValueHandle *recv_h = nullptr;
  if (!validate_context_and_value(context_handle, recv_handle, &recv_ctx_core,
                                  &recv_h, out_err, &err_status)) {
    return err_status;
  }

  MbtIsolateCore *core = ctx_core->iso_core;
  const int32_t argc =
      args_handles != nullptr ? Moonbit_array_length(args_handles) : 0;
  for (int32_t i = 0; i < argc; ++i) {
    auto *arg_h = static_cast<MbtValueHandle *>(args_handles[i]);
    if (arg_h == nullptr || arg_h->released || arg_h->core == nullptr ||
        arg_h->global_val == nullptr || arg_h->global_val->IsEmpty()) {
      write_error_frame(out_err, -1, -1, "V8Value argument has been disposed",
                        "");
      return MBT_V8_ERR_ISOLATE_DISPOSED;
    }
    if (arg_h->core != core) {
      write_error_frame(out_err, -1, -1,
                        "V8Value argument belongs to a different Isolate", "");
      return MBT_V8_ERR_INVALID_ARG;
    }
  }

  CorePin core_pin(core);
  ContextPin ctx_pin(ctx_core);
  v8::Isolate *isolate = core->isolate;
  v8::Global<v8::Value> *global_val = nullptr;
  int32_t type_tag = MBT_V8_VAL_UNDEFINED;

  {
    v8::Locker locker(isolate);
    v8::Isolate::Scope isolate_scope(isolate);
    v8::HandleScope handle_scope(isolate);
    v8::Local<v8::Context> context = ctx_core->global_ctx.Get(isolate);
    v8::Context::Scope context_scope(context);
    v8::TryCatch try_catch(isolate);
    EvalGuard eval_guard(core, timeout_ms);

    v8::Local<v8::Value> fn_val = fn_h->global_val->Get(isolate);
    if (!fn_val->IsFunction()) {
      write_error_frame(out_err, -1, -1,
                        "Expected a JavaScript Function for call", "");
      return MBT_V8_ERR_INVALID_ARG;
    }
    v8::Local<v8::Value> recv_val = recv_h->global_val->Get(isolate);

    std::vector<v8::Local<v8::Value>> argv;
    argv.reserve(static_cast<size_t>(argc));
    for (int32_t i = 0; i < argc; ++i) {
      auto *arg_h = static_cast<MbtValueHandle *>(args_handles[i]);
      argv.push_back(arg_h->global_val->Get(isolate));
    }

    v8::Local<v8::Value> result;
    if (!fn_val.As<v8::Function>()
             ->Call(context, recv_val, argc, argv.empty() ? nullptr : argv.data())
             .ToLocal(&result) ||
        is_terminated_or_requested(core, isolate, try_catch)) {
      return write_try_catch_error(core, isolate, context, try_catch,
                                   MBT_V8_ERR_RUNTIME, out_err);
    }

    eval_guard.stop_watchdog();
    type_tag = classify_v8_value(result);
    global_val = new v8::Global<v8::Value>(isolate, result);
  }

  replace_obj_ref(out_value, make_value_handle(core, global_val, type_tag));
  return MBT_V8_OK;
}

}  // extern "C"
