///|
priv enum RecoveryFailure {
  BeginFails
  BeginClaimsThenFails
  BeginWaits
  AbortFails
}

///|
priv struct RecoveryStore {
  store : &@wb.IdempotencyStore
  failure : RecoveryFailure
  mut begins : Int32
  mut aborts : Int32
}

///|
fn RecoveryStore::new(failure : RecoveryFailure) -> RecoveryStore {
  {
    store: @wb.MemoryIdempotencyStore::new(now_ms=() => 0L),
    failure,
    begins: 0,
    aborts: 0,
  }
}

///|
impl @wb.IdempotencyStore for RecoveryStore with fn begin(
  self,
  scope,
  digest,
  ttl,
) {
  self.begins += 1
  match self.failure {
    BeginFails => fail("private begin error")
    BeginClaimsThenFails if self.begins == 1 => {
      assert_true(self.store.begin(scope, digest, ttl) is Claimed(_))
      fail("private begin error")
    }
    BeginWaits if self.begins == 1 => @async.sleep(10_000)
    _ => ()
  }
  self.store.begin(scope, digest, ttl)
}

///|
impl @wb.IdempotencyStore for RecoveryStore with fn complete(
  self,
  lease,
  record,
) {
  self.store.complete(lease, record)
}

///|
impl @wb.IdempotencyStore for RecoveryStore with fn abort(self, lease) {
  self.aborts += 1
  if self.failure is AbortFails {
    fail("private abort error")
  }
  self.store.abort(lease)
}

///|
fn recovery_trace(code : String, cause_code? : String) -> @wb.TraceEvent {
  @wb.TraceEvent::new(
    op_name="reserve",
    tenant="default",
    subject="editor",
    redacted_input={ "qty": 1 },
    succeeded=false,
    fault_code=code,
    cause_code?,
  )
}

///|
fn recovery_app(
  handler : async (Unit, Int32) -> Int32 raise @wb.PolicyError,
) -> (@wb.App[Unit], @wb.OpSpec[Int32, Int32, @wb.PolicyError]) raise {
  let spec = reserve_spec()
  let app : @wb.App[Unit] = @wb.App::new()
  app.add(@wb.bind(spec, @wb.Policy::public_unit(), handler))
  assert_eq(app.verify(strict=true), [])
  (app, spec)
}

///|
async test "M19 begin exceptions are private retryable faults on all four entry points" {
  let mut writes = 0
  let (app, spec) = recovery_app((_, _) => {
    writes += 1
    3
  })
  let store = RecoveryStore::new(BeginFails)
  let trace = @wb.MemoryTraceSink::new()
  let deps = @wb.RuntimeDeps::new(idempotency=store, trace~)
  let server = @wb.McpServer::new(app, config=@wb.McpConfig::new(deps~))
  let router = @wb.Router::new(
    app,
    authenticator=SettlementActor::{ },
    config=@wb.RouterConfig::new(deps~, mcp_mount=server.http_mount()),
  )
  assert_eq(router.verify(strict=true), [])
  let identity = @wb.Identity::new(subject="editor")
  let principal = @wb.Principal::from_bearer(identity)
  let req = @wb.RequestMeta::new(replay_key="one")
  guard app.call(spec, (), 1, principal~, deps~, req~) is Err(fault) else {
    fail("expected a store fault")
  }
  let expected = @tk.FaultView::from_fault(fault)
  assert_eq(expected.code, "idempotency.store_unavailable")
  assert_eq(expected.status, 503)
  assert_true(expected.retryable)
  assert_true(expected.hint.unwrap().contains("same idempotency key"))
  assert_false(fault.to_json().stringify().contains("private begin error"))

  let http = router.handle(
    (),
    @tk.build_http_request(spec, 1, replay_key="one").unwrap(),
  )
  assert_eq(http.status, 503)
  let http_body = http.body_text().unwrap()
  assert_eq(@tk.FaultView::from_json(@json.parse(http_body)), Some(expected))
  assert_false(http_body.contains("private begin error"))

  let rpc = router.handle(
    (),
    @wb.HttpRequest::json(Post, "/mcp", reservation_call()),
  )
  assert_eq(rpc.status, 200)
  let rpc_body = rpc.body_text().unwrap()
  assert_eq(tool_failure_view(rpc_body), expected)
  assert_false(rpc_body.contains("private begin error"))

  let session = @wb.StdioSession::new(server, identity~)
  guard session.handle_json((), reservation_call()) is Write(frame) else {
    fail("expected STDIO reply")
  }
  let stdio_body = @utf8.decode_lossy(frame)
  assert_eq(tool_failure_view(stdio_body), expected)
  assert_false(stdio_body.contains("private begin error"))
  let event = recovery_trace(expected.code)
  assert_eq(trace.events, [event, event, event, event])
  assert_eq(store.begins, 4)
  assert_eq(writes, 0)
}

