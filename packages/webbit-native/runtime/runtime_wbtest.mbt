///|
test "split_request_target normalizes absolute-form, preserves raw path, and decodes repeated query pairs" {
  match
    split_request_target("/items/a%2Fb?tag=x&tag=hello+world&k=a%26b#frag") {
    Ok((path, query)) => {
      assert_eq(path, "/items/a%2Fb")
      assert_eq(query, [("tag", "x"), ("tag", "hello world"), ("k", "a&b")])
    }
    Err(_) => abort("expected valid origin-form request target")
  }
  match split_request_target("http://example.com:8080/items/1?tag=a&tag=b") {
    Ok((path, query)) => {
      assert_eq(path, "/items/1")
      assert_eq(query, [("tag", "a"), ("tag", "b")])
    }
    Err(_) => abort("expected valid absolute-form request target")
  }
  match split_request_target("http://localhost:8080?return=/echo") {
    Ok((path, query)) => {
      assert_eq(path, "/")
      assert_eq(query, [("return", "/echo")])
    }
    Err(_) => abort("expected query slash not to be treated as path")
  }
  assert_true(split_request_target("/items?bad=%ZZ") is Err(_))
  assert_true(split_request_target("/items?bad=%2") is Err(_))
  assert_true(split_request_target("relative/path") is Err(_))
}

///|
#derive(Debug, Eq)
struct RtEchoIn {
  tags : Array[String]
  delay_ms : Int32
  pad_len : Int32
}

///|
#derive(Debug, Eq)
struct RtEchoOut {
  tags : Array[String]
  calls : Int32
  payload : String
}

///|
struct RtEnv {
  mut calls : Int32
  mut mut_calls : Int32
  cancel_ch : @async.Queue[Unit]
  sse_done_ch : @async.Queue[Unit]
}

///|
fn RtEnv::new() -> RtEnv {
  {
    calls: 0,
    mut_calls: 0,
    cancel_ch: @async.Queue(kind=Blocking(16)),
    sse_done_ch: @async.Queue(kind=Blocking(4)),
  }
}

