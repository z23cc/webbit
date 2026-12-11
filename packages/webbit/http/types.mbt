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
/// Server-Sent Event frame with multi-line `data:` encoding.
#derive(Debug, Eq)
pub struct SseEvent {
  event : String?
  id : String?
  data : String
  retry_ms : Int32?
}

///|
pub fn SseEvent::new(
  data : String,
  event? : String,
  id? : String,
  retry_ms? : Int32,
) -> SseEvent {
  { event, id, data, retry_ms, }
}

///|
pub fn SseEvent::encode(self : SseEvent) -> Bytes {
  let buf = StringBuilder()
  if self.id is Some(id) {
    buf.write_string("id: \{id}\n")
  }
  if self.event is Some(ev) {
    buf.write_string("event: \{ev}\n")
  }
  if self.retry_ms is Some(ms) {
    buf.write_string("retry: \{ms}\n")
  }
  for line in self.data.split("\n") {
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
pub struct HttpRequest {
  verb : @spec.HttpMethod
  path : String
  query : Array[(String, String)]
  headers : Array[(String, String)]
  body : Bytes
}

///|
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
pub fn HttpRequest::body_text(self : HttpRequest) -> String? {
  try @utf8.decode(self.body) catch {
    _ => None
  } noraise {
    s => Some(s)
  }
}

///|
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
pub fn HttpResponse::new(
  status : Int32,
  body : Body,
  headers~ : Array[(String, String)] = [],
) -> HttpResponse {
  { status, headers, body, }
}

///|
pub fn HttpResponse::empty(
  status : Int32,
  headers~ : Array[(String, String)] = [],
) -> HttpResponse {
  { status, headers, body: Empty, }
}

///|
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
/// Encode a structured `Fault` as RFC 9457 `application/problem+json` with
/// `WWW-Authenticate` on 401 and `Retry-After` when `retry_after_ms` is present.
pub fn HttpResponse::problem(
  fault : @spec.Fault,
  www_authenticate~ : String = "Bearer",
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
pub fn verb_to_string(verb : @spec.HttpMethod) -> String {
  match verb {
    Get => "GET"
    Head => "HEAD"
    Post => "POST"
    Put => "PUT"
    Patch => "PATCH"
    Delete => "DELETE"
    Options => "OPTIONS"
  }
}

///|
pub fn is_unsafe_method(verb : @spec.HttpMethod) -> Bool {
  match verb {
    Post | Put | Patch | Delete => true
    Get | Head | Options => false
  }
}