///|
async test "M19 a begin exception after claiming leaves an uncertain outcome" {
  let mut writes = 0
  let (app, spec) = recovery_app((_, _) => {
    writes += 1
    3
  })
  let deps = @wb.RuntimeDeps::new(
    idempotency=RecoveryStore::new(BeginClaimsThenFails),
  )
  let principal = @wb.Principal::from_bearer(
    @wb.Identity::new(subject="editor"),
  )
  let req = @wb.RequestMeta::new(replay_key="one")
  assert_true(
    app.call(spec, (), 1, principal~, deps~, req~)
    is Err({ code: "idempotency.store_unavailable", .. }),
  )
  assert_outcome_unknown(app.call(spec, (), 1, principal~, deps~, req~))
  assert_eq(writes, 0)
}

///|
async test "M19 begin cancellation escapes without a store fault" {
  let mut writes = 0
  let (app, spec) = recovery_app((_, _) => {
    writes += 1
    3
  })
  let store = RecoveryStore::new(BeginWaits)
  let trace = @wb.MemoryTraceSink::new()
  let deps = @wb.RuntimeDeps::new(idempotency=store, trace~)
  let principal = @wb.Principal::from_bearer(
    @wb.Identity::new(subject="editor"),
  )
  let req = @wb.RequestMeta::new(replay_key="one")
  let cancelled = @async.with_timeout_opt(25, () => {
    app.call(spec, (), 1, principal~, deps~, req~)
  })
  assert_eq(cancelled, None)
  assert_eq(store.begins, 1)
  assert_false(
    trace.events.any(event => {
      event.fault_code == Some("idempotency.store_unavailable")
    }),
  )
  assert_eq(writes, 0)
  assert_eq(app.call(spec, (), 1, principal~, deps~, req~), Ok(3))
  assert_eq(writes, 1)
}

///|
async test "M19 abort exceptions leave an uncertain outcome and report release failed" {
  let mut attempts = 0
  let handler_message = "original handler error"
  let handler_error = @wb.PolicyError::Forbidden(handler_message)
  let (app, spec) = recovery_app((_, _) => {
    attempts += 1
    raise handler_error
  })
  let store = RecoveryStore::new(AbortFails)
  let trace = @wb.MemoryTraceSink::new()
  let deps = @wb.RuntimeDeps::new(idempotency=store, trace~)
  let principal = @wb.Principal::from_bearer(
    @wb.Identity::new(subject="editor"),
  )
  let req = @wb.RequestMeta::new(replay_key="one")
  guard app.call(spec, (), 1, principal~, deps~, req~) is Err(fault) else {
    fail("expected a release fault")
  }
  assert_eq(fault.code, "idempotency.release_failed")
  assert_eq(fault.http_status(), 500)
  assert_false(fault.retryable)
  let body = fault.to_json().stringify()
  assert_false(body.contains("private abort error"))
  assert_false(body.contains(handler_message))
  assert_outcome_unknown(app.call(spec, (), 1, principal~, deps~, req~))
  assert_eq(trace.events, [
    recovery_trace(
      fault.code,
      cause_code=@wb.IntoFault::fault(handler_error).code,
    ),
    recovery_trace("idempotency.outcome_unknown"),
  ])
  assert_eq(attempts, 1)
  assert_eq(store.aborts, 1)
}

