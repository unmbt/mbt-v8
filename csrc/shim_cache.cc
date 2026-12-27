#include "shim_internal.h"

using namespace mbt_v8;

extern "C" {

MOONBIT_FFI_EXPORT
int32_t mbt_v8_compile_code_cache(
    void *isolate_handle,
    moonbit_bytes_t js_source_utf8,
    int32_t eager,
    moonbit_bytes_t *out_cache,
    moonbit_bytes_t *out_err) {
  auto *iso_h = static_cast<MbtIsolateHandle *>(isolate_handle);
  MbtIsolateCore *core = retain_isolate_core_from_handle(iso_h);
  if (core == nullptr || core->disposed.load(std::memory_order_acquire)) {
    if (core != nullptr) {
      core->release();
    }
    write_error_frame(out_err, -1, -1, "Isolate has been disposed", "");
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }

  CorePin core_pin(core, CorePin::AdoptTag{});
  v8::Isolate *isolate = core->isolate;
  v8::Locker locker(isolate);
  v8::Isolate::Scope isolate_scope(isolate);
  v8::HandleScope handle_scope(isolate);
  v8::TryCatch try_catch(isolate);
  EvalGuard eval_guard(core, 0);
  v8::Local<v8::Context> context = v8::Context::New(isolate);
  if (context.IsEmpty() || is_terminated_or_requested(core, isolate, try_catch)) {
    if (is_terminated_or_requested(core, isolate, try_catch)) {
      return write_termination_error(core, out_err);
    }
    write_error_frame(out_err, -1, -1, "Failed to create compilation context", "");
    return MBT_V8_ERR_INTERNAL;
  }
  v8::Context::Scope context_scope(context);

  const int32_t code_len =
      js_source_utf8 != nullptr ? Moonbit_array_length(js_source_utf8) : 0;
  v8::Local<v8::String> source_str;
  if (!v8::String::NewFromUtf8(
           isolate, reinterpret_cast<const char *>(js_source_utf8),
           v8::NewStringType::kNormal, code_len)
           .ToLocal(&source_str)) {
    return write_try_catch_error(core, isolate, context, try_catch,
                                 MBT_V8_ERR_INVALID_ARG, out_err);
  }

  v8::ScriptCompiler::Source source(source_str);
  const v8::ScriptCompiler::CompileOptions opts =
      eager != 0 ? v8::ScriptCompiler::kEagerCompile
                 : v8::ScriptCompiler::kNoCompileOptions;

  v8::Local<v8::UnboundScript> unbound;
  if (!v8::ScriptCompiler::CompileUnboundScript(isolate, &source, opts)
           .ToLocal(&unbound) ||
      is_terminated_or_requested(core, isolate, try_catch)) {
    return write_try_catch_error(core, isolate, context, try_catch,
                                 MBT_V8_ERR_SYNTAX, out_err);
  }

  std::unique_ptr<v8::ScriptCompiler::CachedData> cached(
      v8::ScriptCompiler::CreateCodeCache(unbound));
  if (is_terminated_or_requested(core, isolate, try_catch)) {
    return write_termination_error(core, out_err);
  }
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
int32_t mbt_v8_compile_module_code_cache(
    void *isolate_handle,
    moonbit_bytes_t specifier_utf8,
    moonbit_bytes_t js_source_utf8,
    int32_t eager,
    moonbit_bytes_t *out_cache,
    moonbit_bytes_t *out_err) {
  auto *iso_h = static_cast<MbtIsolateHandle *>(isolate_handle);
  MbtIsolateCore *core = retain_isolate_core_from_handle(iso_h);
  if (core == nullptr || core->disposed.load(std::memory_order_acquire)) {
    if (core != nullptr) {
      core->release();
    }
    write_error_frame(out_err, -1, -1, "Isolate has been disposed", "");
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }

  CorePin core_pin(core, CorePin::AdoptTag{});
  v8::Isolate *isolate = core->isolate;
  v8::Locker locker(isolate);
  v8::Isolate::Scope isolate_scope(isolate);
  v8::HandleScope handle_scope(isolate);
  v8::TryCatch try_catch(isolate);
  EvalGuard eval_guard(core, 0);
  v8::Local<v8::Context> context = v8::Context::New(isolate);
  if (context.IsEmpty() || is_terminated_or_requested(core, isolate, try_catch)) {
    if (is_terminated_or_requested(core, isolate, try_catch)) {
      return write_termination_error(core, out_err);
    }
    write_error_frame(out_err, -1, -1, "Failed to create compilation context", "");
    return MBT_V8_ERR_INTERNAL;
  }
  v8::Context::Scope context_scope(context);

  const int32_t spec_len =
      specifier_utf8 != nullptr ? Moonbit_array_length(specifier_utf8) : 0;
  v8::Local<v8::String> name_str;
  if (!v8::String::NewFromUtf8(
           isolate, reinterpret_cast<const char *>(specifier_utf8),
           v8::NewStringType::kNormal, spec_len)
           .ToLocal(&name_str)) {
    return write_try_catch_error(core, isolate, context, try_catch,
                                 MBT_V8_ERR_INVALID_ARG, out_err);
  }

  const int32_t code_len =
      js_source_utf8 != nullptr ? Moonbit_array_length(js_source_utf8) : 0;
  v8::Local<v8::String> source_str;
  if (!v8::String::NewFromUtf8(
           isolate, reinterpret_cast<const char *>(js_source_utf8),
           v8::NewStringType::kNormal, code_len)
           .ToLocal(&source_str)) {
    return write_try_catch_error(core, isolate, context, try_catch,
                                 MBT_V8_ERR_INVALID_ARG, out_err);
  }

  v8::ScriptOrigin origin(
      name_str, 0, 0, false, -1, v8::Local<v8::Value>(), false, false,
      /*is_module=*/true);
  v8::ScriptCompiler::Source source(source_str, origin);
  const v8::ScriptCompiler::CompileOptions opts =
      eager != 0 ? v8::ScriptCompiler::kEagerCompile
                 : v8::ScriptCompiler::kNoCompileOptions;

  v8::Local<v8::Module> mod;
  if (!v8::ScriptCompiler::CompileModule(isolate, &source, opts).ToLocal(&mod) ||
      is_terminated_or_requested(core, isolate, try_catch)) {
    return write_try_catch_error(core, isolate, context, try_catch,
                                 MBT_V8_ERR_SYNTAX, out_err);
  }

  v8::Local<v8::UnboundModuleScript> unbound_mod =
      mod->GetUnboundModuleScript();
  if (unbound_mod.IsEmpty() ||
      is_terminated_or_requested(core, isolate, try_catch)) {
    if (is_terminated_or_requested(core, isolate, try_catch)) {
      return write_termination_error(core, out_err);
    }
    write_error_frame(out_err, -1, -1,
                      "Failed to obtain V8 UnboundModuleScript", "");
    return MBT_V8_ERR_INTERNAL;
  }

  std::unique_ptr<v8::ScriptCompiler::CachedData> cached(
      v8::ScriptCompiler::CreateCodeCache(unbound_mod));
  if (is_terminated_or_requested(core, isolate, try_catch)) {
    return write_termination_error(core, out_err);
  }
  if (!cached || cached->data == nullptr || cached->length <= 0) {
    write_error_frame(out_err, -1, -1,
                      "Failed to serialize V8 module code cache", "");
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
    int32_t timeout_ms,
    moonbit_bytes_t *out_result_utf8,
    moonbit_bytes_t *out_err) {
  MbtContextCore *ctx_core = nullptr;
  if (!validate_context_handle(context_handle, &ctx_core, out_err)) {
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }

  const int32_t cache_len =
      cache_bytes != nullptr ? Moonbit_array_length(cache_bytes) : 0;
  if (cache_len <= 0) {
    write_error_frame(out_err, -1, -1, "V8 code cache is empty", "");
    return MBT_V8_ERR_CODE_CACHE_REJECTED;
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

  const int32_t code_len =
      source_or_placeholder != nullptr ? Moonbit_array_length(source_or_placeholder) : 0;
  v8::Local<v8::String> source_str;
  if (!v8::String::NewFromUtf8(
           isolate, reinterpret_cast<const char *>(source_or_placeholder),
           v8::NewStringType::kNormal, code_len)
           .ToLocal(&source_str)) {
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

  if (!compiled || is_terminated_or_requested(core, isolate, try_catch)) {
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

namespace {

struct SnapshotGuardState {
  v8::Isolate *isolate = nullptr;
  std::mutex termination_mu;
  std::atomic<bool> oom_triggered{false};
  std::atomic<bool> timeout_triggered{false};
};

size_t v8_snapshot_near_heap_limit_callback(
    void *data,
    size_t current_heap_limit,
    size_t initial_heap_limit) {
  auto *state = static_cast<SnapshotGuardState *>(data);
  if (state != nullptr) {
    std::lock_guard<std::mutex> tlock(state->termination_mu);
    state->oom_triggered.store(true, std::memory_order_release);
    if (state->isolate != nullptr) {
      state->isolate->TerminateExecution();
    }
  }
  const size_t bump =
      std::max<size_t>(initial_heap_limit / 2u, 32u * 1024u * 1024u);
  return current_heap_limit + bump;
}

}  // namespace

MOONBIT_FFI_EXPORT
int32_t mbt_v8_create_snapshot(
    moonbit_bytes_t bootstrap_js_utf8,
    int32_t timeout_ms,
    int32_t max_heap_mb,
    moonbit_bytes_t *out_snapshot,
    moonbit_bytes_t *out_err) {
  mbt_v8_platform_init();
  if (timeout_ms < 0) {
    write_error_frame(out_err, -1, -1, "timeout_ms must be > 0", "");
    return MBT_V8_ERR_INVALID_ARG;
  }
  if (max_heap_mb < 0) {
    write_error_frame(out_err, -1, -1, "max_heap_mb must be > 0", "");
    return MBT_V8_ERR_INVALID_ARG;
  }

  // Declare allocator & guard state BEFORE SnapshotCreator so ~SnapshotCreator()
  // runs first and cannot reference freed allocator or near-heap callback state.
  const size_t max_heap_bytes =
      max_heap_mb > 0
          ? static_cast<size_t>(max_heap_mb) * 1024u * 1024u
          : 0u;
  std::unique_ptr<v8::ArrayBuffer::Allocator> allocator(
      max_heap_bytes > 0
          ? static_cast<v8::ArrayBuffer::Allocator *>(
                new BoundedArrayBufferAllocator(max_heap_bytes))
          : v8::ArrayBuffer::Allocator::NewDefaultAllocator());
  SnapshotGuardState snap_state;

  v8::Isolate::CreateParams params;
  params.array_buffer_allocator = allocator.get();
  if (max_heap_bytes > 0) {
    params.constraints.ConfigureDefaultsFromHeapSize(0, max_heap_bytes);
  }

  v8::SnapshotCreator creator(params);
  v8::Isolate *isolate = creator.GetIsolate();
  snap_state.isolate = isolate;
  // Declared after `creator` so teardown cancels any pending termination BEFORE
  // ~SnapshotCreator() runs, even on early error returns or late OOM.
  struct SnapshotTeardownGuard {
    SnapshotGuardState *state;
    ~SnapshotTeardownGuard() {
      if (state != nullptr && state->isolate != nullptr) {
        std::lock_guard<std::mutex> tlock(state->termination_mu);
        if (state->isolate->IsExecutionTerminating()) {
          state->isolate->CancelTerminateExecution();
        }
      }
    }
  } teardown_guard{&snap_state};

  if (max_heap_bytes > 0) {
    isolate->AddNearHeapLimitCallback(
        v8_snapshot_near_heap_limit_callback, &snap_state);
  }

  mbt_v8_status_t bootstrap_status = MBT_V8_OK;
  {
    v8::HandleScope handle_scope(isolate);
    v8::Local<v8::Context> context = v8::Context::New(isolate);
    if (snap_state.oom_triggered.load(std::memory_order_acquire)) {
      write_error_frame(out_err, -1, -1, "JavaScript heap out of memory", "");
      return MBT_V8_ERR_OUT_OF_MEMORY;
    }
    if (context.IsEmpty()) {
      write_error_frame(out_err, -1, -1, "Failed to create snapshot context", "");
      return MBT_V8_ERR_INTERNAL;
    }

    const int32_t code_len =
        bootstrap_js_utf8 != nullptr ? Moonbit_array_length(bootstrap_js_utf8) : 0;
    if (code_len > 0) {
      v8::Context::Scope context_scope(context);
      v8::TryCatch try_catch(isolate);
      SnapshotWatchdogGuard wd_guard(
          isolate, &snap_state.termination_mu,
          &snap_state.timeout_triggered, timeout_ms);

      auto check_terminated = [&]() -> bool {
        if (snap_state.oom_triggered.load(std::memory_order_acquire)) {
          wd_guard.stop();
          {
            std::lock_guard<std::mutex> tlock(snap_state.termination_mu);
            isolate->CancelTerminateExecution();
          }
          write_error_frame(out_err, -1, -1, "JavaScript heap out of memory", "");
          bootstrap_status = MBT_V8_ERR_OUT_OF_MEMORY;
          return true;
        }
        if (snap_state.timeout_triggered.load(std::memory_order_acquire) ||
            try_catch.HasTerminated() ||
            isolate->IsExecutionTerminating()) {
          wd_guard.stop();
          {
            std::lock_guard<std::mutex> tlock(snap_state.termination_mu);
            isolate->CancelTerminateExecution();
          }
          write_error_frame(out_err, -1, -1, "JavaScript execution timed out", "");
          bootstrap_status = MBT_V8_ERR_TERMINATED;
          return true;
        }
        return false;
      };

      v8::Local<v8::String> source;
      if (!v8::String::NewFromUtf8(
               isolate, reinterpret_cast<const char *>(bootstrap_js_utf8),
               v8::NewStringType::kNormal, code_len)
               .ToLocal(&source)) {
        if (!check_terminated()) {
          bootstrap_status = write_try_catch_error(
              nullptr, isolate, context, try_catch, MBT_V8_ERR_INVALID_ARG, out_err);
          check_terminated();
        }
      } else {
        v8::ScriptOrigin origin(
            v8::String::NewFromUtf8Literal(isolate, "<snapshot>"));
        v8::Local<v8::Script> script;
        if (!v8::Script::Compile(context, source, &origin).ToLocal(&script)) {
          if (!check_terminated()) {
            bootstrap_status = write_try_catch_error(
                nullptr, isolate, context, try_catch, MBT_V8_ERR_SYNTAX, out_err);
            check_terminated();
          }
        } else {
          v8::Local<v8::Value> res;
          if (!script->Run(context).ToLocal(&res)) {
            if (!check_terminated()) {
              bootstrap_status = write_try_catch_error(
                  nullptr, isolate, context, try_catch, MBT_V8_ERR_RUNTIME, out_err);
              check_terminated();
            }
          }
        }
      }
      // Stop watchdog BEFORE final termination check so no late timeout can fire
      // between check_terminated() and SetDefaultContext()/CreateBlob().
      wd_guard.stop();
      if (bootstrap_status == MBT_V8_OK) {
        check_terminated();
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
  if (snap_state.oom_triggered.load(std::memory_order_acquire)) {
    delete[] blob.data;
    write_error_frame(out_err, -1, -1, "JavaScript heap out of memory", "");
    return MBT_V8_ERR_OUT_OF_MEMORY;
  }
  if (blob.data == nullptr || blob.raw_size <= 0) {
    write_error_frame(out_err, -1, -1, "Failed to serialize V8 heap snapshot", "");
    return MBT_V8_ERR_INTERNAL;
  }

  const char *ver_cstr = v8::V8::GetVersion();
  const std::string ver_str = ver_cstr != nullptr ? ver_cstr : "";
  const size_t ver_len = ver_str.size();
  const size_t blob_len = static_cast<size_t>(blob.raw_size);
  // C1 fix: prevent int32 overflow on oversized snapshot envelopes.
  if (ver_len > 1024u ||
      blob_len > static_cast<size_t>(INT32_MAX) - 24u - ver_len) {
    delete[] blob.data;
    write_error_frame(out_err, -1, -1, "Snapshot exceeds Int32 byte length limit", "");
    return MBT_V8_ERR_INTERNAL;
  }

  const uint64_t hash = fnv1a_64(
      reinterpret_cast<const uint8_t *>(blob.data), blob_len);
  const size_t total = 24u + ver_len + blob_len;
  moonbit_bytes_t snap_bytes = moonbit_make_bytes_raw(static_cast<int32_t>(total));
  std::memcpy(snap_bytes, kSnapshotMagic, 8u);
  write_u32_le(snap_bytes + 8u, static_cast<uint32_t>(ver_len));
  if (ver_len > 0) {
    std::memcpy(snap_bytes + 12u, ver_str.data(), ver_len);
  }
  const size_t blen_off = 12u + ver_len;
  write_u32_le(snap_bytes + blen_off, static_cast<uint32_t>(blob_len));
  write_u64_le(snap_bytes + blen_off + 4u, hash);
  std::memcpy(snap_bytes + blen_off + 12u, blob.data, blob_len);
  delete[] blob.data;
  replace_bytes_ref(out_snapshot, snap_bytes);
  return MBT_V8_OK;
}

}  // extern "C"
