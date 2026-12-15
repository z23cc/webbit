///|
fn m29_write_request() -> @wb.HttpRequest {
  @wb.HttpRequest::json(Post, "/write", { "qty": 1 }, headers=[
    ("idempotency-key", "one"),
  ])
}

///|
async fn m29_cancel_committed_write(
  replay : @wb.ReplayPolicy,
  deadline~ : Bool,
  uncertain~ : Bool,
) -> Unit {
  let spec = m22_replay_spec(
    replay~,
    http=@wb.HttpBind::new(Post, "/write", success_status=200),
  )
  let app : @wb.App[Unit] = @wb.App::new()
  let writes = Ref(0)
  let committed = @async.Semaphore(1, initial_value=0)
  let suspended = @async.Semaphore(1, initial_value=0)
  app.add(
    @wb.bind(spec, @wb.Policy::require_scopes([]), (_, _) => {
      writes.val += 1
      if writes.val == 1 {
        committed.release()
        suspended.acquire()
      }
      7
    }),
  )
  let store = @wb.MemoryIdempotencyStore::new(now_ms=() => 0L)
  let deps = @wb.RuntimeDeps::new(idempotency=store)
  let router = f7_replay_router(app, app, deps, @wb.RuntimeDeps::new())
  assert_eq(router.verify(strict=true), [])

  let req = m29_write_request()
  @async.with_timeout(2_000, () => {
    @async.with_task_group(group => {
      let expired = Ref(false)
      let first = group.spawn(allow_failure=true, () => {
        router.handle((), req, deadline_expired=() => expired.val)
      })
      committed.acquire()
      // The native host reports deadline expiry before cancelling the task.
      expired.val = deadline
      first.cancel()
      try first.wait() catch {
        @async.WaitedTaskAlreadyCancelled => ()
        _ => fail("committed write failed before it could be cancelled")
      } noraise {
        _ => fail("expected the suspended write to be cancelled")
      }
    })
  })
  assert_eq(writes.val, 1)
  let claims = store.uncertain_claims().map(claim => claim.scope.key)
  let retry = router.handle((), req)
  let body = retry.body_text().unwrap()
  if uncertain {
    assert_eq((claims, retry.status, writes.val), (["one"], 409, 1))
    assert_true(
      @json.parse(body)
      is { "code": "idempotency.outcome_unknown", "retryable": false, .. },
      msg=body,
    )
  } else {
    assert_eq((claims, retry.status, writes.val), ([], 200, 2))
    assert_eq(@json.parse(body), 7)
  }
}

///|
async test "M29 Required ordinary cancellation quarantines a committed write" {
  m29_cancel_committed_write(Required, deadline=false, uncertain=true)
}

///|
async test "M29 Required deadline cancellation quarantines a committed write" {
  m29_cancel_committed_write(Required, deadline=true, uncertain=true)
}

///|
async test "M29 Optional cancellation preserves its existing claim disposition" {
  m29_cancel_committed_write(Optional, deadline=false, uncertain=false)
  m29_cancel_committed_write(Optional, deadline=true, uncertain=true)
}

///|
async test "M29 Required business rejection releases the key for a retry" {
  let spec = m22_replay_spec(
    replay=Required,
    http=@wb.HttpBind::new(Post, "/write", success_status=200),
  )
  let app : @wb.App[Unit] = @wb.App::new()
  let mut attempts = 0
  app.add(
    @wb.bind(spec, @wb.Policy::require_scopes([]), (_, _) => {
      attempts += 1
      if attempts == 1 {
        raise @wb.PolicyError::Forbidden("write rejected")
      }
      7
    }),
  )
  let store = @wb.MemoryIdempotencyStore::new(now_ms=() => 0L)
  let deps = @wb.RuntimeDeps::new(idempotency=store)
  let router = f7_replay_router(app, app, deps, @wb.RuntimeDeps::new())
  assert_eq(router.verify(strict=true), [])

  let rejected = router.handle((), m29_write_request())
  assert_eq(rejected.status, 403)
  assert_true(store.uncertain_claims().is_empty())
  assert_eq(f7_replay_call(router, false, 1), 7)
  assert_eq(attempts, 2)
}

///|
async fn m29_replay_after_schema_change(
  stored_value : Int32,
) -> (@wb.Router[Unit], Ref[Int32], @wb.MemoryTraceSink) {
  let http = @wb.HttpBind::new(Post, "/write", success_status=200)
  let mcp = @wb.McpBind::named("local_write")
  let store = @wb.MemoryIdempotencyStore::new(now_ms=() => 0L)
  let old_app : @wb.App[Unit] = @wb.App::new()
  let old_writes = f7_add_write(old_app, @wb.int(), stored_value, http~, mcp~)
  let old_router = f7_replay_router(
    old_app,
    old_app,
    @wb.RuntimeDeps::new(idempotency=store),
    @wb.RuntimeDeps::new(),
  )
  assert_eq(old_router.verify(strict=true), [])
  assert_eq(
    f7_replay_call(old_router, false, 1),
    Json::number(stored_value.to_double()),
  )
  assert_eq(old_writes.val, 1)

  let app : @wb.App[Unit] = @wb.App::new()
  let writes = f7_add_write(app, @wb.int(min=8), 9, http~, mcp~)
  let trace = @wb.MemoryTraceSink::new()
  let deps = @wb.RuntimeDeps::new(idempotency=store, trace~)
  let router = f7_replay_router(app, app, deps, @wb.RuntimeDeps::new())
  assert_eq(router.verify(strict=true), [])
  (router, writes, trace)
}

