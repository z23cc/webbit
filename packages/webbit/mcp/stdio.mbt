///|
/// Errors returned by bounded STDIO line framing.
#derive(Debug, Eq)
pub(all) enum StdioFrameError {
  FrameTooLarge(max_bytes~ : Int32)
  InvalidUtf8
}

///|
/// Bounded Sans-IO newline-delimited UTF-8 JSON-RPC frame decoder for STDIO.
/// Enforces `max_frame_bytes` before buffering unbounded lines so hostile or
/// corrupted streams cannot OOM the process, and recovers cleanly after an
/// oversized line once the next newline arrives.
pub struct StdioFrameBuffer {
  max_frame_bytes : Int32
  priv buf : Array[Byte]
  priv mut dropping_oversized : Bool
}

///|
pub fn StdioFrameBuffer::new(
  max_frame_bytes~ : Int32 = 1_048_576,
) -> StdioFrameBuffer {
  { max_frame_bytes, buf: [], dropping_oversized: false, }
}

///|
fn decode_line_bytes(raw : Array[Byte]) -> Result[String?, StdioFrameError] {
  let mut end = raw.length()
  if end > 0 && raw[end - 1] == b'\r' {
    end -= 1
  }
  if end == 0 {
    return Ok(None)
  }
  let slice = Bytes::from_array(raw[0:end])
  let decoded = try @utf8.decode(slice) catch {
    _ => return Err(InvalidUtf8)
  } noraise {
    s => s
  }
  if decoded.trim().to_owned() == "" {
    Ok(None)
  } else {
    Ok(Some(decoded))
  }
}

///|
/// Push a chunk of bytes read from stdin (e.g. via `read_some(max_len=...)`)
/// and return every decoded frame or per-frame error in exact stream order so
/// an oversized/invalid line never drops subsequent valid frames in the same chunk.
pub fn StdioFrameBuffer::push(
  self : StdioFrameBuffer,
  chunk : Bytes,
) -> Array[Result[String, StdioFrameError]] {
  let out : Array[Result[String, StdioFrameError]] = []
  for b in chunk {
    if b == b'\n' {
      if self.dropping_oversized {
        self.dropping_oversized = false
        self.buf.clear()
        out.push(Err(FrameTooLarge(max_bytes=self.max_frame_bytes)))
      } else {
        match decode_line_bytes(self.buf) {
          Ok(Some(line)) => out.push(Ok(line))
          Ok(None) => ()
          Err(e) => out.push(Err(e))
        }
        self.buf.clear()
      }
    } else if self.dropping_oversized {
      continue
    } else if self.buf.length() >= self.max_frame_bytes {
      self.dropping_oversized = true
      self.buf.clear()
    } else {
      self.buf.push(b)
    }
  }
  out
}

///|
/// Flush any trailing unterminated frame when stdin reaches EOF.
pub fn StdioFrameBuffer::finish(
  self : StdioFrameBuffer,
) -> Result[String?, StdioFrameError] {
  if self.dropping_oversized {
    self.dropping_oversized = false
    self.buf.clear()
    return Err(FrameTooLarge(max_bytes=self.max_frame_bytes))
  }
  let res = decode_line_bytes(self.buf)
  self.buf.clear()
  res
}

///|
/// Encode a JSON-RPC 2.0 response as a single newline-terminated UTF-8 STDIO frame.
pub fn encode_stdio_frame(payload : Json) -> Bytes {
  @utf8.encode("\{payload.stringify()}\n")
}

///|
/// Lightweight classification of a raw STDIO JSON-RPC line so concurrent runners
/// can handle `notifications/cancelled` immediately on the reader loop and track
/// cancellable in-flight request IDs without blocking on slow handlers.
#derive(Debug, Eq)
pub(all) enum StdioPeek {
  CancelNotification(JsonRpcId)
  CancellableRequest(JsonRpcId)
  Other
}

