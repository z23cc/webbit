///|
/// Errors raised by native runtime startup and streaming lifecycle hooks.
#derive(Debug, Eq)
pub suberror RuntimeError {
  StartupVerifyFailed(Array[@wb.VerifyIssue])
  SseStreamClosed
  StdioOutputBackpressure(queue_cap~ : Int32)
}

///|
/// Configuration for the native HTTP/1.1 server runtime.
/// Pass `max_connections=None` explicitly for unlimited concurrent connections.
pub struct HttpServerConfig {
  max_body_bytes : Int32
  max_header_bytes : Int32
  max_headers : Int32
  max_connections : Int32?
  header_timeout_ms : Int32
  body_timeout_ms : Int32
  handler_timeout_ms : Int32
  write_timeout_ms : Int32
  shutdown_grace_ms : Int32
  read_chunk_bytes : Int32
  dual_stack : Bool?
  reuse_addr : Bool
  observer : &RuntimeObserver?
}

///|
fn positive_timeout(ms : Int32) -> Int32 {
  if ms > 0 {
    ms
  } else {
    1_000
  }
}

///|
/// Timeouts are in milliseconds. The write budget applies per socket write,
/// so an SSE producer can wait between events without consuming its budget.
pub fn HttpServerConfig::new(
  max_body_bytes~ : Int32 = 1_048_576,
  max_header_bytes~ : Int32 = 16_384,
  max_headers~ : Int32 = 100,
  max_connections~ : Int32? = Some(256),
  header_timeout_ms~ : Int32 = 15_000,
  body_timeout_ms~ : Int32 = 30_000,
  handler_timeout_ms~ : Int32 = 30_000,
  write_timeout_ms~ : Int32 = 30_000,
  shutdown_grace_ms~ : Int32 = 30_000,
  read_chunk_bytes~ : Int32 = 8192,
  dual_stack? : Bool,
  reuse_addr~ : Bool = true,
  observer? : &RuntimeObserver,
) -> HttpServerConfig {
  let body_limit = if max_body_bytes <= 0 { 1 } else { max_body_bytes }
  let hdr_bytes = if max_header_bytes <= 0 { 1024 } else { max_header_bytes }
  let hdr_count = if max_headers <= 0 { 16 } else { max_headers }
  let conn_limit = match max_connections {
    Some(n) => Some(if n <= 0 { 1 } else { n })
    None => None
  }
  let chunk_limit = if read_chunk_bytes <= 0 { 1024 } else { read_chunk_bytes }
  {
    max_body_bytes: body_limit,
    max_header_bytes: hdr_bytes,
    max_headers: hdr_count,
    max_connections: conn_limit,
    header_timeout_ms: positive_timeout(header_timeout_ms),
    body_timeout_ms: positive_timeout(body_timeout_ms),
    handler_timeout_ms: positive_timeout(handler_timeout_ms),
    write_timeout_ms: positive_timeout(write_timeout_ms),
    shutdown_grace_ms: positive_timeout(shutdown_grace_ms),
    read_chunk_bytes: chunk_limit,
    dual_stack,
    reuse_addr,
    observer,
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
fn encode_hex_int(n : Int32) -> String {
  if n <= 0 {
    "0"
  } else {
    n.to_string(radix=16)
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
fn normalize_origin_form(raw_target : String) -> Result[String, String] {
  if raw_target.has_prefix("/") {
    return Ok(raw_target)
  }
  let after_scheme = if raw_target.has_prefix("http://") {
    Some(raw_target[7:].to_owned())
  } else if raw_target.has_prefix("https://") {
    Some(raw_target[8:].to_owned())
  } else {
    None
  }
  match after_scheme {
    Some(rest) => {
      let slash = rest.find("/")
      let query = rest.find("?")
      let frag = rest.find("#")
      let mut auth_end = rest.length()
      if slash is Some(i) && i < auth_end {
        auth_end = i
      }
      if query is Some(i) && i < auth_end {
        auth_end = i
      }
      if frag is Some(i) && i < auth_end {
        auth_end = i
      }
      if auth_end == 0 {
        return Err("absolute-form request target missing authority")
      }
      if slash is Some(si) && si == auth_end {
        Ok(rest[si:].to_owned())
      } else if query is Some(qi) && qi == auth_end {
        Ok("/" + rest[qi:].to_owned())
      } else {
        Ok("/")
      }
    }
    None => Err("request target must be origin-form or http(s) absolute-form")
  }
}

///|
/// Split an HTTP/1.1 request target into `(raw_path, decoded_query_pairs)`,
/// normalizing absolute-form URIs to origin-form, preserving `raw_path`
/// untouched for `Router` segment decoding, and keeping repeated query keys.
fn split_request_target(
  raw_target : String,
) -> Result[(String, Array[(String, String)]), @wb.Fault] {
  let normalized = match normalize_origin_form(raw_target) {
    Ok(s) => s
    Err(msg) =>
      return Err(
        @wb.Fault::validation(
          [{ pointer: "/path", code: "http.invalid_target", message: msg, }],
          code="http.invalid_target",
          message=msg,
        ),
      )
  }
  let no_frag = match normalized.find("#") {
    Some(idx) => normalized[0:idx].to_owned()
    None => normalized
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
fn is_http_token_char(c : Char) -> Bool {
  let n = c.to_int()
  (n >= 'A'.to_int() && n <= 'Z'.to_int()) ||
  (n >= 'a'.to_int() && n <= 'z'.to_int()) ||
  (n >= '0'.to_int() && n <= '9'.to_int()) ||
  c == '!' ||
  c == '#' ||
  c == '$' ||
  c == '%' ||
  c == '&' ||
  c == '\'' ||
  c == '*' ||
  c == '+' ||
  c == '-' ||
  c == '.' ||
  c == '^' ||
  c == '_' ||
  c == '`' ||
  c == '|' ||
  c == '~'
}

///|
fn is_valid_http_token(s : String) -> Bool {
  if s.length() == 0 {
    return false
  }
  for c in s {
    if !is_http_token_char(c) {
      return false
    }
  }
  true
}

///|
fn has_illegal_header_ctl(s : String) -> Bool {
  for c in s {
    let n = c.to_int()
    if (n < 0x20 && n != 0x09) || n == 0x7F {
      return true
    }
  }
  false
}

///|
fn sanitize_header_value(s : String) -> String {
  let buf = StringBuilder()
  for c in s {
    if c != '\r' && c != '\n' {
      buf.write_char(c)
    }
  }
  buf.to_string()
}

///|
fn parse_http_method(raw : String) -> Result[@wb.HttpMethod?, Unit] {
  match raw {
    "GET" => Ok(Some(Get))
    "HEAD" => Ok(Some(Head))
    "POST" => Ok(Some(Post))
    "PUT" => Ok(Some(Put))
    "PATCH" => Ok(Some(Patch))
    "DELETE" => Ok(Some(Delete))
    "OPTIONS" => Ok(Some(Options))
    other => if is_valid_http_token(other) { Ok(None) } else { Err(()) }
  }
}

///|
fn parse_non_negative_decimal_int64(raw : String) -> Int64? {
  let s = raw.trim().to_owned()
  if s.length() == 0 {
    return None
  }
  let mut acc = 0L
  for c in s {
    let n = c.to_int()
    if n < '0'.to_int() || n > '9'.to_int() {
      return None
    }
    let digit = (n - '0'.to_int()).to_int64()
    if acc > (9_223_372_036_854_775_807L - digit) / 10L {
      return None
    }
    acc = acc * 10L + digit
  }
  Some(acc)
}

///|
fn parse_hex_int32(raw : String) -> Int32? {
  let s = raw.trim().to_owned()
  if s.length() == 0 {
    return None
  }
  let bytes = @utf8.encode(s)
  let mut acc = 0L
  for b in bytes {
    match hex_nibble(b) {
      Some(d) => {
        acc = (acc << 4) | d.to_int64()
        if acc > 2_147_483_647L {
          return None
        }
      }
      None => return None
    }
  }
  Some(acc.to_int())
}

///|
fn status_reason_phrase(code : Int32) -> String {
  match code {
    100 => "Continue"
    200 => "OK"
    201 => "Created"
    202 => "Accepted"
    204 => "No Content"
    301 => "Moved Permanently"
    302 => "Found"
    304 => "Not Modified"
    307 => "Temporary Redirect"
    308 => "Permanent Redirect"
    400 => "Bad Request"
    401 => "Unauthorized"
    403 => "Forbidden"
    404 => "Not Found"
    405 => "Method Not Allowed"
    408 => "Request Timeout"
    409 => "Conflict"
    413 => "Payload Too Large"
    415 => "Unsupported Media Type"
    417 => "Expectation Failed"
    422 => "Unprocessable Content"
    429 => "Too Many Requests"
    431 => "Request Header Fields Too Large"
    500 => "Internal Server Error"
    501 => "Not Implemented"
    503 => "Service Unavailable"
    504 => "Gateway Timeout"
    505 => "HTTP Version Not Supported"
    _ => if code >= 200 && code < 300 { "OK" } else { "Error" }
  }
}

///|
priv struct ConnReader {
  tcp : @socket.Tcp
  chunk_bytes : Int32
  buf : Array[Byte]
  mut pos : Int32
}

///|
fn ConnReader::new(tcp : @socket.Tcp, chunk_bytes : Int32) -> ConnReader {
  { tcp, chunk_bytes, buf: [], pos: 0, }
}

///|
async fn ConnReader::refill(self : ConnReader) -> Bool {
  self.buf.clear()
  self.pos = 0
  match self.tcp.read_some(max_len=self.chunk_bytes) {
    None => false
    Some(chunk) => {
      if chunk.length() == 0 {
        return false
      }
      for b in chunk {
        self.buf.push(b)
      }
      true
    }
  }
}

///|
priv enum LineRead {
  Line(String, Int32)
  CleanEof
  UnexpectedEof
  TooLarge
  BadFraming
}

///|
async fn ConnReader::read_crlf_line(
  self : ConnReader,
  max_bytes : Int32,
  allow_clean_eof : Bool,
) -> LineRead {
  let line : Array[Byte] = []
  let mut saw_cr = false
  for ;; {
    while self.pos < self.buf.length() {
      let b = self.buf[self.pos]
      self.pos += 1
      if saw_cr {
        if b == b'\n' {
          let bytes = Bytes::from_array(line)
          let text = try @utf8.decode(bytes) catch {
            _ => return BadFraming
          } noraise {
            s => s
          }
          return Line(text, line.length() + 2)
        } else {
          return BadFraming
        }
      }
      if b == b'\r' {
        saw_cr = true
      } else if b == b'\n' {
        return BadFraming
      } else {
        if line.length() >= max_bytes {
          return TooLarge
        }
        line.push(b)
      }
    }
    let got = self.refill()
    if !got {
      if allow_clean_eof && line.length() == 0 && !saw_cr {
        return CleanEof
      }
      return UnexpectedEof
    }
  }
}

///|
async fn ConnReader::read_exact(self : ConnReader, len : Int32) -> Bytes? {
  if len == 0 {
    return Some(b"")
  }
  let out : Array[Byte] = []
  while out.length() < len {
    if self.pos < self.buf.length() {
      let avail = self.buf.length() - self.pos
      let need = len - out.length()
      let take = if avail < need { avail } else { need }
      for i = 0; i < take; i = i + 1 {
        out.push(self.buf[self.pos + i])
      }
      self.pos += take
    } else if !self.refill() {
      return None
    }
  }
  Some(Bytes::from_array(out))
}

///|
priv enum BodyReadError {
  BodyTooLarge
  BodyBadFraming
  BodyUnexpectedEof
}

///|
async fn ConnReader::read_chunked_body(
  self : ConnReader,
  max_body_bytes : Int32,
  max_header_bytes : Int32,
) -> Result[Bytes, BodyReadError] {
  let acc : Array[Byte] = []
  for ;; {
    let size_line = match self.read_crlf_line(1024, false) {
      Line(s, _) => s
      TooLarge | BadFraming => return Err(BodyBadFraming)
      CleanEof | UnexpectedEof => return Err(BodyUnexpectedEof)
    }
    let hex_part = match size_line.find(";") {
      Some(idx) => size_line[0:idx].to_owned()
      None => size_line
    }
    let chunk_size = match parse_hex_int32(hex_part) {
      Some(n) if n >= 0 => n
      _ => return Err(BodyBadFraming)
    }
    if chunk_size == 0 {
      let mut trailer_budget = max_header_bytes
      for ;; {
        match self.read_crlf_line(trailer_budget, false) {
          Line("", _) => return Ok(Bytes::from_array(acc))
          Line(_, consumed) => {
            trailer_budget -= consumed
            if trailer_budget <= 0 {
              return Err(BodyBadFraming)
            }
          }
          TooLarge | BadFraming => return Err(BodyBadFraming)
          CleanEof | UnexpectedEof => return Err(BodyUnexpectedEof)
        }
      }
    }
    // Compare against remaining budget (never `acc.length() + chunk_size`) so
    // an attacker-controlled chunk size near Int32::MAX cannot wrap negative.
    if chunk_size > max_body_bytes - acc.length() {
      return Err(BodyTooLarge)
    }
    let chunk = match self.read_exact(chunk_size) {
      Some(b) => b
      None => return Err(BodyUnexpectedEof)
    }
    for b in chunk {
      acc.push(b)
    }
    match self.read_exact(2) {
      Some(crlf) if crlf == b"\r\n" => ()
      Some(_) => return Err(BodyBadFraming)
      None => return Err(BodyUnexpectedEof)
    }
  }
}

///|
priv enum RequestFraming {
  NoBody
  FixedLength(Int32)
  Chunked
}

///|
priv struct ParsedRequestHead {
  verb : @wb.HttpMethod
  raw_target : String
  is_http11 : Bool
  headers : Array[(String, String)]
  framing : RequestFraming
  should_close : Bool
  expect_continue : Bool
}

///|
priv enum HeadOutcome {
  Parsed(ParsedRequestHead)
  CleanClose
  WireError(Int32, String, String, String)
}

///|
fn header_tokens_contain(
  headers : Array[(String, String)],
  name : String,
  tok : String,
) -> Bool {
  for pair in headers {
    if pair.0 == name {
      for part in pair.1.split(",") {
        if part.to_owned().trim().to_owned().to_lower() == tok {
          return true
        }
      }
    }
  }
  false
}

///|
async fn read_request_head(
  reader : ConnReader,
  config : HttpServerConfig,
) -> HeadOutcome {
  let mut remaining_budget = config.max_header_bytes
  let req_line = match reader.read_crlf_line(remaining_budget, true) {
    CleanEof => return CleanClose
    UnexpectedEof => return CleanClose
    TooLarge =>
      return WireError(
        431,
        "http.header_too_large",
        "request line exceeded max_header_bytes (\{config.max_header_bytes})",
        "Reduce request URI and header size below the server limit.",
      )
    BadFraming =>
      return WireError(
        400, "http.bad_request", "malformed HTTP request line", "Send a valid HTTP/1.1 request line terminated by CRLF.",
      )
    Line(s, consumed) => {
      remaining_budget -= consumed
      s
    }
  }

  let parts : Array[String] = []
  for part in req_line.split(" ") {
    parts.push(part.to_owned())
  }
  if parts.length() != 3 || parts[1] == "" {
    return WireError(
      400, "http.bad_request", "malformed HTTP request line", "Send METHOD SP request-target SP HTTP/1.1.",
    )
  }
  let raw_meth = parts[0]
  let raw_target = parts[1]
  let raw_ver = parts[2]

  let is_http11 = if raw_ver == "HTTP/1.1" {
    true
  } else if raw_ver == "HTTP/1.0" {
    false
  } else if raw_ver.has_prefix("HTTP/") {
    return WireError(
      505,
      "http.version_not_supported",
      "unsupported HTTP version '\{raw_ver}'",
      "Use HTTP/1.1.",
    )
  } else {
    return WireError(
      400, "http.bad_request", "malformed HTTP version token", "Use HTTP/1.1.",
    )
  }

  let verb = match parse_http_method(raw_meth) {
    Ok(Some(v)) => v
    Ok(None) =>
      return WireError(
        501,
        "http.method_not_implemented",
        "HTTP method '\{raw_meth}' is not supported by webbit",
        "Use standard HTTP methods (GET, POST, PUT, PATCH, DELETE, HEAD, OPTIONS).",
      )
    Err(_) =>
      return WireError(
        400, "http.bad_request", "invalid HTTP method token", "Send a valid HTTP method token.",
      )
  }

  let headers : Array[(String, String)] = []
  let mut host_count = 0
  let mut has_te = false
  let te_codings : Array[String] = []
  let cl_values : Array[Int64] = []
  let mut expect_continue = false

  for ;; {
    if remaining_budget <= 0 {
      return WireError(
        431,
        "http.header_too_large",
        "request headers exceeded max_header_bytes (\{config.max_header_bytes})",
        "Reduce request header size below the server limit.",
      )
    }
    let line = match reader.read_crlf_line(remaining_budget, false) {
      Line("", _) => break
      Line(s, consumed) => {
        remaining_budget -= consumed
        s
      }
      TooLarge =>
        return WireError(
          431,
          "http.header_too_large",
          "request headers exceeded max_header_bytes (\{config.max_header_bytes})",
          "Reduce request header size below the server limit.",
        )
      BadFraming =>
        return WireError(
          400, "http.bad_request", "malformed HTTP header line", "Ensure headers are valid UTF-8 lines terminated by CRLF.",
        )
      CleanEof | UnexpectedEof => return CleanClose
    }
    if headers.length() >= config.max_headers {
      return WireError(
        431,
        "http.too_many_headers",
        "request exceeded max_headers (\{config.max_headers})",
        "Reduce the number of request headers.",
      )
    }
    let colon = match line.find(":") {
      Some(idx) => idx
      None =>
        return WireError(
          400, "http.bad_request", "HTTP header line missing ':' separator", "Format every header as Name: Value.",
        )
    }
    let raw_name = line[0:colon].to_owned()
    if !is_valid_http_token(raw_name) {
      return WireError(
        400, "http.bad_request", "invalid HTTP header field name", "Header field names must be valid RFC 9110 tokens without whitespace.",
      )
    }
    let lower = raw_name.to_lower()
    let val = line[colon + 1:].to_owned().trim().to_owned()
    if has_illegal_header_ctl(val) {
      return WireError(
        400, "http.bad_request", "invalid control character in HTTP header field value",
        "Remove NUL and control characters from HTTP headers.",
      )
    }
    headers.push((lower, val))

    if lower == "host" {
      host_count += 1
    } else if lower == "transfer-encoding" {
      has_te = true
      for part in val.split(",") {
        let tok = part.to_owned().trim().to_owned().to_lower()
        if tok != "" {
          te_codings.push(tok)
        }
      }
    } else if lower == "content-length" {
      for part in val.split(",") {
        match parse_non_negative_decimal_int64(part.to_owned()) {
          Some(n) => cl_values.push(n)
          None =>
            return WireError(
              400, "http.invalid_content_length", "invalid Content-Length header value",
              "Provide a valid non-negative integer Content-Length.",
            )
        }
      }
    } else if lower == "expect" {
      if val.to_lower() == "100-continue" {
        expect_continue = true
      } else {
        return WireError(
          417,
          "http.expectation_failed",
          "unsupported Expect header '\{val}'",
          "Only Expect: 100-continue is supported.",
        )
      }
    }
  }

  if is_http11 && host_count != 1 {
    return WireError(
      400, "http.invalid_host", "HTTP/1.1 requests require exactly one Host header",
      "Include a single Host header.",
    )
  }

  // RFC 9112 §6.3: reject Content-Length combined with Transfer-Encoding to prevent smuggling.
  if has_te && cl_values.length() > 0 {
    return WireError(
      400, "http.conflicting_framing", "request must not contain both Transfer-Encoding and Content-Length",
      "Send either Content-Length or Transfer-Encoding: chunked, never both.",
    )
  }

  let framing = if has_te {
    if te_codings.length() == 0 {
      return WireError(
        400, "http.invalid_transfer_encoding", "empty Transfer-Encoding header",
        "Use Transfer-Encoding: chunked or omit Transfer-Encoding.",
      )
    }
    if te_codings.length() != 1 || te_codings[0] != "chunked" {
      return WireError(
        501, "http.transfer_encoding_not_implemented", "only Transfer-Encoding: chunked is supported",
        "Send Transfer-Encoding: chunked or a fixed Content-Length.",
      )
    }
    Chunked
  } else if cl_values.length() > 0 {
    let first = cl_values[0]
    for v in cl_values {
      if v != first {
        return WireError(
          400, "http.conflicting_content_length", "multiple Content-Length headers with differing values",
          "Send a single unambiguous Content-Length header.",
        )
      }
    }
    if first > config.max_body_bytes.to_int64() {
      return WireError(
        413,
        "http.payload_too_large",
        "request body exceeded max_body_bytes (\{config.max_body_bytes})",
        "Reduce request body size below the server limit.",
      )
    }
    FixedLength(first.to_int())
  } else {
    NoBody
  }

  let req_close = header_tokens_contain(headers, "connection", "close")
  let req_keep_alive = header_tokens_contain(
    headers, "connection", "keep-alive",
  )
  let should_close = if is_http11 {
    req_close
  } else {
    !req_keep_alive || req_close
  }

  Parsed({
    verb,
    raw_target,
    is_http11,
    headers,
    framing,
    should_close,
    expect_continue,
  })
}

///|
async fn wait_until(deadline : Int64) -> Unit noraise {
  let remaining = deadline - @async.now()
  if remaining > 0L {
    @async.sleep(remaining.to_int())
  }
}

///|
// A spawned timer may not run until the operation first suspends.
// Capture the deadline before starting either task.
async fn[T] with_http_timeout(
  timeout_ms : Int32,
  run : async () -> T,
  on_timeout? : () -> Unit,
) -> T? {
  let deadline = @async.now() + timeout_ms.to_int64()
  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      wait_until(deadline)
      if on_timeout is Some(expire) {
        expire()
      }
      group.return_immediately(None)
    })
    Some(run())
  })
}

///|
priv suberror SocketWriteTimeout

///|
priv struct ConnWriter {
  tcp : @socket.Tcp
  timeout_ms : Int32
}

///|
async fn ConnWriter::write(self : ConnWriter, bytes : Bytes) -> Unit {
  if with_http_timeout(self.timeout_ms, () => self.tcp.write(bytes)) is None {
    raise SocketWriteTimeout
  }
}

///|
priv struct ConnBodySink {
  writer : ConnWriter
  mu : @async.Mutex
  chunked : Bool
  mut poisoned : Bool
}

///|
impl @wb.BodySink for ConnBodySink with fn write(self, chunk) {
  if chunk.length() == 0 {
    return
  }
  self.mu.acquire()
  let mut completed = false
  defer {
    if !completed {
      self.poisoned = true
    }
    self.mu.release()
  }
  if self.poisoned {
    raise RuntimeError::SseStreamClosed
  }
  if self.chunked {
    let prefix = @utf8.encode("\{encode_hex_int(chunk.length())}\r\n")
    let frame : Array[Byte] = []
    for b in prefix {
      frame.push(b)
    }
    for b in chunk {
      frame.push(b)
    }
    frame.push(b'\r')
    frame.push(b'\n')
    self.writer.write(Bytes::from_array(frame))
  } else {
    self.writer.write(chunk)
  }
  completed = true
}

///|
impl @wb.BodySink for ConnBodySink with fn flush(self) {
  self.mu.acquire()
  defer self.mu.release()
  if self.poisoned {
    raise RuntimeError::SseStreamClosed
  }
}

///|
fn append_response_head(
  status : Int32,
  headers : Array[(String, String)],
  fixed_content_length : Int32?,
  chunked : Bool,
  should_close : Bool,
) -> Bytes {
  let buf = StringBuilder()
  buf.write_string("HTTP/1.1 \{status} \{status_reason_phrase(status)}\r\n")
  for pair in headers {
    if !is_valid_http_token(pair.0) {
      continue
    }
    let lower = pair.0.to_lower()
    if lower == "transfer-encoding" || lower == "connection" {
      continue
    }
    if lower == "content-length" &&
      (status == 204 || chunked || fixed_content_length is Some(_)) {
      continue
    }
    buf.write_string("\{pair.0}: \{sanitize_header_value(pair.1)}\r\n")
  }
  if chunked {
    buf.write_string("Transfer-Encoding: chunked\r\n")
  } else if fixed_content_length is Some(len) {
    buf.write_string("Content-Length: \{len}\r\n")
  }
  if should_close {
    buf.write_string("Connection: close\r\n")
  }
  buf.write_string("\r\n")
  @utf8.encode(buf.to_string())
}

///|
async fn write_problem_wire(
  writer : ConnWriter,
  status : Int32,
  code : String,
  message : String,
  hint : String,
  verb : @wb.HttpMethod?,
  should_close : Bool,
  write_outcome~ : @wb.WriteOutcome = Known,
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
      // Defaults to `Known`: every other caller rejects the request before
      // dispatch, so the handler never ran.
      (
        "write_outcome",
        Json::string(
          match write_outcome {
            Known => "known"
            Unknown => "unknown"
          },
        ),
      ),
      ("hint", Json::string(hint)),
    ]),
  )
  let bytes = @utf8.encode(payload.stringify())
  let is_head = verb is Some(Head)
  let bodyless = is_head || status == 204 || status == 304
  let fixed_len = if status == 204 { None } else { Some(bytes.length()) }
  let head = append_response_head(
    status,
    [("content-type", "application/problem+json; charset=utf-8")],
    fixed_len,
    false,
    should_close,
  )
  writer.write(head)
  if !bodyless && bytes.length() > 0 {
    writer.write(bytes)
  }
}