///|
fn build_runtime_test_stack(
  max_stdio_frame_bytes~ : Int32 = 1_048_576,
  max_stdio_in_flight~ : Int32 = 16,
) -> (@wb.Router[RtEnv], @wb.McpServer[RtEnv]) {
  let app : @wb.App[RtEnv] = @wb.App::new()
  let echo_spec : @wb.OpSpec[RtEchoIn, RtEchoOut, @wb.PolicyError] = @wb.OpSpec::new(
    name="rt_echo",
    toolset="runtime",
    summary="Echo tags with optional async delay and payload size",
    effect=ReadOnly,
    idempotent=true,
    input=@wb.object(b => {
      let tags = b.req_default("tags", @wb.array(@wb.string()), [], s => s.tags)
      let delay_ms = b.req_default("delay_ms", @wb.int(min=0, max=5000), 0, s => {
        s.delay_ms
      })
      let pad_len = b.req_default("pad_len", @wb.int(min=0, max=200_000), 0, s => {
        s.pad_len
      })
      r => {
        tags: r.get(tags),
        delay_ms: r.get(delay_ms),
        pad_len: r.get(pad_len),
      }
    }),
    output=@wb.object(b => {
      let tags = b.req("tags", @wb.array(@wb.string()), s => s.tags)
      let calls = b.req("calls", @wb.int(), s => s.calls)
      let payload = b.req("payload", @wb.string(), s => s.payload)
      r => { tags: r.get(tags), calls: r.get(calls), payload: r.get(payload), }
    }),
    input_samples=[{ tags: ["a", "b"], delay_ms: 0, pad_len: 0, }],
    output_samples=[{ tags: ["a", "b"], calls: 1, payload: "", }],
    http=@wb.HttpBind::new(Get, "/echo"),
    mcp=@wb.McpBind::default(),
  )
  let write_spec : @wb.OpSpec[Unit, Int32, @wb.PolicyError] = @wb.OpSpec::new(
    name="rt_write",
    toolset="runtime",
    summary="Mutating op verifying duplicate Idempotency-Key rejection over wire",
    effect=Mutating,
    idempotent=true,
    input=@wb.empty_object(),
    output=@wb.int(),
    input_samples=[()],
    output_samples=[1],
    http=@wb.HttpBind::new(Post, "/write"),
    mcp=@wb.McpBind::default(),
  )
  let no_content_spec : @wb.OpSpec[Unit, Unit, @wb.PolicyError] = @wb.OpSpec::new(
    name="rt_noop",
    toolset="runtime",
    summary="Returns HTTP 204 No Content",
    effect=Destructive,
    idempotent=true,
    input=@wb.empty_object(),
    output=@wb.empty_object(),
    input_samples=[()],
    output_samples=[()],
    http=@wb.HttpBind::new(Delete, "/noop", success_status=204),
    mcp=@wb.McpBind::default(),
  )
  let pub_env_policy : @wb.Policy[RtEnv, RtEnv] = @wb.Policy::public_with((
    env,
    _,
  ) => env)
  app.add(
    @wb.bind(echo_spec, pub_env_policy, (env, inp) => {
      let mut finished = false
      defer (if !finished {
        ignore(env.cancel_ch.try_put(())) catch {
          _ => ()
        }
      })
      if inp.delay_ms > 0 {
        @async.sleep(inp.delay_ms)
      }
      env.calls += 1
      let payload = if inp.pad_len > 0 {
        String::make(inp.pad_len, 'A')
      } else {
        ""
      }
      finished = true
      { tags: inp.tags, calls: env.calls, payload, }
    }),
  )
  app.add(
    @wb.bind(write_spec, pub_env_policy, (env, _) => {
      env.mut_calls += 1
      env.mut_calls
    }),
  )
  app.add(@wb.bind(no_content_spec, @wb.Policy::public_unit(), (_, _) => ()))

  let store = @wb.MemoryIdempotencyStore::new(now_ms=@async.now)
  let deps = @wb.RuntimeDeps::new(idempotency=store as &@wb.IdempotencyStore)
  let mcp = @wb.McpServer::new(
    app,
    config=@wb.McpConfig::new(
      server_info=@wb.ServerInfo::new(name="rt-test", version="1.0.0"),
      allowed_origins=["https://app.example.com"],
      max_stdio_frame_bytes~,
      max_stdio_in_flight~,
      deps~,
    ),
  )
  let router = @wb.Router::new(
    app,
    config=@wb.RouterConfig::new(
      discovery=@wb.DiscoveryConfig::new(title="Runtime Test", version="1.0.0"),
      deps~,
      mcp_mount=mcp.http_mount(),
    ),
  )
  router.raw_route(
    @wb.RawRoute::new(
      Get,
      "/cookies",
      reason="Multi-value Set-Cookie wire preservation test",
      access=Public,
      handler=(_, _, _, _) => {
        @wb.HttpResponse::text(200, "text/plain", "ok", headers=[
          ("set-cookie", "a=1; Expires=Wed, 21 Oct 2015 07:28:00 GMT; Path=/"),
          ("set-cookie", "b=2; Path=/; HttpOnly"),
        ])
      },
    ),
  )
  router.raw_route(
    @wb.RawRoute::new(
      Get,
      "/events",
      reason="Live TCP SSE stream with heartbeat and disconnect cleanup verification",
      access=Public,
      handler=(env, _, _, _) => {
        @wb.HttpResponse::sse(sink => {
          defer ignore(env.sse_done_ch.try_put(()))
          run_sse_with_heartbeat(sink, heartbeat_ms=25, s => {
            s.write(
              @wb.SseEvent::new("hello", event="greeting", id="1").encode(),
            )
            s.flush()
            for ;; {
              @async.sleep(500)
            }
          })
        })
      },
    ),
  )
  router.raw_route(
    @wb.RawRoute::new(
      Get,
      "/events-idle",
      reason="Idle SSE stream verifying headers flush before first event",
      access=Public,
      handler=(_, _, _, _) => {
        @wb.HttpResponse::sse(sink => {
          sink.flush()
          @async.sleep(200)
          sink.write(@wb.SseEvent::new("late", event="tick").encode())
        })
      },
    ),
  )
  (router, mcp)
}

///|
async fn raw_tcp_exchange(port : Int32, raw_request : String) -> String {
  let addr = @socket.Addr::parse("127.0.0.1:\{port}")
  let tcp = @socket.Tcp::connect(addr)
  defer tcp.close()
  tcp.write(@utf8.encode(raw_request))
  let buf = StringBuilder()
  for ;; {
    match tcp.read_some(max_len=4096) {
      None => break
      Some(chunk) => buf.write_string(@utf8.decode_lossy(chunk))
    }
  }
  buf.to_string()
}