///|
async test "M19 abort exceptions during handler cancellation preserve cancellation" {
  let (app, spec) = recovery_app((_, _) => {
    @async.sleep(10_000)
    3
  })
  let store = RecoveryStore::new(AbortFails)
  let trace = @wb.MemoryTraceSink::new()
  let deps = @wb.RuntimeDeps::new(idempotency=store, trace~)
  let principal = @wb.Principal::from_bearer(
    @wb.Identity::new(subject="editor"),
  )
  let req = @wb.RequestMeta::new(replay_key="one")
  let cancelled = @async.with_timeout_opt(25, () => {
    app.call(spec, (), 1, principal~, deps~, req~)
  })
  assert_eq(cancelled, None)
  assert_eq(store.aborts, 1)
  assert_eq(trace.events, [recovery_trace("idempotency.release_failed")])
  assert_outcome_unknown(app.call(spec, (), 1, principal~, deps~, req~))
}

///|
async test "M19 a genuinely overlapping execution still reports in flight" {
  let entered = @async.Semaphore(1, initial_value=0)
  let finish = @async.Semaphore(1, initial_value=0)
  let mut writes = 0
  let (app, spec) = recovery_app((_, _) => {
    writes += 1
    if writes == 1 {
      entered.release()
      finish.acquire()
    }
    3
  })
  let store = @wb.MemoryIdempotencyStore::new(now_ms=() => 0L)
  let deps = @wb.RuntimeDeps::new(idempotency=store)
  let principal = @wb.Principal::from_bearer(
    @wb.Identity::new(subject="editor"),
  )
  let req = @wb.RequestMeta::new(replay_key="one")
  @async.with_task_group(group => {
    let running = group.spawn(() => {
      app.call(spec, (), 1, principal~, deps~, req~)
    })
    entered.acquire()
    let overlap = app.call(spec, (), 1, principal~, deps~, req~)
    finish.release()
    guard overlap is Err(fault) else { fail("expected in-flight conflict") }
    assert_eq(fault.code, "idempotency.in_flight")
    assert_eq(fault.http_status(), 409)
    assert_true(fault.retryable)
    assert_eq(running.wait(), Ok(3))
  })
  assert_eq(writes, 1)
}

///|
async test "M19 memory settlement rejects stale leases and incorrect digests" {
  let store : &@wb.IdempotencyStore = @wb.MemoryIdempotencyStore::new(now_ms=() => {
    0L
  })
  let scope = @wb.ReplayScope::new(
    tenant="",
    subject="editor",
    op_name="reserve",
    key="one",
  )
  guard store.begin(scope, "original", 10) is Claimed(old) else {
    fail("expected initial lease")
  }
  store.abort(old)
  guard store.begin(scope, "current", 10) is Claimed(current) else {
    fail("expected replacement lease")
  }
  let wrong = @wb.StoredReplay::new(
    digest_sha256="original",
    outcome=Succeeded(1),
  )
  let expected = @wb.StoredReplay::new(
    digest_sha256="current",
    outcome=Succeeded(2),
  )
  let stale = @wb.StoredReplay::new(
    digest_sha256="current",
    outcome=Succeeded(3),
  )
  let stale_rejected = try store.complete(old, stale) catch {
    _ => true
  } noraise {
    _ => false
  }
  let digest_rejected = try store.complete(current, wrong) catch {
    _ => true
  } noraise {
    _ => false
  }
  store.abort(old)
  store.complete(current, expected)
  let settled_rejected = try store.complete(old, stale) catch {
    _ => true
  } noraise {
    _ => false
  }
  assert_eq(store.begin(scope, "current", 10), Replay(expected))
  assert_eq(store.begin(scope, "original", 10), DigestMismatch)
  assert_true(stale_rejected)
  assert_true(digest_rejected)
  assert_true(settled_rejected)
}