///|
/// Write a Sans-IO `HttpResponse` losslessly to a TCP connection.
/// Returns `true` if the connection MUST be closed afterward.
async fn write_webbit_response(
  writer : ConnWriter,
  verb : @wb.HttpMethod,
  resp : @wb.HttpResponse,
  is_http11 : Bool,
  should_close : Bool,
) -> Bool {
  let bodyless = verb == Head || resp.status == 204 || resp.status == 304
  let resp_close = should_close ||
    header_tokens_contain(resp.headers, "connection", "close")
  match resp.body {
    Empty => {
      let fixed_len = if bodyless { None } else { Some(0) }
      let head = append_response_head(
        resp.status,
        resp.headers,
        fixed_len,
        false,
        resp_close,
      )
      writer.write(head)
      resp_close
    }
    Text(s) => {
      let bytes = @utf8.encode(s)
      let fixed_len = if resp.status == 204 || resp.status == 304 {
        None
      } else {
        Some(bytes.length())
      }
      let head = append_response_head(
        resp.status,
        resp.headers,
        fixed_len,
        false,
        resp_close,
      )
      writer.write(head)
      if !bodyless && bytes.length() > 0 {
        writer.write(bytes)
      }
      resp_close
    }
    Bytes(bytes) => {
      let fixed_len = if resp.status == 204 || resp.status == 304 {
        None
      } else {
        Some(bytes.length())
      }
      let head = append_response_head(
        resp.status,
        resp.headers,
        fixed_len,
        false,
        resp_close,
      )
      writer.write(head)
      if !bodyless && bytes.length() > 0 {
        writer.write(bytes)
      }
      resp_close
    }
    Stream(producer) => {
      if bodyless {
        let head = append_response_head(
          resp.status,
          resp.headers,
          None,
          false,
          resp_close,
        )
        writer.write(head)
        return resp_close
      }
      // RFC 9112 §6.1: never send Transfer-Encoding: chunked to HTTP/1.0 clients;
      // use close-delimited framing for HTTP/1.0 streams instead.
      let use_chunked = is_http11
      let stream_close = resp_close || !use_chunked
      // Flush status + headers immediately so SSE clients observe connection establishment
      // before the first event or keep-alive heartbeat arrives.
      let head = append_response_head(
        resp.status,
        resp.headers,
        None,
        use_chunked,
        stream_close,
      )
      writer.write(head)
      let sink : ConnBodySink = {
        writer,
        mu: @async.Mutex(),
        chunked: use_chunked,
        poisoned: false,
      }
      let mut ok = false
      producer(sink as &@wb.BodySink) catch {
        _ => return true
      }
      ok = !sink.poisoned
      if ok {
        if use_chunked {
          writer.write(b"0\r\n\r\n") catch {
            _ => return true
          }
        }
        stream_close
      } else {
        true
      }
    }
  }
}

