#include <cmath>
#include "shim_internal.h"

namespace mbt_v8 {

namespace {

int32_t alloc_timer_id(MbtContextCore *ctx_core) {
  int32_t id = ctx_core->next_timer_id;
  if (id <= 0) {
    id = 1;
  }
  while (ctx_core->timers.find(id) != ctx_core->timers.end()) {
    id = (id == INT32_MAX) ? 1 : (id + 1);
  }
  ctx_core->next_timer_id = (id == INT32_MAX) ? 1 : (id + 1);
  return id;
}

// Pure C++ setTimeout / setInterval implementation (H2 fix):
// Completely immune to JS prototype pollution (Function.prototype.call,
// Map.prototype, Object.prototype, Array.prototype, TypeError, etc.).
void v8_schedule_timer_impl(
    const v8::FunctionCallbackInfo<v8::Value> &info,
    bool is_interval) {
  v8::Isolate *isolate = info.GetIsolate();
  v8::HandleScope handle_scope(isolate);
  v8::Local<v8::Context> context = isolate->GetCurrentContext();

  if (info.Length() < 1 || !info[0]->IsFunction()) {
    v8::Local<v8::String> msg =
        is_interval
            ? v8::String::NewFromUtf8Literal(
                  isolate, "setInterval callback must be a function")
            : v8::String::NewFromUtf8Literal(
                  isolate, "setTimeout callback must be a function");
    isolate->ThrowException(v8::Exception::TypeError(msg));
    return;
  }

  auto *core = static_cast<MbtIsolateCore *>(isolate->GetData(0));
  if (core == nullptr || core->disposed.load(std::memory_order_acquire)) {
    isolate->ThrowException(v8::Exception::Error(
        v8::String::NewFromUtf8Literal(isolate, "Isolate has been disposed")));
    return;
  }

  int32_t context_id = 0;
  v8::Local<v8::Data> cb_data = info.DataV2();
  if (!cb_data.IsEmpty() && cb_data->IsValue()) {
    v8::Local<v8::Value> cb_val = cb_data.As<v8::Value>();
    if (cb_val->IsInt32()) {
      context_id = cb_val->Int32Value(context).FromMaybe(0);
    }
  }
  MbtContextCore *ctx_core = lookup_and_retain_context(core, context_id);
  if (ctx_core == nullptr) {
    isolate->ThrowException(v8::Exception::Error(
        v8::String::NewFromUtf8Literal(isolate, "Context has been disposed")));
    return;
  }
  ContextPin ctx_pin(ctx_core);
  ctx_core->release();  // transfer lookup ref to ctx_pin

  int32_t delay_ms = 0;
  if (info.Length() >= 2 && !info[1]->IsUndefined()) {
    double raw_ms = 0.0;
    if (!info[1]->NumberValue(context).To(&raw_ms)) {
      return;  // JS exception or termination already scheduled
    }
    if (std::isfinite(raw_ms) && raw_ms > 0.0) {
      if (raw_ms >= static_cast<double>(INT32_MAX)) {
        delay_ms = INT32_MAX;
      } else {
        delay_ms = static_cast<int32_t>(std::floor(raw_ms));
      }
    }
  }

  // Enforce timer ceiling AFTER delay coercion so re-entrant `valueOf()`
  // callbacks cannot push `timers.size()` past kMaxActiveTimers.
  constexpr size_t kMaxActiveTimers = 4096u;
  if (ctx_core->timers.size() >= kMaxActiveTimers) {
    isolate->ThrowException(v8::Exception::RangeError(
        v8::String::NewFromUtf8Literal(isolate, "Too many active timers")));
    return;
  }

  const int32_t timer_id = alloc_timer_id(ctx_core);
  MbtTimerEntry entry;
  entry.cb.Reset(isolate, info[0].As<v8::Function>());
  entry.is_interval = is_interval;
  if (info.Length() > 2) {
    entry.args.reserve(static_cast<size_t>(info.Length() - 2));
    for (int i = 2; i < info.Length(); ++i) {
      entry.args.emplace_back(isolate, info[i]);
    }
  }
  ctx_core->timers.emplace(timer_id, std::move(entry));

  mbt_v8_timer_event_fn cb = g_timer_callback.load(std::memory_order_acquire);
  if (cb != nullptr) {
    cb(context_id, is_interval ? 2 : 1, timer_id, delay_ms);
  }
  info.GetReturnValue().Set(v8::Integer::New(isolate, timer_id));
}

void v8_set_timeout_cb(const v8::FunctionCallbackInfo<v8::Value> &info) {
  v8_schedule_timer_impl(info, false);
}

void v8_set_interval_cb(const v8::FunctionCallbackInfo<v8::Value> &info) {
  v8_schedule_timer_impl(info, true);
}

void v8_clear_timer_cb(const v8::FunctionCallbackInfo<v8::Value> &info) {
  v8::Isolate *isolate = info.GetIsolate();
  v8::HandleScope handle_scope(isolate);
  v8::Local<v8::Context> context = isolate->GetCurrentContext();

  if (info.Length() < 1 || info[0]->IsUndefined() || info[0]->IsNull()) {
    return;
  }

  auto *core = static_cast<MbtIsolateCore *>(isolate->GetData(0));
  if (core == nullptr || core->disposed.load(std::memory_order_acquire)) {
    return;
  }

  int32_t context_id = 0;
  v8::Local<v8::Data> cb_data = info.DataV2();
  if (!cb_data.IsEmpty() && cb_data->IsValue()) {
    v8::Local<v8::Value> cb_val = cb_data.As<v8::Value>();
    if (cb_val->IsInt32()) {
      context_id = cb_val->Int32Value(context).FromMaybe(0);
    }
  }
  MbtContextCore *ctx_core = lookup_and_retain_context(core, context_id);
  if (ctx_core == nullptr) {
    return;
  }
  ContextPin ctx_pin(ctx_core);
  ctx_core->release();

  double raw_id = 0.0;
  if (!info[0]->NumberValue(context).To(&raw_id) || !std::isfinite(raw_id)) {
    return;
  }
  if (raw_id < 1.0 || raw_id > static_cast<double>(INT32_MAX)) {
    return;
  }
  const int32_t timer_id = static_cast<int32_t>(raw_id);
  auto it = ctx_core->timers.find(timer_id);
  if (it != ctx_core->timers.end()) {
    it->second.reset();
    ctx_core->timers.erase(it);
    mbt_v8_timer_event_fn cb = g_timer_callback.load(std::memory_order_acquire);
    if (cb != nullptr) {
      cb(context_id, 3, timer_id, 0);
    }
  }
}

void v8_queue_microtask_cb(const v8::FunctionCallbackInfo<v8::Value> &info) {
  v8::Isolate *isolate = info.GetIsolate();
  v8::HandleScope handle_scope(isolate);
  if (info.Length() < 1 || !info[0]->IsFunction()) {
    isolate->ThrowException(v8::Exception::TypeError(
        v8::String::NewFromUtf8Literal(
            isolate, "queueMicrotask callback must be a function")));
    return;
  }
  isolate->EnqueueMicrotask(info[0].As<v8::Function>());
}

bool install_global_fn(
    v8::Isolate *isolate,
    v8::Local<v8::Context> context,
    const char *name,
    v8::FunctionCallback cb,
    v8::Local<v8::Value> data) {
  v8::Local<v8::String> fn_name;
  if (!v8::String::NewFromUtf8(isolate, name, v8::NewStringType::kNormal)
           .ToLocal(&fn_name)) {
    return false;
  }
  v8::Local<v8::FunctionTemplate> tmpl =
      v8::FunctionTemplate::New(isolate, cb, data);
  v8::Local<v8::Function> fn;
  if (!tmpl->GetFunction(context).ToLocal(&fn)) {
    return false;
  }
  fn->SetName(fn_name);
  bool ok = false;
  return context->Global()->Set(context, fn_name, fn).To(&ok) && ok;
}

}  // namespace

}  // namespace mbt_v8