///|
async test "startup verify(strict=true) fails closed for both NativeHttpServer::bind and serve_stdio_io" {
  let (router, mcp) = build_runtime_test_stack()
  router.raw_route(
    @wb.RawRoute::new(
      Get,
      "/events",
      reason="Intentional duplicate route",
      access=Public,
      handler=(_, _, _, _) => @wb.HttpResponse::empty(200),
    ),
  )
  let env = RtEnv::new()
  let mut http_failed = false
  try {
    let srv = NativeHttpServer::bind(router, env, addr="127.0.0.1:0")
    srv.close()
  } catch {
    StartupVerifyFailed(issues) => {
      assert_true(issues.length() > 0)
      http_failed = true
    }
    _ => abort("expected StartupVerifyFailed from NativeHttpServer::bind")
  }
  assert_true(http_failed)

  let bad_app : @wb.App[Unit] = @wb.App::new()
  let dup_spec : @wb.OpSpec[Unit, Unit, @wb.PolicyError] = @wb.OpSpec::new(
    name="dup_op",
    toolset="demo",
    summary="Duplicate op",
    effect=ReadOnly,
    idempotent=true,
    input=@wb.empty_object(),
    output=@wb.empty_object(),
    input_samples=[()],
    output_samples=[()],
    mcp=@wb.McpBind::default(),
  )
  bad_app.add(@wb.bind(dup_spec, @wb.Policy::public_unit(), (_, _) => ()))
  bad_app.add(@wb.bind(dup_spec, @wb.Policy::public_unit(), (_, _) => ()))
  let bad_mcp = @wb.McpServer::new(bad_app)
  let bad_session = @wb.StdioSession::new(
    bad_mcp,
    identity=@wb.Identity::new(subject="s", tenant="t", scopes=[]),
  )
  let (in_r, in_w) = @pipe.pipe()
  let (out_r, out_w) = @pipe.pipe()
  defer {
    in_r.close()
    in_w.close()
    out_r.close()
    out_w.close()
  }
  let mut stdio_failed = false
  serve_stdio_io(bad_session, (), in_r as &@aio.Reader, out_w as &@aio.Writer) catch {
    StartupVerifyFailed(issues) => {
      assert_true(issues.length() > 0)
      stdio_failed = true
    }
    _ => abort("expected StartupVerifyFailed from serve_stdio_io")
  }
  assert_true(stdio_failed)
  ignore(mcp)
}

