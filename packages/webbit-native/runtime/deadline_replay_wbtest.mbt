///|
struct M20DeadlineActor {}

///|
impl @wb.Authenticator for M20DeadlineActor with fn authenticate(_, _) {
  Authenticated(@wb.Identity::new(subject="deadline-writer"), via=Bearer)
}

///|
fn m20_deadline_router(
  store : &@wb.IdempotencyStore,
  write : async (@wb.Principal, Unit) -> Int32 raise @wb.PolicyError,
) -> @wb.Router[Unit] {
  let app : @wb.App[Unit] = @wb.App::new()
  let spec : @wb.OpSpec[Unit, Int32, @wb.PolicyError] = @wb.OpSpec::new(
    name="deadline_write",
    summary="Write a record",
    effect=Mutating,
    input=@wb.empty_object(),
    output=@wb.int(),
    http=@wb.HttpBind::new(Post, "/deadline-write", success_status=200),
    mcp=@wb.McpBind::default(),
    input_samples=[()],
    output_samples=[1],
  )
  app.add(@wb.bind(spec, @wb.Policy::require_scopes([]), write))
  let mcp = @wb.McpServer::new(app)
  @wb.Router::new(
    app,
    authenticator=M20DeadlineActor::{ },
    config=@wb.RouterConfig::new(
      deps=@wb.RuntimeDeps::new(idempotency=store),
      mcp_mount=mcp.http_mount(),
    ),
  )
}

///|
async fn m20_replay_write(router : @wb.Router[Unit]) -> @wb.HttpResponse {
  router.handle(
    (),
    @wb.HttpRequest::json(Post, "/deadline-write", {}, headers=[
      ("idempotency-key", "one"),
    ]),
  )
}

///|
async fn m20_assert_unknown(router : @wb.Router[Unit]) -> Unit {
  let response = m20_replay_write(router)
  let body = response.body_text().unwrap()
  assert_eq(response.status, 409, msg=body)
  assert_true(
    @json.parse(body)
    is { "code": "idempotency.outcome_unknown", "retryable": false, .. },
    msg=body,
  )
}

///|
async fn m20_assert_wire_timeout(port : Int32) -> Unit {
  let reply = raw_tcp_exchange(
    port, "POST /deadline-write HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nContent-Type: application/json\r\nContent-Length: 2\r\nIdempotency-Key: one\r\n\r\n{}",
  )
  assert_true(reply.has_prefix("HTTP/1.1 504 "), msg=reply)
  guard reply.split_once("\r\n\r\n") is Some((_, body)) else { fail(reply) }
  assert_true(
    @json.parse(body.to_owned())
    is { "code": "http.handler_timeout", "retryable": false, .. },
    msg=reply,
  )
}

///|
async test "M20 native handler timeout quarantines a write that already committed" {
  let writes = Ref(0)
  let store = @wb.MemoryIdempotencyStore::new(now_ms=@async.now)
  let router = m20_deadline_router(store, (_, _) => {
    writes.val += 1
    if writes.val == 1 {
      @async.sleep(60_000)
    }
    writes.val
  })
  assert_eq(router.verify(strict=true), [])
  let server = NativeHttpServer::bind(
    router,
    (),
    addr="127.0.0.1:0",
    config=HttpServerConfig::new(handler_timeout_ms=100),
  )
  defer server.close()
  @async.with_timeout(5_000, () => {
    @async.with_task_group(group => {
      group.spawn_bg(() => server.serve())
      m20_assert_wire_timeout(server.port())
      assert_eq(writes.val, 1)
      m20_assert_unknown(router)
      assert_eq(writes.val, 1)
      server.close()
    })
  })
}

///|
async test "M20 shutdown grace expiry quarantines a committed mounted MCP write" {
  let writes = Ref(0)
  let entered = @async.Queue(kind=Blocking(1))
  let exited_at = Ref(None)
  let store = @wb.MemoryIdempotencyStore::new(now_ms=@async.now)
  let router = m20_deadline_router(store, (_, _) => {
    writes.val += 1
    if writes.val == 1 {
      defer {
        exited_at.val = Some(@async.now())
      }
      ignore(entered.try_put(())) catch {
        _ => ()
      }
      @async.sleep(60_000)
    }
    writes.val
  })
  assert_eq(router.verify(strict=true), [])
  let server = NativeHttpServer::bind(
    router,
    (),
    addr="127.0.0.1:0",
    config=HttpServerConfig::new(
      handler_timeout_ms=30_000,
      shutdown_grace_ms=100,
    ),
  )
  defer server.close()
  @async.with_timeout(5_000, () => {
    @async.with_task_group(group => {
      let serving = group.spawn(() => server.serve())
      let tcp = @socket.Tcp::connect(
        @socket.Addr::parse("127.0.0.1:\{server.port()}"),
      )
      defer tcp.close()
      let body = (
        {
          "jsonrpc": "2.0",
          "id": 1,
          "method": "tools/call",
          "params": {
            "name": "deadline_write",
            "arguments": {},
            "_meta": { "idempotencyKey": "one" },
          },
        } : Json).stringify()
      let len = @utf8.encode(body).length()
      tcp.write(
        @utf8.encode(
          "POST /mcp HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: \{len}\r\n\r\n\{body}",
        ),
      )
      assert_true(
        @async.with_timeout_opt(2_000, () => entered.get()) is Some(_),
        msg="mounted MCP call did not enter the write handler",
      )
      assert_eq(writes.val, 1)
      let closing_at = @async.now()
      server.close()
      assert_true(
        @async.with_timeout_opt(2_000, () => serving.wait()) is Some(_),
        msg="serve did not return after shutdown grace expired",
      )
      guard exited_at.val is Some(exit) else {
        fail("serve returned with the committed MCP handler still active")
      }
      assert_true(
        exit - closing_at >= 90L,
        msg="MCP handler exited before the 100 ms grace period",
      )
      m20_assert_unknown(router)
      assert_eq(writes.val, 1)
    })
  })
}

