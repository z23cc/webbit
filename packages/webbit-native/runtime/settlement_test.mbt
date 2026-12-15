///|
async test "a handler editing default tags cannot affect a later request digest" {
  let original = [" open "]
  let app : @wb.App[Unit] = @wb.App::new()
  let spec : @wb.OpSpec[Array[String], Int32, @wb.PolicyError] = @wb.OpSpec::new(
    name="tag",
    summary="Tag",
    effect=Mutating,
    input=@wb.object(b => {
      let tags = b.req_default(
        "tags",
        @wb.array(@wb.string(trim=true)),
        original,
        v => v,
      )
      r => r.get(tags)
    }),
    output=@wb.int(),
    input_samples=[["open"]],
    output_samples=[2],
  )
  let mut effects = 0
  app.add(
    @wb.bind(spec, @wb.Policy::public_unit(), (_, tags) => {
      effects += 1
      tags.push("seen")
      tags.length()
    }),
  )
  let h = @tk.TestHarness::new(app)
  assert_eq(h.verify(strict=true), [])
  let actor = Some(
    @wb.Principal::from_bearer(@wb.Identity::new(subject="editor")),
  )
  let req = @wb.RequestMeta::new(replay_key="tag-key")
  for body in ([{}, {}, { "tags": ["open"] }] : Array[Json]) {
    assert_eq(app.invoke("tag", (), actor, body, deps=h.deps, req~), Ok(2))
  }
  assert_eq(h.trace.events.map(e => e.replayed), [false, true, true])
  assert_true(
    app.invoke("tag", (), actor, { "tags": [] }, deps=h.deps, req~)
    is Err({ code: "idempotency.digest_mismatch", .. }),
  )
  assert_eq(effects, 1)
  assert_eq(original, [" open "])
}

///|
struct SettlementActor {}

///|
impl @wb.Authenticator for SettlementActor with fn authenticate(_, _) {
  Authenticated(@wb.Identity::new(subject="editor"), via=Bearer)
}

///|
fn reserve_spec() -> @wb.OpSpec[Int32, Int32, @wb.PolicyError] {
  @wb.OpSpec::new(
    name="reserve",
    summary="Reserve stock",
    effect=Mutating,
    input=@wb.object(b => {
      let qty = b.req("qty", @wb.int(min=1), v => v)
      r => r.get(qty)
    }),
    output=@wb.int(min=0),
    http=@wb.HttpBind::new(Post, "/reserve"),
    mcp=@wb.McpBind::default(),
    input_samples=[1],
    output_samples=[2],
  )
}

///|
fn reservation_call() -> Json {
  {
    "jsonrpc": "2.0",
    "id": 1,
    "method": "tools/call",
    "params": {
      "name": "reserve",
      "arguments": { "qty": 1 },
      "_meta": { "idempotencyKey": "one" },
    },
  }
}

///|
fn assert_tool_failure(
  response : @wb.HttpResponse,
  code : String,
) -> Unit raise {
  assert_eq(response.status, 200)
  let view = tool_failure_view(response.body_text().unwrap())
  assert_eq(view.code, code)
  assert_eq(view.status, 500)
  assert_false(view.retryable)
}

///|
fn tool_failure_view(body : String) -> @tk.FaultView raise {
  guard @json.parse(body) is { "result": Object(result), .. } else {
    fail("missing tool result")
  }
  assert_false(result.contains("structuredContent"))
  assert_true(result.get("isError") == Some(true))
  guard result.get("_meta") is Some({ "webbit_fault": fault, .. }) else {
    fail("missing tool fault")
  }
  guard result.get("content") is Some([{ "text": String(text), .. }]) else {
    fail("missing fault text")
  }
  assert_eq(@json.parse(text), fault)
  guard @tk.FaultView::from_json(fault) is Some(view) else { fail("bad fault") }
  view
}