///|
async test "NativeHttpServer live loopback TCP: lossless headers, Set-Cookie, CL+TE rejection, 100-continue, Connection: close, 413/431, SSE immediate flush & disconnect, idle timeout, and graceful close()" {
  let (router, _) = build_runtime_test_stack()
  let env = RtEnv::new()

  let server = NativeHttpServer::bind(
    router,
    env,
    addr="127.0.0.1:0",
    config=HttpServerConfig::new(
      max_body_bytes=64,
      max_header_bytes=1024,
      max_connections=Some(2),
      header_timeout_ms=120,
      body_timeout_ms=1_000,
    ),
  )
  let port = server.port()
  let base = "http://127.0.0.1:\{port}"

  @async.with_task_group(group => {
    let serve_task = group.spawn(() => server.serve())

    // 1. Standard GET with repeated query params + /llms.txt + 204 + HEAD
    let (echo_resp, echo_body) = @ahttp.get("\{base}/echo?tags=alpha&tags=beta")
    assert_eq(echo_resp.code, 200)
    match @json.parse(echo_body.text()) {
      Object(m) => {
        assert_eq(
          m.get("tags"),
          Some(Json::array([Json::string("alpha"), Json::string("beta")])),
        )
        assert_eq(m.get("calls"), Some(Json::number(1.0)))
      }
      _ => abort("expected JSON object from /echo")
    }

    let (llms_resp, llms_body) = @ahttp.get("\{base}/llms.txt")
    assert_eq(llms_resp.code, 200)
    assert_true(llms_body.text().contains("POST /mcp"))

    let (del_resp, del_body) = @ahttp.request(
      "\{base}/noop",
      Delete,
      Map([]),
      "",
    )
    assert_eq(del_resp.code, 204)
    assert_eq(del_body.binary(), b"")
    assert_eq(
      del_resp.headers.get(@ahttp.CaseInsensitiveString("content-type")),
      None,
    )

    let (head_resp, head_body) = @ahttp.request(
      "\{base}/echo",
      Head,
      Map([]),
      "",
    )
    assert_eq(head_resp.code, 200)
    assert_eq(head_body.binary(), b"")

    // 2. Absolute-form URI and OPTIONS *
    let abs_raw = raw_tcp_exchange(
      port,
      "GET http://127.0.0.1:\{port}/cookies HTTP/1.1\r\nHost: 127.0.0.1:\{port}\r\nConnection: close\r\n\r\n",
    )
    assert_true(abs_raw.has_prefix("HTTP/1.1 200 OK\r\n"))
    assert_true(
      abs_raw.contains(
        "set-cookie: a=1; Expires=Wed, 21 Oct 2015 07:28:00 GMT; Path=/\r\n",
      ),
    )
    assert_true(abs_raw.contains("set-cookie: b=2; Path=/; HttpOnly\r\n"))
    assert_true(abs_raw.contains("Connection: close\r\n"))

    let opt_star = raw_tcp_exchange(
      port,
      "OPTIONS * HTTP/1.1\r\nHost: 127.0.0.1:\{port}\r\nConnection: close\r\n\r\n",
    )
    assert_true(opt_star.has_prefix("HTTP/1.1 200 OK\r\n"))
    assert_true(
      opt_star.contains("allow: GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS"),
    )

    // Absolute-form with query containing '/' routes to '/' (404), NOT '/echo'
    let calls_before_abs_q = env.calls
    let abs_q = raw_tcp_exchange(
      port,
      "GET http://127.0.0.1:\{port}?return=/echo HTTP/1.1\r\nHost: 127.0.0.1:\{port}\r\nConnection: close\r\n\r\n",
    )
    assert_true(abs_q.has_prefix("HTTP/1.1 404 "))
    assert_eq(env.calls, calls_before_abs_q)

    // OPTIONS * with declared body + Expect: 100-continue consumes body cleanly without desyncing keep-alive
    let opt_tcp = @socket.Tcp::connect(@socket.Addr::parse("127.0.0.1:\{port}"))
    opt_tcp.write(
      @utf8.encode(
        "OPTIONS * HTTP/1.1\r\nHost: 127.0.0.1:\{port}\r\nContent-Length: 4\r\nExpect: 100-continue\r\n\r\n",
      ),
    )
    let opt_interim = match
      @async.with_timeout_opt(500, () => opt_tcp.read_some(max_len=1024)) {
      Some(Some(b)) => @utf8.decode_lossy(b)
      _ => abort("expected 100 Continue on OPTIONS * with body")
    }
    assert_true(opt_interim.has_prefix("HTTP/1.1 100 Continue\r\n\r\n"))
    opt_tcp.write(
      @utf8.encode(
        "bodyGET /cookies HTTP/1.1\r\nHost: 127.0.0.1:\{port}\r\nConnection: close\r\n\r\n",
      ),
    )
    let opt_buf = StringBuilder()
    for ;; {
      match opt_tcp.read_some(max_len=2048) {
        None => break
        Some(b) => opt_buf.write_string(@utf8.decode_lossy(b))
      }
    }
    opt_tcp.close()
    let opt_wire = opt_buf.to_string()
    assert_true(opt_wire.has_prefix("HTTP/1.1 200 OK\r\n"))
    assert_true(opt_wire.contains("set-cookie: b=2; Path=/; HttpOnly\r\n"))

    // Chunked Int32 overflow regression: 1-byte chunk + 0x7fffffff must immediately return 413
    let chunk_overflow = raw_tcp_exchange(
      port,
      "POST /write HTTP/1.1\r\nHost: 127.0.0.1:\{port}\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n1\r\na\r\n7fffffff\r\n",
    )
    assert_true(chunk_overflow.has_prefix("HTTP/1.1 413 "))
    assert_true(chunk_overflow.contains("http.payload_too_large"))

    // HTTP/1.0 stream uses close-delimited framing, never Transfer-Encoding: chunked
    let http10_sse = raw_tcp_exchange(port, "GET /events-idle HTTP/1.0\r\n\r\n")
    assert_true(http10_sse.has_prefix("HTTP/1.1 200 OK\r\n"))
    assert_true(!http10_sse.contains("Transfer-Encoding: chunked"))
    assert_true(http10_sse.contains("Connection: close\r\n"))
    assert_true(http10_sse.contains("event: tick\ndata: late\n\n"))

    // 3. Duplicate Idempotency-Key headers are preserved losslessly and rejected with 422
    let dup_idem = raw_tcp_exchange(
      port,
      "POST /write HTTP/1.1\r\nHost: 127.0.0.1:\{port}\r\nContent-Type: application/json\r\nContent-Length: 2\r\nIdempotency-Key: k1\r\nIdempotency-Key: k2\r\nConnection: close\r\n\r\n{}",
    )
    assert_true(dup_idem.has_prefix("HTTP/1.1 422 "))
    assert_true(dup_idem.contains("input.duplicate_conflict"))
    assert_eq(env.mut_calls, 0)

    // 4. Conflicting Content-Length + Transfer-Encoding rejected with 400 and connection closed
    let cl_te = raw_tcp_exchange(
      port,
      "POST /write HTTP/1.1\r\nHost: 127.0.0.1:\{port}\r\nContent-Length: 2\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
    )
    assert_true(cl_te.has_prefix("HTTP/1.1 400 "))
    assert_true(cl_te.contains("http.conflicting_framing"))

    // 5. Oversized header rejected with 431 and oversized body rejected with 413
    let huge_hdr_val = String::make(1200, 'x')
    let too_big_hdr = raw_tcp_exchange(
      port,
      "GET /echo HTTP/1.1\r\nHost: 127.0.0.1:\{port}\r\nX-Pad: \{huge_hdr_val}\r\n\r\n",
    )
    assert_true(too_big_hdr.has_prefix("HTTP/1.1 431 "))
    assert_true(too_big_hdr.contains("http.header_too_large"))

    let big_payload = "{\"pad\":\"0123456789012345678901234567890123456789012345678901234567890123456789\"}"
    let (too_big_resp, too_big_body) = @ahttp.post(
      "\{base}/mcp",
      big_payload,
      headers=Map([
        (@ahttp.CaseInsensitiveString("content-type"), "application/json"),
      ]),
    )
    assert_eq(too_big_resp.code, 413)
    assert_true(too_big_body.text().contains("http.payload_too_large"))

    // 6. Expect: 100-continue receives 100 Continue BEFORE body is transmitted
    let addr = @socket.Addr::parse("127.0.0.1:\{port}")
    let exp_tcp = @socket.Tcp::connect(addr)
    exp_tcp.write(
      @utf8.encode(
        "POST /write HTTP/1.1\r\nHost: 127.0.0.1:\{port}\r\nContent-Type: application/json\r\nContent-Length: 2\r\nExpect: 100-continue\r\nConnection: close\r\n\r\n",
      ),
    )
    let interim = match
      @async.with_timeout_opt(500, () => exp_tcp.read_some(max_len=1024)) {
      Some(Some(b)) => @utf8.decode_lossy(b)
      _ => abort("expected 100 Continue interim response")
    }
    assert_true(interim.has_prefix("HTTP/1.1 100 Continue\r\n\r\n"))
    exp_tcp.write(b"{}")
    let exp_rest = StringBuilder()
    for ;; {
      match exp_tcp.read_some(max_len=1024) {
        None => break
        Some(b) => exp_rest.write_string(@utf8.decode_lossy(b))
      }
    }
    exp_tcp.close()
    assert_true(exp_rest.to_string().has_prefix("HTTP/1.1 200 OK\r\n"))
    assert_eq(env.mut_calls, 1)

    // 7. MCP Streamable HTTP Origin 403 & valid ping 200
    let ping_body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}"
    let (evil_resp, evil_body) = @ahttp.post(
      "\{base}/mcp",
      ping_body,
      headers=Map([
        (@ahttp.CaseInsensitiveString("content-type"), "application/json"),
        (@ahttp.CaseInsensitiveString("origin"), "https://evil.example.com"),
      ]),
    )
    assert_eq(evil_resp.code, 403)
    assert_true(evil_body.text().contains("mcp.origin_forbidden"))
    // Rejected before dispatch, so no handler ran and the write outcome is proven.
    guard @json.parse(evil_body.text()) is Object(evil_problem) else {
      fail("expected RFC 9457 problem JSON from the Origin gate")
    }
    assert_eq(evil_problem.get("write_outcome"), Some(Json::string("known")))
    guard @wb.Fault::from_json(Json::object(evil_problem)) is Some(evil_fault) else {
      fail("the Origin problem should decode to a Fault")
    }
    assert_eq(evil_fault.write_outcome, Known)

    let (mcp_resp, mcp_body) = @ahttp.post(
      "\{base}/mcp",
      ping_body,
      headers=Map([
        (@ahttp.CaseInsensitiveString("content-type"), "application/json"),
        (@ahttp.CaseInsensitiveString("mcp-protocol-version"), "2025-11-25"),
      ]),
    )
    assert_eq(mcp_resp.code, 200)
    assert_true(mcp_body.text().contains("\"result\":{}"))

    // 8. Idle SSE stream flushes HTTP 200 headers immediately BEFORE the 200ms event
    let idle_sse_tcp = @socket.Tcp::connect(addr)
    idle_sse_tcp.write(
      @utf8.encode(
        "GET /events-idle HTTP/1.1\r\nHost: 127.0.0.1:\{port}\r\nConnection: close\r\n\r\n",
      ),
    )
    let sse_head_fast = match
      @async.with_timeout_opt(80, () => idle_sse_tcp.read_some(max_len=1024)) {
      Some(Some(b)) => @utf8.decode_lossy(b)
      _ => abort("expected SSE status+headers to flush before first event")
    }
    assert_true(sse_head_fast.has_prefix("HTTP/1.1 200 OK\r\n"))
    assert_true(sse_head_fast.contains("text/event-stream"))
    idle_sse_tcp.close()

    // 9. Live SSE streaming with heartbeat + client disconnect cleanup via channel
    let (sse_resp, sse_client) = @ahttp.get_stream("\{base}/events")
    assert_eq(sse_resp.code, 200)
    let first_ev = match sse_client.read_until("\n\n") {
      Some(ev) => ev
      None => abort("expected initial SSE event")
    }
    assert_true(first_ev.contains("event: greeting"))
    assert_true(first_ev.contains("data: hello"))
    let hb_ev = match sse_client.read_until("\n\n") {
      Some(ev) => ev
      None => abort("expected SSE heartbeat")
    }
    assert_true(hb_ev.contains(": keep-alive"))
    sse_client.close()
    assert_true(
      @async.with_timeout_opt(1_000, () => env.sse_done_ch.get()) is Some(_),
    )

    // 10. Idle-socket timeout releases max_connections=2 slots automatically
    let idle1 = @socket.Tcp::connect(addr)
    let idle2 = @socket.Tcp::connect(addr)
    defer {
      idle1.close()
      idle2.close()
    }
    let (after_idle_resp, _) = match
      @async.with_timeout_opt(1_000, () => @ahttp.get("\{base}/echo")) {
      Some(r) => r
      None =>
        abort("expected idle sockets to time out and free connection slots")
    }
    assert_eq(after_idle_resp.code, 200)

    // 11. Graceful close() wakes idle keep-alive sockets and causes serve() to return cleanly
    let keep_idle = @socket.Tcp::connect(addr)
    defer keep_idle.close()
    keep_idle.write(
      @utf8.encode("GET /echo HTTP/1.1\r\nHost: 127.0.0.1:\{port}\r\n\r\n"),
    )
    let _ = keep_idle.read_some(max_len=1024)
    server.close()
    server.close() // idempotent
    assert_true(
      @async.with_timeout_opt(1_000, () => serve_task.wait()) is Some(_),
    )
    let refused = try {
      let c = @socket.Tcp::connect(addr)
      c.close()
      false
    } catch {
      _ => true
    }
    assert_true(refused)
  })
}