using namespace mbt_v8;

extern "C" {

MOONBIT_FFI_EXPORT
void mbt_v8_isolate_perform_microtask_checkpoint(void *isolate_handle) {
  auto *iso_h = static_cast<MbtIsolateHandle *>(isolate_handle);
  MbtIsolateCore *core = retain_isolate_core_from_handle(iso_h);
  if (core == nullptr || core->disposed.load(std::memory_order_acquire)) {
    if (core != nullptr) {
      core->release();
    }
    return;
  }
  CorePin core_pin(core, CorePin::AdoptTag{});
  v8::Isolate *isolate = core->isolate;
  v8::Locker locker(isolate);
  v8::Isolate::Scope isolate_scope(isolate);
  EvalGuard eval_guard(core, 0);
  isolate->PerformMicrotaskCheckpoint();
}

// M1 + M5 fix: Fallible microtask drain with timeout_ms & OOM propagation.
MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_perform_microtask_checkpoint(
    void *context_handle,
    int32_t timeout_ms,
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

  isolate->PerformMicrotaskCheckpoint();
  if (is_terminated_or_requested(core, isolate, try_catch)) {
    return write_termination_error(core, out_err);
  }
  eval_guard.stop_watchdog();
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_promise_state(
    void *context_handle,
    void *value_handle,
    int32_t *out_state,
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
    int32_t timeout_ms,
    moonbit_string_t *out_result_utf16,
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
  EvalGuard eval_guard(core, timeout_ms);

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
      return write_exception_value_error(
          core, isolate, context, try_catch, exc, out_err);
    }
    val = promise->Result();
  }

  v8::Local<v8::String> result_str;
  if (!val->ToString(context).ToLocal(&result_str) ||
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
int32_t mbt_v8_value_promise_result_value(
    void *context_handle,
    void *value_handle,
    int32_t timeout_ms,
    void **out_value,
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

    v8::Local<v8::Value> val = val_h->global_val->Get(isolate);
    if (!val->IsPromise()) {
      write_error_frame(out_err, -1, -1, "Expected a JavaScript Promise", "");
      return MBT_V8_ERR_INVALID_ARG;
    }
    v8::Local<v8::Promise> promise = val.As<v8::Promise>();
    if (promise->State() == v8::Promise::kPending) {
      write_error_frame(out_err, -1, -1, "Promise is still pending", "");
      return MBT_V8_ERR_RUNTIME;
    }
    if (promise->State() == v8::Promise::kRejected) {
      v8::Local<v8::Value> exc = promise->Result();
      promise->MarkAsHandled();
      return write_exception_value_error(
          core, isolate, context, try_catch, exc, out_err);
    }

    eval_guard.stop_watchdog();
    v8::Local<v8::Value> res = promise->Result();
    type_tag = classify_v8_value(res);
    global_val = new v8::Global<v8::Value>(isolate, res);
  }

  replace_obj_ref(out_value, make_value_handle(core, global_val, type_tag));
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_promise_reason_value(
    void *context_handle,
    void *value_handle,
    void **out_value,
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
  v8::Global<v8::Value> *global_val = nullptr;
  int32_t type_tag = MBT_V8_VAL_UNDEFINED;

  {
    v8::Locker locker(isolate);
    v8::Isolate::Scope isolate_scope(isolate);
    v8::HandleScope handle_scope(isolate);
    v8::Local<v8::Context> context = ctx_core->global_ctx.Get(isolate);
    v8::Context::Scope context_scope(context);

    v8::Local<v8::Value> val = val_h->global_val->Get(isolate);
    if (!val->IsPromise()) {
      write_error_frame(out_err, -1, -1, "Expected a JavaScript Promise", "");
      return MBT_V8_ERR_INVALID_ARG;
    }
    v8::Local<v8::Promise> promise = val.As<v8::Promise>();
    if (promise->State() != v8::Promise::kRejected) {
      write_error_frame(out_err, -1, -1, "Promise is not rejected", "");
      return MBT_V8_ERR_INVALID_ARG;
    }
    v8::Local<v8::Value> reason = promise->Result();
    promise->MarkAsHandled();
    type_tag = classify_v8_value(reason);
    global_val = new v8::Global<v8::Value>(isolate, reason);
  }

  replace_obj_ref(out_value, make_value_handle(core, global_val, type_tag));
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
void mbt_v8_set_timer_callback(mbt_v8_timer_event_fn callback) {
  g_timer_callback.store(callback, std::memory_order_release);
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_install_timer_bridge(
    void *context_handle,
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

  if (ctx_core->timer_bridge_installed) {
    return MBT_V8_OK;
  }

  v8::Local<v8::Context> context = ctx_core->global_ctx.Get(isolate);
  v8::Context::Scope context_scope(context);
  v8::TryCatch try_catch(isolate);
  EvalGuard eval_guard(core, 0);

  v8::Local<v8::Integer> ctx_id_val =
      v8::Integer::New(isolate, ctx_core->context_id);
  if (!install_global_fn(isolate, context, "setTimeout", v8_set_timeout_cb,
                         ctx_id_val) ||
      !install_global_fn(isolate, context, "setInterval", v8_set_interval_cb,
                         ctx_id_val) ||
      !install_global_fn(isolate, context, "clearTimeout", v8_clear_timer_cb,
                         ctx_id_val) ||
      !install_global_fn(isolate, context, "clearInterval", v8_clear_timer_cb,
                         ctx_id_val) ||
      !install_global_fn(isolate, context, "queueMicrotask",
                         v8_queue_microtask_cb, v8::Undefined(isolate))) {
    return write_try_catch_error(core, isolate, context, try_catch,
                                 MBT_V8_ERR_RUNTIME, out_err);
  }

  ctx_core->timer_bridge_installed = true;
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_fire_timer(
    void *context_handle,
    int32_t timer_id,
    int32_t timeout_ms,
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

  auto it = ctx_core->timers.find(timer_id);
  if (it == ctx_core->timers.end() || it->second.cb.IsEmpty()) {
    return MBT_V8_OK;
  }

  v8::Local<v8::Context> context = ctx_core->global_ctx.Get(isolate);
  v8::Context::Scope context_scope(context);
  v8::TryCatch try_catch(isolate);
  EvalGuard eval_guard(core, timeout_ms);

  v8::Local<v8::Function> cb = it->second.cb.Get(isolate);
  std::vector<v8::Local<v8::Value>> argv;
  argv.reserve(it->second.args.size());
  for (const auto &g : it->second.args) {
    argv.push_back(g.Get(isolate));
  }
  const bool is_interval = it->second.is_interval;
  if (!is_interval) {
    it->second.reset();
    ctx_core->timers.erase(it);
  }

  v8::Local<v8::Value> ignored;
  if (!cb->Call(context, v8::Undefined(isolate),
                static_cast<int>(argv.size()),
                argv.empty() ? nullptr : argv.data())
           .ToLocal(&ignored) ||
      is_terminated_or_requested(core, isolate, try_catch)) {
    return write_try_catch_error(core, isolate, context, try_catch,
                                 MBT_V8_ERR_RUNTIME, out_err);
  }
  eval_guard.stop_watchdog();
  return MBT_V8_OK;
}

// H2 fix: Zero JS executed during cleanup -- directly resets all Global handles
// in the C++ timer table under v8::Locker.
MOONBIT_FFI_EXPORT
void mbt_v8_context_clear_timers(void *context_handle) {
  auto *ctx_h = static_cast<MbtContextHandle *>(context_handle);
  if (ctx_h == nullptr || ctx_h->released || ctx_h->ctx_core == nullptr ||
      ctx_h->ctx_core->iso_core == nullptr) {
    return;
  }

  MbtContextCore *ctx_core = ctx_h->ctx_core;
  MbtIsolateCore *core = ctx_core->iso_core;
  CorePin core_pin(core);
  ContextPin ctx_pin(ctx_core);
  if (core->isolate == nullptr) {
    return;
  }
  v8::Locker locker(core->isolate);
  ctx_core->clear_all_timers_locked();
}

}  // extern "C"
