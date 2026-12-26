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

}  // extern "C"
