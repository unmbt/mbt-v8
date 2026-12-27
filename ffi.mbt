///|
priv type RawIsolate

///|
priv type RawContext

///|
priv type RawValue

///|
priv type RawBuffer

///|
extern "c" fn mbt_v8_version() -> Bytes = "mbt_v8_version"

///|
extern "c" fn mbt_v8_platform_init() -> Unit = "mbt_v8_platform_init"

///|
extern "c" fn mbt_v8_isolate_placeholder() -> RawIsolate = "mbt_v8_isolate_placeholder"

///|
#borrow(snapshot_or_empty, out_isolate, out_err)
extern "c" fn mbt_v8_isolate_new(
  isolate_id : Int32,
  snapshot_or_empty : Bytes,
  max_heap_mb : Int32,
  max_host_args_bytes : Int32,
  max_stack_kb : Int32,
  out_isolate : Ref[RawIsolate],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_isolate_new"

///|
#borrow(isolate_handle)
extern "c" fn mbt_v8_isolate_dispose(isolate_handle : RawIsolate) -> Unit = "mbt_v8_isolate_dispose"

///|
#borrow(isolate_handle)
extern "c" fn mbt_v8_isolate_terminate_execution(
  isolate_handle : RawIsolate,
) -> Unit = "mbt_v8_isolate_terminate_execution"

///|
#borrow(isolate_handle)
extern "c" fn mbt_v8_isolate_cancel_terminate_execution(
  isolate_handle : RawIsolate,
) -> Unit = "mbt_v8_isolate_cancel_terminate_execution"

///|
#borrow(isolate_handle)
extern "c" fn mbt_v8_isolate_low_memory_notification(
  isolate_handle : RawIsolate,
) -> Unit = "mbt_v8_isolate_low_memory_notification"

///|
#borrow(isolate_handle, out_stats_bytes, out_err)
extern "c" fn mbt_v8_isolate_heap_statistics(
  isolate_handle : RawIsolate,
  out_stats_bytes : Ref[Bytes],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_isolate_heap_statistics"

///|
extern "c" fn mbt_v8_context_placeholder() -> RawContext = "mbt_v8_context_placeholder"

///|
#borrow(isolate_handle, out_context, out_err)
extern "c" fn mbt_v8_context_new(
  isolate_handle : RawIsolate,
  context_id : Int32,
  out_context : Ref[RawContext],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_context_new"

///|
#borrow(parent_context_handle, out_context, out_err)
extern "c" fn mbt_v8_context_new_realm(
  parent_context_handle : RawContext,
  context_id : Int32,
  out_context : Ref[RawContext],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_context_new_realm"

///|
#borrow(context_handle)
extern "c" fn mbt_v8_context_dispose(context_handle : RawContext) -> Unit = "mbt_v8_context_dispose"

///|
#borrow(context_handle, code_utf8, filename_utf8, out_result_utf8, out_err)
extern "c" fn mbt_v8_context_eval_utf8(
  context_handle : RawContext,
  code_utf8 : Bytes,
  filename_utf8 : Bytes,
  timeout_ms : Int32,
  out_result_utf8 : Ref[Bytes],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_context_eval_utf8"

///|
extern "c" fn mbt_v8_set_host_dispatcher(
  dispatcher : FuncRef[(Int32, Int32, Bytes) -> Bytes],
) -> Unit = "mbt_v8_set_host_dispatcher"

///|
extern "c" fn mbt_v8_set_value_host_dispatcher(
  dispatcher : FuncRef[(Int32, Int32, Int32) -> Unit],
) -> Unit = "mbt_v8_set_value_host_dispatcher"

///|
extern "c" fn mbt_v8_set_isolate_cleanup(
  cleanup : FuncRef[(Int32) -> Unit],
) -> Unit = "mbt_v8_set_isolate_cleanup"

///|
extern "c" fn mbt_v8_set_context_cleanup(
  cleanup : FuncRef[(Int32) -> Unit],
) -> Unit = "mbt_v8_set_context_cleanup"

///|
#borrow(context_handle, name_utf8, out_err)
extern "c" fn mbt_v8_context_register_fn(
  context_handle : RawContext,
  name_utf8 : Bytes,
  slot_id : Int32,
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_context_register_fn"

///|
#borrow(context_handle, name_utf8, out_err)
extern "c" fn mbt_v8_context_register_value_fn(
  context_handle : RawContext,
  name_utf8 : Bytes,
  slot_id : Int32,
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_context_register_value_fn"

///|
#borrow(context_handle, name_utf8, out_value, out_err)
extern "c" fn mbt_v8_context_new_value_fn(
  context_handle : RawContext,
  name_utf8 : Bytes,
  slot_id : Int32,
  out_value : Ref[RawValue],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_context_new_value_fn"

///|
#borrow(out_context, out_isolate_id, out_context_id)
extern "c" fn mbt_v8_host_current_context(
  out_context : Ref[RawContext],
  out_isolate_id : Ref[Int32],
  out_context_id : Ref[Int32],
) -> Int32 = "mbt_v8_host_current_context"

///|
#borrow(out_value)
extern "c" fn mbt_v8_host_get_arg_value(
  index : Int32,
  out_value : Ref[RawValue],
) -> Int32 = "mbt_v8_host_get_arg_value"

///|
#borrow(value_handle)
extern "c" fn mbt_v8_host_set_return_value(value_handle : RawValue) -> Int32 = "mbt_v8_host_set_return_value"

///|
#borrow(err_utf8)
extern "c" fn mbt_v8_host_set_return_error(err_utf8 : Bytes) -> Unit = "mbt_v8_host_set_return_error"

///|
extern "c" fn mbt_v8_value_placeholder() -> RawValue = "mbt_v8_value_placeholder"

///|
#borrow(context_handle, str_val, out_value, out_err)
extern "c" fn mbt_v8_value_new_primitive(
  context_handle : RawContext,
  kind : Int32,
  bool_val : Int32,
  num_val : Double,
  str_val : String,
  out_value : Ref[RawValue],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_value_new_primitive"

///|
#borrow(context_handle, out_value, out_err)
extern "c" fn mbt_v8_value_new_int32(
  context_handle : RawContext,
  int_val : Int32,
  out_value : Ref[RawValue],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_value_new_int32"

///|
#borrow(context_handle, out_value, out_err)
extern "c" fn mbt_v8_value_new_object(
  context_handle : RawContext,
  out_value : Ref[RawValue],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_value_new_object"

///|
#borrow(context_handle, out_value, out_err)
extern "c" fn mbt_v8_value_new_array(
  context_handle : RawContext,
  length : Int32,
  out_value : Ref[RawValue],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_value_new_array"

///|
#borrow(context_handle, data, out_value, out_err)
extern "c" fn mbt_v8_value_new_uint8_array(
  context_handle : RawContext,
  data : Bytes,
  out_value : Ref[RawValue],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_value_new_uint8_array"

///|
#borrow(context_handle, value_handle, out_int32, out_err)
extern "c" fn mbt_v8_value_to_int32(
  context_handle : RawContext,
  value_handle : RawValue,
  timeout_ms : Int32,
  out_int32 : Ref[Int32],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_value_to_int32"

///|
#borrow(context_handle, obj_handle, key_utf16, out_value, out_err)
extern "c" fn mbt_v8_value_get_property(
  context_handle : RawContext,
  obj_handle : RawValue,
  key_utf16 : String,
  timeout_ms : Int32,
  out_value : Ref[RawValue],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_value_get_property"

///|
#borrow(context_handle, obj_handle, key_utf16, val_handle, out_err)
extern "c" fn mbt_v8_value_set_property(
  context_handle : RawContext,
  obj_handle : RawValue,
  key_utf16 : String,
  val_handle : RawValue,
  timeout_ms : Int32,
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_value_set_property"

///|
#borrow(context_handle, obj_handle, key_utf16, out_deleted, out_err)
extern "c" fn mbt_v8_value_delete_property(
  context_handle : RawContext,
  obj_handle : RawValue,
  key_utf16 : String,
  timeout_ms : Int32,
  out_deleted : Ref[Int32],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_value_delete_property"

///|
#borrow(context_handle, obj_handle, out_value, out_err)
extern "c" fn mbt_v8_value_get_index(
  context_handle : RawContext,
  obj_handle : RawValue,
  index : Int32,
  timeout_ms : Int32,
  out_value : Ref[RawValue],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_value_get_index"

///|
#borrow(context_handle, obj_handle, val_handle, out_err)
extern "c" fn mbt_v8_value_set_index(
  context_handle : RawContext,
  obj_handle : RawValue,
  index : Int32,
  val_handle : RawValue,
  timeout_ms : Int32,
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_value_set_index"

///|
#borrow(context_handle, val_handle, out_len, out_err)
extern "c" fn mbt_v8_value_array_length(
  context_handle : RawContext,
  val_handle : RawValue,
  out_len : Ref[Int32],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_value_array_length"

///|
#borrow(context_handle, fn_handle, recv_handle, args_handles, out_value, out_err)
extern "c" fn mbt_v8_value_call(
  context_handle : RawContext,
  fn_handle : RawValue,
  recv_handle : RawValue,
  args_handles : FixedArray[RawValue],
  timeout_ms : Int32,
  out_value : Ref[RawValue],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_value_call"

///|
#borrow(value_handle)
extern "c" fn mbt_v8_value_dispose(value_handle : RawValue) -> Unit = "mbt_v8_value_dispose"

///|
#borrow(value_handle)
extern "c" fn mbt_v8_value_type_tag(value_handle : RawValue) -> Int32 = "mbt_v8_value_type_tag"

///|
#borrow(context_handle, value_handle, out_json_utf8, out_err)
extern "c" fn mbt_v8_value_to_json(
  context_handle : RawContext,
  value_handle : RawValue,
  out_json_utf8 : Ref[Bytes],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_value_to_json"

///|
#borrow(context_handle, value_handle, out_double, out_err)
extern "c" fn mbt_v8_value_to_double(
  context_handle : RawContext,
  value_handle : RawValue,
  out_double : Ref[Double],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_value_to_double"

///|
#borrow(context_handle, value_handle, out_bool, out_err)
extern "c" fn mbt_v8_value_to_bool(
  context_handle : RawContext,
  value_handle : RawValue,
  out_bool : Ref[Int32],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_value_to_bool"

///|
#borrow(context_handle, value_handle, out_bytes, out_err)
extern "c" fn mbt_v8_value_to_bytes(
  context_handle : RawContext,
  value_handle : RawValue,
  out_bytes : Ref[Bytes],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_value_to_bytes"

///|
#borrow(isolate_handle, js_source_utf8, out_cache, out_err)
extern "c" fn mbt_v8_compile_code_cache(
  isolate_handle : RawIsolate,
  js_source_utf8 : Bytes,
  eager : Int32,
  out_cache : Ref[Bytes],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_compile_code_cache"

///|
#borrow(isolate_handle, specifier_utf8, js_source_utf8, out_cache, out_err)
extern "c" fn mbt_v8_compile_module_code_cache(
  isolate_handle : RawIsolate,
  specifier_utf8 : Bytes,
  js_source_utf8 : Bytes,
  eager : Int32,
  out_cache : Ref[Bytes],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_compile_module_code_cache"

///|
#borrow(context_handle, source_or_placeholder, cache_bytes, filename_utf8, out_result_utf8, out_err)
extern "c" fn mbt_v8_context_eval_with_code_cache(
  context_handle : RawContext,
  source_or_placeholder : Bytes,
  cache_bytes : Bytes,
  filename_utf8 : Bytes,
  timeout_ms : Int32,
  out_result_utf8 : Ref[Bytes],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_context_eval_with_code_cache"

///|
#borrow(bootstrap_js_utf8, out_snapshot, out_err)
extern "c" fn mbt_v8_create_snapshot(
  bootstrap_js_utf8 : Bytes,
  timeout_ms : Int32,
  max_heap_mb : Int32,
  out_snapshot : Ref[Bytes],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_create_snapshot"

///|
extern "c" fn mbt_v8_set_esm_resolver(
  resolver : FuncRef[(Int32, Int32, Bytes, Bytes) -> Bytes],
) -> Unit = "mbt_v8_set_esm_resolver"

///|
#borrow(context_handle, out_value, out_err)
extern "c" fn mbt_v8_context_global_object(
  context_handle : RawContext,
  out_value : Ref[RawValue],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_context_global_object"

///|
#borrow(context_handle, value_handle, out_err)
extern "c" fn mbt_v8_context_detach_array_buffer(
  context_handle : RawContext,
  value_handle : RawValue,
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_context_detach_array_buffer"

///|
#borrow(context_handle, out_err)
extern "c" fn mbt_v8_context_set_module_resolver(
  context_handle : RawContext,
  resolver_slot_id : Int32,
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_context_set_module_resolver"

///|
#borrow(context_handle, out_prev_slot_id)
extern "c" fn mbt_v8_context_set_active_esm_slot(
  context_handle : RawContext,
  resolver_slot_id : Int32,
  out_prev_slot_id : Ref[Int32],
) -> Int32 = "mbt_v8_context_set_active_esm_slot"

///|
#borrow(context_handle, entry_specifier_utf8, entry_source_utf8, out_result_utf8, out_err)
extern "c" fn mbt_v8_context_eval_esm(
  context_handle : RawContext,
  entry_specifier_utf8 : Bytes,
  entry_source_utf8 : Bytes,
  resolver_slot_id : Int32,
  timeout_ms : Int32,
  out_result_utf8 : Ref[Bytes],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_context_eval_esm"

///|
#borrow(context_handle, entry_specifier_utf8, entry_source_utf8, out_eval_value, out_namespace_value, out_err)
extern "c" fn mbt_v8_context_eval_esm_start(
  context_handle : RawContext,
  entry_specifier_utf8 : Bytes,
  entry_source_utf8 : Bytes,
  resolver_slot_id : Int32,
  timeout_ms : Int32,
  persist_modules : Int32,
  out_eval_value : Ref[RawValue],
  out_namespace_value : Ref[RawValue],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_context_eval_esm_start"

///|
#borrow(context_handle, entry_specifier_utf8, entry_source_utf8, entry_cache_or_empty, out_eval_value, out_namespace_value, out_err)
extern "c" fn mbt_v8_context_eval_esm_start_cached(
  context_handle : RawContext,
  entry_specifier_utf8 : Bytes,
  entry_source_utf8 : Bytes,
  entry_cache_or_empty : Bytes,
  resolver_slot_id : Int32,
  timeout_ms : Int32,
  persist_modules : Int32,
  strict_cache : Int32,
  out_eval_value : Ref[RawValue],
  out_namespace_value : Ref[RawValue],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_context_eval_esm_start_cached"

///|
#borrow(context_handle, eval_value_handle, namespace_value_handle, out_result_utf16, out_err)
extern "c" fn mbt_v8_esm_extract_result_utf16(
  context_handle : RawContext,
  eval_value_handle : RawValue,
  namespace_value_handle : RawValue,
  timeout_ms : Int32,
  out_result_utf16 : Ref[String],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_esm_extract_result_utf16"

///|
#borrow(context_handle, code_utf16, filename_utf16, out_result_utf16, out_err)
extern "c" fn mbt_v8_context_eval_utf16(
  context_handle : RawContext,
  code_utf16 : String,
  filename_utf16 : String,
  timeout_ms : Int32,
  out_result_utf16 : Ref[String],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_context_eval_utf16"

///|
#borrow(context_handle, code_utf16, filename_utf16, out_value, out_err)
extern "c" fn mbt_v8_context_eval_value_utf16(
  context_handle : RawContext,
  code_utf16 : String,
  filename_utf16 : String,
  timeout_ms : Int32,
  out_value : Ref[RawValue],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_context_eval_value_utf16"

///|
#borrow(context_handle, value_handle, out_utf16, out_err)
extern "c" fn mbt_v8_value_to_utf16(
  context_handle : RawContext,
  value_handle : RawValue,
  out_utf16 : Ref[String],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_value_to_utf16"

///|
extern "c" fn mbt_v8_buffer_placeholder() -> RawBuffer = "mbt_v8_buffer_placeholder"

///|
#borrow(isolate_handle, out_buffer, out_err)
extern "c" fn mbt_v8_buffer_new(
  isolate_handle : RawIsolate,
  byte_length : Int32,
  out_buffer : Ref[RawBuffer],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_buffer_new"

///|
#borrow(isolate_handle, src_bytes, out_buffer, out_err)
extern "c" fn mbt_v8_buffer_from_bytes(
  isolate_handle : RawIsolate,
  src_bytes : Bytes,
  out_buffer : Ref[RawBuffer],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_buffer_from_bytes"

///|
#borrow(context_handle, value_handle, out_buffer, out_err)
extern "c" fn mbt_v8_value_to_buffer(
  context_handle : RawContext,
  value_handle : RawValue,
  out_buffer : Ref[RawBuffer],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_value_to_buffer"

///|
#borrow(context_handle, buffer_handle, name_utf8, out_err)
extern "c" fn mbt_v8_buffer_attach_global(
  context_handle : RawContext,
  buffer_handle : RawBuffer,
  name_utf8 : Bytes,
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_buffer_attach_global"

///|
#borrow(context_handle, buffer_handle, out_value, out_err)
extern "c" fn mbt_v8_buffer_to_value(
  context_handle : RawContext,
  buffer_handle : RawBuffer,
  out_value : Ref[RawValue],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_buffer_to_value"

///|
#borrow(buffer_handle)
extern "c" fn mbt_v8_buffer_byte_length(buffer_handle : RawBuffer) -> Int32 = "mbt_v8_buffer_byte_length"

///|
#borrow(buffer_handle, out_bytes, out_err)
extern "c" fn mbt_v8_buffer_read_bytes(
  buffer_handle : RawBuffer,
  offset : Int32,
  length : Int32,
  out_bytes : Ref[Bytes],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_buffer_read_bytes"

///|
#borrow(buffer_handle, src_bytes, out_err)
extern "c" fn mbt_v8_buffer_write_bytes(
  buffer_handle : RawBuffer,
  offset : Int32,
  src_bytes : Bytes,
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_buffer_write_bytes"

///|
#borrow(buffer_handle, out_byte, out_err)
extern "c" fn mbt_v8_buffer_get_byte(
  buffer_handle : RawBuffer,
  index : Int32,
  out_byte : Ref[Int32],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_buffer_get_byte"

///|
#borrow(buffer_handle, out_err)
extern "c" fn mbt_v8_buffer_set_byte(
  buffer_handle : RawBuffer,
  index : Int32,
  byte_val : Int32,
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_buffer_set_byte"

///|
#borrow(buffer_handle)
extern "c" fn mbt_v8_buffer_dispose(buffer_handle : RawBuffer) -> Unit = "mbt_v8_buffer_dispose"

///|
#borrow(isolate_handle)
extern "c" fn mbt_v8_isolate_perform_microtask_checkpoint(
  isolate_handle : RawIsolate,
) -> Unit = "mbt_v8_isolate_perform_microtask_checkpoint"

///|
#borrow(context_handle, out_err)
extern "c" fn mbt_v8_context_perform_microtask_checkpoint(
  context_handle : RawContext,
  timeout_ms : Int32,
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_context_perform_microtask_checkpoint"

///|
#borrow(context_handle, value_handle, out_state, out_err)
extern "c" fn mbt_v8_value_promise_state(
  context_handle : RawContext,
  value_handle : RawValue,
  out_state : Ref[Int32],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_value_promise_state"

///|
#borrow(context_handle, value_handle, out_result_utf16, out_err)
extern "c" fn mbt_v8_value_promise_result_utf16(
  context_handle : RawContext,
  value_handle : RawValue,
  timeout_ms : Int32,
  out_result_utf16 : Ref[String],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_value_promise_result_utf16"

///|
#borrow(context_handle, value_handle, out_value, out_err)
extern "c" fn mbt_v8_value_promise_result_value(
  context_handle : RawContext,
  value_handle : RawValue,
  timeout_ms : Int32,
  out_value : Ref[RawValue],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_value_promise_result_value"

///|
#borrow(context_handle, value_handle, out_value, out_err)
extern "c" fn mbt_v8_value_promise_reason_value(
  context_handle : RawContext,
  value_handle : RawValue,
  out_value : Ref[RawValue],
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_value_promise_reason_value"

///|
extern "c" fn mbt_v8_set_timer_callback(
  callback : FuncRef[(Int32, Int32, Int32, Int32) -> Unit],
) -> Unit = "mbt_v8_set_timer_callback"

///|
#borrow(context_handle, out_err)
extern "c" fn mbt_v8_context_install_timer_bridge(
  context_handle : RawContext,
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_context_install_timer_bridge"

///|
#borrow(context_handle, out_err)
extern "c" fn mbt_v8_context_fire_timer(
  context_handle : RawContext,
  timer_id : Int32,
  timeout_ms : Int32,
  out_err : Ref[Bytes],
) -> Int32 = "mbt_v8_context_fire_timer"

///|
#borrow(context_handle)
extern "c" fn mbt_v8_context_clear_timers(context_handle : RawContext) -> Unit = "mbt_v8_context_clear_timers"
