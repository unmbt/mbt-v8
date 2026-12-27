#pragma once

#include <stdint.h>
#include <moonbit.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
  MBT_V8_OK = 0,
  MBT_V8_ERR_SYNTAX = 1,
  MBT_V8_ERR_RUNTIME = 2,
  MBT_V8_ERR_ISOLATE_DISPOSED = 3,
  MBT_V8_ERR_INVALID_ARG = 4,
  MBT_V8_ERR_CODE_CACHE_REJECTED = 5,
  MBT_V8_ERR_MODULE = 6,
  MBT_V8_ERR_INTERNAL = 7,
  MBT_V8_ERR_TYPESCRIPT = 8,
  MBT_V8_ERR_TERMINATED = 9,
  MBT_V8_ERR_OUT_OF_MEMORY = 10,
} mbt_v8_status_t;

typedef enum {
  MBT_V8_VAL_UNDEFINED = 0,
  MBT_V8_VAL_NULL = 1,
  MBT_V8_VAL_BOOLEAN = 2,
  MBT_V8_VAL_NUMBER = 3,
  MBT_V8_VAL_BIGINT = 4,
  MBT_V8_VAL_STRING = 5,
  MBT_V8_VAL_SYMBOL = 6,
  MBT_V8_VAL_OBJECT = 7,
  MBT_V8_VAL_ARRAY = 8,
  MBT_V8_VAL_FUNCTION = 9,
  MBT_V8_VAL_UINT8_ARRAY = 10,
} mbt_v8_value_kind_t;

// Phase 0: version & platform bootstrap
MOONBIT_FFI_EXPORT
moonbit_bytes_t mbt_v8_version(void);

MOONBIT_FFI_EXPORT
void mbt_v8_platform_init(void);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_abi_probe(void);

