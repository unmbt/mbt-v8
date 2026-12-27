///|
/// State of a JavaScript `Promise` value.
#derive(Debug, Eq)
pub(all) enum PromiseState {
  NotPromise
  Pending
  Fulfilled
  Rejected
}

///|
/// Inspect the `PromiseState` of `self` inside `ctx`.
pub fn V8Value::promise_state(
  self : V8Value,
  ctx : Context,
) -> PromiseState raise V8Error {
  let out_state = Ref(0)
  let out_err = Ref(b"")
  let status = mbt_v8_value_promise_state(ctx.raw, self.raw, out_state, out_err)
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  match out_state.val {
    1 => Pending
    2 => Fulfilled
    3 => Rejected
    _ => NotPromise
  }
}

///|
/// Extract the fulfilled result `V8Value` of a settled JS `Promise`.
///
/// - If `self` is not a `Promise`, raises `InvalidArgument`.
/// - If `self` is still `Pending`, raises `RuntimeError`.
/// - If `self` is `Rejected`, marks the rejection handled and raises a
///   `RuntimeError` with the error message and side-effect-free V8 stack trace
///   (never invoking `.stack` getters). Optional `timeout_ms` bounds message
///   formatting against malicious `toString()` / `.message` getters.
pub fn V8Value::promise_result(
  self : V8Value,
  ctx : Context,
  timeout_ms? : Int32,
) -> V8Value raise V8Error {
  let t_ms = validate_timeout_ms(timeout_ms)
  let out_val = Ref(mbt_v8_value_placeholder())
  let out_err = Ref(b"")
  let status = mbt_v8_value_promise_result_value(
    ctx.raw,
    self.raw,
    t_ms,
    out_val,
    out_err,
  )
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  { raw: out_val.val, }
}

///|
/// Extract the raw rejection reason `V8Value` of a `Rejected` JS `Promise` and
/// mark the rejection handled.
/// Raises `InvalidArgument` if `self` is not a `Rejected` `Promise`.
pub fn V8Value::promise_reason(
  self : V8Value,
  ctx : Context,
) -> V8Value raise V8Error {
  let out_val = Ref(mbt_v8_value_placeholder())
  let out_err = Ref(b"")
  let status = mbt_v8_value_promise_reason_value(
    ctx.raw,
    self.raw,
    out_val,
    out_err,
  )
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  { raw: out_val.val, }
}

///|
priv enum TimerEvent {
  Spawn(Int32, Int32, Bool)
  Cancel(Int32)
}

///|
priv struct AsyncLoopQueue {
  // Single causally-ordered event log prevents same-turn Spawn+Cancel races (H6 fix).
  events : Array[TimerEvent]
}

///|
let active_async_loops : Map[Int32, AsyncLoopQueue] = Map([])

///|
/// Per-context async mutex so concurrent `eval_js_async` / `eval_esm_async`
/// calls on the same `Context` queue cooperatively instead of failing.
let context_async_locks : Map[Int32, @async.Mutex] = Map([])

///|
let timer_callback_installed : Ref[Bool] = Ref(false)

///|
fn get_context_async_lock(context_id : Int32) -> @async.Mutex {
  match context_async_locks.get(context_id) {
    Some(m) => m
    None => {
      let m = @async.Mutex()
      context_async_locks[context_id] = m
      m
    }
  }
}

///|
fn timer_event_trampoline(
  context_id : Int32,
  op : Int32,
  timer_id : Int32,
  delay_ms : Int32,
) -> Unit {
  if active_async_loops.get(context_id) is Some(q) {
    let clamped_delay = if delay_ms < 0 { 0 } else { delay_ms }
    match op {
      1 => q.events.push(Spawn(timer_id, clamped_delay, false))
      2 => q.events.push(Spawn(timer_id, clamped_delay, true))
      3 => q.events.push(Cancel(timer_id))
      _ => ()
    }
  }
}

///|
fn ensure_timer_callback() -> Unit {
  if !timer_callback_installed.val {
    timer_callback_installed.val = true
    mbt_v8_set_timer_callback(fn(ctx_id, op, timer_id, delay_ms) {
      timer_event_trampoline(ctx_id, op, timer_id, delay_ms)
    })
  }
}

///|
fn Context::ensure_timer_bridge(self : Context) -> Unit raise V8Error {
  ensure_timer_callback()
  let out_err = Ref(b"")
  let status = mbt_v8_context_install_timer_bridge(self.raw, out_err)
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
}