///|
async test "serve_stdio_io over real OS pipes: concurrent out-of-order ping, mid-flight cancel cleanup, backpressure, initialize duplicate-ID check, oversized recovery, and clean EOF drain" {
  let (_, mcp) = build_runtime_test_stack(
    max_stdio_frame_bytes=220,
    max_stdio_in_flight=2,
  )
  let env = RtEnv::new()

  let session = @wb.StdioSession::new(
    mcp,
    identity=@wb.Identity::new(subject="stdio-agent", tenant="acme", scopes=[]),
  )

  let (in_read, in_write) = @pipe.pipe()
  let (out_read, out_write) = @pipe.pipe()
  let (err_read, err_write) = @pipe.pipe()

  let stderr_buf = StringBuilder()

  @async.with_task_group(group => {
    group.spawn_bg(() => {
      defer {
        in_read.close()
        out_write.close()
        err_write.close()
      }
      serve_stdio_io(
        session,
        env,
        in_read as &@aio.Reader,
        out_write as &@aio.Writer,
        stderr=err_write as &@aio.Writer,
        config=StdioServerConfig::new(read_chunk_bytes=64),
      )
    })

    group.spawn_bg(() => {
      defer err_read.close()
      for ;; {
        match err_read.read_some(max_len=512) {
          None => break
          Some(b) => stderr_buf.write_string(@utf8.decode_lossy(b))
        }
      }
    })

    let read_next_frame : async () -> Json = () => {
      match out_read.read_until("\n") {
        Some(line) => @json.parse(line)
        None => abort("unexpected EOF on STDIO stdout pipe")
      }
    }

    // 1. Initialize handshake
    in_write.write(
      "{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{},\"clientInfo\":{\"name\":\"pipe-client\",\"version\":\"1.0\"}}}\n",
    )
    let init_resp = read_next_frame()
    assert_true(
      init_resp.stringify().contains("\"protocolVersion\":\"2025-06-18\""),
    )
    in_write.write(
      "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n",
    )

    // 2. Oversized frame (> 220 bytes) emits -32600 + stderr diagnostic, then recovers
    let huge = "{\"jsonrpc\":\"2.0\",\"id\":99,\"method\":\"ping\",\"pad\":\"012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789\"}\n"
    in_write.write(huge)
    let huge_resp = read_next_frame()
    assert_true(huge_resp.stringify().contains("-32600"))

    // 3. Invalid UTF-8 frame emits -32700 + stderr diagnostic, then recovers
    in_write.write(b"\xff\xfe\n")
    let utf8_resp = read_next_frame()
    assert_true(utf8_resp.stringify().contains("-32700"))

    // 4. Slow calls (id=10, 11) + duplicate ping (id=10) + duplicate initialize (id=10) + overload (id=12)
    in_write.write(
      "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"tools/call\",\"params\":{\"name\":\"rt_echo\",\"arguments\":{\"tags\":[\"slow\"],\"delay_ms\":400}}}\n",
    )
    in_write.write(
      "{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"tools/call\",\"params\":{\"name\":\"rt_echo\",\"arguments\":{\"tags\":[\"slow2\"],\"delay_ms\":400}}}\n",
    )
    in_write.write("{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"ping\"}\n")
    in_write.write(
      "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{},\"clientInfo\":{\"name\":\"dup\",\"version\":\"1.0\"}}}\n",
    )
    in_write.write("{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"ping\"}\n")

    let dup_ping = read_next_frame()
    assert_true(dup_ping.stringify().contains("-32600"))
    let dup_init = read_next_frame()
    assert_true(dup_init.stringify().contains("-32600"))
    assert_eq(session.protocol_version(), "2025-06-18")
    let busy_resp = read_next_frame()
    assert_true(busy_resp.stringify().contains("-32001"))

    // Cancel id=10 and id=11 mid-flight -> exact 2 cleanups via channel, zero frames emitted
    in_write.write(
      "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":10}}\n",
    )
    in_write.write(
      "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":11}}\n",
    )
    assert_true(
      @async.with_timeout_opt(1_000, () => {
        let _ = env.cancel_ch.get()
        let _ = env.cancel_ch.get()
      })
      is Some(_),
    )

    // 5. Slow call (id=20, 40ms) + immediate ping (id=21) -> ping completes FIRST, EOF drains id=20 cleanly
    in_write.write(
      "{\"jsonrpc\":\"2.0\",\"id\":20,\"method\":\"tools/call\",\"params\":{\"name\":\"rt_echo\",\"arguments\":{\"tags\":[\"drain\"],\"delay_ms\":40}}}\n",
    )
    in_write.write("{\"jsonrpc\":\"2.0\",\"id\":21,\"method\":\"ping\"}\n")
    in_write.close()

    let fast_ping = read_next_frame()
    let slow_drain = read_next_frame()
    // Exact EOF proves cancelled ids 10 & 11 emitted ZERO frames (no result, no -32603).
    assert_eq(out_read.read_until("\n"), None)
    out_read.close()

    match fast_ping {
      Object(m) => assert_eq(m.get("id"), Some(Json::number(21.0)))
      _ => abort("expected ping response first")
    }
    match slow_drain {
      Object(m) => {
        assert_eq(m.get("id"), Some(Json::number(20.0)))
        assert_true(slow_drain.stringify().contains("\"drain\""))
      }
      _ => abort("expected drained slow response second")
    }
  })

  assert_eq(env.calls, 1)
  assert_true(stderr_buf.to_string().contains("[webbit-stdio]"))
}