///|
async test "an invalid output settles once whether HTTP or MCP executes first" {
  let spec = reserve_spec()
  let identity = @wb.Identity::new(subject="editor")
  let principal = @wb.Principal::from_bearer(identity)
  for first_mcp in [true, false] {
    let mut writes = 0
    let app : @wb.App[Unit] = @wb.App::new()
    app.add(
      @wb.bind(spec, @wb.Policy::public_unit(), (_, _) => {
        writes += 1
        -234567
      }),
    )
    let h = @tk.TestHarness::new(app, authenticator=SettlementActor::{ })
    assert_eq(h.verify(strict=true), [])
    for via_mcp in [first_mcp, !first_mcp] {
      if via_mcp {
        let rpc = h.mcp_http((), reservation_call())
        assert_tool_failure(rpc, "internal.output_contract")
        assert_false(rpc.body_text().unwrap().contains("-234567"))
      } else {
        guard h.http_call(spec, (), 1, replay_key="one")
          is HttpFault(500, fv, body) else {
          fail("HTTP should fail closed")
        }
        assert_eq(fv.code, "internal.output_contract")
        assert_false(fv.retryable)
        assert_false(body.contains("-234567"))
      }
    }
    let req = @wb.RequestMeta::new(replay_key="one")
    guard app.call(spec, (), 1, principal~, deps=h.deps, req~) is Err(f) else {
      fail("typed call must replay the violation")
    }
    assert_eq(f.code, "internal.output_contract")
    assert_true(f.hint.unwrap().contains("write"))
    assert_eq(
      app.invoke(
        "reserve",
        (),
        Some(principal),
        { "qty": 1 },
        deps=h.deps,
        req~,
      ),
      Err(f),
    )
    guard h.mcp_stdio_call(spec, (), 1, identity~, replay_key="one")
      is ToolFault(view, _) else {
      fail("stdio must replay the violation")
    }
    assert_eq(view, @tk.FaultView::from_fault(f))
    assert_eq(h.trace.events.map(e => e.replayed), [
      false, true, true, true, true,
    ])
    for e in h.trace.events {
      assert_false(e.succeeded)
      assert_eq(e.fault_code, Some(f.code))
    }
    assert_true(
      h.http_call(spec, (), 2, replay_key="one")
      is HttpFault(409, { code: "idempotency.digest_mismatch", .. }, _),
    )
    let progressive = @wb.McpServer::new(
      app,
      config=@wb.McpConfig::new(exposure=Progressive(threshold=0), deps=h.deps),
    )
    let session = @wb.StdioSession::new(progressive, identity~)
    guard session.handle_json((), {
        "jsonrpc": "2.0",
        "id": 2,
        "method": "tools/call",
        "params": {
          "name": "webbit_call_op",
          "arguments": {
            "tool_name": "reserve",
            "arguments": { "qty": 1 },
            "idempotency_key": "one",
          },
        },
      })
      is Write(frame) else {
      fail("expected STDIO reply")
    }
    guard @json.parse(@utf8.decode_lossy(frame))
      is { "result": Object(result), .. } else {
      fail("missing progressive result")
    }
    assert_true(
      result.get("_meta")
      is Some(
        { "webbit_fault": { "code": "internal.output_contract", .. }, .. },
      ),
    )
    assert_false(result.contains("structuredContent"))
    assert_eq(writes, 1)
  }
}

///|
async test "unkeyed normalization is a contract fault with an effect-specific hint" {
  for effect in [@wb.Effect::ReadOnly, Mutating] {
    let app : @wb.App[Unit] = @wb.App::new()
    let spec : @wb.OpSpec[Unit, String, @wb.PolicyError] = @wb.OpSpec::new(
      name="label",
      summary="Label",
      effect~,
      input=@wb.empty_object(),
      output=@wb.string(trim=true),
      input_samples=[()],
      output_samples=["Inbox"],
    )
    app.add(@wb.bind(spec, @wb.Policy::public_unit(), (_, _) => " Inbox "))
    assert_eq(app.verify(strict=true), [])
    guard app.call(spec, (), ()) is Err(f) else {
      fail("unexpected normalization")
    }
    assert_eq(f.code, "internal.output_contract")
    assert_false(f.retryable)
    assert_eq(f.hint.unwrap().contains("write"), effect != ReadOnly)
  }
}

///|
priv struct BrokenSettlement {
  store : &@wb.IdempotencyStore
  saved : Bool
  mut aborts : Int32
  mut completions : Int32
}

///|
impl @wb.IdempotencyStore for BrokenSettlement with fn begin(
  self,
  scope,
  digest,
  ttl,
) {
  self.store.begin(scope, digest, ttl)
}

///|
impl @wb.IdempotencyStore for BrokenSettlement with fn complete(
  self,
  lease,
  record,
) {
  self.completions += 1
  if self.saved {
    self.store.complete(lease, record)
  }
  fail("settlement exception must stay private")
}