///|
fn remaining_budget_ms(deadline : Int64?) -> Int32 raise V8Error {
  match deadline {
    None => 0
    Some(dl) => {
      let rem = dl - @async.now()
      if rem <= 0L {
        raise ExecutionTerminated(
          message="JavaScript async execution timed out",
        )
      }
      if rem > 2147483647L {
        2147483647
      } else {
        rem.to_int()
      }
    }
  }
}

///|
fn Context::fire_timer(
  self : Context,
  timer_id : Int32,
  timeout_ms : Int32,
) -> Unit raise V8Error {
  let out_err = Ref(b"")
  let status = mbt_v8_context_fire_timer(
    self.raw,
    timer_id,
    timeout_ms,
    out_err,
  )
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
}

///|
fn Context::drain_microtasks_checked(
  self : Context,
  timeout_ms : Int32,
) -> Unit raise V8Error {
  let out_err = Ref(b"")
  let status = mbt_v8_context_perform_microtask_checkpoint(
    self.raw,
    timeout_ms,
    out_err,
  )
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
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
  timeout_ms : Int32,
) -> String raise V8Error {
  let out_str = Ref("")
  let out_err = Ref(b"")
  let status = mbt_v8_value_promise_result_utf16(
    self.raw,
    val.raw,
    timeout_ms,
    out_str,
    out_err,
  )
  if status != 0 {
    raise v8_error_from_status(status, out_err.val)
  }
  out_str.val
}

///|
/// Serialize async evaluations on the same `Context`, install the native C++
/// timer bridge, and clean up JS timers deterministically via C ABI on exit or
/// cancellation.
async fn Context::run_serialized_async(
  self : Context,
  timeout_ms : Int32?,
  body : async (Int64?) -> String raise V8Error,
) -> String raise V8Error {
  let t_ms = validate_timeout_ms(timeout_ms)
  let deadline : Int64? = if t_ms > 0 {
    Some(@async.now() + t_ms.to_int64())
  } else {
    None
  }
  let ctx_id = self.id
  if !active_isolate_ids.contains(self.isolate_id) {
    raise IsolateDisposed(message="Isolate has been disposed")
  }
  if !active_context_ids.contains(ctx_id) {
    raise IsolateDisposed(message="Context has been disposed")
  }
  let lock = get_context_async_lock(ctx_id)
  match deadline {
    None => lock.acquire()
    Some(_) => {
      let rem = remaining_budget_ms(deadline)
      let acquired = @async.with_timeout_opt(rem, () => lock.acquire()) catch {
        err =>
          raise InternalError(message="Failed to acquire async lock: \{err}")
      }
      if acquired is None {
        raise ExecutionTerminated(
          message="JavaScript async execution timed out",
        )
      }
    }
  }
  defer lock.release()

  self.ensure_timer_bridge()

  let queue : AsyncLoopQueue = { events: [], }
  active_async_loops[ctx_id] = queue
  defer {
    active_async_loops.remove(ctx_id)
    mbt_v8_context_clear_timers(self.raw)
  }

  body(deadline)
}