///|
async test "serve_stdio_io: cancelling a >64KiB response under OS pipe backpressure never tears stdout frames" {
  let (_, mcp) = build_runtime_test_stack(max_stdio_in_flight=4)
  let env = RtEnv::new()
  let session = @wb.StdioSession::new(
    mcp,
    identity=@wb.Identity::new(subject="stdio-bp", tenant="acme", scopes=[]),
  )

  let (in_read, in_write) = @pipe.pipe()
  let (out_read, out_write) = @pipe.pipe()

  @async.with_task_group(group => {
    group.spawn_bg(() => {
      defer {
        in_read.close()
        out_write.close()
      }
      serve_stdio_io(
        session,
        env,
        in_read as &@aio.Reader,
        out_write as &@aio.Writer,
      )
    })

    // Trigger an ~80 KiB response (exceeds typical 64 KiB OS pipe buffer) while NOT reading out_read yet.
    in_write.write(
      "{\"jsonrpc\":\"2.0\",\"id\":50,\"method\":\"tools/call\",\"params\":{\"name\":\"rt_echo\",\"arguments\":{\"tags\":[\"big\"],\"pad_len\":80000}}}\n",
    )
    // Yield briefly so id=50 commits and blocks mid-write inside the OS pipe buffer.
    @async.sleep(30)
    // Cancel id=50 while its write is backpressured, then send ping id=51 and close stdin.
    in_write.write(
      "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":50}}\n",
    )
    in_write.write("{\"jsonrpc\":\"2.0\",\"id\":51,\"method\":\"ping\"}\n")
    in_write.close()

    // Drain every stdout line; EVERY line MUST be a complete valid JSON-RPC 2.0 object
    // and id=51 MUST arrive intact on its own line.
    let mut saw_ping_51 = false
    for ;; {
      match out_read.read_until("\n") {
        None => break
        Some(line) => {
          let parsed = @json.parse(line)
          match parsed {
            Object(m) => {
              assert_eq(m.get("jsonrpc"), Some(Json::string("2.0")))
              if m.get("id") == Some(Json::number(51.0)) {
                assert_eq(m.get("result"), Some(Json::object(Map([]))))
                saw_ping_51 = true
              }
            }
            _ => abort("expected JSON-RPC object frame")
          }
        }
      }
    }
    out_read.close()
    assert_true(saw_ping_51)
  })
}

