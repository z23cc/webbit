///|
/// Configuration for the native `moonbitlang/async/http` runtime adapter.
pub struct HttpServerConfig {
  max_body_bytes : Int32
  max_connections : Int32?
  read_chunk_bytes : Int32
  dual_stack : Bool?
  reuse_addr : Bool
}

///|
pub fn HttpServerConfig::new(
  max_body_bytes~ : Int32 = 1_048_576,
  max_connections~ : Int32 = 256,
  read_chunk_bytes~ : Int32 = 8192,
  dual_stack? : Bool,
  reuse_addr~ : Bool = true,
) -> HttpServerConfig {
  let body_limit = if max_body_bytes <= 0 { 1 } else { max_body_bytes }
  let chunk_limit = if read_chunk_bytes <= 0 { 1024 } else { read_chunk_bytes }
  let conn_limit = if max_connections <= 0 {
    None
  } else {
    Some(max_connections)
  }
  {
    max_body_bytes: body_limit,
    max_connections: conn_limit,
    read_chunk_bytes: chunk_limit,
    dual_stack,
    reuse_addr,
  }
}

///|
fn hex_nibble(b : Byte) -> Int32? {
  let c = b.to_int()
  if c >= '0'.to_int() && c <= '9'.to_int() {
    Some(c - '0'.to_int())
  } else if c >= 'a'.to_int() && c <= 'f'.to_int() {
    Some(c - 'a'.to_int() + 10)
  } else if c >= 'A'.to_int() && c <= 'F'.to_int() {
    Some(c - 'A'.to_int() + 10)
  } else {
    None
  }
}

///|
fn decode_query_component(raw : String) -> Result[String, String] {
  let src = @utf8.encode(raw)
  let out : Array[Byte] = []
  let mut i = 0
  while i < src.length() {
    let b = src[i]
    if b == b'+' {
      out.push(b' ')
      i += 1
    } else if b == b'%' {
      if i + 2 >= src.length() {
        return Err("truncated percent-escape in query string")
      }
      match (hex_nibble(src[i + 1]), hex_nibble(src[i + 2])) {
        (Some(hi), Some(lo)) => {
          out.push(((hi << 4) | lo).to_byte())
          i += 3
        }
        _ => return Err("invalid percent-escape in query string")
      }
    } else {
      out.push(b)
      i += 1
    }
  }
  let bytes = Bytes::from_array(out)
  let decoded = try @utf8.decode(bytes) catch {
    _ => return Err("invalid UTF-8 sequence in query string")
  } noraise {
    s => s
  }
  Ok(decoded)
}

///|
/// Split a raw HTTP request target into `(raw_path, decoded_query_pairs)`,
/// preserving `raw_path` untouched for `Router` segment decoding and keeping
/// repeated query parameter keys in wire order.
fn split_request_target(
  raw_target : String,
) -> Result[(String, Array[(String, String)]), @wb.Fault] {
  let no_frag = match raw_target.find("#") {
    Some(idx) => raw_target[0:idx].to_owned()
    None => raw_target
  }
  let (raw_path, raw_query) = match no_frag.find("?") {
    Some(qidx) =>
      (no_frag[0:qidx].to_owned(), Some(no_frag[qidx + 1:].to_owned()))
    None => (no_frag, None)
  }
  let pairs : Array[(String, String)] = []
  if raw_query is Some(qs) && qs != "" {
    for part_view in qs.split("&") {
      let part = part_view.to_owned()
      if part == "" {
        continue
      }
      let (raw_k, raw_v) = match part.find("=") {
        Some(eidx) => (part[0:eidx].to_owned(), part[eidx + 1:].to_owned())
        None => (part, "")
      }
      let k = match decode_query_component(raw_k) {
        Ok(s) => s
        Err(msg) =>
          return Err(
            @wb.Fault::validation(
              [
                {
                  pointer: "/query",
                  code: "query.invalid_encoding",
                  message: msg,
                },
              ],
              code="query.invalid_encoding",
              message=msg,
            ),
          )
      }
      let v = match decode_query_component(raw_v) {
        Ok(s) => s
        Err(msg) =>
          return Err(
            @wb.Fault::validation(
              [
                {
                  pointer: "/query/\{k}",
                  code: "query.invalid_encoding",
                  message: msg,
                },
              ],
              code="query.invalid_encoding",
              message=msg,
            ),
          )
      }
      pairs.push((k, v))
    }
  }
  Ok((raw_path, pairs))
}

///|
fn map_request_method(meth : @ahttp.RequestMethod) -> @wb.HttpMethod? {
  match meth {
    Get => Some(Get)
    Post => Some(Post)
    Put => Some(Put)
    Patch => Some(Patch)
    Delete => Some(Delete)
    Head => Some(Head)
    Options => Some(Options)
    Connect | Trace => None
  }
}