///|
fn[Env] verify_router_startup(
  router : @wb.Router[Env],
) -> Unit raise RuntimeError {
  let issues = router.verify(strict=true)
  if issues.length() > 0 {
    raise RuntimeError::StartupVerifyFailed(issues)
  }
}

///|
/// Bound native HTTP/1.1 server directly over `@socket.TcpServer` with:
/// - Mandatory `Router::verify(strict=true)` fail-closed at startup (`bind` & `serve`).
/// - Lossless multi-value request & response headers (including multiple `Set-Cookie`
///   and repeated `Idempotency-Key` / `Origin` / `MCP-Protocol-Version` detection).
/// - Strict HTTP/1.1 framing checks (rejecting `Content-Length` + `Transfer-Encoding`),
///   `Expect: 100-continue`, `Connection: close`, bounded header & body sizes, and
///   read, handler and write deadlines.
/// - Graceful shutdown via `close()` that immediately stops accepting, closes idle
///   keep-alive connections, drains in-flight requests, and makes `serve()` return.
pub struct NativeHttpServer[Env] {
  router : @wb.Router[Env]
  env : Env
  config : HttpServerConfig
  priv tcp_server : @socket.TcpServer
  priv shutdown_deadline : Ref[Int64?]
  priv accept_task : Ref[@async.Task[Unit]?]
  priv read_waiters : Map[Int64, () -> Unit]
  priv next_waiter_id : Ref[Int64]
  priv active_connections : Ref[Int32]
}