///|
impl @wb.IdempotencyStore for BrokenSettlement with fn abort(self, lease) {
  self.aborts += 1
  self.store.abort(lease)
}

///|
fn assert_outcome_unknown(result : Result[Int32, @wb.Fault]) -> Unit raise {
  guard result is Err(fault) else { fail("expected an uncertain outcome") }
  assert_eq(fault.code, "idempotency.outcome_unknown")
  assert_eq(fault.http_status(), 409)
  assert_false(fault.retryable)
  assert_eq(fault.retry_after_ms, None)
}

///|
async test "M19 settlement failure replays saved outcomes and quarantines unsaved claims" {
  for saved in [false, true] {
    for valid in [false, true] {
      let mut now = 0L
      let store : BrokenSettlement = {
        store: @wb.MemoryIdempotencyStore::new(now_ms=() => now),
        saved,
        aborts: 0,
        completions: 0,
      }
      let trace = @wb.MemoryTraceSink::new()
      let deps = @wb.RuntimeDeps::new(
        idempotency=store,
        trace~,
        replay_ttl_ms=10,
      )
      let mut writes = 0
      let app : @wb.App[Unit] = @wb.App::new()
      let spec = reserve_spec()
      app.add(
        @wb.bind(spec, @wb.Policy::public_unit(), (_, _) => {
          writes += 1
          if valid {
            3
          } else {
            -1
          }
        }),
      )
      let server = @wb.McpServer::new(app)
      let router = @wb.Router::new(
        app,
        authenticator=SettlementActor::{ },
        config=@wb.RouterConfig::new(deps~, mcp_mount=server.http_mount()),
      )
      assert_eq(router.verify(strict=true), [])
      let rpc = router.handle(
        (),
        @wb.HttpRequest::json(Post, "/mcp", reservation_call()),
      )
      assert_tool_failure(rpc, "idempotency.settle_failed")
      assert_false(rpc.body_text().unwrap().contains("settlement exception"))
      assert_eq(trace.events[0].fault_code, Some("idempotency.settle_failed"))
      assert_false(trace.events[0].succeeded)
      assert_false(trace.events[0].replayed)
      let principal = @wb.Principal::from_bearer(
        @wb.Identity::new(subject="editor"),
      )
      let req = @wb.RequestMeta::new(replay_key="one")
      let retry = app.call(spec, (), 1, principal~, deps~, req~)
      if !saved {
        assert_outcome_unknown(retry)
        now = 1_000_000L
        assert_outcome_unknown(app.call(spec, (), 1, principal~, deps~, req~))
        assert_true(
          app.call(spec, (), 2, principal~, deps~, req~)
          is Err({ code: "idempotency.digest_mismatch", .. }),
        )
      } else if valid {
        assert_eq(retry, Ok(3))
      } else {
        assert_true(retry is Err({ code: "internal.output_contract", .. }))
      }
      assert_eq(trace.events[1].replayed, saved)
      assert_eq(store.aborts, 0)
      assert_eq(store.completions, 1)
      assert_eq(writes, 1)
    }
  }
}

///|
async test "raising before a write releases the claim and successful retries share one result" {
  let spec = reserve_spec()
  let app : @wb.App[Unit] = @wb.App::new()
  let mut attempts = 0
  app.add(
    @wb.bind(spec, @wb.Policy::public_unit(), (_, _) => {
      attempts += 1
      if attempts == 1 {
        raise @wb.PolicyError::Forbidden("not executed")
      }
      3
    }),
  )
  let h = @tk.TestHarness::new(app, authenticator=SettlementActor::{ })
  let identity = @wb.Identity::new(subject="editor")
  assert_true(
    h.http_call(spec, (), 1, replay_key="one") is HttpFault(403, _, _),
  )
  assert_eq(h.mcp_http_call(spec, (), 1, replay_key="one"), ToolOk(3))
  assert_eq(
    h.mcp_stdio_call(spec, (), 1, identity~, replay_key="one"),
    ToolOk(3),
  )
  assert_eq(h.http_call(spec, (), 1, replay_key="one"), Ok(200, 3))
  assert_eq(attempts, 2)
  assert_eq(h.trace.events.map(e => (e.succeeded, e.replayed)), [
    (false, false),
    (true, false),
    (true, true),
    (true, true),
  ])
}