///|
fn status_reason_phrase(code : Int32) -> String {
  match code {
    200 => "OK"
    201 => "Created"
    202 => "Accepted"
    204 => "No Content"
    304 => "Not Modified"
    400 => "Bad Request"
    401 => "Unauthorized"
    403 => "Forbidden"
    404 => "Not Found"
    405 => "Method Not Allowed"
    409 => "Conflict"
    413 => "Payload Too Large"
    415 => "Unsupported Media Type"
    422 => "Unprocessable Content"
    429 => "Too Many Requests"
    500 => "Internal Server Error"
    501 => "Not Implemented"
    503 => "Service Unavailable"
    _ => if code >= 200 && code < 300 { "OK" } else { "Error" }
  }
}

///|
async fn read_bounded_body(
  reader : &@aio.Reader,
  max_body_bytes : Int32,
  chunk_bytes : Int32,
) -> Result[Bytes, Unit] {
  let acc : Array[Byte] = []
  for ;; {
    let remaining = max_body_bytes - acc.length()
    // Read one extra byte past the limit so we detect overflow without buffering unboundedly.
    let to_read = if remaining >= chunk_bytes {
      chunk_bytes
    } else {
      remaining + 1
    }
    match reader.read_some(max_len=to_read) {
      None => break
      Some(chunk) => {
        if acc.length() + chunk.length() > max_body_bytes {
          return Err(())
        }
        for b in chunk {
          acc.push(b)
        }
      }
    }
  }
  Ok(Bytes::from_array(acc))
}

///|
priv struct ConnBodySink {
  conn : @ahttp.ServerConnection
  mu : @async.Mutex
  mut started : Bool
}

///|
impl @wb.BodySink for ConnBodySink with fn write(self, chunk) {
  if chunk.length() == 0 {
    return
  }
  self.mu.acquire()
  defer self.mu.release()
  self.started = true
  self.conn.write(chunk)
}

///|
impl @wb.BodySink for ConnBodySink with fn flush(self) {
  self.mu.acquire()
  defer self.mu.release()
  if self.started {
    self.conn.flush()
  }
}

///|
fn build_response_headers(
  headers : Array[(String, String)],
  fixed_content_length : Int32?,
) -> Map[@ahttp.CaseInsensitiveString, String] {
  let out : Map[@ahttp.CaseInsensitiveString, String] = Map([])
  for pair in headers {
    let lower = pair.0.to_lower()
    if lower == "content-length" ||
      lower == "transfer-encoding" ||
      lower == "host" ||
      lower == "user-agent" {
      continue
    }
    let key = @ahttp.CaseInsensitiveString(pair.0)
    match out.get(key) {
      None => out[key] = pair.1
      Some(prev) => out[key] = "\{prev}, \{pair.1}"
    }
  }
  if fixed_content_length is Some(len) {
    out[@ahttp.CaseInsensitiveString("Content-Length")] = len.to_string()
  }
  out
}

///|
async fn write_problem_json(
  conn : @ahttp.ServerConnection,
  status : Int32,
  code : String,
  message : String,
  hint : String,
  req_meth : @ahttp.RequestMethod,
) -> Unit {
  let payload = Json::object(
    Map([
      ("type", Json::string("urn:webbit:fault:\{code}")),
      ("title", Json::string(code)),
      ("status", Json::number(status.to_double())),
      ("detail", Json::string(message)),
      ("code", Json::string(code)),
      ("message", Json::string(message)),
      ("retryable", Json::boolean(false)),
      ("hint", Json::string(hint)),
    ]),
  )
  let bytes = @utf8.encode(payload.stringify())
  let fixed_len = if req_meth == Head || status == 204 || status == 304 {
    None
  } else {
    Some(bytes.length())
  }
  let extra_headers = build_response_headers(
    [("content-type", "application/problem+json; charset=utf-8")],
    fixed_len,
  )
  conn.send_response(status, status_reason_phrase(status), extra_headers~)
  if fixed_len is Some(_) {
    conn.write(bytes)
  }
  conn.end_response()
}

///|
async fn write_webbit_response(
  conn : @ahttp.ServerConnection,
  req_meth : @ahttp.RequestMethod,
  resp : @wb.HttpResponse,
) -> Unit {
  let reason = status_reason_phrase(resp.status)
  let bodyless = req_meth == Head || resp.status == 204 || resp.status == 304
  match resp.body {
    Empty => {
      let fixed_len = if bodyless { None } else { Some(0) }
      let extra_headers = build_response_headers(resp.headers, fixed_len)
      conn.send_response(resp.status, reason, extra_headers~)
      conn.end_response()
    }
    Text(s) => {
      let bytes = @utf8.encode(s)
      let fixed_len = if bodyless { None } else { Some(bytes.length()) }
      let extra_headers = build_response_headers(resp.headers, fixed_len)
      conn.send_response(resp.status, reason, extra_headers~)
      if !bodyless && bytes.length() > 0 {
        conn.write(bytes)
      }
      conn.end_response()
    }
    Bytes(bytes) => {
      let fixed_len = if bodyless { None } else { Some(bytes.length()) }
      let extra_headers = build_response_headers(resp.headers, fixed_len)
      conn.send_response(resp.status, reason, extra_headers~)
      if !bodyless && bytes.length() > 0 {
        conn.write(bytes)
      }
      conn.end_response()
    }
    Stream(producer) => {
      let extra_headers = build_response_headers(resp.headers, None)
      conn.send_response(resp.status, reason, extra_headers~)
      if bodyless {
        conn.end_response()
        return
      }
      let sink : ConnBodySink = { conn, mu: @async.Mutex(), started: false, }
      errdefer conn.close()
      producer(sink as &@wb.BodySink)
      conn.end_response()
    }
  }
}