///|
pub async fn[Env] NativeHttpServer::bind(
  router : @wb.Router[Env],
  env : Env,
  addr~ : String = "127.0.0.1:8080",
  config~ : HttpServerConfig = HttpServerConfig::new(),
) -> NativeHttpServer[Env] {
  verify_router_startup(router)
  let parsed_addr = @socket.Addr::parse(addr)
  let tcp_server = @socket.TcpServer(
    parsed_addr,
    dual_stack?=config.dual_stack,
    reuse_addr=config.reuse_addr,
  )
  {
    router,
    env,
    config,
    tcp_server,
    shutdown_deadline: Ref(None),
    accept_task: { val: None, },
    read_waiters: Map([]),
    next_waiter_id: { val: 1L, },
    active_connections: { val: 0, },
  }
}

///|
/// Bind the listening TCP socket first (so ephemeral `:0` ports resolve to a real
/// bound address), build the `(Router, Env)` pair from that bound `@socket.Addr`,
/// and enforce `Router::verify(strict=true)` fail-closed before returning.
/// Closes the bound socket automatically if `build` or verification raises.
pub async fn[Env] NativeHttpServer::bind_with(
  addr~ : String = "127.0.0.1:8080",
  config~ : HttpServerConfig = HttpServerConfig::new(),
  build : (@socket.Addr) -> (@wb.Router[Env], Env),
) -> NativeHttpServer[Env] {
  let parsed_addr = @socket.Addr::parse(addr)
  let tcp_server = @socket.TcpServer(
    parsed_addr,
    dual_stack?=config.dual_stack,
    reuse_addr=config.reuse_addr,
  )
  errdefer tcp_server.close()
  let (router, env) = build(tcp_server.addr)
  verify_router_startup(router)
  {
    router,
    env,
    config,
    tcp_server,
    shutdown_deadline: Ref(None),
    accept_task: { val: None, },
    read_waiters: Map([]),
    next_waiter_id: { val: 1L, },
    active_connections: { val: 0, },
  }
}

