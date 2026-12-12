///|
/// Streaming body sink implemented by native server connections and in-memory test sinks.
pub(open) trait BodySink {
  async fn write(Self, Bytes) -> Unit
  async fn flush(Self) -> Unit
}

///|
/// Zero-port in-memory `BodySink` capturing streamed chunks and flush counts for tests.
pub struct MemoryBodySink {
  chunks : Array[Bytes]
  mut flushes : Int32
}

///|
/// Create an empty `MemoryBodySink`.
pub fn MemoryBodySink::new() -> MemoryBodySink {
  { chunks: [], flushes: 0, }
}

///|
pub impl BodySink for MemoryBodySink with fn write(self, chunk) {
  self.chunks.push(chunk)
}

///|
pub impl BodySink for MemoryBodySink with fn flush(self) {
  self.flushes += 1
}

///|
/// Decode and concatenate all captured chunks as UTF-8 text (lossy on invalid bytes).
pub fn MemoryBodySink::to_text(self : MemoryBodySink) -> String {
  let buf = StringBuilder()
  for chunk in self.chunks {
    buf.write_string(@utf8.decode_lossy(chunk))
  }
  buf.to_string()
}

///|
/// Streaming-capable HTTP response body.
pub(all) enum Body {
  Empty
  Text(String)
  Bytes(Bytes)
  Stream(async (&BodySink) -> Unit)
}

///|
/// Server-Sent Event frame with injection-safe single-line fields and normalized
/// CR/CRLF/LF multi-line `data:` encoding.
#derive(Debug, Eq)
pub struct SseEvent {
  event : String?
  id : String?
  data : String
  retry_ms : Int32?
}

///|
/// Construct an `SseEvent` with `data` and optional `event`, `id`, and `retry_ms` fields.
pub fn SseEvent::new(
  data : String,
  event? : String,
  id? : String,
  retry_ms? : Int32,
) -> SseEvent {
  { event, id, data, retry_ms, }
}

///|
fn sanitize_sse_single_line(s : String, strip_nul : Bool) -> String {
  let buf = StringBuilder()
  for ch in s {
    if ch == '\r' || ch == '\n' || (strip_nul && ch == '\u{0}') {
      continue
    }
    buf.write_char(ch)
  }
  buf.to_string()
}

///|
fn normalize_sse_newlines(s : String) -> String {
  let chars = s.to_array()
  let buf = StringBuilder()
  let mut i = 0
  while i < chars.length() {
    if chars[i] == '\r' {
      buf.write_char('\n')
      if i + 1 < chars.length() && chars[i + 1] == '\n' {
        i += 2
      } else {
        i += 1
      }
    } else {
      buf.write_char(chars[i])
      i += 1
    }
  }
  buf.to_string()
}

///|
/// Encode this `SseEvent` into UTF-8 SSE wire bytes, stripping CR/LF/NUL from
/// single-line headers and splitting multi-line `data:` safely.
pub fn SseEvent::encode(self : SseEvent) -> Bytes {
  let buf = StringBuilder()
  if self.id is Some(id) {
    let clean = sanitize_sse_single_line(id, true)
    buf.write_string("id: \{clean}\n")
  }
  if self.event is Some(ev) {
    let clean = sanitize_sse_single_line(ev, false)
    buf.write_string("event: \{clean}\n")
  }
  if self.retry_ms is Some(ms) && ms >= 0 {
    buf.write_string("retry: \{ms}\n")
  }
  let normalized = normalize_sse_newlines(self.data)
  for line in normalized.split("\n") {
    buf.write_string("data: \{line}\n")
  }
  buf.write_char('\n')
  @utf8.encode(buf.to_string())
}

///|
/// Comment heartbeat frame used by SSE streams to detect disconnected clients.
pub fn sse_heartbeat() -> Bytes {
  @utf8.encode(": keep-alive\n\n")
}

///|
/// Lossless Sans-IO HTTP request preserving repeated query keys, multi-value
/// lowercase headers, and raw byte bodies.
/// Ingress contract: `path` is the raw URL path without query string; `Router`
/// percent-decodes each segment after splitting on `/`.
pub struct HttpRequest {
  verb : @spec.HttpMethod
  path : String
  query : Array[(String, String)]
  headers : Array[(String, String)]
  body : Bytes
}