///|
/// Drive a pending `V8Value` (typically a JS Promise) to settlement using
/// `moonbitlang/core/async` cooperative timers (`setTimeout` & `setInterval`)
/// and checked microtask checkpoints.
async fn Context::drive_promise_until_settled(
  self : Context,
  val : V8Value,
  deadline : Int64?,
) -> Unit raise V8Error {
  let ctx_id = self.id
  let queue = match active_async_loops.get(ctx_id) {
    Some(q) => q
    None => raise InternalError(message="Async event loop not initialized")
  }

  @async.with_task_group(group => {
    let active_timers : Map[Int32, @async.Task[Unit]] = Map([])
    let interval_delays : Map[Int32, Int32] = Map([])
    let ready_timers : Array[Int32] = []
    let wake = @async.Cond()

    defer {
      for _, task in active_timers {
        task.cancel()
      }
      active_timers.clear()
      interval_delays.clear()
    }

    fn spawn_timer_task(timer_id : Int32, delay_ms : Int32) -> Unit {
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

    // Drain timer events in exact causal order, coalescing same-turn Spawn+Cancel
    // pairs so cancelled timers never spawn wasted async tasks (H6 fix).
    fn drain_timer_events() -> Unit {
      if queue.events.is_empty() {
        return
      }
      let pending_spawns : Map[Int32, (Int32, Bool)] = Map([])
      let pending_cancels : Map[Int32, Unit] = Map([])
      for ev in queue.events {
        match ev {
          Spawn(timer_id, delay_ms, is_interval) => {
            pending_cancels.remove(timer_id)
            pending_spawns[timer_id] = (delay_ms, is_interval)
          }
          Cancel(cancel_id) => {
            pending_spawns.remove(cancel_id)
            pending_cancels[cancel_id] = ()
          }
        }
      }
      queue.events.clear()
      for cancel_id, _ in pending_cancels {
        interval_delays.remove(cancel_id)
        if active_timers.get(cancel_id) is Some(t) {
          t.cancel()
          active_timers.remove(cancel_id)
        }
      }
      for timer_id, spec in pending_spawns {
        let (delay_ms, is_interval) = spec
        if active_timers.get(timer_id) is Some(old) {
          old.cancel()
          active_timers.remove(timer_id)
        }
        if is_interval {
          interval_delays[timer_id] = delay_ms
        } else {
          interval_delays.remove(timer_id)
        }
        spawn_timer_task(timer_id, delay_ms)
      }
    }

    for ;; {
      // 1. Drain all ready V8 microtasks first (with OOM & timeout propagation).
      self.drain_microtasks_checked(remaining_budget_ms(deadline))

      // 2. If the target Promise already settled, exit immediately without
      //    spawning background timer tasks that would just be cancelled.
      let state = self.promise_state(val)
      if state != 1 {
        break
      }

      // 3. Apply all scheduled/cancelled timers in causal order.
      drain_timer_events()

      // 4. Still pending: if no timers remain, fail fast instead of deadlocking.
      if active_timers.is_empty() && ready_timers.is_empty() {
        raise RuntimeError(
          message="Promise remained pending with no active timers or microtasks",
          stack="",
          line=-1,
          column=-1,
        )
      }

      // 5. Wait cooperatively for the next timer to become ready (bounded by deadline).
      while ready_timers.is_empty() {
        match deadline {
          None => wake.wait()
          Some(_) => {
            let rem = remaining_budget_ms(deadline)
            match @async.with_timeout_opt(rem, () => wake.wait()) {
              Some(_) => ()
              None =>
                raise ExecutionTerminated(
                  message="JavaScript async execution timed out",
                )
            }
          }
        }
      }

      // Fire one macrotask per turn so microtasks run between timers per JS spec.
      let next_id = ready_timers.remove(0)
      if active_timers.contains(next_id) {
        active_timers.remove(next_id)
        self.fire_timer(next_id, remaining_budget_ms(deadline))

        // Drain microtasks and check settlement before re-arming intervals.
        self.drain_microtasks_checked(remaining_budget_ms(deadline))
        if self.promise_state(val) != 1 {
          break
        }

        // Apply events produced by the timer callback and its microtasks in
        // causal order before deciding whether an active interval re-arms.
        drain_timer_events()

        if interval_delays.get(next_id) is Some(interval_ms) &&
          !active_timers.contains(next_id) {
          spawn_timer_task(next_id, interval_ms)
        }
      }
    }
  }) catch {
    V8Error::_ as err => raise err
    err => raise InternalError(message="Async event loop failed: \{err}")
  }
}

///|
/// Evaluate JavaScript code (supporting `Promise`, `async`/`await`,
/// `queueMicrotask`, `setTimeout`, `clearTimeout`, `setInterval`, and
/// `clearInterval`) driven cooperatively by `moonbitlang/core/async` until
/// settlement. Concurrent calls on the same `Context` serialize cleanly.
/// Optional `timeout_ms` bounds both synchronous JS turns and async waits.
pub async fn Context::eval_js_async(
  self : Context,
  code : String,
  filename~ : String = "<async>",
  timeout_ms? : Int32,
) -> String raise V8Error {
  self.run_serialized_async(timeout_ms, deadline => {
    let bud = remaining_budget_ms(deadline)
    let val = if bud > 0 {
      self.eval_value(code, filename~, timeout_ms=bud)
    } else {
      self.eval_value(code, filename~)
    }
    defer val.dispose()
    self.drive_promise_until_settled(val, deadline)
    self.promise_result_string(val, remaining_budget_ms(deadline))
  })
}