///|
pub fn[Env] NativeHttpServer::addr(
  self : NativeHttpServer[Env],
) -> @socket.Addr {
  self.tcp_server.addr
}

///|
pub fn[Env] NativeHttpServer::port(self : NativeHttpServer[Env]) -> Int32 {
  self.tcp_server.addr.port()
}

///|
/// Stop accepting, cancel incomplete request reads and drain admitted work.
/// After shutdown_grace_ms, cancel remaining handlers and streams. Protected
/// cleanup (including replay settlement) still runs to completion.
/// Idempotent: repeated calls do not extend the grace period.
pub fn[Env] NativeHttpServer::close(self : NativeHttpServer[Env]) -> Unit {
  if self.shutdown_deadline.val is Some(_) {
    return
  }
  self.shutdown_deadline.val = Some(
    @async.now() + self.config.shutdown_grace_ms.to_int64(),
  )
  emit_runtime_event(
    self.config.observer,
    HttpShutdownStarted(grace_ms=self.config.shutdown_grace_ms),
  )
  self.tcp_server.close()
  if self.accept_task.val is Some(task) {
    task.cancel()
  }
  let callbacks : Array[() -> Unit] = []
  for _, cb in self.read_waiters {
    callbacks.push(cb)
  }
  self.read_waiters.clear()
  for cb in callbacks {
    cb()
  }
}