///|
/// Bound native HTTP/1.1 server wrapping `moonbitlang/async/http.Server` and a
/// Sans-IO `webbit` `Router`. Use `NativeHttpServer::bind` with `"127.0.0.1:0"`
/// when you need to inspect the ephemeral `port()` before calling `serve()`.
pub struct NativeHttpServer[Env] {
  router : @wb.Router[Env]
  env : Env
  config : HttpServerConfig
  priv server : @ahttp.Server
}

///|
pub async fn[Env] NativeHttpServer::bind(
  router : @wb.Router[Env],
  env : Env,
  addr~ : String = "127.0.0.1:8080",
  config~ : HttpServerConfig = HttpServerConfig::new(),
) -> NativeHttpServer[Env] {
  let parsed_addr = @socket.Addr::parse(addr)
  let server = @ahttp.Server(
    parsed_addr,
    dual_stack?=config.dual_stack,
    reuse_addr=config.reuse_addr,
  )
  { router, env, config, server, }
}

///|
pub fn[Env] NativeHttpServer::addr(
  self : NativeHttpServer[Env],
) -> @socket.Addr {
  self.server.addr
}

///|
pub fn[Env] NativeHttpServer::port(self : NativeHttpServer[Env]) -> Int32 {
  self.server.addr.port()
}

///|
pub fn[Env] NativeHttpServer::close(self : NativeHttpServer[Env]) -> Unit {
  self.server.close()
}

///|
/// Run the accept/request loop until cancelled. Closes the listening socket
/// automatically on cancellation or error.
pub async fn[Env] NativeHttpServer::serve(self : NativeHttpServer[Env]) -> Unit {
  self.server.run_forever(
    allow_failure=true,
    max_connections?=self.config.max_connections,
    (req, body_reader, conn) => {
      let verb = match map_request_method(req.meth) {
        Some(v) => v
        None => {
          write_problem_json(
            conn,
            501,
            "http.method_not_implemented",
            "HTTP method is not supported by webbit",
            "Use standard HTTP methods (GET, POST, PUT, PATCH, DELETE, HEAD, OPTIONS).",
            req.meth,
          )
          return
        }
      }
      let (raw_path, query) = match split_request_target(req.path) {
        Ok(pair) => pair
        Err(fault) => {
          let resp = @wb.HttpResponse::problem(fault)
          write_webbit_response(conn, req.meth, resp)
          return
        }
      }
      let body = match
        read_bounded_body(
          body_reader,
          self.config.max_body_bytes,
          self.config.read_chunk_bytes,
        ) {
        Ok(b) => b
        Err(_) => {
          write_problem_json(
            conn,
            413,
            "http.payload_too_large",
            "request body exceeded max_body_bytes (\{self.config.max_body_bytes})",
            "Reduce request body size below the server limit.",
            req.meth,
          )
          // Close the connection so unread overflow bytes cannot desync keep-alive.
          conn.close()
          return
        }
      }
      let headers : Array[(String, String)] = []
      for k, v in req.headers {
        headers.push((k.0.to_lower(), v))
      }
      let wb_req = @wb.HttpRequest::new(verb, raw_path, query~, headers~, body~)
      let wb_resp = self.router.handle(self.env, wb_req)
      write_webbit_response(conn, req.meth, wb_resp)
    },
  )
}

///|
/// Bind and serve a `webbit` `Router` over native TCP HTTP/1.1 until cancelled.
pub async fn[Env] serve_http(
  router : @wb.Router[Env],
  env : Env,
  addr~ : String = "127.0.0.1:8080",
  config~ : HttpServerConfig = HttpServerConfig::new(),
) -> Unit {
  let bound = NativeHttpServer::bind(router, env, addr~, config~)
  bound.serve()
}

///|
/// Run an SSE stream producer alongside a periodic keep-alive heartbeat task
/// sharing a serialized `BodySink`. Any write/flush failure (such as a client
/// TCP disconnect) cancels both tasks promptly so `defer` cleanup runs.
pub async fn run_sse_with_heartbeat(
  sink : &@wb.BodySink,
  heartbeat_ms~ : Int32 = 15_000,
  run : async (&@wb.BodySink) -> Unit,
) -> Unit {
  let interval = if heartbeat_ms <= 0 { 15_000 } else { heartbeat_ms }
  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      for ;; {
        @async.sleep(interval)
        sink.write(@wb.sse_heartbeat())
        sink.flush()
      }
    })
    run(sink)
  })
}