///|
struct M20DelayedSettlement {
  store : &@wb.IdempotencyStore
  saved : @async.Queue[Unit]
}

///|
impl @wb.IdempotencyStore for M20DelayedSettlement with fn begin(
  self,
  scope,
  digest,
  ttl,
) {
  self.store.begin(scope, digest, ttl)
}

///|
impl @wb.IdempotencyStore for M20DelayedSettlement with fn complete(
  self,
  lease,
  replay,
) {
  @async.protect_from_cancel(() => @async.sleep(250))
  self.store.complete(lease, replay)
  ignore(self.saved.try_put(()))
}

///|
impl @wb.IdempotencyStore for M20DelayedSettlement with fn abort(self, lease) {
  self.store.abort(lease)
}

///|
async test "M20 handler timeout during nocancel completion still replays the saved result" {
  let writes = Ref(0)
  let saved = @async.Queue(kind=Blocking(1))
  let store : M20DelayedSettlement = {
    store: @wb.MemoryIdempotencyStore::new(now_ms=@async.now),
    saved,
  }
  let router = m20_deadline_router(store, (_, _) => {
    writes.val += 1
    writes.val
  })
  assert_eq(router.verify(strict=true), [])
  let server = NativeHttpServer::bind(
    router,
    (),
    addr="127.0.0.1:0",
    config=HttpServerConfig::new(handler_timeout_ms=100),
  )
  defer server.close()
  @async.with_timeout(5_000, () => {
    @async.with_task_group(group => {
      group.spawn_bg(() => server.serve())
      m20_assert_wire_timeout(server.port())
      saved.get()
      let replay = m20_replay_write(router)
      assert_eq(replay.status, 200)
      assert_eq(@json.parse(replay.body_text().unwrap()), 1)
      assert_eq(writes.val, 1)
      server.close()
    })
  })
}

///|
async test "M20 reconciling timed-out writes restores capacity on abort or replay expiry" {
  for committed in [true, false] {
    let now = Ref(0L)
    let attempts = Ref(0)
    let writes = Ref(0)
    let store = @wb.MemoryIdempotencyStore::new(capacity=1, now_ms=() => now.val)
    let router = m20_deadline_router(store, (_, _) => {
      attempts.val += 1
      if attempts.val == 1 {
        if committed {
          writes.val += 1
        }
        @async.sleep(60_000)
      }
      writes.val += 1
      writes.val
    })
    assert_eq(router.verify(strict=true), [])
    let server = NativeHttpServer::bind(
      router,
      (),
      addr="127.0.0.1:0",
      config=HttpServerConfig::new(handler_timeout_ms=100),
    )
    defer server.close()
    @async.with_timeout(5_000, () => {
      @async.with_task_group(group => {
        group.spawn_bg(() => server.serve())
        m20_assert_wire_timeout(server.port())
        m20_assert_unknown(router)
        let fresh = @wb.HttpRequest::json(Post, "/deadline-write", {}, headers=[
          ("idempotency-key", "fresh"),
        ])
        let blocked = router.handle((), fresh)
        assert_eq(blocked.status, 503)
        assert_true(
          @json.parse(blocked.body_text().unwrap())
          is { "code": "idempotency.capacity_exhausted", .. },
        )
        guard store.uncertain_claims() is [claim] else {
          fail("expected one uncertain claim after the timeout")
        }
        assert_eq(claim.scope.key, "one")
        assert_eq(attempts.val, 1)
        if committed {
          assert_eq(writes.val, 1)
          let saved = @wb.StoredReplay::new(
            digest_sha256=claim.digest_sha256,
            outcome=Succeeded(1),
          )
          assert_true(store.confirm_completed(claim, saved))
          let replay = m20_replay_write(router)
          assert_eq(replay.status, 200)
          assert_eq(@json.parse(replay.body_text().unwrap()), 1)
          assert_eq(writes.val, 1)
          let default_replay_ttl_ms = 86_400_000L
          now.val = default_replay_ttl_ms - 1L
          assert_eq(router.handle((), fresh).status, 503)
          now.val = default_replay_ttl_ms
        } else {
          assert_eq(writes.val, 0)
          assert_true(store.confirm_aborted(claim))
        }
        assert_true(store.uncertain_claims().is_empty())
        assert_eq(router.handle((), fresh).status, 200)
        assert_eq(attempts.val, 2)
        assert_eq(writes.val, if committed { 2 } else { 1 })
        server.close()
      })
    })
  }
}
