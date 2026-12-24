///|
priv struct AsyncLoopQueue {
  pending_spawns : Array[(Int32, Int32)]
  pending_cancels : Array[Int32]
}

///|
let active_async_loops : Map[Int32, AsyncLoopQueue] = Map([])

///|
fn parse_non_neg_i32(s : String) -> Int32 {
  let parsed = @string.parse_int(s) catch { _ => 0 }
  if parsed < 0 {
    0
  } else {
    parsed
  }
}

///|
let timer_bridge_js : String =
  #|(() => {
  #|  const schedule = globalThis.__mbt_v8_schedule_timer;
  #|  const cancel = globalThis.__mbt_v8_cancel_timer;
  #|  delete globalThis.__mbt_v8_schedule_timer;
  #|  delete globalThis.__mbt_v8_cancel_timer;
  #|  const timers = new Map();
  #|  const mapGet = Map.prototype.get;
  #|  const mapSet = Map.prototype.set;
  #|  const mapDelete = Map.prototype.delete;
  #|  const mapClear = Map.prototype.clear;
  #|  const resolvedPromise = Promise.resolve();
  #|  const promiseThen = Promise.prototype.then;
  #|  let nextId = 1;
  #|  globalThis.setTimeout = function setTimeout(cb, delay = 0, ...args) {
  #|    if (typeof cb !== 'function') {
  #|      throw new TypeError('setTimeout callback must be a function');
  #|    }
  #|    const id = nextId++;
  #|    let ms = Number(delay);
  #|    if (!Number.isFinite(ms) || ms < 0) ms = 0;
  #|    if (ms > 2147483647) ms = 2147483647;
  #|    mapSet.call(timers, id, () => cb(...args));
  #|    schedule(String(id), String(Math.floor(ms)));
  #|    return id;
  #|  };
  #|  globalThis.clearTimeout = function clearTimeout(id) {
  #|    const n = Number(id);
  #|    if (mapDelete.call(timers, n)) {
  #|      cancel(String(n));
  #|    }
  #|  };
  #|  if (typeof globalThis.queueMicrotask !== 'function') {
  #|    globalThis.queueMicrotask = function queueMicrotask(cb) {
  #|      if (typeof cb !== 'function') {
  #|        throw new TypeError('queueMicrotask callback must be a function');
  #|      }
  #|      promiseThen.call(resolvedPromise, cb);
  #|    };
  #|  }
  #|  Object.defineProperty(globalThis, '__mbt_v8_fire_timer', {
  #|    value(id) {
  #|      const fn = mapGet.call(timers, id);
  #|      if (fn !== undefined) {
  #|        mapDelete.call(timers, id);
  #|        fn();
  #|      }
  #|    },
  #|    configurable: false,
  #|    writable: false,
  #|    enumerable: false,
  #|  });
  #|  Object.defineProperty(globalThis, '__mbt_v8_clear_timers', {
  #|    value() {
  #|      mapClear.call(timers);
  #|    },
  #|    configurable: false,
  #|    writable: false,
  #|    enumerable: false,
  #|  });
  #|})();

///|
fn Context::ensure_timer_bridge(self : Context) -> Unit raise V8Error {
  if self.timer_bridge_installed {
    return
  }
  let ctx_id = self.id
  self.register_fn("__mbt_v8_schedule_timer", args => {
    if args.length() >= 2 {
      let id = parse_non_neg_i32(args[0])
      let delay_ms = parse_non_neg_i32(args[1])
      if active_async_loops.get(ctx_id) is Some(q) {
        q.pending_spawns.push((id, delay_ms))
      }
    }
    ""
  })
  self.register_fn("__mbt_v8_cancel_timer", args => {
    if args.length() >= 1 {
      let id = parse_non_neg_i32(args[0])
      if active_async_loops.get(ctx_id) is Some(q) {
        q.pending_cancels.push(id)
      }
    }
    ""
  })
  ignore(self.eval_js(timer_bridge_js, filename="<mbt-v8-timers>"))
  self.timer_bridge_installed = true
}

///|
fn Context::promise_state(self : Context, val : V8Value) -> Int32 raise V8Error {
  let out_state = Ref(0)
  let out_err = Ref(b"")
  let status = mbt_v8_value_promise_state(self.raw, val.raw, out_state, out_err)
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  out_state.val
}

