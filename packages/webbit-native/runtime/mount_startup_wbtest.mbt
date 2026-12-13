///|
fn f7_home_router(app : @wb.App[Unit], marker : String) -> @wb.Router[Unit] {
  let mcp = @wb.McpServer::new(app)
  let router = @wb.Router::new(
    app,
    config=@wb.RouterConfig::new(mcp_mount=mcp.http_mount()),
  )
  router.raw_route(
    @wb.RawRoute::new(
      Get,
      "/home",
      reason="Serve a listener-specific home page",
      access=Public,
      handler=(_, _, _, _) => @wb.HttpResponse::text(200, "text/plain", marker),
    ),
  )
  router
}

///|
fn f7_status_op(
  name : String,
  tool : String,
  marker : String,
  path~ : String = "/status",
  summary~ : String = "Report status",
) -> @wb.Op[Unit] {
  let spec : @wb.OpSpec[Unit, String, @wb.PolicyError] = @wb.OpSpec::new(
    name~,
    summary~,
    toolset="status",
    effect=ReadOnly,
    input=@wb.empty_object(),
    output=@wb.string(),
    input_samples=[()],
    output_samples=[marker],
    http=@wb.HttpBind::new(Get, path),
    mcp=@wb.McpBind::named(tool),
  )
  @wb.bind(spec, @wb.Policy::public_unit(), (_, _) => marker)
}

///|
async test "F7 shared App serves each Router home on a separate listener" {
  let app : @wb.App[Unit] = @wb.App::new()
  let router_a = f7_home_router(app, "A")
  let router_b = f7_home_router(app, "B")
  assert_eq(router_a.verify(strict=true).map(issue => issue.code), [])
  assert_eq(router_b.verify(strict=true).map(issue => issue.code), [])
  let a = NativeHttpServer::bind(router_a, (), addr="127.0.0.1:0")
  defer a.close()
  let b = NativeHttpServer::bind(router_b, (), addr="127.0.0.1:0")
  defer b.close()
  assert_true(a.port() != b.port())
  @async.with_timeout(5_000, () => {
    @async.with_task_group(group => {
      group.spawn_bg(() => a.serve())
      group.spawn_bg(() => b.serve())
      let request = "GET /home HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
      let reply_a = raw_tcp_exchange(a.port(), request)
      let reply_b = raw_tcp_exchange(b.port(), request)
      assert_true(reply_a.has_prefix("HTTP/1.1 200 OK\r\n"))
      assert_true(reply_b.has_prefix("HTTP/1.1 200 OK\r\n"))
      assert_true(reply_a.has_suffix("\r\n\r\nA"))
      assert_true(reply_b.has_suffix("\r\n\r\nB"))
      a.close()
      b.close()
    })
  })
}

///|
async test "F7 serve rejects a late Op collision and immediately releases its port" {
  let app : @wb.App[Unit] = @wb.App::new()
  let router = f7_home_router(app, "A")
  let config = HttpServerConfig::new(reuse_addr=false)
  let server = NativeHttpServer::bind(router, (), addr="127.0.0.1:0", config~)
  defer server.close()
  let addr = "127.0.0.1:\{server.port()}"
  app.add(f7_status_op("late_home", "late_home", "late", path="/home"))
  try @async.with_timeout(5_000, () => server.serve()) catch {
    StartupVerifyFailed(issues) =>
      assert_true(
        issues.any(issue => issue.code == "verify.duplicate_http_route"),
      )
    err => raise err
  } noraise {
    _ => fail("serve accepted a late GET /home collision")
  }
  let rebound = NativeHttpServer::bind(
    f7_home_router(@wb.App::new(), "B"),
    (),
    addr~,
    config~,
  )
  rebound.close()
}

///|
fn f7_status_session(app : @wb.App[Unit]) -> @wb.StdioSession[Unit] {
  @wb.StdioSession::new(
    @wb.McpServer::new(app),
    identity=@wb.Identity::new(subject="pipe-client", tenant="test", scopes=[]),
  )
}

///|
let f7_stdio_initialize : Json = {
  "jsonrpc": "2.0",
  "id": 1,
  "method": "initialize",
  "params": {
    "protocolVersion": "2025-06-18",
    "capabilities": {},
    "clientInfo": { "name": "pipe-client", "version": "1.0" },
  },
}