///|
/// Construct an `HttpRequest` normalizing header names to lowercase.
pub fn HttpRequest::new(
  verb : @spec.HttpMethod,
  path : String,
  query~ : Array[(String, String)] = [],
  headers~ : Array[(String, String)] = [],
  body~ : Bytes = b"",
) -> HttpRequest {
  let norm_headers = headers.map(pair => (pair.0.to_lower(), pair.1))
  { verb, path, query, headers: norm_headers, body, }
}

///|
/// Construct an `HttpRequest` with a UTF-8 JSON `payload`, adding
/// `content-type: application/json` if not already supplied in `headers`.
pub fn HttpRequest::json(
  verb : @spec.HttpMethod,
  path : String,
  payload : Json,
  query~ : Array[(String, String)] = [],
  headers~ : Array[(String, String)] = [],
) -> HttpRequest {
  let all_headers : Array[(String, String)] = []
  let mut has_ct = false
  for pair in headers {
    let k = pair.0.to_lower()
    if k == "content-type" {
      has_ct = true
    }
    all_headers.push((k, pair.1))
  }
  if !has_ct {
    all_headers.push(("content-type", "application/json"))
  }
  {
    verb,
    path,
    query,
    headers: all_headers,
    body: @utf8.encode(payload.stringify()),
  }
}

///|
/// Return the first request header value matching `name` (case-insensitive).
pub fn HttpRequest::header(self : HttpRequest, name : String) -> String? {
  let key = name.to_lower()
  for pair in self.headers {
    if pair.0 == key {
      return Some(pair.1)
    }
  }
  None
}

///|
/// Return all request header values matching `name` (case-insensitive) in wire order.
pub fn HttpRequest::headers_all(
  self : HttpRequest,
  name : String,
) -> Array[String] {
  let key = name.to_lower()
  let out : Array[String] = []
  for pair in self.headers {
    if pair.0 == key {
      out.push(pair.1)
    }
  }
  out
}

///|
/// Decode the request `body` as strict UTF-8, returning `None` on invalid UTF-8.
pub fn HttpRequest::body_text(self : HttpRequest) -> String? {
  try @utf8.decode(self.body) catch {
    _ => None
  } noraise {
    s => Some(s)
  }
}

///|
/// Project this request into a read-only `@core.AuthInput` for ingress authentication.
pub fn HttpRequest::to_auth_input(self : HttpRequest) -> @core.AuthInput {
  @core.AuthInput::new(self.verb, self.path, self.headers)
}

///|
/// Lossless Sans-IO HTTP response supporting multi-value headers and streaming bodies.
pub struct HttpResponse {
  status : Int32
  headers : Array[(String, String)]
  body : Body
}

///|
/// Construct an `HttpResponse` with explicit `status`, `body`, and `headers`.
pub fn HttpResponse::new(
  status : Int32,
  body : Body,
  headers~ : Array[(String, String)] = [],
) -> HttpResponse {
  { status, headers, body, }
}

///|
/// Construct a bodyless `HttpResponse` (e.g. `204 No Content`, `202 Accepted`).
pub fn HttpResponse::empty(
  status : Int32,
  headers~ : Array[(String, String)] = [],
) -> HttpResponse {
  { status, headers, body: Empty, }
}

///|
/// Construct a binary `HttpResponse` with the given `content_type` and `Bytes` body.
pub fn HttpResponse::bytes(
  status : Int32,
  content_type : String,
  data : Bytes,
  headers~ : Array[(String, String)] = [],
) -> HttpResponse {
  let out : Array[(String, String)] = [("content-type", content_type)]
  for h in headers {
    out.push(h)
  }
  { status, headers: out, body: Bytes(data), }
}

///|
/// Construct a UTF-8 text `HttpResponse` with the given `content_type`.
pub fn HttpResponse::text(
  status : Int32,
  content_type : String,
  text : String,
  headers~ : Array[(String, String)] = [],
) -> HttpResponse {
  let out : Array[(String, String)] = [("content-type", content_type)]
  for h in headers {
    out.push(h)
  }
  { status, headers: out, body: Text(text), }
}