///|
/// Inspect a raw JSON-RPC line for fast-path cancellation / in-flight registration.
/// Protects `initialize` from cancellation per the MCP specification.
pub fn peek_stdio_line(line : String) -> StdioPeek {
  let parsed = try @json.parse(line, reject_duplicate_keys=true) catch {
    _ => return Other
  } noraise {
    v => v
  }
  guard parsed is Object(m) else { return Other }
  guard m.get("jsonrpc") == Some(Json::string("2.0")) else { return Other }
  guard m.get("method") is Some(String(rpc_method)) else { return Other }
  match m.get("id") {
    None =>
      if rpc_method == "notifications/cancelled" {
        if m.get("params") is Some(Object(pm)) &&
          pm.get("requestId") is Some(rid) {
          if parse_rpc_id(rid) is Some(target_id) {
            return CancelNotification(target_id)
          }
        }
        Other
      } else {
        Other
      }
    Some(raw_id) =>
      if rpc_method == "initialize" {
        Other
      } else {
        match parse_rpc_id(raw_id) {
          Some(id) => CancellableRequest(id)
          None => Other
        }
      }
  }
}

///|
/// Per-connection table of cancellable in-flight STDIO requests keyed by `JsonRpcId`.
pub struct InFlightRegistry {
  priv entries : Map[JsonRpcId, () -> Unit]
}

///|
pub fn InFlightRegistry::new() -> InFlightRegistry {
  { entries: Map([]), }
}

///|
pub fn InFlightRegistry::register(
  self : InFlightRegistry,
  id : JsonRpcId,
  cancel_fn : () -> Unit,
) -> Unit {
  self.entries[id] = cancel_fn
}

///|
pub fn InFlightRegistry::complete(
  self : InFlightRegistry,
  id : JsonRpcId,
) -> Unit {
  self.entries.remove(id)
}

///|
/// Trigger cancellation for an in-flight `JsonRpcId`, returning `true` if found.
/// Unknown or already-completed IDs are safely ignored (`false`).
pub fn InFlightRegistry::cancel(
  self : InFlightRegistry,
  id : JsonRpcId,
) -> Bool {
  match self.entries.get(id) {
    Some(cancel_fn) => {
      self.entries.remove(id)
      cancel_fn()
      true
    }
    None => false
  }
}

///|
pub fn InFlightRegistry::len(self : InFlightRegistry) -> Int32 {
  self.entries.length()
}

///|
/// Action emitted by `StdioSession::handle_line` for the transport writer/loop.
#derive(Debug, Eq)
pub(all) enum StdioStep {
  Write(Bytes)
  NoOutput
  Cancel(JsonRpcId)
}

///|
/// Sans-IO STDIO session stamped strictly with `CredentialMode::StdioLauncher`.
pub struct StdioSession[Env] {
  server : McpServer[Env]
  principal : @core.Principal
}

///|
/// Construct a STDIO MCP session, stamping `Principal::from_stdio_launcher`
/// internally so caller-supplied credential modes cannot spoof transport trust.
pub fn[Env] StdioSession::new(
  server : McpServer[Env],
  identity~ : @core.Identity,
) -> StdioSession[Env] {
  {
    server,
    principal: @core.Principal::from_stdio_launcher(
      subject=identity.subject,
      tenant=identity.tenant,
      scopes=identity.scopes,
    ),
  }
}

///|
/// Handle a single decoded UTF-8 JSON-RPC line under the session's stamped
/// `StdioLauncher` principal.
pub async fn[Env] StdioSession::handle_line(
  self : StdioSession[Env],
  env : Env,
  line : String,
) -> StdioStep {
  match self.server.dispatch_raw(env, Some(self.principal), line) {
    Response(json) | HttpBadRequest(json) => Write(encode_stdio_frame(json))
    Accepted => NoOutput
    CancelRequested(id) => Cancel(id)
  }
}
