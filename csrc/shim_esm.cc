#include "shim_internal.h"

namespace mbt_v8 {

namespace {

struct EsmEvalState {
  MbtContextCore *ctx_core = nullptr;
  int32_t resolver_slot_id = 0;
  bool persist_modules = false;
  bool reuse_cached = false;
  bool strict_cache = false;
  std::unordered_map<std::string, v8::Global<v8::Module>> modules;
  // Pinned handles to already-cached modules reused during InstantiateModule,
  // shielding instantiation from re-entrant clear_module_resolver().
  std::unordered_map<std::string, v8::Global<v8::Module>> pinned_cached;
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
    for (auto &kv : pinned_cached) {
      kv.second.Reset();
    }
    pinned_cached.clear();
    hash_to_specifier.clear();
    resolved_edges.clear();
  }
};

thread_local EsmEvalState *g_active_esm_state = nullptr;
thread_local MbtContextCore *g_active_dyn_esm_ctx = nullptr;
thread_local EsmEvalState *g_active_dyn_staged = nullptr;

constexpr size_t kMaxCachedDynamicModules = 4096u;
constexpr size_t kMaxDynamicEdges = 16384u;

struct DynEsmCtxGuard {
  MbtContextCore *prev_ctx;
  EsmEvalState *prev_staged;
  DynEsmCtxGuard(MbtContextCore *ctx, EsmEvalState *staged)
      : prev_ctx(g_active_dyn_esm_ctx), prev_staged(g_active_dyn_staged) {
    g_active_dyn_esm_ctx = ctx;
    g_active_dyn_staged = staged;
  }
  ~DynEsmCtxGuard() {
    g_active_dyn_esm_ctx = prev_ctx;
    g_active_dyn_staged = prev_staged;
  }
};

struct ActiveEsmSlotGuard {
  MbtContextCore *ctx;
  int32_t prev_slot;
  ActiveEsmSlotGuard(MbtContextCore *c, int32_t slot_id)
      : ctx(c), prev_slot(c != nullptr ? c->active_esm_slot_id : 0) {
    if (ctx != nullptr) {
      ctx->active_esm_slot_id = slot_id;
    }
  }
  ~ActiveEsmSlotGuard() {
    if (ctx != nullptr) {
      ctx->active_esm_slot_id = prev_slot;
    }
  }
};

void upsert_dynamic_module_locked(
    MbtContextCore *ctx_core,
    v8::Isolate *isolate,
    const std::string &spec,
    v8::Local<v8::Module> mod) {
  auto existing = ctx_core->dynamic_modules.find(spec);
  if (existing != ctx_core->dynamic_modules.end()) {
    if (!existing->second.IsEmpty() && existing->second.Get(isolate) == mod) {
      return;
    }
    const v8::Global<v8::Module> *old_ptr = &existing->second;
    for (auto hit = ctx_core->dynamic_module_hashes.begin();
         hit != ctx_core->dynamic_module_hashes.end();) {
      if (hit->second.first == old_ptr) {
        hit = ctx_core->dynamic_module_hashes.erase(hit);
      } else {
        ++hit;
      }
    }
    existing->second.Reset(isolate, mod);
    ctx_core->dynamic_module_hashes.emplace(
        mod->GetIdentityHash(), std::make_pair(&existing->second, spec));
    return;
  }
  auto [dit, _ins] = ctx_core->dynamic_modules.emplace(
      spec, v8::Global<v8::Module>(isolate, mod));
  ctx_core->dynamic_module_hashes.emplace(
      mod->GetIdentityHash(), std::make_pair(&dit->second, spec));
}

void evict_dynamic_module_locked(
    MbtContextCore *ctx_core,
    v8::Isolate *isolate,
    v8::Local<v8::Module> mod) {
  if (ctx_core == nullptr || mod.IsEmpty()) {
    return;
  }
  std::vector<std::string> keys_to_evict;
  const int id_hash = mod->GetIdentityHash();
  auto range = ctx_core->dynamic_module_hashes.equal_range(id_hash);
  for (auto it = range.first; it != range.second; ++it) {
    if (it->second.first != nullptr &&
        !it->second.first->IsEmpty() &&
        it->second.first->Get(isolate) == mod) {
      keys_to_evict.push_back(it->second.second);
    }
  }
  for (const std::string &k : keys_to_evict) {
    auto mit = ctx_core->dynamic_modules.find(k);
    if (mit != ctx_core->dynamic_modules.end()) {
      const v8::Global<v8::Module> *ptr = &mit->second;
      for (auto hit = ctx_core->dynamic_module_hashes.begin();
           hit != ctx_core->dynamic_module_hashes.end();) {
        if (hit->second.first == ptr) {
          hit = ctx_core->dynamic_module_hashes.erase(hit);
        } else {
          ++hit;
        }
      }
      mit->second.Reset();
      ctx_core->dynamic_modules.erase(mit);
    }
    const std::string ref_prefix = std::to_string(k.size()) + ":" + k + ":";
    for (auto eit = ctx_core->dynamic_resolved_edges.begin();
         eit != ctx_core->dynamic_resolved_edges.end();) {
      if (eit->second == k || eit->first.rfind(ref_prefix, 0) == 0) {
        eit = ctx_core->dynamic_resolved_edges.erase(eit);
      } else {
        ++eit;
      }
    }
  }
}

struct DynImportDepthGuard {
  MbtContextCore *ctx;
  explicit DynImportDepthGuard(MbtContextCore *c) : ctx(c) {
    if (ctx != nullptr) {
      ctx->dynamic_import_depth += 1;
    }
  }
  ~DynImportDepthGuard() {
    if (ctx != nullptr) {
      ctx->dynamic_import_depth -= 1;
    }
  }
};

MbtContextCore *retain_context_core_from_v8_context(
    v8::Isolate *isolate,
    v8::Local<v8::Context> context,
    MbtIsolateCore **out_core) {
  if (isolate == nullptr || context.IsEmpty()) {
    return nullptr;
  }
  auto *core = static_cast<MbtIsolateCore *>(isolate->GetData(0));
  if (core == nullptr || core->disposed.load(std::memory_order_acquire)) {
    return nullptr;
  }
  if (context->GetNumberOfEmbedderDataFields() < 2) {
    return nullptr;
  }
  v8::Local<v8::Value> ed = context->GetEmbedderData(1);
  if (ed.IsEmpty() || !ed->IsInt32()) {
    return nullptr;
  }
  const int32_t context_id = ed->Int32Value(context).FromMaybe(0);
  if (context_id == 0) {
    return nullptr;
  }
  MbtContextCore *ctx_core = lookup_and_retain_context(core, context_id);
  if (ctx_core == nullptr) {
    return nullptr;
  }
  if (out_core != nullptr) {
    *out_core = core;
  }
  return ctx_core;
}

void v8_dyn_import_settle_from_promise(
    const v8::FunctionCallbackInfo<v8::Value> &info,
    bool is_reject) {
  v8::Isolate *isolate = info.GetIsolate();
  v8::HandleScope hs(isolate);
  v8::Local<v8::Context> context = isolate->GetCurrentContext();
  auto *core = static_cast<MbtIsolateCore *>(isolate->GetData(0));
  if (core == nullptr || core->disposed.load(std::memory_order_acquire)) {
    return;
  }

  int32_t context_id = 0;
  int32_t import_id = 0;
  v8::Local<v8::Data> cb_data = info.DataV2();
  if (!cb_data.IsEmpty() && cb_data->IsValue()) {
    v8::Local<v8::Value> cb_val = cb_data.As<v8::Value>();
    if (cb_val->IsBigInt()) {
      bool lossless = false;
      const uint64_t packed = cb_val.As<v8::BigInt>()->Uint64Value(&lossless);
      context_id = static_cast<int32_t>(packed >> 32);
      import_id = static_cast<int32_t>(packed & 0xFFFFFFFFULL);
    }
  }
  if (context_id == 0 || import_id == 0) {
    return;
  }

  MbtContextCore *ctx_core = lookup_and_retain_context(core, context_id);
  if (ctx_core == nullptr) {
    return;
  }
  CorePin core_pin(core);
  ContextPin ctx_pin(ctx_core);
  ctx_core->release();

  auto it = ctx_core->pending_dyn_imports.find(import_id);
  if (it == ctx_core->pending_dyn_imports.end()) {
    return;
  }
  v8::Local<v8::Promise::Resolver> resolver = it->second.resolver.Get(isolate);
  v8::Local<v8::Module> mod = it->second.module.Get(isolate);
  it->second.reset();
  ctx_core->pending_dyn_imports.erase(it);

  if (resolver.IsEmpty() || mod.IsEmpty() ||
      isolate->IsExecutionTerminating() ||
      core->terminate_requested.load(std::memory_order_acquire) ||
      core->oom_triggered.load(std::memory_order_acquire) ||
      core->timeout_triggered.load(std::memory_order_acquire)) {
    return;
  }

  if (is_reject) {
    v8::Local<v8::Value> reason =
        info.Length() > 0 ? info[0] : v8::Undefined(isolate).As<v8::Value>();
    if (resolver->Reject(context, reason).IsNothing()) {
      return;
    }
  } else {
    if (resolver->Resolve(context, mod->GetModuleNamespace()).IsNothing()) {
      return;
    }
  }
}

void v8_dyn_import_on_eval_fulfilled(
    const v8::FunctionCallbackInfo<v8::Value> &info) {
  v8_dyn_import_settle_from_promise(info, false);
}

void v8_dyn_import_on_eval_rejected(
    const v8::FunctionCallbackInfo<v8::Value> &info) {
  v8_dyn_import_settle_from_promise(info, true);
}

void v8_dyn_import_finish_microtask(
    const v8::FunctionCallbackInfo<v8::Value> &info) {
  v8::Isolate *isolate = info.GetIsolate();
  v8::HandleScope hs(isolate);
  v8::Local<v8::Context> context = isolate->GetCurrentContext();
  auto *core = static_cast<MbtIsolateCore *>(isolate->GetData(0));
  if (core == nullptr || core->disposed.load(std::memory_order_acquire)) {
    return;
  }

  int32_t context_id = 0;
  int32_t import_id = 0;
  v8::Local<v8::Data> cb_data = info.DataV2();
  if (!cb_data.IsEmpty() && cb_data->IsValue()) {
    v8::Local<v8::Value> cb_val = cb_data.As<v8::Value>();
    if (cb_val->IsBigInt()) {
      bool lossless = false;
      const uint64_t packed = cb_val.As<v8::BigInt>()->Uint64Value(&lossless);
      context_id = static_cast<int32_t>(packed >> 32);
      import_id = static_cast<int32_t>(packed & 0xFFFFFFFFULL);
    }
  }
  if (context_id == 0 || import_id == 0) {
    return;
  }

  MbtContextCore *ctx_core = lookup_and_retain_context(core, context_id);
  if (ctx_core == nullptr) {
    return;
  }
  CorePin core_pin(core);
  ContextPin ctx_pin(ctx_core);
  ctx_core->release();

  auto it = ctx_core->pending_dyn_imports.find(import_id);
  if (it == ctx_core->pending_dyn_imports.end()) {
    return;
  }
  v8::Local<v8::Promise::Resolver> resolver = it->second.resolver.Get(isolate);
  v8::Local<v8::Module> mod = it->second.module.Get(isolate);

  auto remove_pending = [&]() {
    auto cur = ctx_core->pending_dyn_imports.find(import_id);
    if (cur != ctx_core->pending_dyn_imports.end()) {
      cur->second.reset();
      ctx_core->pending_dyn_imports.erase(cur);
    }
  };

  if (resolver.IsEmpty() || mod.IsEmpty() ||
      isolate->IsExecutionTerminating() ||
      core->terminate_requested.load(std::memory_order_acquire) ||
      core->oom_triggered.load(std::memory_order_acquire) ||
      core->timeout_triggered.load(std::memory_order_acquire)) {
    remove_pending();
    return;
  }

  const v8::Module::Status st = mod->GetStatus();
  if (st == v8::Module::kErrored) {
    remove_pending();
    if (resolver->Reject(context, mod->GetException()).IsNothing()) {
      return;
    }
    return;
  }
  if (st == v8::Module::kUninstantiated || st == v8::Module::kInstantiating) {
    remove_pending();
    if (resolver
            ->Reject(context,
                     v8::Exception::Error(v8::String::NewFromUtf8Literal(
                         isolate, "Module is not instantiated")))
            .IsNothing()) {
      return;
    }
    return;
  }

  if (st == v8::Module::kEvaluating) {
    // Re-entrant microtask checkpoint while this module is still in its
    // synchronous top-level evaluation; calling Evaluate() would trigger V8's
    // FATAL CHECK. Reject cleanly instead of crashing the process.
    remove_pending();
    if (resolver
            ->Reject(context,
                     v8::Exception::Error(v8::String::NewFromUtf8Literal(
                         isolate,
                         "Module is currently evaluating synchronously")))
            .IsNothing()) {
      return;
    }
    return;
  }

  // Note: V8 maps both `Evaluated` and `EvaluatingAsync` (pending TLA) to
  // `v8::Module::kEvaluated`. Always call `Evaluate(context)` on this microtask
  // turn (matching V8 d8) so `EvaluatingAsync` returns the live pending TLA
  // promise rather than resolving prematurely.
  v8::TryCatch inner_tc(isolate);
  v8::Local<v8::Value> eval_val;
  if (!mod->Evaluate(context).ToLocal(&eval_val) ||
      is_terminated_or_requested(core, isolate, inner_tc)) {
    remove_pending();
    if (is_terminated_or_requested(core, isolate, inner_tc)) {
      evict_dynamic_module_locked(ctx_core, isolate, mod);
      return;
    }
    v8::Local<v8::Value> exc = inner_tc.Exception();
    if (exc.IsEmpty()) {
      exc = v8::Exception::Error(
          v8::String::NewFromUtf8Literal(isolate, "Module evaluation failed"));
    }
    if (resolver->Reject(context, exc).IsNothing()) {
      return;
    }
    return;
  }

  if (!eval_val.IsEmpty() && eval_val->IsPromise()) {
    v8::Local<v8::Promise> ep = eval_val.As<v8::Promise>();
    if (ep->State() == v8::Promise::kRejected) {
      remove_pending();
      ep->MarkAsHandled();
      if (resolver->Reject(context, ep->Result()).IsNothing()) {
        return;
      }
      return;
    }
    if (ep->State() == v8::Promise::kFulfilled) {
      remove_pending();
      if (resolver->Resolve(context, mod->GetModuleNamespace()).IsNothing()) {
        return;
      }
      return;
    }
    // Keep pending_dyn_imports[import_id] alive until ep settles via PerformPromiseThen
    // (exact ECMAScript ContinueDynamicImport microtask timing).
    const uint64_t packed =
        (static_cast<uint64_t>(static_cast<uint32_t>(context_id)) << 32) |
        static_cast<uint64_t>(static_cast<uint32_t>(import_id));
    v8::Local<v8::BigInt> tag = v8::BigInt::NewFromUnsigned(isolate, packed);
    v8::Local<v8::Function> on_fulfill;
    v8::Local<v8::Function> on_reject;
    if (!v8::Function::New(context, v8_dyn_import_on_eval_fulfilled, tag)
             .ToLocal(&on_fulfill) ||
        !v8::Function::New(context, v8_dyn_import_on_eval_rejected, tag)
             .ToLocal(&on_reject)) {
      remove_pending();
      return;
    }
    v8::Local<v8::Promise> chained;
    if (!ep->Then(context, on_fulfill, on_reject).ToLocal(&chained)) {
      remove_pending();
      return;
    }
    return;
  }

  remove_pending();
  if (resolver->Resolve(context, mod->GetModuleNamespace()).IsNothing()) {
    return;
  }
}

v8::MaybeLocal<v8::Promise> reject_dyn_import_with_error(
    v8::Isolate *isolate,
    v8::Local<v8::Context> context,
    v8::Local<v8::Value> exception) {
  v8::Local<v8::Promise::Resolver> resolver;
  if (!v8::Promise::Resolver::New(context).ToLocal(&resolver)) {
    return v8::MaybeLocal<v8::Promise>();
  }
  if (exception.IsEmpty()) {
    exception = v8::Exception::Error(
        v8::String::NewFromUtf8Literal(isolate, "Dynamic import failed"));
  }
  if (resolver->Reject(context, exception).IsNothing()) {
    return v8::MaybeLocal<v8::Promise>();
  }
  return resolver->GetPromise();
}

v8::MaybeLocal<v8::Promise> reject_dyn_import_msg(
    v8::Isolate *isolate,
    v8::Local<v8::Context> context,
    mbt_v8_status_t err_code,
    const std::string &msg) {
  v8::Local<v8::String> msg_str;
  if (!v8::String::NewFromUtf8(
           isolate, msg.data(), v8::NewStringType::kNormal,
           static_cast<int>(msg.size()))
           .ToLocal(&msg_str)) {
    msg_str = v8::String::NewFromUtf8Literal(isolate, "Dynamic import failed");
  }
  v8::Local<v8::Value> exc;
  if (err_code == MBT_V8_ERR_SYNTAX || err_code == MBT_V8_ERR_TYPESCRIPT) {
    exc = v8::Exception::SyntaxError(msg_str);
  } else if (err_code == MBT_V8_ERR_INVALID_ARG) {
    exc = v8::Exception::TypeError(msg_str);
  } else {
    exc = v8::Exception::Error(msg_str);
  }
  return reject_dyn_import_with_error(isolate, context, exc);
}

bool decode_esm_resolver_reply(
    moonbit_bytes_t reply,
    const std::string &req_spec,
    std::string *out_resolved_id,
    std::string *out_source,
    std::string *out_cache,
    bool *out_has_cache,
    mbt_v8_status_t *out_err_code,
    int32_t *out_err_line,
    int32_t *out_err_col,
    std::string *out_err_msg) {
  if (out_cache != nullptr) {
    out_cache->clear();
  }
  if (out_has_cache != nullptr) {
    *out_has_cache = false;
  }
  if (reply == nullptr) {
    *out_err_code = MBT_V8_ERR_MODULE;
    *out_err_line = -1;
    *out_err_col = -1;
    *out_err_msg = "ESM resolver returned null";
    return false;
  }
  const int32_t reply_len = Moonbit_array_length(reply);
  if (reply_len < 1) {
    *out_err_code = MBT_V8_ERR_MODULE;
    *out_err_line = -1;
    *out_err_col = -1;
    *out_err_msg = "Malformed ESM resolver reply";
    return false;
  }
  const uint8_t tag = reply[0];
  if (tag != 0u && tag != 2u) {
    *out_err_code = MBT_V8_ERR_MODULE;
    *out_err_line = -1;
    *out_err_col = -1;
    *out_err_msg = "Failed to resolve module: " + req_spec;
    if (reply_len >= 17) {
      *out_err_code = static_cast<mbt_v8_status_t>(
          static_cast<int32_t>(read_u32_le_ptr(reply + 1)));
      *out_err_line = static_cast<int32_t>(read_u32_le_ptr(reply + 5));
      *out_err_col = static_cast<int32_t>(read_u32_le_ptr(reply + 9));
      uint32_t mlen = read_u32_le_ptr(reply + 13);
      if (mlen <= static_cast<uint32_t>(reply_len - 17)) {
        out_err_msg->assign(reinterpret_cast<const char *>(reply + 17), mlen);
      }
    }
    return false;
  }
  if (reply_len < 9) {
    *out_err_code = MBT_V8_ERR_MODULE;
    *out_err_line = -1;
    *out_err_col = -1;
    *out_err_msg = "Truncated ESM resolver reply";
    return false;
  }
  const uint32_t id_len = read_u32_le_ptr(reply + 1);
  if (id_len > static_cast<uint32_t>(reply_len - 9)) {
    *out_err_code = MBT_V8_ERR_MODULE;
    *out_err_line = -1;
    *out_err_col = -1;
    *out_err_msg = "Malformed ESM resolved_id frame";
    return false;
  }
  out_resolved_id->assign(reinterpret_cast<const char *>(reply + 5), id_len);
  const size_t src_len_off = 5u + id_len;
  const uint32_t src_len = read_u32_le_ptr(reply + src_len_off);
  if (src_len > static_cast<uint32_t>(reply_len) - (src_len_off + 4u)) {
    *out_err_code = MBT_V8_ERR_MODULE;
    *out_err_line = -1;
    *out_err_col = -1;
    *out_err_msg = "Malformed ESM source frame";
    return false;
  }
  out_source->assign(
      reinterpret_cast<const char *>(reply + src_len_off + 4u), src_len);
  if (tag == 2u) {
    const size_t cache_len_off = src_len_off + 4u + src_len;
    if (cache_len_off + 4u > static_cast<size_t>(reply_len)) {
      *out_err_code = MBT_V8_ERR_MODULE;
      *out_err_line = -1;
      *out_err_col = -1;
      *out_err_msg = "Truncated ESM code cache frame";
      return false;
    }
    const uint32_t cache_len = read_u32_le_ptr(reply + cache_len_off);
    if (cache_len > static_cast<uint32_t>(reply_len) - (cache_len_off + 4u)) {
      *out_err_code = MBT_V8_ERR_MODULE;
      *out_err_line = -1;
      *out_err_col = -1;
      *out_err_msg = "Malformed ESM code cache frame";
      return false;
    }
    if (out_has_cache != nullptr) {
      *out_has_cache = true;
    }
    if (out_cache != nullptr && cache_len > 0) {
      out_cache->assign(
          reinterpret_cast<const char *>(reply + cache_len_off + 4u),
          cache_len);
    }
  }
  return true;
}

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

v8::MaybeLocal<v8::Module> v8_dynamic_esm_resolve_callback(
    v8::Local<v8::Context> /*context*/,
    v8::Local<v8::String> specifier,
    v8::Local<v8::FixedArray> /*import_attributes*/,
    v8::Local<v8::Module> referrer) {
  v8::Isolate *isolate = v8::Isolate::GetCurrent();
  MbtContextCore *ctx_core = g_active_dyn_esm_ctx;
  if (ctx_core == nullptr) {
    isolate->ThrowException(v8::Exception::Error(
        v8::String::NewFromUtf8Literal(
            isolate, "No active dynamic ESM context")));
    return v8::MaybeLocal<v8::Module>();
  }
  const std::string req_spec = v8_value_to_std_string(isolate, specifier);
  std::string ref_spec;
  const int ref_hash = referrer->GetIdentityHash();
  auto find_ref_in_hashes =
      [&](const std::unordered_multimap<
          int, std::pair<const v8::Global<v8::Module> *, std::string>> &hashes) {
        auto range = hashes.equal_range(ref_hash);
        for (auto it = range.first; it != range.second; ++it) {
          if (it->second.first != nullptr &&
              !it->second.first->IsEmpty() &&
              it->second.first->Get(isolate) == referrer) {
            ref_spec = it->second.second;
            return true;
          }
        }
        return false;
      };
  if (g_active_dyn_staged != nullptr) {
    find_ref_in_hashes(g_active_dyn_staged->hash_to_specifier);
  }
  if (ref_spec.empty() && g_active_esm_state != nullptr &&
      g_active_esm_state->ctx_core == ctx_core) {
    find_ref_in_hashes(g_active_esm_state->hash_to_specifier);
  }
  if (ref_spec.empty()) {
    find_ref_in_hashes(ctx_core->dynamic_module_hashes);
  }

  const std::string edge_key = make_edge_key(ref_spec, req_spec);
  std::string target_id;
  bool found_edge = false;
  if (g_active_dyn_staged != nullptr) {
    auto it = g_active_dyn_staged->resolved_edges.find(edge_key);
    if (it != g_active_dyn_staged->resolved_edges.end()) {
      target_id = it->second;
      found_edge = true;
    }
  }
  if (!found_edge && g_active_esm_state != nullptr &&
      g_active_esm_state->ctx_core == ctx_core) {
    auto it = g_active_esm_state->resolved_edges.find(edge_key);
    if (it != g_active_esm_state->resolved_edges.end()) {
      target_id = it->second;
      found_edge = true;
    }
  }
  if (!found_edge) {
    auto it = ctx_core->dynamic_resolved_edges.find(edge_key);
    if (it != ctx_core->dynamic_resolved_edges.end()) {
      target_id = it->second;
      found_edge = true;
    }
  }
  if (!found_edge) {
    std::string msg = "Unresolved module specifier: " + req_spec;
    v8::Local<v8::String> msg_str;
    if (v8::String::NewFromUtf8(isolate, msg.data(), v8::NewStringType::kNormal,
                                static_cast<int>(msg.size()))
            .ToLocal(&msg_str)) {
      isolate->ThrowException(v8::Exception::Error(msg_str));
    }
    return v8::MaybeLocal<v8::Module>();
  }

  if (g_active_dyn_staged != nullptr) {
    auto mod_it = g_active_dyn_staged->modules.find(target_id);
    if (mod_it != g_active_dyn_staged->modules.end() &&
        !mod_it->second.IsEmpty()) {
      return mod_it->second.Get(isolate);
    }
    auto pin_it = g_active_dyn_staged->pinned_cached.find(target_id);
    if (pin_it != g_active_dyn_staged->pinned_cached.end() &&
        !pin_it->second.IsEmpty()) {
      return pin_it->second.Get(isolate);
    }
  }
  if (g_active_esm_state != nullptr &&
      g_active_esm_state->ctx_core == ctx_core) {
    auto mod_it = g_active_esm_state->modules.find(target_id);
    if (mod_it != g_active_esm_state->modules.end() &&
        !mod_it->second.IsEmpty()) {
      return mod_it->second.Get(isolate);
    }
  }
  const bool allow_persist_lookup =
      !(g_active_esm_state != nullptr &&
        g_active_esm_state->ctx_core == ctx_core &&
        !g_active_esm_state->persist_modules);
  if (allow_persist_lookup) {
    auto mod_it = ctx_core->dynamic_modules.find(target_id);
    if (mod_it != ctx_core->dynamic_modules.end() &&
        !mod_it->second.IsEmpty()) {
      return mod_it->second.Get(isolate);
    }
  }
  isolate->ThrowException(v8::Exception::Error(
      v8::String::NewFromUtf8Literal(isolate, "Module missing from cache")));
  return v8::MaybeLocal<v8::Module>();
}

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

inline bool is_reusable_module_status(v8::Module::Status st) {
  return st == v8::Module::kInstantiated || st == v8::Module::kEvaluated;
}

v8::MaybeLocal<v8::Module> v8_esm_resolve_callback(
    v8::Local<v8::Context> /*context*/,
    v8::Local<v8::String> specifier,
    v8::Local<v8::FixedArray> /*import_attributes*/,
    v8::Local<v8::Module> referrer) {
  v8::Isolate *isolate = v8::Isolate::GetCurrent();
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
  if (mod_it != state->modules.end() && !mod_it->second.IsEmpty()) {
    return mod_it->second.Get(isolate);
  }
  auto pin_it = state->pinned_cached.find(edge_it->second);
  if (pin_it != state->pinned_cached.end() && !pin_it->second.IsEmpty()) {
    return pin_it->second.Get(isolate);
  }
  if (state->reuse_cached && state->ctx_core != nullptr) {
    auto cached_it = state->ctx_core->dynamic_modules.find(edge_it->second);
    if (cached_it != state->ctx_core->dynamic_modules.end() &&
        !cached_it->second.IsEmpty()) {
      v8::Local<v8::Module> cm = cached_it->second.Get(isolate);
      if (is_reusable_module_status(cm->GetStatus())) {
        return cm;
      }
    }
  }
  isolate->ThrowException(v8::Exception::Error(
      v8::String::NewFromUtf8Literal(isolate, "Module missing from cache")));
  return v8::MaybeLocal<v8::Module>();
}

mbt_v8_status_t compile_instantiate_evaluate_esm(
    MbtIsolateCore *core,
    MbtContextCore *ctx_core,
    v8::Isolate *isolate,
    v8::Local<v8::Context> context,
    v8::TryCatch &try_catch,
    moonbit_bytes_t entry_specifier_utf8,
    moonbit_bytes_t entry_source_utf8,
    moonbit_bytes_t entry_cache_or_empty,
    int32_t resolver_slot_id,
    bool persist_modules,
    bool reuse_cached,
    bool strict_cache,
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
  const int32_t entry_cache_len =
      entry_cache_or_empty != nullptr ? Moonbit_array_length(entry_cache_or_empty) : 0;

  auto is_disposed_now = [&]() -> bool {
    return core->disposed.load(std::memory_order_acquire) ||
           ctx_core == nullptr ||
           ctx_core->disposed.load(std::memory_order_acquire);
  };

  // Reuse an already-evaluated entry module when `reuse_cached` is enabled
  // (`load_esm(..., persist_modules=true)`), preserving singleton identity and
  // avoiding duplicate module records or erased `import.meta.url` mappings.
  if (reuse_cached && ctx_core != nullptr) {
    auto cached_entry = ctx_core->dynamic_modules.find(entry_spec);
    if (cached_entry != ctx_core->dynamic_modules.end() &&
        !cached_entry->second.IsEmpty()) {
      v8::Local<v8::Module> cached_mod = cached_entry->second.Get(isolate);
      const v8::Module::Status st = cached_mod->GetStatus();
      if (st == v8::Module::kErrored) {
        evict_dynamic_module_locked(ctx_core, isolate, cached_mod);
      } else if (is_reusable_module_status(st)) {
        v8::Local<v8::Value> eval_val;
        if (!cached_mod->Evaluate(context).ToLocal(&eval_val) ||
            is_terminated_or_requested(core, isolate, try_catch)) {
          return write_try_catch_error(core, isolate, context, try_catch,
                                       MBT_V8_ERR_RUNTIME, out_err);
        }
        *out_eval_val = eval_val;
        *out_ns_val = cached_mod->GetModuleNamespace();
        return MBT_V8_OK;
      }
    }
  }

  auto compile_module_from_bytes = [&](const std::string &spec_str,
                                       const char *src_ptr,
                                       int32_t src_len,
                                       const uint8_t *cache_ptr,
                                       int32_t cache_len,
                                       bool has_explicit_cache,
                                       v8::Local<v8::Module> *out_mod) -> mbt_v8_status_t {
    if (has_explicit_cache && (cache_ptr == nullptr || cache_len <= 0)) {
      if (strict_cache) {
        write_error_frame(out_err, -1, -1, "V8 module code cache is empty", "");
        return MBT_V8_ERR_CODE_CACHE_REJECTED;
      }
    }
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
    if (cache_ptr != nullptr && cache_len > 0) {
      auto *cached_data = new v8::ScriptCompiler::CachedData(
          cache_ptr, cache_len,
          v8::ScriptCompiler::CachedData::BufferNotOwned);
      v8::ScriptCompiler::Source source(src_str, origin, cached_data);
      const bool compiled =
          v8::ScriptCompiler::CompileModule(
              isolate, &source, v8::ScriptCompiler::kConsumeCodeCache)
              .ToLocal(out_mod);
      if (is_terminated_or_requested(core, isolate, try_catch)) {
        return write_termination_error(core, out_err);
      }
      if (strict_cache && source.GetCachedData() != nullptr &&
          source.GetCachedData()->rejected) {
        write_error_frame(
            out_err, -1, -1,
            "V8 module code cache rejected (version, flags, or source mismatch)",
            "");
        return MBT_V8_ERR_CODE_CACHE_REJECTED;
      }
      if (!compiled) {
        return write_try_catch_error(core, isolate, context, try_catch,
                                     MBT_V8_ERR_SYNTAX, out_err);
      }
      return MBT_V8_OK;
    }
    v8::ScriptCompiler::Source source(src_str, origin);
    if (!v8::ScriptCompiler::CompileModule(isolate, &source).ToLocal(out_mod) ||
        is_terminated_or_requested(core, isolate, try_catch)) {
      return write_try_catch_error(core, isolate, context, try_catch,
                                   MBT_V8_ERR_SYNTAX, out_err);
    }
    return MBT_V8_OK;
  };

  EsmEvalState state;
  state.ctx_core = ctx_core;
  state.resolver_slot_id = resolver_slot_id;
  state.persist_modules = persist_modules;
  state.reuse_cached = reuse_cached;
  state.strict_cache = strict_cache;
  EsmStateGuard guard(&state);

  v8::Local<v8::Module> entry_mod;
  mbt_v8_status_t status = compile_module_from_bytes(
      entry_spec, reinterpret_cast<const char *>(entry_source_utf8),
      entry_src_len, entry_cache_or_empty, entry_cache_len,
      /*has_explicit_cache=*/false, &entry_mod);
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
    v8::HandleScope iter_scope(isolate);
    if (is_terminated_or_requested(core, isolate, try_catch)) {
      return write_termination_error(core, out_err);
    }
    if (is_disposed_now()) {
      write_error_frame(out_err, -1, -1, "Context has been disposed", "");
      return MBT_V8_ERR_ISOLATE_DISPOSED;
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
      if (is_disposed_now()) {
        write_error_frame(out_err, -1, -1, "Context has been disposed", "");
        return MBT_V8_ERR_ISOLATE_DISPOSED;
      }
      v8::Local<v8::ModuleRequest> req =
          requests->Get(i).As<v8::ModuleRequest>();
      const std::string req_spec =
          v8_value_to_std_string(isolate, req->GetSpecifier());
      const std::string edge_key = make_edge_key(cur_spec, req_spec);
      if (state.resolved_edges.find(edge_key) != state.resolved_edges.end()) {
        continue;
      }
      if (state.resolved_edges.size() >= kMaxDynamicEdges) {
        write_error_frame(out_err, -1, -1,
                          "ESM static module edge limit exceeded", "");
        return MBT_V8_ERR_MODULE;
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
      if (is_disposed_now()) {
        if (reply != nullptr) {
          moonbit_decref(reply);
        }
        write_error_frame(out_err, -1, -1, "Context has been disposed", "");
        return MBT_V8_ERR_ISOLATE_DISPOSED;
      }
      std::string resolved_id;
      std::string dep_src;
      std::string dep_cache;
      bool dep_has_cache = false;
      mbt_v8_status_t dep_err_code = MBT_V8_OK;
      int32_t dep_err_line = -1;
      int32_t dep_err_col = -1;
      std::string dep_err_msg;
      const bool dep_ok = decode_esm_resolver_reply(
          reply, req_spec, &resolved_id, &dep_src, &dep_cache, &dep_has_cache,
          &dep_err_code, &dep_err_line, &dep_err_col, &dep_err_msg);
      if (reply != nullptr) {
        moonbit_decref(reply);
      }
      if (!dep_ok) {
        write_error_frame(out_err, dep_err_line, dep_err_col, dep_err_msg, "");
        return dep_err_code;
      }

      state.resolved_edges[edge_key] = resolved_id;

      bool already_present =
          state.modules.find(resolved_id) != state.modules.end() ||
          state.pinned_cached.find(resolved_id) != state.pinned_cached.end();
      if (!already_present && reuse_cached && ctx_core != nullptr) {
        auto cached_it = ctx_core->dynamic_modules.find(resolved_id);
        if (cached_it != ctx_core->dynamic_modules.end() &&
            !cached_it->second.IsEmpty()) {
          v8::Local<v8::Module> cm = cached_it->second.Get(isolate);
          const v8::Module::Status st = cm->GetStatus();
          if (st == v8::Module::kErrored) {
            evict_dynamic_module_locked(ctx_core, isolate, cm);
          } else if (is_reusable_module_status(st)) {
            state.pinned_cached[resolved_id].Reset(isolate, cm);
            already_present = true;
          }
        }
      }
      if (!already_present) {
        if (state.modules.size() >= kMaxCachedDynamicModules) {
          write_error_frame(out_err, -1, -1,
                            "ESM static module graph limit exceeded", "");
          return MBT_V8_ERR_MODULE;
        }
        v8::Local<v8::Module> dep_mod;
        const uint8_t *cache_ptr =
            dep_cache.empty()
                ? nullptr
                : reinterpret_cast<const uint8_t *>(dep_cache.data());
        mbt_v8_status_t dep_status = compile_module_from_bytes(
            resolved_id, dep_src.data(), static_cast<int32_t>(dep_src.size()),
            cache_ptr, static_cast<int32_t>(dep_cache.size()), dep_has_cache,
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

  if (is_disposed_now()) {
    write_error_frame(out_err, -1, -1, "Context has been disposed", "");
    return MBT_V8_ERR_ISOLATE_DISPOSED;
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

  if (is_disposed_now()) {
    write_error_frame(out_err, -1, -1, "Context has been disposed", "");
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }

  v8::Local<v8::Value> eval_val;
  if (!entry_mod->Evaluate(context).ToLocal(&eval_val) ||
      is_terminated_or_requested(core, isolate, try_catch)) {
    return write_try_catch_error(core, isolate, context, try_catch,
                                 MBT_V8_ERR_RUNTIME, out_err);
  }

  // Publish evaluated static ESM modules into the Context's unified module
  // cache ONLY when evaluation settled synchronously without error (C2 +
  // Hardening fix): never cache `kErrored`, rejected, or unsettled TLA modules,
  // and verify capacity atomically so we never commit a torn partial graph.
  bool can_publish =
      persist_modules && !is_disposed_now() &&
      entry_mod->GetStatus() == v8::Module::kEvaluated;
  if (can_publish && !eval_val.IsEmpty() && eval_val->IsPromise()) {
    if (eval_val.As<v8::Promise>()->State() != v8::Promise::kFulfilled) {
      can_publish = false;
    }
  }
  if (can_publish) {
    size_t new_mods = 0u;
    for (auto &kv : state.modules) {
      if (kv.second.IsEmpty()) continue;
      if (kv.second.Get(isolate)->GetStatus() != v8::Module::kEvaluated) {
        can_publish = false;
        break;
      }
      if (ctx_core->dynamic_modules.find(kv.first) ==
          ctx_core->dynamic_modules.end()) {
        new_mods += 1u;
      }
    }
    size_t new_edges = 0u;
    if (can_publish) {
      for (const auto &ekv : state.resolved_edges) {
        if (ctx_core->dynamic_resolved_edges.find(ekv.first) ==
            ctx_core->dynamic_resolved_edges.end()) {
          new_edges += 1u;
        }
      }
    }
    if (can_publish &&
        ctx_core->dynamic_modules.size() + new_mods <= kMaxCachedDynamicModules &&
        ctx_core->dynamic_resolved_edges.size() + new_edges <= kMaxDynamicEdges) {
      for (auto &kv : state.modules) {
        if (kv.second.IsEmpty()) continue;
        v8::Local<v8::Module> m = kv.second.Get(isolate);
        upsert_dynamic_module_locked(ctx_core, isolate, kv.first, m);
      }
      for (const auto &ekv : state.resolved_edges) {
        ctx_core->dynamic_resolved_edges[ekv.first] = ekv.second;
      }
    }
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

void v8_init_import_meta_callback(
    v8::Local<v8::Context> context,
    v8::Local<v8::Module> module,
    v8::Local<v8::Object> meta) {
  v8::Isolate *isolate = v8::Isolate::GetCurrent();
  if (isolate == nullptr || module.IsEmpty() || meta.IsEmpty()) {
    return;
  }
  std::string url;
  const int id_hash = module->GetIdentityHash();
  if (g_active_esm_state != nullptr) {
    auto range = g_active_esm_state->hash_to_specifier.equal_range(id_hash);
    for (auto it = range.first; it != range.second; ++it) {
      if (it->second.first != nullptr &&
          !it->second.first->IsEmpty() &&
          it->second.first->Get(isolate) == module) {
        url = it->second.second;
        break;
      }
    }
  }
  if (url.empty() && g_active_dyn_staged != nullptr) {
    auto range = g_active_dyn_staged->hash_to_specifier.equal_range(id_hash);
    for (auto it = range.first; it != range.second; ++it) {
      if (it->second.first != nullptr &&
          !it->second.first->IsEmpty() &&
          it->second.first->Get(isolate) == module) {
        url = it->second.second;
        break;
      }
    }
  }
  if (url.empty()) {
    MbtIsolateCore *core = nullptr;
    MbtContextCore *ctx_core =
        retain_context_core_from_v8_context(isolate, context, &core);
    if (ctx_core != nullptr) {
      ContextPin ctx_pin(ctx_core);
      ctx_core->release();
      auto range = ctx_core->dynamic_module_hashes.equal_range(id_hash);
      for (auto it = range.first; it != range.second; ++it) {
        if (it->second.first != nullptr &&
            !it->second.first->IsEmpty() &&
            it->second.first->Get(isolate) == module) {
          url = it->second.second;
          break;
        }
      }
    }
  }
  // Fallback to V8's ScriptOrigin resource name so lazy `import.meta.url`
  // inside isolated (`persist_modules = false`) modules still returns the
  // module specifier after EsmEvalState exits.
  if (url.empty()) {
    v8::Local<v8::Value> res_name = module->GetResourceName();
    if (!res_name.IsEmpty() && res_name->IsString()) {
      url = v8_value_to_std_string(isolate, res_name);
    }
  }
  v8::Local<v8::String> url_key =
      v8::String::NewFromUtf8Literal(isolate, "url");
  v8::Local<v8::String> url_val;
  if (!v8::String::NewFromUtf8(
           isolate, url.data(), v8::NewStringType::kNormal,
           static_cast<int>(url.size()))
           .ToLocal(&url_val)) {
    url_val = v8::String::Empty(isolate);
  }
  if (meta->CreateDataProperty(context, url_key, url_val).IsNothing()) {
    return;
  }
}

v8::MaybeLocal<v8::Promise> v8_dynamic_import_callback(
    v8::Local<v8::Context> context,
    v8::Local<v8::Data> /*host_defined_options*/,
    v8::Local<v8::Value> resource_name,
    v8::Local<v8::String> specifier,
    v8::Local<v8::FixedArray> import_attributes) {
  v8::Isolate *isolate = v8::Isolate::GetCurrent();
  if (isolate == nullptr || context.IsEmpty()) {
    return v8::MaybeLocal<v8::Promise>();
  }

  MbtIsolateCore *core = nullptr;
  MbtContextCore *ctx_core =
      retain_context_core_from_v8_context(isolate, context, &core);
  if (ctx_core == nullptr || core == nullptr) {
    return reject_dyn_import_msg(
        isolate, context, MBT_V8_ERR_ISOLATE_DISPOSED,
        "Context has been disposed");
  }
  CorePin core_pin(core);
  ContextPin ctx_pin(ctx_core);
  ctx_core->release();  // transfer lookup ref to ctx_pin

  if (isolate->IsExecutionTerminating() ||
      core->terminate_requested.load(std::memory_order_acquire) ||
      core->oom_triggered.load(std::memory_order_acquire) ||
      core->timeout_triggered.load(std::memory_order_acquire)) {
    return v8::MaybeLocal<v8::Promise>();
  }

  constexpr int32_t kMaxDynamicImportDepth = 64;
  if (ctx_core->dynamic_import_depth >= kMaxDynamicImportDepth) {
    return reject_dyn_import_with_error(
        isolate, context,
        v8::Exception::RangeError(v8::String::NewFromUtf8Literal(
            isolate, "Dynamic import recursion limit exceeded")));
  }
  DynImportDepthGuard depth_guard(ctx_core);

  if (!import_attributes.IsEmpty() && import_attributes->Length() > 0) {
    return reject_dyn_import_msg(
        isolate, context, MBT_V8_ERR_INVALID_ARG,
        "Import attributes are not supported");
  }

  int32_t slot_id = 0;
  bool using_persistent_slot = false;
  if (g_active_esm_state != nullptr &&
      g_active_esm_state->ctx_core == ctx_core &&
      g_active_esm_state->resolver_slot_id > 0) {
    slot_id = g_active_esm_state->resolver_slot_id;
  } else if (ctx_core->active_esm_slot_id > 0) {
    slot_id = ctx_core->active_esm_slot_id;
  } else if (ctx_core->module_resolver_slot_id > 0) {
    slot_id = ctx_core->module_resolver_slot_id;
    using_persistent_slot = true;
  }
  if (slot_id <= 0) {
    return reject_dyn_import_msg(
        isolate, context, MBT_V8_ERR_MODULE,
        "No module resolver registered for dynamic import()");
  }

  mbt_v8_esm_resolve_fn resolver =
      g_esm_resolver.load(std::memory_order_acquire);
  if (resolver == nullptr) {
    return reject_dyn_import_msg(
        isolate, context, MBT_V8_ERR_MODULE,
        "ESM resolver not initialized");
  }

  auto is_terminated_now = [&]() -> bool {
    return isolate->IsExecutionTerminating() ||
           core->terminate_requested.load(std::memory_order_acquire) ||
           core->oom_triggered.load(std::memory_order_acquire) ||
           core->timeout_triggered.load(std::memory_order_acquire);
  };
  auto is_disposed_now = [&]() -> bool {
    return core->disposed.load(std::memory_order_acquire) ||
           ctx_core->disposed.load(std::memory_order_acquire);
  };

  const std::string ref_spec =
      (!resource_name.IsEmpty() && resource_name->IsString())
          ? v8_value_to_std_string(isolate, resource_name)
          : std::string();
  const std::string req_spec = v8_value_to_std_string(isolate, specifier);

  moonbit_bytes_t ref_bytes =
      make_bytes_from_ptr(ref_spec.data(), ref_spec.size());
  moonbit_bytes_t req_bytes =
      make_bytes_from_ptr(req_spec.data(), req_spec.size());
  moonbit_bytes_t reply =
      resolver(core->isolate_id, slot_id, ref_bytes, req_bytes);
  moonbit_decref(ref_bytes);
  moonbit_decref(req_bytes);

  if (is_terminated_now() || is_disposed_now()) {
    if (reply != nullptr) {
      moonbit_decref(reply);
    }
    if (is_terminated_now()) {
      return v8::MaybeLocal<v8::Promise>();
    }
    return reject_dyn_import_msg(
        isolate, context, MBT_V8_ERR_ISOLATE_DISPOSED,
        "Context has been disposed");
  }

  std::string entry_resolved_id;
  std::string entry_source;
  std::string entry_cache;
  bool entry_has_cache = false;
  mbt_v8_status_t err_code = MBT_V8_OK;
  int32_t err_line = -1;
  int32_t err_col = -1;
  std::string err_msg;
  const bool decoded = decode_esm_resolver_reply(
      reply, req_spec, &entry_resolved_id, &entry_source, &entry_cache,
      &entry_has_cache, &err_code, &err_line, &err_col, &err_msg);
  if (reply != nullptr) {
    moonbit_decref(reply);
  }
  if (!decoded) {
    return reject_dyn_import_msg(isolate, context, err_code, err_msg);
  }

  const bool allow_persist =
      !(g_active_esm_state != nullptr &&
        g_active_esm_state->ctx_core == ctx_core &&
        !g_active_esm_state->persist_modules);
  const bool dyn_strict_cache =
      g_active_esm_state != nullptr &&
      g_active_esm_state->ctx_core == ctx_core &&
      g_active_esm_state->strict_cache;

  auto finish_module = [&](v8::Local<v8::Module> mod)
      -> v8::MaybeLocal<v8::Promise> {
    v8::Local<v8::Promise::Resolver> pr;
    if (!v8::Promise::Resolver::New(context).ToLocal(&pr)) {
      return v8::MaybeLocal<v8::Promise>();
    }
    constexpr size_t kMaxPendingDynImports = 4096u;
    if (ctx_core->pending_dyn_imports.size() >= kMaxPendingDynImports) {
      return reject_dyn_import_with_error(
          isolate, context,
          v8::Exception::RangeError(v8::String::NewFromUtf8Literal(
              isolate, "Too many pending dynamic imports")));
    }
    int32_t import_id = ctx_core->next_dyn_import_id;
    if (import_id <= 0) import_id = 1;
    while (ctx_core->pending_dyn_imports.find(import_id) !=
           ctx_core->pending_dyn_imports.end()) {
      import_id = (import_id == INT32_MAX) ? 1 : (import_id + 1);
    }
    ctx_core->next_dyn_import_id =
        (import_id == INT32_MAX) ? 1 : (import_id + 1);

    MbtPendingDynImport entry;
    entry.resolver.Reset(isolate, pr);
    entry.module.Reset(isolate, mod);
    ctx_core->pending_dyn_imports.emplace(import_id, std::move(entry));

    const uint64_t packed =
        (static_cast<uint64_t>(static_cast<uint32_t>(ctx_core->context_id))
         << 32) |
        static_cast<uint64_t>(static_cast<uint32_t>(import_id));
    v8::Local<v8::Function> microtask_fn;
    if (!v8::Function::New(
             context, v8_dyn_import_finish_microtask,
             v8::BigInt::NewFromUnsigned(isolate, packed))
             .ToLocal(&microtask_fn)) {
      auto it = ctx_core->pending_dyn_imports.find(import_id);
      if (it != ctx_core->pending_dyn_imports.end()) {
        it->second.reset();
        ctx_core->pending_dyn_imports.erase(it);
      }
      return v8::MaybeLocal<v8::Promise>();
    }
    isolate->EnqueueMicrotask(microtask_fn);
    return pr->GetPromise();
  };

  // Check active static ESM graph first (same module instance if imported both
  // statically and dynamically during the same eval_esm / eval_esm_async).
  if (g_active_esm_state != nullptr &&
      g_active_esm_state->ctx_core == ctx_core) {
    auto it = g_active_esm_state->modules.find(entry_resolved_id);
    if (it != g_active_esm_state->modules.end() && !it->second.IsEmpty()) {
      return finish_module(it->second.Get(isolate));
    }
  }

  // Check persistent per-context dynamic module cache (skip when running
  // inside an isolated `load_esm(..., persist_modules=false)` call).
  if (allow_persist) {
    auto cached_it = ctx_core->dynamic_modules.find(entry_resolved_id);
    if (cached_it != ctx_core->dynamic_modules.end() &&
        !cached_it->second.IsEmpty()) {
      v8::Local<v8::Module> cached_mod = cached_it->second.Get(isolate);
      if (cached_mod->GetStatus() == v8::Module::kErrored) {
        evict_dynamic_module_locked(ctx_core, isolate, cached_mod);
      } else {
        return finish_module(cached_mod);
      }
    }
  }

  // Compile entry and transitive static dependencies into an isolated local
  // staging buffer (C3 fix) so failed resolutions, re-entrant
  // clear_module_resolver(), or disposal never leave partial/dangling entries
  // in ctx_core->dynamic_*.
  EsmEvalState staged;
  staged.ctx_core = ctx_core;
  staged.resolver_slot_id = slot_id;
  staged.persist_modules = allow_persist;
  staged.strict_cache = dyn_strict_cache;
  struct StagedCleanup {
    EsmEvalState *s;
    ~StagedCleanup() { s->reset_all(); }
  } staged_cleanup{&staged};

  auto has_existing_module = [&](const std::string &id) -> bool {
    if (staged.modules.find(id) != staged.modules.end()) return true;
    if (staged.pinned_cached.find(id) != staged.pinned_cached.end()) return true;
    if (g_active_esm_state != nullptr &&
        g_active_esm_state->ctx_core == ctx_core &&
        g_active_esm_state->modules.find(id) !=
            g_active_esm_state->modules.end()) {
      return true;
    }
    if (allow_persist) {
      auto cit = ctx_core->dynamic_modules.find(id);
      if (cit != ctx_core->dynamic_modules.end() && !cit->second.IsEmpty()) {
        v8::Local<v8::Module> cm = cit->second.Get(isolate);
        if (cm->GetStatus() == v8::Module::kErrored) {
          evict_dynamic_module_locked(ctx_core, isolate, cm);
        } else if (is_reusable_module_status(cm->GetStatus())) {
          staged.pinned_cached[id].Reset(isolate, cm);
          return true;
        }
      }
    }
    return false;
  };

  auto compile_mod = [&](const std::string &spec_id,
                         const std::string &src_text,
                         const std::string &cache_bytes,
                         bool has_explicit_cache,
                         v8::Local<v8::Module> *out_mod,
                         v8::Local<v8::Value> *out_exc,
                         bool *out_terminated) -> bool {
    v8::TryCatch inner_tc(isolate);
    if (has_explicit_cache && cache_bytes.empty() && dyn_strict_cache) {
      *out_terminated = false;
      *out_exc = v8::Exception::Error(v8::String::NewFromUtf8Literal(
          isolate, "V8 module code cache is empty"));
      return false;
    }
    v8::Local<v8::String> name_str;
    v8::Local<v8::String> src_str;
    if (!v8::String::NewFromUtf8(
             isolate, spec_id.data(), v8::NewStringType::kNormal,
             static_cast<int>(spec_id.size()))
             .ToLocal(&name_str) ||
        !v8::String::NewFromUtf8(
             isolate, src_text.data(), v8::NewStringType::kNormal,
             static_cast<int>(src_text.size()))
             .ToLocal(&src_str)) {
      *out_terminated = is_terminated_or_requested(core, isolate, inner_tc);
      *out_exc = inner_tc.Exception();
      return false;
    }
    v8::ScriptOrigin origin(
        name_str, 0, 0, false, -1, v8::Local<v8::Value>(), false, false,
        /*is_module=*/true);
    if (!cache_bytes.empty()) {
      auto *cached_data = new v8::ScriptCompiler::CachedData(
          reinterpret_cast<const uint8_t *>(cache_bytes.data()),
          static_cast<int>(cache_bytes.size()),
          v8::ScriptCompiler::CachedData::BufferNotOwned);
      v8::ScriptCompiler::Source source(src_str, origin, cached_data);
      const bool compiled =
          v8::ScriptCompiler::CompileModule(
              isolate, &source, v8::ScriptCompiler::kConsumeCodeCache)
              .ToLocal(out_mod);
      if (is_terminated_or_requested(core, isolate, inner_tc)) {
        *out_terminated = true;
        *out_exc = inner_tc.Exception();
        return false;
      }
      if (dyn_strict_cache && source.GetCachedData() != nullptr &&
          source.GetCachedData()->rejected) {
        *out_terminated = false;
        *out_exc = v8::Exception::Error(v8::String::NewFromUtf8Literal(
            isolate,
            "V8 module code cache rejected (version, flags, or source mismatch)"));
        return false;
      }
      if (!compiled) {
        *out_terminated = false;
        *out_exc = inner_tc.Exception();
        return false;
      }
      return true;
    }
    v8::ScriptCompiler::Source source(src_str, origin);
    if (!v8::ScriptCompiler::CompileModule(isolate, &source).ToLocal(out_mod) ||
        is_terminated_or_requested(core, isolate, inner_tc)) {
      *out_terminated = is_terminated_or_requested(core, isolate, inner_tc);
      *out_exc = inner_tc.Exception();
      return false;
    }
    return true;
  };

  if (allow_persist &&
      ctx_core->dynamic_modules.size() + 1u > kMaxCachedDynamicModules) {
    return reject_dyn_import_with_error(
        isolate, context,
        v8::Exception::RangeError(v8::String::NewFromUtf8Literal(
            isolate, "Dynamic module cache limit exceeded")));
  }

  v8::Local<v8::Module> entry_mod;
  v8::Local<v8::Value> compile_exc;
  bool terminated = false;
  if (!compile_mod(entry_resolved_id, entry_source, entry_cache,
                   entry_has_cache, &entry_mod, &compile_exc, &terminated)) {
    if (terminated) {
      return v8::MaybeLocal<v8::Promise>();
    }
    return reject_dyn_import_with_error(isolate, context, compile_exc);
  }

  auto [e_it, _e_ins] = staged.modules.emplace(
      entry_resolved_id, v8::Global<v8::Module>(isolate, entry_mod));
  staged.hash_to_specifier.emplace(
      entry_mod->GetIdentityHash(),
      std::make_pair(&e_it->second, entry_resolved_id));

  std::deque<std::string> queue;
  queue.push_back(entry_resolved_id);

  while (!queue.empty()) {
    v8::EscapableHandleScope iter_scope(isolate);
    if (is_terminated_now() || is_disposed_now()) {
      if (is_terminated_now()) {
        return v8::MaybeLocal<v8::Promise>();
      }
      return iter_scope.EscapeMaybe(reject_dyn_import_msg(
          isolate, context, MBT_V8_ERR_ISOLATE_DISPOSED,
          "Context has been disposed"));
    }
    std::string cur_spec = queue.front();
    queue.pop_front();

    auto cur_it = staged.modules.find(cur_spec);
    if (cur_it == staged.modules.end()) continue;
    v8::Local<v8::Module> cur_mod = cur_it->second.Get(isolate);
    v8::Local<v8::FixedArray> requests = cur_mod->GetModuleRequests();
    const int req_count = requests->Length();

    for (int i = 0; i < req_count; ++i) {
      v8::Local<v8::ModuleRequest> req =
          requests->Get(i).As<v8::ModuleRequest>();
      const std::string dep_req_spec =
          v8_value_to_std_string(isolate, req->GetSpecifier());
      const std::string edge_key = make_edge_key(cur_spec, dep_req_spec);
      if (staged.resolved_edges.find(edge_key) != staged.resolved_edges.end()) {
        continue;
      }
      if (allow_persist) {
        auto edge_it = ctx_core->dynamic_resolved_edges.find(edge_key);
        if (edge_it != ctx_core->dynamic_resolved_edges.end()) {
          // Copy target_id by value so evicting an errored module inside
          // has_existing_module() cannot invalidate the string reference.
          const std::string target_id = edge_it->second;
          if (has_existing_module(target_id)) {
            staged.resolved_edges[edge_key] = target_id;
            continue;
          }
        }
      }

      const size_t existing_edges =
          allow_persist ? ctx_core->dynamic_resolved_edges.size() : 0u;
      if (existing_edges + staged.resolved_edges.size() + 1u >
          kMaxDynamicEdges) {
        return iter_scope.EscapeMaybe(reject_dyn_import_with_error(
            isolate, context,
            v8::Exception::RangeError(v8::String::NewFromUtf8Literal(
                isolate, "Dynamic module edge cache limit exceeded"))));
      }

      moonbit_bytes_t d_ref =
          make_bytes_from_ptr(cur_spec.data(), cur_spec.size());
      moonbit_bytes_t d_req =
          make_bytes_from_ptr(dep_req_spec.data(), dep_req_spec.size());
      moonbit_bytes_t d_reply = resolver(core->isolate_id, slot_id, d_ref, d_req);
      moonbit_decref(d_ref);
      moonbit_decref(d_req);

      if (is_terminated_now() || is_disposed_now()) {
        if (d_reply != nullptr) {
          moonbit_decref(d_reply);
        }
        if (is_terminated_now()) {
          return v8::MaybeLocal<v8::Promise>();
        }
        return iter_scope.EscapeMaybe(reject_dyn_import_msg(
            isolate, context, MBT_V8_ERR_ISOLATE_DISPOSED,
            "Context has been disposed"));
      }

      std::string dep_resolved_id;
      std::string dep_src;
      std::string dep_cache;
      bool dep_has_cache = false;
      mbt_v8_status_t dep_err_code = MBT_V8_OK;
      int32_t dep_err_line = -1;
      int32_t dep_err_col = -1;
      std::string dep_err_msg;
      const bool dep_ok = decode_esm_resolver_reply(
          d_reply, dep_req_spec, &dep_resolved_id, &dep_src, &dep_cache,
          &dep_has_cache, &dep_err_code, &dep_err_line, &dep_err_col,
          &dep_err_msg);
      if (d_reply != nullptr) {
        moonbit_decref(d_reply);
      }
      if (!dep_ok) {
        return iter_scope.EscapeMaybe(reject_dyn_import_msg(
            isolate, context, dep_err_code, dep_err_msg));
      }

      staged.resolved_edges[edge_key] = dep_resolved_id;
      if (!has_existing_module(dep_resolved_id)) {
        const size_t existing_mods =
            allow_persist ? ctx_core->dynamic_modules.size() : 0u;
        if (existing_mods + staged.modules.size() + 1u >
            kMaxCachedDynamicModules) {
          return iter_scope.EscapeMaybe(reject_dyn_import_with_error(
              isolate, context,
              v8::Exception::RangeError(v8::String::NewFromUtf8Literal(
                  isolate, "Dynamic module cache limit exceeded"))));
        }
        v8::Local<v8::Module> dep_mod;
        v8::Local<v8::Value> dep_exc;
        bool dep_term = false;
        if (!compile_mod(dep_resolved_id, dep_src, dep_cache, dep_has_cache,
                         &dep_mod, &dep_exc, &dep_term)) {
          if (dep_term) {
            return v8::MaybeLocal<v8::Promise>();
          }
          return iter_scope.EscapeMaybe(
              reject_dyn_import_with_error(isolate, context, dep_exc));
        }
        auto [d_it, _d_ins] = staged.modules.emplace(
            dep_resolved_id, v8::Global<v8::Module>(isolate, dep_mod));
        staged.hash_to_specifier.emplace(
            dep_mod->GetIdentityHash(),
            std::make_pair(&d_it->second, dep_resolved_id));
        queue.push_back(dep_resolved_id);
      }
    }
  }

  {
    DynEsmCtxGuard dyn_guard(ctx_core, &staged);
    v8::TryCatch inner_tc(isolate);
    bool instantiated = false;
    if (!entry_mod
             ->InstantiateModule(context, v8_dynamic_esm_resolve_callback)
             .To(&instantiated) ||
        !instantiated ||
        is_terminated_or_requested(core, isolate, inner_tc)) {
      if (is_terminated_or_requested(core, isolate, inner_tc)) {
        return v8::MaybeLocal<v8::Promise>();
      }
      return reject_dyn_import_with_error(
          isolate, context, inner_tc.Exception());
    }
  }

  if (is_terminated_now()) {
    return v8::MaybeLocal<v8::Promise>();
  }
  if (is_disposed_now()) {
    return reject_dyn_import_msg(
        isolate, context, MBT_V8_ERR_ISOLATE_DISPOSED,
        "Context has been disposed");
  }
  if (using_persistent_slot && ctx_core->module_resolver_slot_id <= 0) {
    return reject_dyn_import_msg(
        isolate, context, MBT_V8_ERR_MODULE,
        "Module resolver was cleared during dynamic import()");
  }

  // Commit staged modules and edges atomically after instantiation succeeds
  // (skipped when executing inside an isolated `persist_modules=false` load).
  if (allow_persist) {
    for (auto &kv : staged.modules) {
      if (kv.second.IsEmpty()) continue;
      v8::Local<v8::Module> m = kv.second.Get(isolate);
      upsert_dynamic_module_locked(ctx_core, isolate, kv.first, m);
    }
    for (const auto &ekv : staged.resolved_edges) {
      ctx_core->dynamic_resolved_edges[ekv.first] = ekv.second;
    }
  }

  return finish_module(entry_mod);
}

}  // namespace mbt_v8

using namespace mbt_v8;

extern "C" {

MOONBIT_FFI_EXPORT
void mbt_v8_set_esm_resolver(mbt_v8_esm_resolve_fn resolver) {
  g_esm_resolver.store(resolver, std::memory_order_release);
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_set_module_resolver(
    void *context_handle,
    int32_t resolver_slot_id,
    moonbit_bytes_t *out_err) {
  MbtContextCore *ctx_core = nullptr;
  if (!validate_context_handle(context_handle, &ctx_core, out_err)) {
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }
  MbtIsolateCore *core = ctx_core->iso_core;
  CorePin core_pin(core);
  ContextPin ctx_pin(ctx_core);
  v8::Isolate *isolate = core->isolate;
  {
    v8::Locker locker(isolate);
    ctx_core->module_resolver_slot_id = resolver_slot_id;
    if (resolver_slot_id <= 0) {
      ctx_core->clear_dynamic_modules_locked();
    }
  }
  return MBT_V8_OK;
}

MOONBIT_FFI_EXPORT
int32_t mbt_v8_context_set_active_esm_slot(
    void *context_handle,
    int32_t resolver_slot_id,
    int32_t *out_prev_slot_id) {
  if (out_prev_slot_id != nullptr) {
    *out_prev_slot_id = 0;
  }
  MbtContextCore *ctx_core = nullptr;
  moonbit_bytes_t dummy_err = nullptr;
  if (!validate_context_handle(context_handle, &ctx_core, &dummy_err)) {
    if (dummy_err != nullptr) {
      moonbit_decref(dummy_err);
    }
    return MBT_V8_ERR_ISOLATE_DISPOSED;
  }
  MbtIsolateCore *core = ctx_core->iso_core;
  CorePin core_pin(core);
  ContextPin ctx_pin(ctx_core);
  v8::Isolate *isolate = core->isolate;
  {
    v8::Locker locker(isolate);
    if (out_prev_slot_id != nullptr) {
      *out_prev_slot_id = ctx_core->active_esm_slot_id;
    }
    ctx_core->active_esm_slot_id = resolver_slot_id;
  }
  return MBT_V8_OK;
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
  ActiveEsmSlotGuard active_slot_guard(ctx_core, resolver_slot_id);

  v8::Local<v8::Value> eval_val;
  v8::Local<v8::Value> ns_val;
  mbt_v8_status_t status = compile_instantiate_evaluate_esm(
      core, ctx_core, isolate, context, try_catch, entry_specifier_utf8,
      entry_source_utf8, nullptr, resolver_slot_id, /*persist_modules=*/true,
      /*reuse_cached=*/false, /*strict_cache=*/false, &eval_val, &ns_val,
      out_err);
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
      *utf8 != nullptr ? static_cast<size_t>(utf8.length()) : 0u;
  replace_bytes_ref(out_result_utf8, make_bytes_from_ptr(raw_str, raw_len));
  return MBT_V8_OK;
}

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
    ActiveEsmSlotGuard active_slot_guard(ctx_core, resolver_slot_id);

    v8::Local<v8::Value> eval_val;
    v8::Local<v8::Value> ns_val;
    // persist_modules == 0: neither reuse nor publish (isolated load_esm)
    // persist_modules == 1: publish only, compile fresh (eval_esm_async compat)
    // persist_modules == 2: reuse cached modules AND publish (load_esm persist)
    mbt_v8_status_t status = compile_instantiate_evaluate_esm(
        core, ctx_core, isolate, context, try_catch, entry_specifier_utf8,
        entry_source_utf8, entry_cache_or_empty, resolver_slot_id,
        persist_modules != 0, persist_modules == 2, strict_cache != 0,
        &eval_val, &ns_val, out_err);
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
int32_t mbt_v8_context_eval_esm_start(
    void *context_handle,
    moonbit_bytes_t entry_specifier_utf8,
    moonbit_bytes_t entry_source_utf8,
    int32_t resolver_slot_id,
    int32_t timeout_ms,
    int32_t persist_modules,
    void **out_eval_value,
    void **out_namespace_value,
    moonbit_bytes_t *out_err) {
  return mbt_v8_context_eval_esm_start_cached(
      context_handle, entry_specifier_utf8, entry_source_utf8, nullptr,
      resolver_slot_id, timeout_ms, persist_modules, /*strict_cache=*/0,
      out_eval_value, out_namespace_value, out_err);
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