///|
async test "M29 HTTP rejects a successful receipt the current output schema cannot decode" {
  let (router, writes, trace) = m29_replay_after_schema_change(7)
  let retry = router.handle((), m29_write_request())
  let body = retry.body_text().unwrap()
  assert_eq((retry.status, writes.val), (500, 0))
  assert_true(
    @json.parse(body) is { "code": "internal.output_contract", .. },
    msg=body,
  )
  assert_eq(trace.events.map(e => (e.replayed, e.succeeded, e.fault_code)), [
    (true, false, Some("internal.output_contract")),
  ])
}

///|
async test "M29 MCP rejects a successful receipt the current output schema cannot decode" {
  let (router, writes, trace) = m29_replay_after_schema_change(7)
  let retry = router.handle(
    (),
    @wb.HttpRequest::json(Post, "/mcp", {
      "jsonrpc": "2.0",
      "id": 1,
      "method": "tools/call",
      "params": {
        "name": "local_write",
        "arguments": { "qty": 1 },
        "_meta": { "idempotencyKey": "one" },
      },
    }),
  )
  assert_eq(writes.val, 0)
  assert_tool_failure(retry, "internal.output_contract")
  assert_eq(trace.events.map(e => (e.replayed, e.succeeded, e.fault_code)), [
    (true, false, Some("internal.output_contract")),
  ])
}

///|
async test "M29 HTTP and MCP still replay a compatible successful receipt" {
  let (router, writes, trace) = m29_replay_after_schema_change(8)
  assert_eq(f7_replay_call(router, false, 1), 8)
  f7_assert_tool_replay(f7_replay_call(router, true, 1), { "value": 8 }, 8)
  assert_eq(writes.val, 0)
  assert_eq(trace.events.map(e => (e.replayed, e.succeeded)), [
    (true, true),
    (true, true),
  ])
}

///|
async test "M29 replayed output contract failures retain the uncertain outcome on both wires" {
  let (router, writes, _) = m29_replay_after_schema_change(7)
  let http = router.handle((), m29_write_request())
  assert_eq(http.status, 500)
  let rpc = router.handle(
    (),
    @wb.HttpRequest::json(Post, "/mcp", {
      "jsonrpc": "2.0",
      "id": 1,
      "method": "tools/call",
      "params": {
        "name": "local_write",
        "arguments": { "qty": 1 },
        "_meta": { "idempotencyKey": "one" },
      },
    }),
  )
  assert_eq(rpc.status, 200)
  for
    problem in [
      @json.parse(http.body_text().unwrap()),
      mcp_wire_fault(@json.parse(rpc.body_text().unwrap())),
    ] {
    let fault = assert_wire_write_outcome(
      problem,
      "internal.output_contract",
      "unknown",
      Unknown,
    )
    assert_eq(
      fault.hint,
      Some(
        "The write may have taken effect. Check the current state before proceeding. Do not retry with a new key.",
      ),
    )
  }
  assert_eq(writes.val, 0)
}

///|
async test "output contract faults preserve the operation's effect on the HTTP and MCP wires" {
  for
    (effect, verb, marker, outcome) in [
      (
        @wb.Effect::ReadOnly,
        @wb.HttpMethod::Get,
        "known",
        @wb.WriteOutcome::Known,
      ),
      (Mutating, Post, "unknown", Unknown),
      (Destructive, Delete, "unknown", Unknown),
    ] {
    let spec : @wb.OpSpec[Unit, Int32, @wb.PolicyError] = @wb.OpSpec::new(
      name="output",
      summary="Return an output",
      effect~,
      input=@wb.empty_object(),
      output=@wb.int(min=0),
      http=@wb.HttpBind::new(verb, "/output"),
      mcp=@wb.McpBind::default(),
      input_samples=[()],
      output_samples=[1],
    )
    let app : @wb.App[Unit] = @wb.App::new()
    app.add(@wb.bind(spec, @wb.Policy::public_unit(), (_, _) => -1))
    let router = @wb.Router::new(
      app,
      config=@wb.RouterConfig::new(
        mcp_mount=@wb.McpServer::new(app).http_mount(),
      ),
    )
    assert_eq(router.verify(strict=true), [])
    let http = router.handle((), @wb.HttpRequest::new(verb, "/output"))
    assert_eq(http.status, 500)
    let rpc = router.handle(
      (),
      @wb.HttpRequest::json(Post, "/mcp", {
        "jsonrpc": "2.0",
        "id": 1,
        "method": "tools/call",
        "params": { "name": "output", "arguments": {} },
      }),
    )
    assert_eq(rpc.status, 200)
    for
      problem in [
        @json.parse(http.body_text().unwrap()),
        mcp_wire_fault(@json.parse(rpc.body_text().unwrap())),
      ] {
      let fault = assert_wire_write_outcome(
        problem, "internal.output_contract", marker, outcome,
      )
      let hint = if effect == ReadOnly {
        "Report this output contract violation to the application owner."
      } else {
        "The write may have taken effect. Check the current state before proceeding. Do not retry with a new key."
      }
      assert_eq(fault.hint, Some(hint))
    }
  }
}
