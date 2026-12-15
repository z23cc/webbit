///|
fn m20_add_route(
  router : @wb.Router[Unit],
  path : String,
  handler : async () -> @wb.HttpResponse,
  verb~ : @wb.HttpMethod = Get,
) -> Unit {
  router.raw_route(
    @wb.RawRoute::new(
      verb,
      path,
      reason="M20 native HTTP wire regression",
      access=Public,
      handler=(_, _, _, _) => handler(),
    ),
  )
}

///|
async fn m20_serve(
  router : @wb.Router[Unit],
  config : HttpServerConfig,
  run : async (NativeHttpServer[Unit], @async.Task[Unit]) -> Unit,
) -> Unit {
  assert_true(router.verify(strict=true).is_empty())
  let server = NativeHttpServer::bind(router, (), addr="127.0.0.1:0", config~)
  defer server.close()
  @async.with_timeout(3_000, () => {
    @async.with_task_group(group => {
      let serving = group.spawn(() => server.serve())
      run(server, serving)
      server.close()
      serving.wait()
    })
  })
}

///|
async fn m20_read_wire(tcp : @socket.Tcp, until? : String) -> String {
  let wire = StringBuilder()
  while tcp.read_some(max_len=4096) is Some(chunk) {
    wire.write_string(@utf8.decode_lossy(chunk))
    if until is Some(marker) && wire.to_string().contains(marker) {
      break
    }
  }
  wire.to_string()
}

///|
test "M20 HTTP time budgets default to 30s and normalize nonpositive values" {
  let defaults = HttpServerConfig::new()
  assert_eq(defaults.handler_timeout_ms, 30_000)
  assert_eq(defaults.write_timeout_ms, 30_000)
  assert_eq(defaults.shutdown_grace_ms, 30_000)

  let normalized = HttpServerConfig::new(
    handler_timeout_ms=0,
    write_timeout_ms=-1,
    shutdown_grace_ms=0,
  )
  assert_eq(normalized.handler_timeout_ms, 1_000)
  assert_eq(normalized.write_timeout_ms, 1_000)
  assert_eq(normalized.shutdown_grace_ms, 1_000)
}

///|
async test "M20 handler timeout cancels the handler, sends a non-retryable 504 and disconnects" {
  let router = @wb.Router::new(@wb.App::new())
  let exited = Ref(false)
  let release : @async.Queue[Unit] = @async.Queue(kind=Unbounded)
  m20_add_route(router, "/hang", () => {
    defer {
      exited.val = true
    }
    release.get()
    @wb.HttpResponse::empty(200)
  })
  m20_serve(router, HttpServerConfig::new(handler_timeout_ms=150), (server, _) => {
    let wire = raw_tcp_exchange(
      server.port(),
      "GET /hang HTTP/1.1\r\nHost: localhost\r\n\r\n",
    )
    guard wire.split_once("\r\n\r\n") is Some((headers, body)) else {
      fail("expected a complete HTTP timeout response")
    }
    assert_true(headers.has_prefix("HTTP/1.1 504 "))
    let header_lines = headers.to_owned().to_lower() + "\r\n"
    assert_true(header_lines.contains("\r\nconnection: close\r\n"))
    guard @json.parse(body.to_owned()) is Object(problem) else {
      fail("expected JSON problem from handler timeout")
    }
    assert_eq(problem.get("code"), Some(Json::string("http.handler_timeout")))
    assert_eq(problem.get("retryable"), Some(Json::boolean(false)))
    // A safe method cannot have mutated anything, so keep its retry unblocked.
    assert_eq(problem.get("write_outcome"), Some(Json::string("known")))
    assert_true(exited.val)
  })
}