///|
fn assert_wire_write_outcome(
  payload : Json,
  code : String,
  marker : String,
  outcome : @wb.WriteOutcome,
) -> @wb.Fault raise {
  guard payload is Object(fields) else { fail("expected a problem object") }
  assert_eq(fields.get("code"), Some(Json::string(code)))
  assert_eq(fields.get("status"), Some(500))
  assert_eq(fields.get("retryable"), Some(false))
  assert_eq(fields.get("write_outcome"), Some(Json::string(marker)))
  guard @wb.Fault::from_json(payload) is Some(fault) else {
    fail("problem object should decode to a Fault")
  }
  assert_eq(
    (fault.code, fault.http_status(), fault.retryable, fault.write_outcome),
    (code, 500, false, outcome),
  )
  fault
}

///|
fn mcp_wire_fault(payload : Json) -> Json raise {
  guard payload
    is {
      "result": { "isError": true, "_meta": { "webbit_fault": fault, .. }, .. },
      ..
    } else {
    fail("expected a tool error with _meta.webbit_fault")
  }
  fault
}

///|
async test "failed settlement preserves an uncertain outcome on the HTTP and MCP wires" {
  let spec : @wb.OpSpec[Int32, Int32, @wb.PolicyError] = @wb.OpSpec::new(
    name="reserve",
    summary="Reserve stock",
    effect=Mutating,
    input=reserve_spec().input,
    output=@wb.int(min=0),
    http=@wb.HttpBind::new(Post, "/reserve"),
    mcp=@wb.McpBind::default(),
    input_samples=[1],
    output_samples=[3],
    reconcile_ops=["read_stock"],
  )
  let read_stock : @wb.OpSpec[Unit, Int32, @wb.PolicyError] = @wb.OpSpec::new(
    name="read_stock",
    summary="Read stock",
    effect=ReadOnly,
    input=@wb.empty_object(),
    output=@wb.int(min=0),
    input_samples=[()],
    output_samples=[3],
  )
  let app : @wb.App[Unit] = @wb.App::new()
  let mut writes = 0
  app.add(
    @wb.bind(spec, @wb.Policy::public_unit(), (_, _) => {
      writes += 1
      3
    }),
  )
  app.add(@wb.bind(read_stock, @wb.Policy::public_unit(), (_, _) => 3))
  let store : BrokenSettlement = {
    store: @wb.MemoryIdempotencyStore::new(now_ms=() => 0L),
    saved: false,
    aborts: 0,
    completions: 0,
  }
  let router = @wb.Router::new(
    app,
    authenticator=SettlementActor::{ },
    config=@wb.RouterConfig::new(
      deps=@wb.RuntimeDeps::new(idempotency=store),
      mcp_mount=@wb.McpServer::new(app).http_mount(),
    ),
  )
  assert_eq(router.verify(strict=true), [])
  let server = @runtime.NativeHttpServer::bind(router, (), addr="127.0.0.1:0")
  defer server.close()
  let base = "http://127.0.0.1:\{server.port()}"
  @async.with_timeout(2_000, () => {
    @async.with_task_group(group => {
      group.spawn_bg(() => server.serve(), no_wait=true)
      let content_type = @ahttp.CaseInsensitiveString("content-type")
      let (http, http_body) = @ahttp.post(
        base + "/reserve",
        "{\"qty\":1}",
        headers=Map([
          (content_type, "application/json"),
          (@ahttp.CaseInsensitiveString("idempotency-key"), "http-key"),
        ]),
      )
      assert_eq(http.code, 500)
      assert_eq(
        http.headers.get(content_type),
        Some("application/problem+json; charset=utf-8"),
      )
      let (rpc, rpc_body) = @ahttp.post(
        base + "/mcp",
        reservation_call().stringify(),
        headers=Map([(content_type, "application/json")]),
      )
      assert_eq(rpc.code, 200)
      let code = "idempotency.settle_failed"
      for
        problem in [
          @json.parse(http_body.text()),
          mcp_wire_fault(@json.parse(rpc_body.text())),
        ] {
        assert_true(problem is { "suggested_ops": ["read_stock"], .. })
        let fault = assert_wire_write_outcome(problem, code, "unknown", Unknown)
        assert_eq(fault.suggested_ops, ["read_stock"])
        assert_eq(
          fault.hint,
          Some(
            "The write may have taken effect. Stop automatic retries and check the current state.",
          ),
        )
      }
    })
  })
  assert_eq((writes, store.completions), (2, 2))
}