///|
priv enum RequestAction {
  OptionsStar
  Dispatch(@wb.HttpRequest)
}

///|
async fn[Env] NativeHttpServer::read_request(
  self : NativeHttpServer[Env],
  reader : ConnReader,
  writer : ConnWriter,
) -> (ParsedRequestHead, RequestAction)? {
  let head_opt = with_http_timeout(self.config.header_timeout_ms, () => {
    read_request_head(reader, self.config)
  })
  let head = match head_opt {
    None => {
      emit_runtime_event(
        self.config.observer,
        HttpRequestTimedOut(stage="header"),
      )
      return None
    }
    Some(CleanClose) => return None
    Some(WireError(status, code, msg, hint)) => {
      write_problem_wire(writer, status, code, msg, hint, None, true)
      return None
    }
    Some(Parsed(h)) => h
  }

  let is_options_star = head.verb == Options && head.raw_target == "*"
  let target_pair : (String, Array[(String, String)])? = if is_options_star {
    None
  } else {
    match split_request_target(head.raw_target) {
      Ok(pair) => Some(pair)
      Err(fault) => {
        if fault.code == "http.invalid_target" {
          write_problem_wire(
            writer,
            400,
            fault.code,
            fault.message,
            "Send an origin-form path or http(s) absolute-form URI.",
            Some(head.verb),
            true,
          )
        } else {
          let resp = @wb.HttpResponse::problem(fault)
          let _ = write_webbit_response(
            writer,
            head.verb,
            resp,
            head.is_http11,
            true,
          )
        }
        return None
      }
    }
  }

  let expects_body = match head.framing {
    NoBody => false
    FixedLength(n) => n > 0
    Chunked => true
  }
  if head.expect_continue && head.is_http11 && expects_body {
    writer.write(b"HTTP/1.1 100 Continue\r\n\r\n")
  }

  let body : Bytes = match head.framing {
    NoBody => b""
    FixedLength(n) =>
      match
        with_http_timeout(self.config.body_timeout_ms, () => {
          reader.read_exact(n)
        }) {
        None => {
          emit_runtime_event(
            self.config.observer,
            HttpRequestTimedOut(stage="body"),
          )
          write_problem_wire(
            writer,
            408,
            "http.request_timeout",
            "timed out reading HTTP request body",
            "Send the full request body within body_timeout_ms.",
            Some(head.verb),
            true,
          )
          return None
        }
        Some(None) => return None
        Some(Some(b)) => b
      }
    Chunked =>
      match
        with_http_timeout(self.config.body_timeout_ms, () => {
          reader.read_chunked_body(
            self.config.max_body_bytes,
            self.config.max_header_bytes,
          )
        }) {
        None => {
          emit_runtime_event(
            self.config.observer,
            HttpRequestTimedOut(stage="body"),
          )
          write_problem_wire(
            writer,
            408,
            "http.request_timeout",
            "timed out reading chunked HTTP request body",
            "Complete the chunked request body within body_timeout_ms.",
            Some(head.verb),
            true,
          )
          return None
        }
        Some(Err(BodyTooLarge)) => {
          write_problem_wire(
            writer,
            413,
            "http.payload_too_large",
            "request body exceeded max_body_bytes (\{self.config.max_body_bytes})",
            "Reduce request body size below the server limit.",
            Some(head.verb),
            true,
          )
          return None
        }
        Some(Err(BodyBadFraming)) => {
          write_problem_wire(
            writer,
            400,
            "http.bad_request",
            "malformed chunked request body",
            "Send a valid RFC 9112 chunked transfer body.",
            Some(head.verb),
            true,
          )
          return None
        }
        Some(Err(BodyUnexpectedEof)) => return None
        Some(Ok(b)) => b
      }
  }

  guard target_pair is Some((raw_path, query)) else {
    return Some((head, OptionsStar))
  }
  let request = @wb.HttpRequest::new(
    head.verb,
    raw_path,
    query~,
    headers=head.headers,
    body~,
  )
  Some((head, Dispatch(request)))
}