///|
async fn f7_stdio_reply(
  input : @pipe.PipeWrite,
  output : @pipe.PipeRead,
  request : Json,
) -> Json {
  input.write(request.stringify() + "\n")
  guard output.read_until("\n") is Some(line) else {
    fail("unexpected EOF on STDIO stdout")
  }
  @json.parse(line)
}

///|
async test "F7 STDIO lists and calls distinct tools with the same HTTP route" {
  let app : @wb.App[Unit] = @wb.App::new()
  app.add(f7_status_op("first_status", "status_a", "A"))
  app.add(f7_status_op("second_status", "status_b", "B"))
  assert_eq(app.verify(strict=true).map(issue => issue.code), [
    "verify.duplicate_http_route",
  ])
  let (in_r, in_w) = @pipe.pipe()
  let (out_r, out_w) = @pipe.pipe()
  defer {
    in_r.close()
    in_w.close()
    out_r.close()
    out_w.close()
  }
  @async.with_timeout(5_000, () => {
    @async.with_task_group(group => {
      let server = group.spawn(() => {
        defer out_w.close()
        serve_stdio_io(f7_status_session(app), (), in_r, out_w)
      })
      let init = f7_stdio_reply(in_w, out_r, f7_stdio_initialize)
      assert_true(
        init
        is { "id": 1, "result": { "protocolVersion": "2025-06-18", .. }, .. },
      )
      in_w.write(
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n",
      )
      let list = f7_stdio_reply(in_w, out_r, {
        "jsonrpc": "2.0",
        "id": 2,
        "method": "tools/list",
      })
      guard list is { "id": 2, "result": { "tools": Array(tools), .. }, .. } else {
        fail("expected tools/list result, got \{list.stringify()}")
      }
      assert_eq(tools.length(), 2)
      for
        (tool, marker, id) in [
          ("status_a", "A", Json::number(3)),
          ("status_b", "B", Json::number(4)),
        ] {
        assert_true(
          tools.any(entry => {
            entry is { "name": String(name), .. } && name == tool
          }),
        )
        let reply = f7_stdio_reply(in_w, out_r, {
          "jsonrpc": "2.0",
          "id": id,
          "method": "tools/call",
          "params": { "name": tool, "arguments": {} },
        })
        guard reply
          is {
            "id": reply_id,
            "result": {
              "isError": false,
              "structuredContent": { "value": String(value), .. },
              ..
            },
            ..
          } else {
          fail("expected successful call to \{tool}, got \{reply.stringify()}")
        }
        assert_eq(reply_id, id)
        assert_eq(value, marker)
      }
      in_w.close()
      server.wait()
    })
  })
}

///|
async fn f7_assert_stdio_startup_rejected(
  app : @wb.App[Unit],
  code : String,
) -> Unit {
  let (in_r, in_w) = @pipe.pipe()
  let (out_r, out_w) = @pipe.pipe()
  defer {
    in_r.close()
    in_w.close()
    out_r.close()
    out_w.close()
  }
  @async.with_timeout(5_000, () => {
    in_w.write(f7_stdio_initialize.stringify() + "\n")
    try serve_stdio_io(f7_status_session(app), (), in_r, out_w) catch {
      StartupVerifyFailed(issues) =>
        assert_true(issues.any(issue => issue.code == code))
      err => raise err
    } noraise {
      _ => fail("STDIO started despite \{code}")
    }
    in_w.close()
    out_w.close()
    assert_true(out_r.read_some(max_len=1) is None)
    guard in_r.read_until("\n") is Some(line) else {
      fail("STDIO consumed the first frame before rejecting startup")
    }
    assert_eq(@json.parse(line), f7_stdio_initialize)
  })
}

///|
async test "F7 STDIO rejects duplicate tools before consuming the first frame" {
  let app : @wb.App[Unit] = @wb.App::new()
  app.add(f7_status_op("first_status", "status", "A"))
  app.add(f7_status_op("second_status", "status", "B", path="/other-status"))
  f7_assert_stdio_startup_rejected(app, "verify.duplicate_mcp_tool_name")
}

///|
async test "F7 STDIO rejects an invalid Op summary before consuming the first frame" {
  let app : @wb.App[Unit] = @wb.App::new()
  app.add(f7_status_op("first_status", "status_a", "A", summary=""))
  f7_assert_stdio_startup_rejected(app, "verify.empty_summary")
}
