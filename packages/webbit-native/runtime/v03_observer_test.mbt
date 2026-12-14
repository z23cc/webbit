///|
#derive(Debug, Eq)
suberror ObsError {
  ObsFail
}

///|
impl @wb.IntoFault for ObsError with fn fault(self) {
  match self {
    ObsFail =>
      @wb.Fault::internal("obs fail", hint="Retry after checking server logs.")
  }
}

///|
fn obs_ping_spec() -> @wb.OpSpec[Unit, String, ObsError] {
  @wb.OpSpec::new(
    name="obs_ping",
    toolset="obs",
    summary="Ping operation for observer tests",
    effect=ReadOnly,
    idempotent=true,
    input=@wb.empty_object(),
    output=@wb.string(min_len=1),
    http=@wb.HttpBind::new(Get, "/obs-ping"),
    mcp=@wb.McpBind::default(),
    input_samples=[()],
    output_samples=["pong"],
    error_samples=[ObsFail],
  )
}

///|
fn obs_slow_spec() -> @wb.OpSpec[Unit, String, ObsError] {
  @wb.OpSpec::new(
    name="obs_slow",
    toolset="obs",
    summary="Slow operation for timeout observer tests",
    effect=ReadOnly,
    idempotent=true,
    input=@wb.empty_object(),
    output=@wb.string(min_len=1),
    http=@wb.HttpBind::new(Get, "/obs-slow"),
    mcp=@wb.McpBind::default(),
    input_samples=[()],
    output_samples=["done"],
    error_samples=[ObsFail],
  )
}

///|
async test "v0.3 HTTP RuntimeObserver records connections, completions, handler timeouts, and shutdown" {
  let app : @wb.App[Unit] = @wb.App::new()
  app.add(
    @wb.bind(obs_ping_spec(), @wb.Policy::public_unit(), (_, _) => "pong"),
  )
  app.add(
    @wb.bind(obs_slow_spec(), @wb.Policy::public_unit(), (_, _) => {
      @async.sleep(5_000)
      "done"
    }),
  )
  let router = @wb.Router::new(app)
  let obs = @runtime.MemoryRuntimeObserver::new()
  let config = @runtime.HttpServerConfig::new(
    handler_timeout_ms=60,
    shutdown_grace_ms=500,
    observer=obs as &@runtime.RuntimeObserver,
  )
  let server = @runtime.NativeHttpServer::bind(
    router,
    (),
    addr="127.0.0.1:0",
    config~,
  )
  let port = server.port()
  @async.with_task_group(group => {
    let srv_task = group.spawn(() => server.serve())
    let (resp1, _) = @ahttp.get("http://127.0.0.1:\{port}/obs-ping")
    assert_eq(resp1.code, 200)
    let (resp2, _) = @ahttp.get("http://127.0.0.1:\{port}/obs-slow")
    assert_eq(resp2.code, 504)
    server.close()
    srv_task.wait()
  })

  assert_true(
    obs.events.iter().any(e => e is HttpConnectionOpened(active_connections=1)),
  )
  assert_true(
    obs.events.iter().any(e => e is HttpConnectionClosed(active_connections=0)),
  )
  assert_true(
    obs.events
    .iter()
    .any(e => {
      e is HttpRequestCompleted(verb="GET", path="/obs-ping", status=200, ..)
    }),
  )
  assert_true(
    obs.events.iter().any(e => e is HttpRequestTimedOut(stage="handler")),
  )
  assert_true(
    obs.events
    .iter()
    .any(e => {
      e is HttpRequestCompleted(verb="GET", path="/obs-slow", status=504, ..)
    }),
  )
  assert_true(
    obs.events.iter().any(e => e is HttpShutdownStarted(grace_ms=500)),
  )
  assert_true(
    obs.events.iter().any(e => e is HttpShutdownCompleted(forced=false)),
  )
}

///|
async test "v0.3 STDIO RuntimeObserver records busy, cancel, and frame rejection events" {
  let app : @wb.App[Unit] = @wb.App::new()
  app.add(
    @wb.bind(obs_slow_spec(), @wb.Policy::public_unit(), (_, _) => {
      @async.sleep(2_000)
      "done"
    }),
  )
  let mcp = @wb.McpServer::new(
    app,
    config=@wb.McpConfig::new(max_stdio_in_flight=1, max_stdio_frame_bytes=256),
  )
  let session = @wb.StdioSession::new(
    mcp,
    identity=@wb.Identity::new(subject="obs-agent"),
  )
  let obs = @runtime.MemoryRuntimeObserver::new()
  let config = @runtime.StdioServerConfig::new(
    observer=obs as &@runtime.RuntimeObserver,
  )
  let (in_read, in_write) = @pipe.pipe()
  let (out_read, out_write) = @pipe.pipe()
  @async.with_task_group(group => {
    let srv_task = group.spawn(() => {
      @runtime.serve_stdio_io(
        session,
        (),
        in_read as &@aio.Reader,
        out_write as &@aio.Writer,
        config~,
      )
    })
    let drain_task = group.spawn(() => {
      let buf = FixedArray::make(4096, b'\x00')
      for ;; {
        let n = out_read.read(buf)
        if n == 0 {
          break
        }
      }
    })
    // 1. Slow request occupies the single worker slot.
    in_write.write(
      @utf8.encode(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"obs_slow\",\"arguments\":{}}}\n",
      ),
    )
    // 2. Second concurrent request hits AtCapacity(limit=1) -> StdioRequestBusy.
    in_write.write(
      @utf8.encode(
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"obs_slow\",\"arguments\":{}}}\n",
      ),
    )
    // 3. Cancel request 1 -> StdioRequestCancelled.
    in_write.write(
      @utf8.encode(
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":1}}\n",
      ),
    )
    // 4. Oversized frame (> 256 B) -> StdioFrameRejected(reason="frame_too_large").
    let pad = "a".repeat(300)
    in_write.write(@utf8.encode("{\"pad\":\"\{pad}\"}\n"))
    in_write.close()
    srv_task.wait()
    out_write.close()
    drain_task.wait()
  })

  assert_true(obs.events.iter().any(e => e is StdioRequestBusy(limit=1)))
  assert_true(obs.events.iter().any(e => e is StdioRequestCancelled))
  assert_true(
    obs.events
    .iter()
    .any(e => e is StdioFrameRejected(reason="frame_too_large")),
  )
}