///|
async test "M20 a handler timeout on an unsafe method reports an unknown write outcome" {
  let router = @wb.Router::new(@wb.App::new())
  let release : @async.Queue[Unit] = @async.Queue(kind=Unbounded)
  m20_add_route(
    router,
    "/deduct",
    () => {
      release.get()
      @wb.HttpResponse::empty(200)
    },
    verb=Post,
  )
  m20_serve(router, HttpServerConfig::new(handler_timeout_ms=150), (server, _) => {
    let wire = raw_tcp_exchange(
      server.port(),
      "POST /deduct HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\n\r\n",
    )
    guard wire.split_once("\r\n\r\n") is Some((headers, body)) else {
      fail("expected a complete HTTP timeout response")
    }
    assert_true(headers.has_prefix("HTTP/1.1 504 "))
    guard @json.parse(body.to_owned()) is Object(problem) else {
      fail("expected JSON problem from handler timeout")
    }
    assert_eq(problem.get("code"), Some(Json::string("http.handler_timeout")))
    assert_eq(problem.get("write_outcome"), Some(Json::string("unknown")))
    guard @wb.Fault::from_json(Json::object(problem)) is Some(fault) else {
      fail("the timeout problem should decode to a Fault")
    }
    assert_eq(fault.write_outcome, Unknown)
  })
}

///|
test "a legacy handler timeout without the marker still decodes as an unknown write" {
  guard @wb.Fault::from_json({ "code": "http.handler_timeout", "status": 504 })
    is Some(fault) else {
    fail("a legacy timeout problem should decode")
  }
  assert_eq(fault.write_outcome, Unknown)
}

///|
async test "M20 a healthy SSE stream survives several write timeout intervals" {
  let router = @wb.Router::new(@wb.App::new())
  m20_add_route(router, "/events", () => {
    @wb.HttpResponse::sse(sink => {
      sink.write(b"data: first\n\n")
      @async.sleep(250)
      sink.write(b"data: second\n\n")
      @async.sleep(250)
      sink.write(b"data: third\n\n")
    })
  })
  m20_serve(router, HttpServerConfig::new(write_timeout_ms=200), (server, _) => {
    let wire = raw_tcp_exchange(
      server.port(),
      "GET /events HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
    )
    assert_true(wire.has_prefix("HTTP/1.1 200 "))
    assert_true(wire.contains("data: first\n\n"))
    assert_true(wire.contains("data: second\n\n"))
    assert_true(wire.contains("data: third\n\n"))
    assert_true(wire.has_suffix("0\r\n\r\n"))
  })
}

///|
async test "M20 write timeout frees the only connection slot while the large response is unread" {
  let router = @wb.Router::new(@wb.App::new())
  let entered : @async.Queue[Unit] = @async.Queue(kind=Unbounded)
  let payload = Bytes::make(32 * 1024 * 1024, b'x')
  m20_add_route(router, "/large", () => {
    entered.put(())
    @wb.HttpResponse::bytes(200, "application/octet-stream", payload)
  })
  m20_add_route(router, "/health", () => {
    @wb.HttpResponse::text(200, "text/plain", "healthy")
  })
  let config = HttpServerConfig::new(
    max_connections=Some(1),
    write_timeout_ms=250,
  )
  m20_serve(router, config, (server, _) => {
    let blocked = @socket.Tcp::connect(server.addr())
    defer blocked.close()
    blocked.write(b"GET /large HTTP/1.1\r\nHost: localhost\r\n\r\n")
    entered.get()
    // Keep the blocked peer open and unread while the second request runs.
    let wire = raw_tcp_exchange(
      server.port(),
      "GET /health HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
    )
    assert_true(wire.has_prefix("HTTP/1.1 200 "))
    assert_true(wire.has_suffix("\r\n\r\nhealthy"))
  })
}