// Phase 1 + Hardening: Isolate, Context, termination, OOM limits, heap stats, and UTF-8 eval
MOONBIT_FFI_EXPORT
void *mbt_v8_isolate_placeholder(void);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_isolate_new(
  int32_t isolate_id,
  moonbit_bytes_t snapshot_or_empty,
  int32_t max_heap_mb,
  int32_t max_host_args_bytes,
  int32_t max_stack_kb,
  void **out_isolate,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
void mbt_v8_isolate_dispose(void *isolate_handle);

MOONBIT_FFI_EXPORT
void mbt_v8_isolate_terminate_execution(void *isolate_handle);

MOONBIT_FFI_EXPORT
void mbt_v8_isolate_cancel_terminate_execution(void *isolate_handle);

MOONBIT_FFI_EXPORT
void mbt_v8_isolate_low_memory_notification(void *isolate_handle);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_isolate_heap_statistics(
  void *isolate_handle,
  moonbit_bytes_t *out_stats_bytes,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
void *mbt_v8_context_placeholder(void);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_new(
  void *isolate_handle,
  int32_t context_id,
  void **out_context,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_new_realm(
  void *parent_context_handle,
  int32_t context_id,
  void **out_context,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
void mbt_v8_context_dispose(void *context_handle);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_eval_utf8(
  void *context_handle,
  moonbit_bytes_t code_utf8,
  moonbit_bytes_t filename_utf8,
  int32_t timeout_ms,
  moonbit_bytes_t *out_result_utf8,
  moonbit_bytes_t *out_err
);

// Phase 2 + Strongly-Typed Callbacks: V8Value handles and Slot-Table + FuncRef trampolines
typedef moonbit_bytes_t (*mbt_v8_host_dispatch_fn)(
  int32_t context_id,
  int32_t slot_id,
  moonbit_bytes_t args_encoded
);

typedef void (*mbt_v8_value_host_dispatch_fn)(
  int32_t context_id,
  int32_t slot_id,
  int32_t argc
);

typedef void (*mbt_v8_isolate_cleanup_fn)(int32_t isolate_id);
typedef void (*mbt_v8_context_cleanup_fn)(int32_t context_id);

MOONBIT_FFI_EXPORT
void mbt_v8_set_host_dispatcher(mbt_v8_host_dispatch_fn dispatcher);

MOONBIT_FFI_EXPORT
void mbt_v8_set_value_host_dispatcher(mbt_v8_value_host_dispatch_fn dispatcher);

MOONBIT_FFI_EXPORT
void mbt_v8_set_isolate_cleanup(mbt_v8_isolate_cleanup_fn cleanup);

MOONBIT_FFI_EXPORT
void mbt_v8_set_context_cleanup(mbt_v8_context_cleanup_fn cleanup);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_register_fn(
  void *context_handle,
  moonbit_bytes_t name_utf8,
  int32_t slot_id,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_register_value_fn(
  void *context_handle,
  moonbit_bytes_t name_utf8,
  int32_t slot_id,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_new_value_fn(
  void *context_handle,
  moonbit_bytes_t name_utf8,
  int32_t slot_id,
  void **out_value,
  moonbit_bytes_t *out_err
);

// Borrowed non-owning Context view inside an active host callback (eliminates U3 cycles)
MOONBIT_FFI_EXPORT
int32_t mbt_v8_host_current_context(
  void **out_context,
  int32_t *out_isolate_id,
  int32_t *out_context_id
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_host_get_arg_value(
  int32_t index,
  void **out_value
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_host_set_return_value(void *value_handle);

MOONBIT_FFI_EXPORT
void mbt_v8_host_set_return_error(moonbit_bytes_t err_utf8);

MOONBIT_FFI_EXPORT
void *mbt_v8_value_placeholder(void);

MOONBIT_FFI_EXPORT
void mbt_v8_value_dispose(void *value_handle);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_type_tag(void *value_handle);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_new_primitive(
  void *context_handle,
  int32_t kind,
  int32_t bool_val,
  double num_val,
  moonbit_string_t str_val,
  void **out_value,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_new_int32(
  void *context_handle,
  int32_t int_val,
  void **out_value,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_new_object(
  void *context_handle,
  void **out_value,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_new_array(
  void *context_handle,
  int32_t length,
  void **out_value,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_new_uint8_array(
  void *context_handle,
  moonbit_bytes_t data,
  void **out_value,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_to_int32(
  void *context_handle,
  void *value_handle,
  int32_t timeout_ms,
  int32_t *out_int32,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_get_property(
  void *context_handle,
  void *obj_handle,
  moonbit_string_t key_utf16,
  int32_t timeout_ms,
  void **out_value,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_set_property(
  void *context_handle,
  void *obj_handle,
  moonbit_string_t key_utf16,
  void *val_handle,
  int32_t timeout_ms,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_delete_property(
  void *context_handle,
  void *obj_handle,
  moonbit_string_t key_utf16,
  int32_t timeout_ms,
  int32_t *out_deleted,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_get_index(
  void *context_handle,
  void *obj_handle,
  int32_t index,
  int32_t timeout_ms,
  void **out_value,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_set_index(
  void *context_handle,
  void *obj_handle,
  int32_t index,
  void *val_handle,
  int32_t timeout_ms,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_array_length(
  void *context_handle,
  void *val_handle,
  int32_t *out_len,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_call(
  void *context_handle,
  void *fn_handle,
  void *recv_handle,
  void **args_handles,
  int32_t timeout_ms,
  void **out_value,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_to_json(
  void *context_handle,
  void *value_handle,
  moonbit_bytes_t *out_json_utf8,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_to_double(
  void *context_handle,
  void *value_handle,
  double *out_double,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_to_bool(
  void *context_handle,
  void *value_handle,
  int32_t *out_bool,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_to_bytes(
  void *context_handle,
  void *value_handle,
  moonbit_bytes_t *out_bytes,
  moonbit_bytes_t *out_err
);

// Whitebox leak-accounting probe (returns live C++/V8 resource counts)
MOONBIT_FFI_EXPORT
int32_t mbt_v8_live_isolates(void);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_live_contexts(void);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_live_values(void);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_live_buffers(void);

// Phase 3: Code Cache, Heap Snapshot, and ESM Module Loader (sync + async top-level await)
MOONBIT_FFI_EXPORT
int32_t mbt_v8_compile_code_cache(
  void *isolate_handle,
  moonbit_bytes_t js_source_utf8,
  int32_t eager,
  moonbit_bytes_t *out_cache,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_compile_module_code_cache(
  void *isolate_handle,
  moonbit_bytes_t specifier_utf8,
  moonbit_bytes_t js_source_utf8,
  int32_t eager,
  moonbit_bytes_t *out_cache,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_eval_with_code_cache(
  void *context_handle,
  moonbit_bytes_t source_or_placeholder,
  moonbit_bytes_t cache_bytes,
  moonbit_bytes_t filename_utf8,
  int32_t timeout_ms,
  moonbit_bytes_t *out_result_utf8,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_create_snapshot(
  moonbit_bytes_t bootstrap_js_utf8,
  int32_t timeout_ms,
  int32_t max_heap_mb,
  moonbit_bytes_t *out_snapshot,
  moonbit_bytes_t *out_err
);

typedef moonbit_bytes_t (*mbt_v8_esm_resolve_fn)(
  int32_t isolate_id,
  int32_t resolver_slot_id,
  moonbit_bytes_t referrer_utf8,
  moonbit_bytes_t specifier_utf8
);

MOONBIT_FFI_EXPORT
void mbt_v8_set_esm_resolver(mbt_v8_esm_resolve_fn resolver);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_global_object(
  void *context_handle,
  void **out_value,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_detach_array_buffer(
  void *context_handle,
  void *value_handle,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_set_module_resolver(
  void *context_handle,
  int32_t resolver_slot_id,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_set_active_esm_slot(
  void *context_handle,
  int32_t resolver_slot_id,
  int32_t *out_prev_slot_id
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_eval_esm(
  void *context_handle,
  moonbit_bytes_t entry_specifier_utf8,
  moonbit_bytes_t entry_source_utf8,
  int32_t resolver_slot_id,
  int32_t timeout_ms,
  moonbit_bytes_t *out_result_utf8,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_eval_esm_start(
  void *context_handle,
  moonbit_bytes_t entry_specifier_utf8,
  moonbit_bytes_t entry_source_utf8,
  int32_t resolver_slot_id,
  int32_t timeout_ms,
  int32_t persist_modules,
  void **out_eval_value,
  void **out_namespace_value,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_eval_esm_start_cached(
  void *context_handle,
  moonbit_bytes_t entry_specifier_utf8,
  moonbit_bytes_t entry_source_utf8,
  moonbit_bytes_t entry_cache_or_empty,
  int32_t resolver_slot_id,
  int32_t timeout_ms,
  int32_t persist_modules,
  int32_t strict_cache,
  void **out_eval_value,
  void **out_namespace_value,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_esm_extract_result_utf16(
  void *context_handle,
  void *eval_value_handle,
  void *namespace_value_handle,
  int32_t timeout_ms,
  moonbit_string_t *out_result_utf16,
  moonbit_bytes_t *out_err
);

// Phase 4: UTF-16 direct fast-path, BackingStore zero-copy buffer, microtasks, Promises & Native Timer Bridge
MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_eval_utf16(
  void *context_handle,
  moonbit_string_t code_utf16,
  moonbit_string_t filename_utf16,
  int32_t timeout_ms,
  moonbit_string_t *out_result_utf16,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_eval_value_utf16(
  void *context_handle,
  moonbit_string_t code_utf16,
  moonbit_string_t filename_utf16,
  int32_t timeout_ms,
  void **out_value,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_to_utf16(
  void *context_handle,
  void *value_handle,
  moonbit_string_t *out_utf16,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
void *mbt_v8_buffer_placeholder(void);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_buffer_new(
  void *isolate_handle,
  int32_t byte_length,
  void **out_buffer,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_buffer_from_bytes(
  void *isolate_handle,
  moonbit_bytes_t src_bytes,
  void **out_buffer,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_to_buffer(
  void *context_handle,
  void *value_handle,
  void **out_buffer,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_buffer_attach_global(
  void *context_handle,
  void *buffer_handle,
  moonbit_bytes_t name_utf8,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_buffer_to_value(
  void *context_handle,
  void *buffer_handle,
  void **out_value,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_buffer_byte_length(void *buffer_handle);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_buffer_read_bytes(
  void *buffer_handle,
  int32_t offset,
  int32_t length,
  moonbit_bytes_t *out_bytes,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_buffer_write_bytes(
  void *buffer_handle,
  int32_t offset,
  moonbit_bytes_t src_bytes,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_buffer_get_byte(
  void *buffer_handle,
  int32_t index,
  int32_t *out_byte,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_buffer_set_byte(
  void *buffer_handle,
  int32_t index,
  int32_t byte_val,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
void mbt_v8_buffer_dispose(void *buffer_handle);

MOONBIT_FFI_EXPORT
void mbt_v8_isolate_perform_microtask_checkpoint(void *isolate_handle);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_perform_microtask_checkpoint(
  void *context_handle,
  int32_t timeout_ms,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_promise_state(
  void *context_handle,
  void *value_handle,
  int32_t *out_state,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_promise_result_utf16(
  void *context_handle,
  void *value_handle,
  int32_t timeout_ms,
  moonbit_string_t *out_result_utf16,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_promise_result_value(
  void *context_handle,
  void *value_handle,
  int32_t timeout_ms,
  void **out_value,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_value_promise_reason_value(
  void *context_handle,
  void *value_handle,
  void **out_value,
  moonbit_bytes_t *out_err
);

// Native C++ timer table & integer-channel timer bridge (zero JS intrinsic fragility)
typedef void (*mbt_v8_timer_event_fn)(
  int32_t context_id,
  int32_t op,
  int32_t timer_id,
  int32_t delay_ms
);

MOONBIT_FFI_EXPORT
void mbt_v8_set_timer_callback(mbt_v8_timer_event_fn callback);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_install_timer_bridge(
  void *context_handle,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_fire_timer(
  void *context_handle,
  int32_t timer_id,
  int32_t timeout_ms,
  moonbit_bytes_t *out_err
);

MOONBIT_FFI_EXPORT
void mbt_v8_context_clear_timers(void *context_handle);

#ifdef __cplusplus
}
#endif