///|
async test "serve_stdio_io: inline overload rejection under stdout backpressure does not block cancelling another in-flight worker" {
  let (_, mcp) = build_runtime_test_stack(max_stdio_in_flight=2)
  let env = RtEnv::new()
  let session = @wb.StdioSession::new(
    mcp,
    identity=@wb.Identity::new(subject="stdio-bp2", tenant="acme", scopes=[]),
  )

  let (in_read, in_write) = @pipe.pipe()
  let (out_read, out_write) = @pipe.pipe()

  @async.with_task_group(group => {
    group.spawn_bg(() => {
      defer {
        in_read.close()
        out_write.close()
      }
      serve_stdio_io(
        session,
        env,
        in_read as &@aio.Reader,
        out_write as &@aio.Writer,
      )
    })

    // 1. id=1 produces ~80 KiB (blocks stdout writer on OS pipe buffer).
    in_write.write(
      "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"rt_echo\",\"arguments\":{\"tags\":[\"big\"],\"pad_len\":80000}}}\n",
    )
    // 2. id=2 starts a delayed tool occupying the 2nd in-flight slot.
    in_write.write(
      "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"rt_echo\",\"arguments\":{\"tags\":[\"cancel-me\"],\"delay_ms\":500}}}\n",
    )
    @async.sleep(30)
    // 3. id=3 triggers an inline -32001 busy reply while stdout is still backpressured,
    //    immediately followed by cancelling id=2 BEFORE stdout is drained.
    in_write.write("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"ping\"}\n")
    in_write.write(
      "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":2}}\n",
    )
    in_write.close()

    // Prove id=2 was cancelled immediately BEFORE we read a single byte from stdout!
    assert_true(
      @async.with_timeout_opt(300, () => env.cancel_ch.get()) is Some(_),
    )

    // Now drain stdout: must see id=1 (complete) and id=3 (-32001), NEVER id=2.
    let mut saw_id1 = false
    let mut saw_id3_busy = false
    let mut saw_id2 = false
    for ;; {
      match out_read.read_until("\n") {
        None => break
        Some(line) =>
          match @json.parse(line) {
            Object(m) =>
              if m.get("id") == Some(Json::number(1.0)) {
                saw_id1 = true
              } else if m.get("id") == Some(Json::number(3.0)) {
                assert_true(line.contains("-32001"))
                saw_id3_busy = true
              } else if m.get("id") == Some(Json::number(2.0)) {
                saw_id2 = true
              }
            _ => abort("expected JSON-RPC object")
          }
      }
    }
    out_read.close()
    assert_true(saw_id1)
    assert_true(saw_id3_busy)
    assert_true(!saw_id2)
    assert_eq(env.calls, 1)
  })
}