///|
async test "M20 close stops accepting, drains an in-flight stream and skips the pipelined request" {
  let router = @wb.Router::new(@wb.App::new())
  let release : @async.Queue[Unit] = @async.Queue(kind=Unbounded)
  let next_calls = Ref(0)
  m20_add_route(router, "/stream", () => {
    @wb.HttpResponse::sse(sink => {
      sink.write(b"data: started\n\n")
      release.get()
      sink.write(b"data: drained\n\n")
    })
  })
  m20_add_route(router, "/next", () => {
    next_calls.val += 1
    @wb.HttpResponse::empty(200)
  })
  m20_serve(router, HttpServerConfig::new(shutdown_grace_ms=1_500), (
    server,
    serving,
  ) => {
    let addr = server.addr()
    let client = @socket.Tcp::connect(addr)
    defer client.close()
    client.write(
      b"GET /stream HTTP/1.1\r\nHost: localhost\r\n\r\nGET /next HTTP/1.1\r\nHost: localhost\r\n\r\n",
    )
    let first = m20_read_wire(client, until="data: started\n\n")
    assert_true(first.has_prefix("HTTP/1.1 200 "))
    assert_true(first.contains("data: started\n\n"))
    server.close()
    let refused = try {
      let connection = @socket.Tcp::connect(addr)
      connection.close()
      false
    } catch {
      _ => true
    }
    assert_true(refused)
    release.put(())
    let rest = m20_read_wire(client)
    assert_true(rest.contains("data: drained\n\n"))
    assert_true(rest.has_suffix("0\r\n\r\n"))
    serving.wait()
    assert_eq(next_calls.val, 0)
  })
}

///|
async test "M20 shutdown grace cancels SSE and a hung handler despite repeated close calls" {
  let router = @wb.Router::new(@wb.App::new())
  let entered : @async.Queue[Unit] = @async.Queue(kind=Unbounded)
  let release : @async.Queue[Unit] = @async.Queue(kind=Unbounded)
  let sse_exited = Ref(false)
  let handler_exited = Ref(false)
  m20_add_route(router, "/events", () => {
    @wb.HttpResponse::sse(sink => {
      defer {
        sse_exited.val = true
      }
      sink.write(b"data: live\n\n")
      release.get()
    })
  })
  m20_add_route(router, "/hang", () => {
    defer {
      handler_exited.val = true
    }
    entered.put(())
    release.get()
    @wb.HttpResponse::empty(200)
  })
  m20_serve(router, HttpServerConfig::new(shutdown_grace_ms=300), (
    server,
    serving,
  ) => {
    let events = @socket.Tcp::connect(server.addr())
    defer events.close()
    events.write(b"GET /events HTTP/1.1\r\nHost: localhost\r\n\r\n")
    assert_true(
      m20_read_wire(events, until="data: live\n\n").contains("data: live\n\n"),
    )
    let hanging = @socket.Tcp::connect(server.addr())
    defer hanging.close()
    hanging.write(b"GET /hang HTTP/1.1\r\nHost: localhost\r\n\r\n")
    entered.get()

    server.close()
    @async.with_task_group(group => {
      group.spawn_bg(no_wait=true, () => {
        for ;; {
          @async.sleep(25)
          server.close()
        }
      })
      serving.wait()
    })
    assert_true(sse_exited.val)
    assert_true(handler_exited.val)
    ignore(m20_read_wire(events))
    ignore(m20_read_wire(hanging))
  })
}

///|
async test "M20 shutdown grace cancels an incomplete body before its body read timeout" {
  let router = @wb.Router::new(@wb.App::new())
  let calls = Ref(0)
  m20_add_route(router, "/upload", verb=Post, () => {
    calls.val += 1
    @wb.HttpResponse::empty(200)
  })
  let config = HttpServerConfig::new(
    shutdown_grace_ms=200,
    body_timeout_ms=10_000,
  )
  m20_serve(router, config, (server, serving) => {
    let client = @socket.Tcp::connect(server.addr())
    defer client.close()
    client.write(
      b"POST /upload HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\nExpect: 100-continue\r\n\r\na",
    )
    let interim = m20_read_wire(client, until="\r\n\r\n")
    assert_eq(interim, "HTTP/1.1 100 Continue\r\n\r\n")
    server.close()
    serving.wait()
    assert_eq(client.read_some(), None)
    assert_eq(calls.val, 0)
  })
}