///|
fn Context::promise_result_string(
  self : Context,
  val : V8Value,
) -> String raise V8Error {
  let out_str = Ref("")
  let out_err = Ref(b"")
  let status = mbt_v8_value_promise_result_utf16(
    self.raw,
    val.raw,
    out_str,
    out_err,
  )
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  out_str.val
}

///|
/// Evaluate JavaScript code (supporting `Promise`, `async`/`await`,
/// `queueMicrotask`, `setTimeout`, and `clearTimeout`) driven cooperatively by
/// `moonbitlang/core/async` until settlement.
pub async fn Context::eval_js_async(
  self : Context,
  code : String,
  filename~ : String = "<async>",
) -> String raise V8Error {
  let ctx_id = self.id
  if active_async_loops.contains(ctx_id) {
    raise InvalidArgument(
      message="Concurrent eval_js_async calls on the same Context are not supported",
    )
  }
  self.ensure_timer_bridge()

  let queue : AsyncLoopQueue = { pending_spawns: [], pending_cancels: [], }
  active_async_loops[ctx_id] = queue
  let final_result : Ref[String] = Ref("")

  defer {
    active_async_loops.remove(ctx_id)
    ignore(self.eval_js("__mbt_v8_clear_timers()", filename="<timers>")) catch {
      _ => ()
    }
  }

  @async.with_task_group(group => {
    let active_timers : Map[Int32, @async.Task[Unit]] = Map([])
    let ready_timers : Array[Int32] = []
    let wake = @async.Cond()

    let val = self.eval_value(code, filename~)
    defer {
      val.dispose()
      for _, task in active_timers {
        task.cancel()
      }
      active_timers.clear()
    }

    for ;; {
      // 1. Apply any cancellations recorded during the last JS turn,
      //    including timers created and cancelled within the same turn.
      let cancelled_in_turn : Map[Int32, Bool] = Map([])
      for cancel_id in queue.pending_cancels {
        cancelled_in_turn[cancel_id] = true
        if active_timers.get(cancel_id) is Some(t) {
          t.cancel()
          active_timers.remove(cancel_id)
        }
      }
      queue.pending_cancels.clear()

      // 2. Spawn MoonBit async timer tasks for newly scheduled setTimeout calls.
      for item in queue.pending_spawns {
        let (timer_id, delay_ms) = item
        if !cancelled_in_turn.contains(timer_id) {
          let task = group.spawn(allow_failure=true, () => {
            if delay_ms > 0 {
              @async.sleep(delay_ms)
            } else {
              @async.pause()
            }
            ready_timers.push(timer_id)
            wake.signal()
          })
          active_timers[timer_id] = task
        }
      }
      queue.pending_spawns.clear()

      // 3. Drain all ready V8 microtasks before checking settlement or firing next macrotask.
      self.isolate.perform_microtask_checkpoint()

      // Microtasks may have scheduled or cancelled timers.
      if !queue.pending_cancels.is_empty() || !queue.pending_spawns.is_empty() {
        continue
      }

      // 4. Inspect target Promise / value settlement state.
      let state = self.promise_state(val)
      if state != 1 {
        final_result.val = self.promise_result_string(val)
        break
      }

      // 5. Still pending: if no timers remain, fail fast instead of deadlocking.
      if active_timers.is_empty() && ready_timers.is_empty() {
        raise RuntimeError(
          message="Promise remained pending with no active timers or microtasks",
          stack="",
          line=-1,
          column=-1,
        )
      }

      // 6. Wait cooperatively for the next timer to become ready.
      while ready_timers.is_empty() {
        wake.wait()
      }

      // Fire one macrotask per turn so microtasks run between timers per JS spec.
      let next_id = ready_timers.remove(0)
      if active_timers.contains(next_id) {
        active_timers.remove(next_id)
        ignore(
          self.eval_js("__mbt_v8_fire_timer(\{next_id})", filename="<timer>"),
        )
      }
    }
  }) catch {
    V8Error::_ as err => raise err
    err => raise InternalError(message="Async event loop failed: \{err}")
  }

  final_result.val
}