///|
async test "serve_stdio_io: saturating inline output queue under stalled stdout fails fast with StdioOutputBackpressure and cancels running workers" {
  let (_, mcp) = build_runtime_test_stack(max_stdio_in_flight=2)
  let env = RtEnv::new()
  let session = @wb.StdioSession::new(
    mcp,
    identity=@wb.Identity::new(subject="stdio-sat", tenant="acme", scopes=[]),
  )

  let (in_read, in_write) = @pipe.pipe()
  let (out_read, out_write) = @pipe.pipe()
  // Use an undrained in-memory @aio.pipe() for stderr (blocks on first write)
  // to prove neither frame-error logs nor fatal backpressure ever block on stderr.
  let (err_read, err_write) = @aio.pipe()
  let mut got_backpressure = false

  @async.with_task_group(group => {
    let srv_task = group.spawn(() => {
      defer {
        in_read.close()
        out_write.close()
        err_write.close()
      }
      serve_stdio_io(
        session,
        env,
        in_read as &@aio.Reader,
        out_write as &@aio.Writer,
        stderr=err_write as &@aio.Writer,
      ) catch {
        StdioOutputBackpressure(queue_cap~) => {
          assert_eq(queue_cap, 12)
          got_backpressure = true
        }
        err => raise err
      }
    })

    // 1. id=1 blocks stdout writer on an 80 KiB write; id=2 sleeps 500ms.
    in_write.write(
      "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"rt_echo\",\"arguments\":{\"tags\":[\"big\"],\"pad_len\":80000}}}\n",
    )
    in_write.write(
      "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"rt_echo\",\"arguments\":{\"tags\":[\"delayed\"],\"delay_ms\":500}}}\n",
    )
    @async.sleep(30)

    // 2. Emit a frame error (triggers stderr diagnostic on the undrained @aio.pipe())
    //    and burst 15 overload pings (> queue_cap=12) while stdout is stalled.
    in_write.write(b"\xff\xfe\n")
    for i = 100; i < 115; i = i + 1 {
      in_write.write("{\"jsonrpc\":\"2.0\",\"id\":\{i},\"method\":\"ping\"}\n")
    }
    in_write.close()

    // Session must fail fast with StdioOutputBackpressure and cancel id=2 BEFORE it finishes.
    assert_true(
      @async.with_timeout_opt(300, () => env.cancel_ch.get()) is Some(_),
    )
    assert_true(@async.with_timeout_opt(300, () => srv_task.wait()) is Some(_))
    out_read.close()
    err_read.close()
  })

  assert_true(got_backpressure)
  assert_eq(env.calls, 1)
}

///|
async test "NativeHttpServer::bind_with exposes bound ephemeral port to builder and enforces startup verify" {
  let seen_port : Ref[Int32] = { val: 0, }
  let server = NativeHttpServer::bind_with(addr="127.0.0.1:0", bound_addr => {
    seen_port.val = bound_addr.port()
    let (router, _) = build_runtime_test_stack()
    (router, RtEnv::new())
  })
  defer server.close()
  assert_true(seen_port.val > 0)
  assert_eq(seen_port.val, server.port())

  let mut failed_verify = false
  let _ = NativeHttpServer::bind_with(addr="127.0.0.1:0", _ => {
    let broken_app : @wb.App[RtEnv] = @wb.App::new()
    let broken_router = @wb.Router::new(broken_app)
    let raw = @wb.RawRoute::new(
      Get,
      "/dup",
      reason="intentional collision for startup verify test",
      access=Public,
      handler=(_, _, _, _) => @wb.HttpResponse::text(200, "text/plain", "a"),
    )
    broken_router.raw_route(raw)
    broken_router.raw_route(raw)
    (broken_router, RtEnv::new())
  }) catch {
    StartupVerifyFailed(issues) => {
      assert_true(issues.length() > 0)
      failed_verify = true
      server
    }
    err => raise err
  }
  assert_true(failed_verify)
}
