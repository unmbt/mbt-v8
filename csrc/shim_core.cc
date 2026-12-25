#include "shim_internal.h"

namespace mbt_v8 {

namespace {

size_t v8_near_heap_limit_callback(
    void *data,
    size_t current_heap_limit,
    size_t initial_heap_limit) {
  auto *core = static_cast<MbtIsolateCore *>(data);
  if (core != nullptr) {
    core->oom_triggered.store(true, std::memory_order_release);
    if (core->isolate != nullptr) {
      core->isolate->TerminateExecution();
    }
  }
  // Temporarily grant headroom so V8 can unwind cleanly after TerminateExecution()
  // instead of hitting V8::FatalProcessOutOfMemory.
  const size_t bump =
      std::max<size_t>(initial_heap_limit / 2u, 32u * 1024u * 1024u);
  return current_heap_limit + bump;
}

}  // namespace

void mbt_isolate_finalizer(void *ptr) {
  mbt_v8_isolate_dispose(ptr);
}

void mbt_context_finalizer(void *ptr) {
  mbt_v8_context_dispose(ptr);
}

}  // namespace mbt_v8

using namespace mbt_v8;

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
  h->is_owner = true;
  h->released = true;
  return h;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_isolate_new(
    int32_t isolate_id,
    moonbit_bytes_t snapshot_or_empty,
    int32_t max_heap_mb,
    void **out_isolate,
    moonbit_bytes_t *out_err) {
  mbt_v8_platform_init();

  if (max_heap_mb < 0) {
    write_error_frame(out_err, -1, -1, "max_heap_mb must be > 0", "");
    return MBT_V8_ERR_INVALID_ARG;
  }

  auto *core = new MbtIsolateCore();
  core->isolate_id = isolate_id;
  const size_t max_heap_bytes =
      max_heap_mb > 0
          ? static_cast<size_t>(max_heap_mb) * 1024u * 1024u
          : 0u;
  core->max_heap_bytes = max_heap_bytes;
  if (max_heap_bytes > 0) {
    core->bounded_allocator = new BoundedArrayBufferAllocator(max_heap_bytes);
    core->allocator = core->bounded_allocator;
  } else {
    core->allocator = v8::ArrayBuffer::Allocator::NewDefaultAllocator();
  }

  v8::Isolate::CreateParams create_params;
  create_params.array_buffer_allocator = core->allocator;
  if (max_heap_bytes > 0) {
    create_params.constraints.ConfigureDefaultsFromHeapSize(0, max_heap_bytes);
  }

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
      core->bounded_allocator = nullptr;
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
    core->bounded_allocator = nullptr;
    delete core;
    write_error_frame(out_err, -1, -1, "Failed to create V8 Isolate", "");
    return MBT_V8_ERR_INTERNAL;
  }
  core->isolate = isolate;
  isolate->SetData(0, core);
  if (max_heap_bytes > 0) {
    v8::Locker locker(isolate);
    v8::Isolate::Scope isolate_scope(isolate);
    isolate->AddNearHeapLimitCallback(v8_near_heap_limit_callback, core);
    isolate->AutomaticallyRestoreInitialHeapLimit(0.5);
  }
  g_live_isolates.fetch_add(1, std::memory_order_relaxed);

  auto *h = static_cast<MbtIsolateHandle *>(
      moonbit_make_external_object(mbt_isolate_finalizer, sizeof(MbtIsolateHandle)));
  h->core = core;
  h->is_owner = true;
  h->released = false;
  replace_obj_ref(out_isolate, h);
  return MBT_V8_OK;
}

// C2 + H3 fix: Striped-lock protected handoff prevents race with cross-thread
// terminate_execution(); borrowed views (`!is_owner`) only drop their refcount
// without disposing the primary owning Isolate or wiping its registries.
MOONBIT_FFI_EXPORT
void mbt_v8_isolate_dispose(void *isolate_handle) {
  auto *h = static_cast<MbtIsolateHandle *>(isolate_handle);
  if (h == nullptr) {
    return;
  }
  MbtIsolateCore *core = nullptr;
  bool is_owner = false;
  {
    std::lock_guard<std::mutex> lock(isolate_handle_lock(h));
    if (h->released) {
      return;
    }
    h->released = true;
    core = h->core;
    is_owner = h->is_owner;
    h->core = nullptr;
  }
  if (core != nullptr) {
    if (is_owner) {
      const int32_t isolate_id = core->isolate_id;
      const bool first_dispose =
          !core->disposed.exchange(true, std::memory_order_acq_rel);
      if (first_dispose) {
        mbt_v8_isolate_cleanup_fn cleanup =
            g_isolate_cleanup.load(std::memory_order_acquire);
        if (cleanup != nullptr) {
          cleanup(isolate_id);
        }
      }
    }
    core->release();
  }
}

MOONBIT_FFI_EXPORT
void mbt_v8_isolate_terminate_execution(void *isolate_handle) {
  auto *h = static_cast<MbtIsolateHandle *>(isolate_handle);
  MbtIsolateCore *core = retain_isolate_core_from_handle(h);
  if (core == nullptr) {
    return;
  }
  CorePin pin(core, CorePin::AdoptTag{});
  if (!core->disposed.load(std::memory_order_acquire) &&
      core->isolate != nullptr) {
    // Thread-safe per V8 API: does not require acquiring v8::Locker.
    std::lock_guard<std::mutex> tlock(core->termination_mu);
    core->terminate_requested.store(true, std::memory_order_release);
    core->isolate->TerminateExecution();
  }
}