///|
async test "M20 shutdown closes buffered partial next requests without dispatching them" {
  let router = @wb.Router::new(@wb.App::new())
  let calls = Ref(0)
  m20_add_route(router, "/ready", () => {
    calls.val += 1
    @wb.HttpResponse::text(200, "text/plain", "ready")
  })
  let config = HttpServerConfig::new(
    shutdown_grace_ms=200,
    header_timeout_ms=10_000,
  )
  m20_serve(router, config, (server, serving) => {
    let incomplete = @socket.Tcp::connect(server.addr())
    defer incomplete.close()
    let finishing = @socket.Tcp::connect(server.addr())
    defer finishing.close()
    for client in [incomplete, finishing] {
      client.write(
        b"GET /ready HTTP/1.1\r\nHost: localhost\r\n\r\nGET /ready HTTP/1.1\r\nHost:",
      )
      let first = m20_read_wire(client, until="\r\n\r\nready")
      assert_true(first.has_prefix("HTTP/1.1 200 "))
      assert_true(first.has_suffix("\r\n\r\nready"))
    }
    // Give the keep-alive parsers a turn to consume the partial pipelined heads.
    @async.sleep(25)
    server.close()
    // The peer may already have closed by the time this final fragment arrives.
    finishing.write(b" localhost\r\n\r\n") catch {
      _ => ()
    }
    serving.wait()
    assert_eq(incomplete.read_some(), None)
    assert_eq(calls.val, 2)
  })
}

///|
async test "M20 handler deadline counts synchronous work before the first suspension" {
  let router = @wb.Router::new(@wb.App::new())
  let completed = Ref(false)
  m20_add_route(router, "/budget", () => {
    let started = @async.now()
    while @async.now() - started < 60L {
      ()
    }
    @async.sleep(270)
    completed.val = true
    @wb.HttpResponse::empty(200)
  })
  m20_serve(router, HttpServerConfig::new(handler_timeout_ms=300), (server, _) => {
    let wire = raw_tcp_exchange(
      server.port(),
      "GET /budget HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
    )
    guard wire.has_prefix("HTTP/1.1 504 ") else {
      fail("expected 504 after both synchronous and suspended work: \{wire}")
    }
    assert_false(completed.val)
  })
}

///|
async test "M20 shutdown grace starts at close before the caller next suspends" {
  let router = @wb.Router::new(@wb.App::new())
  let entered : @async.Queue[Unit] = @async.Queue(kind=Unbounded)
  let release : @async.Queue[Unit] = @async.Queue(kind=Unbounded)
  let exited_at : Ref[Int64?] = Ref(None)
  let completed = Ref(false)
  m20_add_route(router, "/finish", () => {
    defer {
      exited_at.val = Some(@async.now())
    }
    entered.put(())
    release.get()
    completed.val = true
    @wb.HttpResponse::empty(200)
  })
  let grace_ms = 300
  m20_serve(router, HttpServerConfig::new(shutdown_grace_ms=grace_ms), (
    server,
    serving,
  ) => {
    let client = @socket.Tcp::connect(server.addr())
    defer client.close()
    client.write(b"GET /finish HTTP/1.1\r\nHost: localhost\r\n\r\n")
    entered.get()
    let earliest_deadline = @async.now() + grace_ms.to_int64()
    server.close()
    let latest_deadline = @async.now() + grace_ms.to_int64()
    guard server.shutdown_deadline.val is Some(deadline) else {
      fail("close did not synchronously set a shutdown deadline")
    }
    assert_true(deadline >= earliest_deadline)
    assert_true(deadline <= latest_deadline)

    @async.sleep(20)
    server.close()
    assert_eq(server.shutdown_deadline.val, Some(deadline))

    serving.wait()
    guard exited_at.val is Some(handler_exit) else {
      fail("serving returned before the blocked handler exited")
    }
    assert_true(handler_exit >= deadline)
    assert_false(completed.val)
    let wire = m20_read_wire(client)
    guard !wire.has_prefix("HTTP/1.1 200 ") else {
      fail("request completed beyond the original shutdown grace")
    }
  })
}
