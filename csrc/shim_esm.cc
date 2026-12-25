#include "shim_internal.h"

namespace mbt_v8 {

namespace {

struct EsmEvalState {
  std::unordered_map<std::string, v8::Global<v8::Module>> modules;
  // Multimap keyed by Module::GetIdentityHash() with exact Global<Module>* check
  // to eliminate 31-bit identity hash collisions.
  std::unordered_multimap<int, std::pair<const v8::Global<v8::Module> *, std::string>>
      hash_to_specifier;
  // Keyed by length-prefixed "<ref_len>:<referrer>:<requested>" (L2 fix: NUL-safe)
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
  std::string prefix = std::to_string(referrer.size());
  std::string key;
  key.reserve(prefix.size() + 2 + referrer.size() + requested.size());
  key.append(prefix);
  key.push_back(':');
  key.append(referrer);
  key.push_back(':');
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

mbt_v8_status_t compile_instantiate_evaluate_esm(
    MbtIsolateCore *core,
    v8::Isolate *isolate,
    v8::Local<v8::Context> context,
    v8::TryCatch &try_catch,
    moonbit_bytes_t entry_specifier_utf8,
    moonbit_bytes_t entry_source_utf8,
    int32_t resolver_slot_id,
    v8::Local<v8::Value> *out_eval_val,
    v8::Local<v8::Value> *out_ns_val,
    moonbit_bytes_t *out_err) {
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
      return write_try_catch_error(core, isolate, context, try_catch,
                                   MBT_V8_ERR_INVALID_ARG, out_err);
    }
    v8::Local<v8::String> src_str;
    if (!v8::String::NewFromUtf8(isolate, src_ptr, v8::NewStringType::kNormal,
                                 src_len)
             .ToLocal(&src_str)) {
      return write_try_catch_error(core, isolate, context, try_catch,
                                   MBT_V8_ERR_INVALID_ARG, out_err);
    }
    v8::ScriptOrigin origin(
        name_str, 0, 0, false, -1, v8::Local<v8::Value>(), false, false,
        /*is_module=*/true);
    v8::ScriptCompiler::Source source(src_str, origin);
    if (!v8::ScriptCompiler::CompileModule(isolate, &source).ToLocal(out_mod) ||
        is_terminated_or_requested(core, isolate, try_catch)) {
      return write_try_catch_error(core, isolate, context, try_catch,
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

  std::deque<std::string> queue;
  queue.push_back(entry_spec);

  mbt_v8_esm_resolve_fn resolver =
      g_esm_resolver.load(std::memory_order_acquire);

  while (!queue.empty()) {
    if (is_terminated_or_requested(core, isolate, try_catch)) {
      return write_termination_error(core, out_err);
    }
    std::string cur_spec = queue.front();
    queue.pop_front();

    auto it = state.modules.find(cur_spec);
    if (it == state.modules.end()) continue;
    v8::Local<v8::Module> cur_mod = it->second.Get(isolate);
    v8::Local<v8::FixedArray> requests = cur_mod->GetModuleRequests();
    const int req_count = requests->Length();

    for (int i = 0; i < req_count; ++i) {
      if (is_terminated_or_requested(core, isolate, try_catch)) {
        return write_termination_error(core, out_err);
      }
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
      moonbit_decref(ref_bytes);
      moonbit_decref(req_bytes);

      if (is_terminated_or_requested(core, isolate, try_catch)) {
        if (reply != nullptr) {
          moonbit_decref(reply);
        }
        return write_termination_error(core, out_err);
      }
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
          if (mlen <= static_cast<uint32_t>(reply_len - 17)) {
            err_msg.assign(reinterpret_cast<const char *>(reply + 17), mlen);
          }
        }
        moonbit_decref(reply);
        write_error_frame(out_err, err_line, err_col, err_msg, "");
        return err_code;
      }

      if (reply_len < 9) {
        moonbit_decref(reply);
        write_error_frame(out_err, -1, -1, "Truncated ESM resolver reply", "");
        return MBT_V8_ERR_MODULE;
      }
      const uint32_t id_len = read_u32_le_ptr(reply + 1);
      if (id_len > static_cast<uint32_t>(reply_len - 9)) {
        moonbit_decref(reply);
        write_error_frame(out_err, -1, -1, "Malformed ESM resolved_id frame", "");
        return MBT_V8_ERR_MODULE;
      }
      const std::string resolved_id(
          reinterpret_cast<const char *>(reply + 5), id_len);
      const size_t src_len_off = 5u + id_len;
      const uint32_t src_len = read_u32_le_ptr(reply + src_len_off);
      if (src_len > static_cast<uint32_t>(reply_len) - (src_len_off + 4u)) {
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

  bool instantiated = false;
  if (!entry_mod->InstantiateModule(context, v8_esm_resolve_callback)
           .To(&instantiated) ||
      !instantiated ||
      is_terminated_or_requested(core, isolate, try_catch)) {
    if (try_catch.HasCaught() ||
        is_terminated_or_requested(core, isolate, try_catch)) {
      return write_try_catch_error(core, isolate, context, try_catch,
                                   MBT_V8_ERR_MODULE, out_err);
    }
    write_error_frame(out_err, -1, -1, "Failed to instantiate ES module", "");
    return MBT_V8_ERR_MODULE;
  }

  v8::Local<v8::Value> eval_val;
  if (!entry_mod->Evaluate(context).ToLocal(&eval_val) ||
      is_terminated_or_requested(core, isolate, try_catch)) {
    return write_try_catch_error(core, isolate, context, try_catch,
                                 MBT_V8_ERR_RUNTIME, out_err);
  }

  *out_eval_val = eval_val;
  *out_ns_val = entry_mod->GetModuleNamespace();
  return MBT_V8_OK;
}

mbt_v8_status_t extract_esm_result_string(
    MbtIsolateCore *core,
    v8::Isolate *isolate,
    v8::Local<v8::Context> context,
    v8::TryCatch &try_catch,
    v8::Local<v8::Value> eval_val,
    v8::Local<v8::Value> ns_val,
    v8::Local<v8::String> *out_str,
    moonbit_bytes_t *out_err) {
  if (!eval_val.IsEmpty() && eval_val->IsPromise()) {
    v8::Local<v8::Promise> promise = eval_val.As<v8::Promise>();
    if (promise->State() == v8::Promise::kRejected) {
      v8::Local<v8::Value> exc = promise->Result();
      promise->MarkAsHandled();
      return write_exception_value_error(
          core, isolate, context, try_catch, exc, out_err);
    }
    if (promise->State() == v8::Promise::kPending) {
      write_error_frame(
          out_err, -1, -1,
          "Top-level await module did not settle synchronously", "");
      return MBT_V8_ERR_MODULE;
    }
    eval_val = promise->Result();
  }

  v8::Local<v8::Value> out_val = eval_val;
  if (!ns_val.IsEmpty() && ns_val->IsObject()) {
    v8::Local<v8::Object> ns_obj = ns_val.As<v8::Object>();
    v8::Local<v8::String> def_key =
        v8::String::NewFromUtf8Literal(isolate, "default");
    bool has_default = false;
    if (ns_obj->HasOwnProperty(context, def_key).To(&has_default) &&
        has_default) {
      v8::Local<v8::Value> def_val;
      if (!ns_obj->Get(context, def_key).ToLocal(&def_val) ||
          is_terminated_or_requested(core, isolate, try_catch)) {
        if (try_catch.HasCaught() ||
            is_terminated_or_requested(core, isolate, try_catch)) {
          return write_try_catch_error(core, isolate, context, try_catch,
                                       MBT_V8_ERR_RUNTIME, out_err);
        }
      } else {
        out_val = def_val;
      }
    } else if (out_val.IsEmpty() || out_val->IsUndefined()) {
      v8::Local<v8::Array> own_names;
      if (!ns_obj->GetOwnPropertyNames(context).ToLocal(&own_names) ||
          is_terminated_or_requested(core, isolate, try_catch)) {
        return write_try_catch_error(core, isolate, context, try_catch,
                                     MBT_V8_ERR_RUNTIME, out_err);
      }
      if (own_names->Length() > 0) {
        v8::Local<v8::String> json_str;
        if (!v8::JSON::Stringify(context, ns_obj).ToLocal(&json_str) ||
            is_terminated_or_requested(core, isolate, try_catch)) {
          // M3 fix: Always propagate termination/OOM or thrown toJSON() errors.
          if (is_terminated_or_requested(core, isolate, try_catch) ||
              try_catch.HasCaught()) {
            return write_try_catch_error(core, isolate, context, try_catch,
                                         MBT_V8_ERR_RUNTIME, out_err);
          }
        } else {
          out_val = json_str;
        }
      }
    }
  }

  if (!out_val.IsEmpty() && out_val->IsModuleNamespaceObject()) {
    *out_str = v8::String::NewFromUtf8Literal(isolate, "[object Module]");
    return MBT_V8_OK;
  }

  if (!out_val->ToString(context).ToLocal(out_str) ||
      is_terminated_or_requested(core, isolate, try_catch)) {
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
void mbt_v8_set_esm_resolver(mbt_v8_esm_resolve_fn resolver) {
  g_esm_resolver.store(resolver, std::memory_order_release);
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_eval_esm(
    void *context_handle,
    moonbit_bytes_t entry_specifier_utf8,
    moonbit_bytes_t entry_source_utf8,
    int32_t resolver_slot_id,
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
  EvalGuard eval_guard(core, timeout_ms);

  v8::Local<v8::Value> eval_val;
  v8::Local<v8::Value> ns_val;
  mbt_v8_status_t status = compile_instantiate_evaluate_esm(
      core, isolate, context, try_catch, entry_specifier_utf8,
      entry_source_utf8, resolver_slot_id, &eval_val, &ns_val, out_err);
  if (status != MBT_V8_OK) {
    return status;
  }

  isolate->PerformMicrotaskCheckpoint();
  if (is_terminated_or_requested(core, isolate, try_catch)) {
    return write_try_catch_error(core, isolate, context, try_catch,
                                 MBT_V8_ERR_RUNTIME, out_err);
  }

  v8::Local<v8::String> result_str;
  status = extract_esm_result_string(
      core, isolate, context, try_catch, eval_val, ns_val, &result_str, out_err);
  if (status != MBT_V8_OK) {
    return status;
  }

  eval_guard.stop_watchdog();
  v8::String::Utf8Value utf8(isolate, result_str);
  const char *raw_str = *utf8 != nullptr ? *utf8 : "";
  const size_t raw_len =
      utf8.length() >= 0 ? static_cast<size_t>(utf8.length()) : 0u;
  replace_bytes_ref(out_result_utf8, make_bytes_from_ptr(raw_str, raw_len));
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_eval_esm_start(
    void *context_handle,
    moonbit_bytes_t entry_specifier_utf8,
    moonbit_bytes_t entry_source_utf8,
    int32_t resolver_slot_id,
    int32_t timeout_ms,
    void **out_eval_value,
    void **out_namespace_value,
    moonbit_bytes_t *out_err) {
  MbtContextCore *ctx_core = nullptr;
  if (!validate_context_handle(context_handle, &ctx_core, out_err)) {
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }

  MbtIsolateCore *core = ctx_core->iso_core;
  CorePin core_pin(core);
  ContextPin ctx_pin(ctx_core);
  v8::Isolate *isolate = core->isolate;

  v8::Global<v8::Value> *global_eval = nullptr;
  v8::Global<v8::Value> *global_ns = nullptr;
  int32_t eval_tag = MBT_V8_VAL_UNDEFINED;
  int32_t ns_tag = MBT_V8_VAL_UNDEFINED;

  {
    v8::Locker locker(isolate);
    v8::Isolate::Scope isolate_scope(isolate);
    v8::HandleScope handle_scope(isolate);
    v8::Local<v8::Context> context = ctx_core->global_ctx.Get(isolate);
    v8::Context::Scope context_scope(context);
    v8::TryCatch try_catch(isolate);
    EvalGuard eval_guard(core, timeout_ms);

    v8::Local<v8::Value> eval_val;
    v8::Local<v8::Value> ns_val;
    mbt_v8_status_t status = compile_instantiate_evaluate_esm(
        core, isolate, context, try_catch, entry_specifier_utf8,
        entry_source_utf8, resolver_slot_id, &eval_val, &ns_val, out_err);
    if (status != MBT_V8_OK) {
      return status;
    }

    eval_guard.stop_watchdog();
    eval_tag = classify_v8_value(eval_val);
    ns_tag = classify_v8_value(ns_val);
    global_eval = new v8::Global<v8::Value>(isolate, eval_val);
    global_ns = new v8::Global<v8::Value>(isolate, ns_val);
  }

  replace_obj_ref(out_eval_value, make_value_handle(core, global_eval, eval_tag));
  replace_obj_ref(out_namespace_value, make_value_handle(core, global_ns, ns_tag));
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_esm_extract_result_utf16(
    void *context_handle,
    void *eval_value_handle,
    void *namespace_value_handle,
    int32_t timeout_ms,
    moonbit_string_t *out_result_utf16,
    moonbit_bytes_t *out_err) {
  MbtContextCore *ctx_core = nullptr;
  MbtValueHandle *eval_h = nullptr;
  mbt_v8_status_t err_status = MBT_V8_OK;
  if (!validate_context_and_value(context_handle, eval_value_handle, &ctx_core,
                                  &eval_h, out_err, &err_status)) {
    return err_status;
  }
  MbtContextCore *ns_ctx_core = nullptr;
  MbtValueHandle *ns_h = nullptr;
  if (!validate_context_and_value(context_handle, namespace_value_handle,
                                  &ns_ctx_core, &ns_h, out_err, &err_status)) {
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

  v8::Local<v8::Value> eval_val = eval_h->global_val->Get(isolate);
  v8::Local<v8::Value> ns_val = ns_h->global_val->Get(isolate);
  v8::Local<v8::String> result_str;
  mbt_v8_status_t status = extract_esm_result_string(
      core, isolate, context, try_catch, eval_val, ns_val, &result_str, out_err);
  if (status != MBT_V8_OK) {
    return status;
  }
  eval_guard.stop_watchdog();
  replace_string_ref(out_result_utf16,
                     make_moonbit_string_from_v8(isolate, result_str));
  return MBT_V8_OK;
}

}  // extern "C"