MOONBIT_FFI_EXPORT
void mbt_v8_isolate_cancel_terminate_execution(void *isolate_handle) {
  auto *h = static_cast<MbtIsolateHandle *>(isolate_handle);
  MbtIsolateCore *core = retain_isolate_core_from_handle(h);
  if (core == nullptr) {
    return;
  }
  CorePin pin(core, CorePin::AdoptTag{});
  if (!core->disposed.load(std::memory_order_acquire) &&
      core->isolate != nullptr) {
    std::lock_guard<std::mutex> tlock(core->termination_mu);
    core->terminate_requested.store(false, std::memory_order_release);
    core->isolate->CancelTerminateExecution();
  }
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_isolate_heap_statistics(
    void *isolate_handle,
    moonbit_bytes_t *out_stats_bytes,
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

  CorePin pin(core, CorePin::AdoptTag{});
  v8::Isolate *isolate = core->isolate;
  v8::HeapStatistics stats;
  {
    v8::Locker locker(isolate);
    v8::Isolate::Scope isolate_scope(isolate);
    isolate->GetHeapStatistics(&stats);
  }

  // 11 uint64 LE fields = 88 bytes
  moonbit_bytes_t buf = moonbit_make_bytes(88, 0);
  write_u64_le(buf + 0, static_cast<uint64_t>(stats.total_heap_size()));
  write_u64_le(buf + 8, static_cast<uint64_t>(stats.total_heap_size_executable()));
  write_u64_le(buf + 16, static_cast<uint64_t>(stats.total_physical_size()));
  write_u64_le(buf + 24, static_cast<uint64_t>(stats.total_available_size()));
  write_u64_le(buf + 32, static_cast<uint64_t>(stats.used_heap_size()));
  write_u64_le(buf + 40, static_cast<uint64_t>(stats.heap_size_limit()));
  write_u64_le(buf + 48, static_cast<uint64_t>(stats.malloced_memory()));
  write_u64_le(buf + 56, static_cast<uint64_t>(stats.external_memory()));
  write_u64_le(buf + 64, static_cast<uint64_t>(stats.peak_malloced_memory()));
  write_u64_le(buf + 72, static_cast<uint64_t>(stats.number_of_native_contexts()));
  write_u64_le(buf + 80, static_cast<uint64_t>(stats.number_of_detached_contexts()));
  replace_bytes_ref(out_stats_bytes, buf);
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
void *mbt_v8_context_placeholder(void) {
  auto *h = static_cast<MbtContextHandle *>(
      moonbit_make_external_object(mbt_context_finalizer, sizeof(MbtContextHandle)));
  h->ctx_core = nullptr;
  h->is_owner = true;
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

  auto *ctx_core = new MbtContextCore();
  ctx_core->context_id = context_id;

  {
    v8::Locker locker(isolate);
    v8::Isolate::Scope isolate_scope(isolate);
    v8::HandleScope handle_scope(isolate);
    v8::TryCatch try_catch(isolate);
    EvalGuard eval_guard(core, 0);

    v8::Local<v8::Context> local_ctx = v8::Context::New(isolate);
    if (local_ctx.IsEmpty() || try_catch.HasCaught() ||
        is_terminated_or_requested(core, isolate, try_catch)) {
      delete ctx_core;
      if (is_terminated_or_requested(core, isolate, try_catch)) {
        return write_termination_error(core, out_err);
      }
      if (try_catch.HasCaught()) {
        write_error_frame(
            out_err, -1, -1,
            v8_value_to_std_string(isolate, try_catch.Exception()), "");
        return MBT_V8_ERR_RUNTIME;
      }
      write_error_frame(out_err, -1, -1, "Failed to create V8 Context", "");
      return MBT_V8_ERR_INTERNAL;
    }
    ctx_core->global_ctx.Reset(isolate, local_ctx);
  }

  core->retain();
  ctx_core->iso_core = core;
  {
    std::lock_guard<std::mutex> lock(core->contexts_mu);
    core->contexts[context_id] = ctx_core;
  }
  g_live_contexts.fetch_add(1, std::memory_order_relaxed);

  auto *ctx_h = static_cast<MbtContextHandle *>(
      moonbit_make_external_object(mbt_context_finalizer, sizeof(MbtContextHandle)));
  ctx_h->ctx_core = ctx_core;
  ctx_h->is_owner = true;
  ctx_h->released = false;
  replace_obj_ref(out_context, ctx_h);
  return MBT_V8_OK;
}

// H3 fix: Borrowed views (`!is_owner`) only release their refcount and NEVER
// dispose the live owning Context or clear its host callback slots.
MOONBIT_FFI_EXPORT
void mbt_v8_context_dispose(void *context_handle) {
  auto *ctx_h = static_cast<MbtContextHandle *>(context_handle);
  if (ctx_h == nullptr || ctx_h->released) {
    return;
  }
  ctx_h->released = true;
  const bool is_owner = ctx_h->is_owner;
  MbtContextCore *ctx_core = ctx_h->ctx_core;
  ctx_h->ctx_core = nullptr;

  if (ctx_core != nullptr) {
    if (is_owner) {
      const int32_t context_id = ctx_core->context_id;
      const bool first_dispose =
          !ctx_core->disposed.exchange(true, std::memory_order_acq_rel);
      if (first_dispose) {
        mbt_v8_context_cleanup_fn ctx_cleanup =
            g_context_cleanup.load(std::memory_order_acquire);
        if (ctx_cleanup != nullptr && context_id != 0) {
          ctx_cleanup(context_id);
        }
      }
    }
    ctx_core->release();
  }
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

}  // extern "C"
