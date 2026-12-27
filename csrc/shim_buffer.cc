#include "shim_internal.h"

namespace mbt_v8 {

void mbt_buffer_finalizer(void *ptr) {
  mbt_v8_buffer_dispose(ptr);
}

namespace {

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

}  // namespace

}  // namespace mbt_v8

using namespace mbt_v8;

extern "C" {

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
  MbtIsolateCore *core = retain_isolate_core_from_handle(iso_h);
  if (core == nullptr || core->disposed.load(std::memory_order_acquire)) {
    if (core != nullptr) {
      core->release();
    }
    write_error_frame(out_err, -1, -1, "Isolate has been disposed", "");
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }
  if (byte_length < 0) {
    core->release();
    write_error_frame(out_err, -1, -1, "Buffer byte_length must be >= 0", "");
    return MBT_V8_ERR_INVALID_ARG;
  }

  CorePin core_pin(core, CorePin::AdoptTag{});
  v8::Isolate *isolate = core->isolate;
  std::shared_ptr<v8::BackingStore> bs;
  {
    v8::Locker locker(isolate);
    v8::Isolate::Scope isolate_scope(isolate);
    const size_t req_len = static_cast<size_t>(byte_length);
    if (core->bounded_allocator != nullptr &&
        !core->bounded_allocator->can_allocate(req_len)) {
      if (req_len <= core->max_heap_bytes) {
        isolate->LowMemoryNotification();
      }
      if (!core->bounded_allocator->can_allocate(req_len)) {
        write_error_frame(
            out_err, -1, -1,
            "V8Buffer allocation exceeds Isolate max_heap_mb limit", "");
        return MBT_V8_ERR_OUT_OF_MEMORY;
      }
    }
    bs = v8::ArrayBuffer::NewBackingStore(
        isolate, req_len,
        v8::BackingStoreInitializationMode::kZeroInitialized,
        v8::BackingStoreOnFailureMode::kReturnNull);
  }
  if (!bs) {
    write_error_frame(out_err, -1, -1, "Failed to allocate V8 BackingStore", "");
    return core->max_heap_bytes > 0 ? MBT_V8_ERR_OUT_OF_MEMORY
                                    : MBT_V8_ERR_INTERNAL;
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
  MbtIsolateCore *core = retain_isolate_core_from_handle(iso_h);
  if (core == nullptr || core->disposed.load(std::memory_order_acquire)) {
    if (core != nullptr) {
      core->release();
    }
    write_error_frame(out_err, -1, -1, "Isolate has been disposed", "");
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }

  const int32_t len = src_bytes != nullptr ? Moonbit_array_length(src_bytes) : 0;
  CorePin core_pin(core, CorePin::AdoptTag{});
  v8::Isolate *isolate = core->isolate;
  std::shared_ptr<v8::BackingStore> bs;
  {
    v8::Locker locker(isolate);
    v8::Isolate::Scope isolate_scope(isolate);
    const size_t req_len = static_cast<size_t>(len);
    if (core->bounded_allocator != nullptr &&
        !core->bounded_allocator->can_allocate(req_len)) {
      if (req_len <= core->max_heap_bytes) {
        isolate->LowMemoryNotification();
      }
      if (!core->bounded_allocator->can_allocate(req_len)) {
        write_error_frame(
            out_err, -1, -1,
            "V8Buffer allocation exceeds Isolate max_heap_mb limit", "");
        return MBT_V8_ERR_OUT_OF_MEMORY;
      }
    }
    bs = v8::ArrayBuffer::NewBackingStore(
        isolate, req_len,
        len > 0 ? v8::BackingStoreInitializationMode::kUninitialized
                : v8::BackingStoreInitializationMode::kZeroInitialized,
        v8::BackingStoreOnFailureMode::kReturnNull);
  }
  if (!bs) {
    write_error_frame(out_err, -1, -1, "Failed to allocate V8 BackingStore", "");
    return core->max_heap_bytes > 0 ? MBT_V8_ERR_OUT_OF_MEMORY
                                    : MBT_V8_ERR_INTERNAL;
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
  std::shared_ptr<v8::BackingStore> bs;
  size_t byte_offset = 0u;
  size_t byte_length = 0u;

  {
    v8::Locker locker(isolate);
    v8::Isolate::Scope isolate_scope(isolate);
    v8::HandleScope handle_scope(isolate);
    v8::Local<v8::Context> context = ctx_core->global_ctx.Get(isolate);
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
  MbtContextCore *ctx_core = nullptr;
  if (!validate_context_handle(context_handle, &ctx_core, out_err)) {
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }

  auto *buf_h = static_cast<MbtBufferHandle *>(buffer_handle);
  if (buf_h == nullptr || buf_h->released || buf_h->core == nullptr ||
      buf_h->backing_store == nullptr || !(*buf_h->backing_store)) {
    write_error_frame(out_err, -1, -1, "V8Buffer has been disposed", "");
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }
  if (buf_h->core != ctx_core->iso_core) {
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

  v8::Local<v8::String> prop_name;
  if (!v8::String::NewFromUtf8(
           isolate, reinterpret_cast<const char *>(name_utf8),
           v8::NewStringType::kNormal, name_len)
           .ToLocal(&prop_name)) {
    return write_try_catch_error(core, isolate, context, try_catch,
                                 MBT_V8_ERR_INVALID_ARG, out_err);
  }

  // H5 + Hardening fix: reject aliasing a non-shared resizable BackingStore
  // into a second JSArrayBuffer (which violates V8's single-owner invariant
  // and risks OOB/PROT_NONE crashes on rab.resize(0)), guard shrunk offsets,
  // and verify u8.IsEmpty().
  if (!(*buf_h->backing_store)->IsShared() &&
      (*buf_h->backing_store)->IsResizableByUserJavaScript()) {
    write_error_frame(
        out_err, -1, -1,
        "Cannot attach a resizable ArrayBuffer backing store as a new JS view",
        "");
    return MBT_V8_ERR_INVALID_ARG;
  }
  const size_t store_len = (*buf_h->backing_store)->ByteLength();
  if (buf_h->byte_offset > store_len) {
    write_error_frame(
        out_err, -1, -1,
        "Underlying ArrayBuffer shrunk past V8Buffer view offset", "");
    return MBT_V8_ERR_INVALID_ARG;
  }
  const size_t eff_len = effective_buffer_length(buf_h);
  v8::Local<v8::Uint8Array> u8;
  if ((*buf_h->backing_store)->IsShared()) {
    v8::Local<v8::SharedArrayBuffer> sab =
        v8::SharedArrayBuffer::New(isolate, *buf_h->backing_store);
    if (!sab.IsEmpty()) {
      u8 = v8::Uint8Array::New(sab, buf_h->byte_offset, eff_len);
    }
  } else {
    v8::Local<v8::ArrayBuffer> ab =
        v8::ArrayBuffer::New(isolate, *buf_h->backing_store);
    if (!ab.IsEmpty()) {
      u8 = v8::Uint8Array::New(ab, buf_h->byte_offset, eff_len);
    }
  }
  if (u8.IsEmpty() || is_terminated_or_requested(core, isolate, try_catch)) {
    return write_try_catch_error(core, isolate, context, try_catch,
                                 MBT_V8_ERR_RUNTIME, out_err);
  }

  bool ok = false;
  if (!context->Global()->Set(context, prop_name, u8).To(&ok) || !ok ||
      is_terminated_or_requested(core, isolate, try_catch)) {
    return write_try_catch_error(core, isolate, context, try_catch,
                                 MBT_V8_ERR_RUNTIME, out_err);
  }
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_buffer_to_value(
    void *context_handle,
    void *buffer_handle,
    void **out_value,
    moonbit_bytes_t *out_err) {
  MbtContextCore *ctx_core = nullptr;
  if (!validate_context_handle(context_handle, &ctx_core, out_err)) {
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }

  auto *buf_h = static_cast<MbtBufferHandle *>(buffer_handle);
  if (buf_h == nullptr || buf_h->released || buf_h->core == nullptr ||
      buf_h->backing_store == nullptr || !(*buf_h->backing_store)) {
    write_error_frame(out_err, -1, -1, "V8Buffer has been disposed", "");
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }
  if (buf_h->core != ctx_core->iso_core) {
    write_error_frame(out_err, -1, -1,
                      "V8Buffer belongs to a different Isolate", "");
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

    if (!(*buf_h->backing_store)->IsShared() &&
        (*buf_h->backing_store)->IsResizableByUserJavaScript()) {
      write_error_frame(
          out_err, -1, -1,
          "Cannot wrap a resizable ArrayBuffer backing store as a new JS view",
          "");
      return MBT_V8_ERR_INVALID_ARG;
    }
    const size_t store_len = (*buf_h->backing_store)->ByteLength();
    if (buf_h->byte_offset > store_len) {
      write_error_frame(
          out_err, -1, -1,
          "Underlying ArrayBuffer shrunk past V8Buffer view offset", "");
      return MBT_V8_ERR_INVALID_ARG;
    }
    const size_t eff_len = effective_buffer_length(buf_h);
    v8::Local<v8::Uint8Array> u8;
    if ((*buf_h->backing_store)->IsShared()) {
      v8::Local<v8::SharedArrayBuffer> sab =
          v8::SharedArrayBuffer::New(isolate, *buf_h->backing_store);
      if (!sab.IsEmpty()) {
        u8 = v8::Uint8Array::New(sab, buf_h->byte_offset, eff_len);
      }
    } else {
      v8::Local<v8::ArrayBuffer> ab =
          v8::ArrayBuffer::New(isolate, *buf_h->backing_store);
      if (!ab.IsEmpty()) {
        u8 = v8::Uint8Array::New(ab, buf_h->byte_offset, eff_len);
      }
    }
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
  if ((*buf_h->backing_store)->IsImmutable()) {
    write_error_frame(out_err, -1, -1,
                      "Cannot write to an immutable V8Buffer backing store", "");
    return MBT_V8_ERR_INVALID_ARG;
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
  if (base == nullptr) {
    write_error_frame(out_err, -1, -1, "V8Buffer backing store data is null", "");
    return MBT_V8_ERR_INVALID_ARG;
  }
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
  if ((*buf_h->backing_store)->IsImmutable()) {
    write_error_frame(out_err, -1, -1,
                      "Cannot write to an immutable V8Buffer backing store", "");
    return MBT_V8_ERR_INVALID_ARG;
  }
  const size_t eff_len = effective_buffer_length(buf_h);
  if (index < 0 || static_cast<size_t>(index) >= eff_len) {
    write_error_frame(out_err, -1, -1, "V8Buffer index out of bounds", "");
    return MBT_V8_ERR_INVALID_ARG;
  }
  uint8_t *base = static_cast<uint8_t *>((*buf_h->backing_store)->Data());
  if (base == nullptr) {
    write_error_frame(out_err, -1, -1, "V8Buffer backing store data is null", "");
    return MBT_V8_ERR_INVALID_ARG;
  }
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
int32_t mbt_v8_context_detach_array_buffer(
    void *context_handle,
    void *value_handle,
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

  v8::Local<v8::Value> val = val_h->global_val->Get(isolate);
  if (val.IsEmpty() || !val->IsArrayBuffer() || val->IsSharedArrayBuffer()) {
    write_error_frame(
        out_err, -1, -1,
        "Expected a non-shared ArrayBuffer to detach", "");
    return MBT_V8_ERR_INVALID_ARG;
  }
  v8::Local<v8::ArrayBuffer> ab = val.As<v8::ArrayBuffer>();
  if (ab->WasDetached()) {
    return MBT_V8_OK;
  }
  if (!ab->IsDetachable()) {
    write_error_frame(out_err, -1, -1, "ArrayBuffer is not detachable", "");
    return MBT_V8_ERR_INVALID_ARG;
  }
  bool detached = false;
  if (!ab->Detach(v8::Local<v8::Value>()).To(&detached) || !detached) {
    if (try_catch.HasCaught() ||
        is_terminated_or_requested(core, isolate, try_catch)) {
      return write_try_catch_error(core, isolate, context, try_catch,
                                   MBT_V8_ERR_RUNTIME, out_err);
    }
    write_error_frame(out_err, -1, -1, "Failed to detach ArrayBuffer", "");
    return MBT_V8_ERR_INVALID_ARG;
  }
  return MBT_V8_OK;
}

}  // extern "C"