///|
async fn[Env] NativeHttpServer::handle_request(
  self : NativeHttpServer[Env],
  request : @wb.HttpRequest,
  drain_expired : Ref[Bool],
) -> @wb.HttpResponse? {
  let mut timed_out = false
  with_http_timeout(
    self.config.handler_timeout_ms,
    () => {
      self.router.handle(self.env, request, deadline_expired=() => {
        timed_out || drain_expired.val
      })
    },
    // Signal before cancellation so interrupted keyed writes stay reserved.
    on_timeout=() => timed_out = true,
  )
}

///|
async fn[Env] NativeHttpServer::serve_connection(
  self : NativeHttpServer[Env],
  tcp : @socket.Tcp,
  drain_expired : Ref[Bool],
) -> Unit {
  let reader = ConnReader::new(tcp, self.config.read_chunk_bytes)
  let writer : ConnWriter = { tcp, timeout_ms: self.config.write_timeout_ms, }
  while self.shutdown_deadline.val is None {
    // Buffered pipeline prefixes and partial bodies are still unadmitted reads.
    let incoming = @async.with_task_group(group => {
      let task = group.spawn(allow_failure=true, () => {
        self.read_request(reader, writer)
      })
      let id = self.next_waiter_id.val
      self.next_waiter_id.val += 1L
      self.read_waiters[id] = () => task.cancel()
      defer self.read_waiters.remove(id)
      if self.shutdown_deadline.val is Some(_) {
        task.cancel()
      }
      task.wait()
    })
    guard incoming is Some((head, action)) && self.shutdown_deadline.val is None else {
      break
    }
    let started_ms = @async.now()
    let req_path = match action {
      OptionsStar => "*"
      Dispatch(req) => req.path
    }
    let response = match action {
      OptionsStar =>
        @wb.HttpResponse::empty(200, headers=[
          ("allow", "GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS"),
        ])
      Dispatch(req) => {
        guard self.handle_request(req, drain_expired) is Some(resp) else {
          emit_runtime_event(
            self.config.observer,
            HttpRequestTimedOut(stage="handler"),
          )
          emit_runtime_event(
            self.config.observer,
            HttpRequestCompleted(
              verb=head.verb.as_str(),
              path=req.path,
              status=504,
              duration_ms=@async.now() - started_ms,
            ),
          )
          // The handler started and was cut off, so an unsafe method may
          // already have committed. A safe method cannot mutate, so keep its
          // retry unblocked.
          write_problem_wire(
            writer,
            504,
            "http.handler_timeout",
            "the operation exceeded the HTTP handler deadline",
            "Stop automatic retries. For writes, check application state and keep the original key if one was supplied.",
            Some(head.verb),
            true,
            write_outcome=if head.verb.is_safe() { Known } else { Unknown },
          )
          break
        }
        resp
      }
    }
    emit_runtime_event(
      self.config.observer,
      HttpRequestCompleted(
        verb=head.verb.as_str(),
        path=req_path,
        status=response.status,
        duration_ms=@async.now() - started_ms,
      ),
    )
    if write_webbit_response(
        writer,
        head.verb,
        response,
        head.is_http11,
        head.should_close || self.shutdown_deadline.val is Some(_),
      ) {
      break
    }
  }
}