///|
/// Construct a JSON `HttpResponse` with `Content-Type: application/json; charset=utf-8`.
pub fn HttpResponse::json(
  status : Int32,
  payload : Json,
  headers~ : Array[(String, String)] = [],
) -> HttpResponse {
  HttpResponse::text(
    status,
    "application/json; charset=utf-8",
    payload.stringify(),
    headers~,
  )
}

///|
/// Create an HTML response with `Content-Type: text/html; charset=utf-8`.
pub fn HttpResponse::html(
  status : Int32,
  html : String,
  headers~ : Array[(String, String)] = [],
) -> HttpResponse {
  HttpResponse::text(status, "text/html; charset=utf-8", html, headers~)
}

///|
fn sanitize_redirect_location(location : String) -> String {
  if location.length() == 0 {
    return "/"
  }
  for ch in location {
    let code = ch.to_int()
    if code < 0x20 || code == 0x7f {
      return "/"
    }
  }
  location
}

///|
/// Create a `303 See Other` PRG (Post/Redirect/Get) response. Rejects control
/// characters in `location` by falling back to `"/"` to prevent header splitting.
pub fn HttpResponse::redirect_see_other(
  location : String,
  headers~ : Array[(String, String)] = [],
) -> HttpResponse {
  let out : Array[(String, String)] = [
    ("location", sanitize_redirect_location(location)),
  ]
  for h in headers {
    if h.0.to_lower() != "location" {
      out.push(h)
    }
  }
  { status: 303, headers: out, body: Empty, }
}

///|
/// Encode a structured `Fault` as RFC 9457 `application/problem+json` with
/// `WWW-Authenticate` on 401 and `Retry-After` when `retry_after_ms` is present.
pub fn HttpResponse::problem(
  fault : @spec.Fault,
  www_authenticate~ : String = "Bearer",
  extra_headers~ : Array[(String, String)] = [],
) -> HttpResponse {
  let status = fault.http_status()
  let headers : Array[(String, String)] = [
    ("content-type", "application/problem+json; charset=utf-8"),
  ]
  if status == 401 {
    headers.push(("www-authenticate", www_authenticate))
  }
  if fault.retry_after_ms is Some(ms) {
    let secs = if ms <= 0 { 1 } else { (ms + 999) / 1000 }
    headers.push(("retry-after", secs.to_string()))
  }
  for h in extra_headers {
    headers.push(h)
  }
  { status, headers, body: Text(fault.to_json().stringify()), }
}

///|
/// Create a streaming `text/event-stream` HTTP response.
pub fn HttpResponse::sse(
  stream : async (&BodySink) -> Unit,
  headers~ : Array[(String, String)] = [],
) -> HttpResponse {
  let out : Array[(String, String)] = [
    ("content-type", "text/event-stream; charset=utf-8"),
    ("cache-control", "no-cache"),
  ]
  for h in headers {
    out.push(h)
  }
  { status: 200, headers: out, body: Stream(stream), }
}

///|
/// Return the first response header value matching `name` (case-insensitive).
pub fn HttpResponse::header(self : HttpResponse, name : String) -> String? {
  let key = name.to_lower()
  for pair in self.headers {
    if pair.0.to_lower() == key {
      return Some(pair.1)
    }
  }
  None
}

///|
/// Read a non-streaming response body as UTF-8 text (convenience helper for tests).
pub fn HttpResponse::body_text(self : HttpResponse) -> String? {
  match self.body {
    Empty => Some("")
    Text(s) => Some(s)
    Bytes(bs) =>
      try @utf8.decode(bs) catch {
        _ => None
      } noraise {
        s => Some(s)
      }
    Stream(_) => None
  }
}

///|
/// Format an `HttpMethod` as its uppercase wire string (delegates to `HttpMethod::as_str`).
pub fn verb_to_string(verb : @spec.HttpMethod) -> String {
  verb.as_str()
}

///|
/// Return `true` for RFC 9110 unsafe methods (`POST`, `PUT`, `PATCH`, `DELETE`).
pub fn is_unsafe_method(verb : @spec.HttpMethod) -> Bool {
  !verb.is_safe()
}
