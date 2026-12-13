///|
priv struct PendingBegin {
  inner : &@wb.IdempotencyStore
  claimed : @async.Semaphore
  proceed : @async.Semaphore
  mut original : @wb.ReplayLease?
}

///|
fn PendingBegin::new() -> PendingBegin {
  {
    inner: @wb.MemoryIdempotencyStore::new(now_ms=() => 0L),
    claimed: @async.Semaphore(1, initial_value=0),
    proceed: @async.Semaphore(1, initial_value=0),
    original: None,
  }
}

///|
impl @wb.IdempotencyStore for PendingBegin with fn begin(
  self,
  scope,
  digest,
  ttl,
) {
  let result = self.inner.begin(scope, digest, ttl)
  if result is Claimed(lease) && self.original is None {
    self.original = Some(lease)
    self.claimed.release()
    self.proceed.acquire()
  }
  result
}

///|
impl @wb.IdempotencyStore for PendingBegin with fn complete(self, lease, record) {
  self.inner.complete(lease, record)
}

///|
impl @wb.IdempotencyStore for PendingBegin with fn abort(self, lease) {
  self.inner.abort(lease)
}

///|
async test "M19 a claim waiting for begin to return is in flight" {
  let store = PendingBegin::new()
  let mut writes = 0
  let mut during_handler = None
  let (app, spec) = recovery_app((_, _) => {
    during_handler = store.original.map(lease => {
      (lease.scope.is_acquiring(), lease.is_active())
    })
    writes += 1
    3
  })
  let deps = @wb.RuntimeDeps::new(idempotency=store)
  let principal = @wb.Principal::from_bearer(
    @wb.Identity::new(subject="editor"),
  )
  let req = @wb.RequestMeta::new(replay_key="one")
  @async.with_task_group(group => {
    let first = group.spawn(() => app.call(spec, (), 1, principal~, deps~, req~))
    store.claimed.acquire()
    let original = store.original.unwrap()
    assert_true(original.scope.is_acquiring())
    let overlap = app.call(spec, (), 1, principal~, deps~, req~)
    let conflict = app.call(spec, (), 2, principal~, deps~, req~)
    assert_eq(writes, 0)
    assert_true(conflict is Err({ code: "idempotency.digest_mismatch", .. }))
    store.proceed.release()
    assert_eq(first.wait(), Ok(3))
    assert_eq(during_handler, Some((false, true)))
    assert_false(original.scope.is_acquiring())
    assert_false(original.is_active())
    assert_eq(app.call(spec, (), 1, principal~, deps~, req~), Ok(3))
    assert_eq(writes, 1)
    guard overlap is Err(fault) else { fail("expected in-flight conflict") }
    assert_eq(fault.code, "idempotency.in_flight")
    assert_eq(fault.http_status(), 409)
    assert_true(fault.retryable)
  })
}

///|
async test "M19 cancellation before begin returns leaves an uncertain outcome" {
  let mut writes = 0
  let (app, spec) = recovery_app((_, _) => {
    writes += 1
    3
  })
  let store = PendingBegin::new()
  let deps = @wb.RuntimeDeps::new(idempotency=store)
  let principal = @wb.Principal::from_bearer(
    @wb.Identity::new(subject="editor"),
  )
  let req = @wb.RequestMeta::new(replay_key="one")
  @async.with_task_group(group => {
    let first = group.spawn(allow_failure=true, () => {
      app.call(spec, (), 1, principal~, deps~, req~)
    })
    store.claimed.acquire()
    let original = store.original.unwrap()
    assert_true(original.scope.is_acquiring())
    first.cancel()
    try first.wait() catch {
      @async.WaitedTaskAlreadyCancelled => ()
      _ => fail("pending begin failed instead of cancelling")
    } noraise {
      _ => fail("expected the pending begin to be cancelled")
    }
    assert_false(original.scope.is_acquiring())
    assert_false(original.is_active())
    assert_outcome_unknown(app.call(spec, (), 1, principal~, deps~, req~))
    assert_eq(writes, 0)
  })
}