///|
/// Run the accept/request loop until `close()` is called or the task is cancelled.
/// Re-verifies `router.verify(strict=true)` before accepting connections and closes
/// the listening socket automatically on exit.
pub async fn[Env] NativeHttpServer::serve(self : NativeHttpServer[Env]) -> Unit {
  defer self.close()
  verify_router_startup(self.router)
  let conn_sem : @async.Semaphore? = self.config.max_connections.map(n => {
    @async.Semaphore(n)
  })
  let drain_expired = Ref(false)
  @async.with_task_group(group => {
    let accept_t = group.spawn(allow_failure=true, () => {
      while self.shutdown_deadline.val is None {
        if conn_sem is Some(sem) {
          sem.acquire()
        }
        if self.shutdown_deadline.val is Some(_) {
          if conn_sem is Some(sem) {
            sem.release()
          }
          break
        }
        let accepted = @async.handle_cancellation(() => self.tcp_server.accept()) catch {
          _ => {
            if conn_sem is Some(sem) {
              sem.release()
            }
            if self.shutdown_deadline.val is Some(_) {
              break
            }
            // Brief backoff avoids busy-spinning on persistent EMFILE/ENFILE accept errors.
            @async.sleep(20)
            continue
          }
        }
        match accepted {
          None => {
            if conn_sem is Some(sem) {
              sem.release()
            }
            break
          }
          Some((tcp, _)) => {
            self.active_connections.val += 1
            emit_runtime_event(
              self.config.observer,
              HttpConnectionOpened(
                active_connections=self.active_connections.val,
              ),
            )
            group.spawn_bg(allow_failure=true, () => {
              defer {
                tcp.close()
                self.active_connections.val -= 1
                emit_runtime_event(
                  self.config.observer,
                  HttpConnectionClosed(
                    active_connections=self.active_connections.val,
                  ),
                )
                if conn_sem is Some(sem) {
                  sem.release()
                }
              }
              self.serve_connection(tcp, drain_expired)
            })
          }
        }
      }
    })
    self.accept_task.val = Some(accept_t)
    defer {
      self.accept_task.val = None
    }
    let _ = @async.handle_cancellation(() => accept_t.wait()) catch {
      _ => None
    }
    // This timer disappears as soon as the last connection drains.
    if self.shutdown_deadline.val is Some(deadline) {
      group.spawn_bg(no_wait=true, () => {
        wait_until(deadline)
        drain_expired.val = true
        group.return_immediately(())
      })
    }
  })
  if self.shutdown_deadline.val is Some(_) {
    emit_runtime_event(
      self.config.observer,
      HttpShutdownCompleted(forced=drain_expired.val),
    )
  }
}

///|
/// Run `serve()` and convert external task cancellation (including OS `SIGINT`
/// and `SIGTERM` global cancellation signals) into a bounded graceful drain via
/// `close()` up to `config.shutdown_grace_ms`. Invokes optional `on_shutdown`
/// (protected from cancellation) after draining completes so callers can flush
/// `RuntimeObserver` metrics or shutdown logs before process exit.
pub async fn[Env] NativeHttpServer::serve_graceful(
  self : NativeHttpServer[Env],
  on_shutdown? : async () -> Unit nocancel,
) -> Unit {
  @async.with_task_group(outer => {
    let srv = outer.spawn(() => @async.protect_from_cancel(() => self.serve()))
    let _ = @async.handle_cancellation(() => srv.wait())
    self.close()
    @async.protect_from_cancel(() => {
      srv.wait() catch {
        @async.WaitedTaskAlreadyCancelled => ()
        err => raise err
      }
      if on_shutdown is Some(cb) {
        cb()
      }
    })
  })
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
/// sharing a serialized `BodySink`. Stops the heartbeat timer cleanly when `run`
/// finishes so a heartbeat write is never torn mid-frame, while any write/flush
/// failure (such as a client TCP disconnect) cancels `run` promptly so `defer` runs.
pub async fn run_sse_with_heartbeat(
  sink : &@wb.BodySink,
  heartbeat_ms~ : Int32 = 15_000,
  run : async (&@wb.BodySink) -> Unit,
) -> Unit {
  let interval = if heartbeat_ms <= 0 { 15_000 } else { heartbeat_ms }
  let stop : Ref[Bool] = { val: false, }
  let active_timer : Ref[@async.Timer?] = { val: None, }
  @async.with_task_group(group => {
    group.spawn_bg(() => {
      while !stop.val {
        let timer = @async.Timer(interval)
        active_timer.val = Some(timer)
        let cancelled = try {
          timer.wait()
          false
        } catch {
          @async.TimerCancelled => true
          err => raise err
        }
        active_timer.val = None
        if stop.val || cancelled {
          break
        }
        sink.write(@wb.sse_heartbeat())
        sink.flush()
      }
    })
    defer {
      stop.val = true
      if active_timer.val is Some(timer) {
        timer.cancel()
      }
    }
    run(sink)
  })
}
