///|
/// Errors returned by bounded STDIO line framing.
#derive(Debug, Eq)
pub(all) enum StdioFrameError {
  FrameTooLarge(max_bytes~ : Int32)
  InvalidUtf8
}

///|
/// Bounded Sans-IO newline-delimited UTF-8 JSON-RPC frame decoder for STDIO.
/// Enforces `max_frame_bytes` on payload bytes (excluding `\r\n` / `\n` line
/// delimiters), strips leading UTF-8 BOM, and recovers cleanly after an
/// oversized line without dropping subsequent valid frames in the same chunk.
pub struct StdioFrameBuffer {
  max_frame_bytes : Int32
  priv buf : Array[Byte]
  priv mut dropping_oversized : Bool
}

///|
/// Create a `StdioFrameBuffer` enforcing `max_frame_bytes` (clamped to `>= 1`).
pub fn StdioFrameBuffer::new(
  max_frame_bytes~ : Int32 = 1_048_576,
) -> StdioFrameBuffer {
  let limit = if max_frame_bytes <= 0 { 1 } else { max_frame_bytes }
  { max_frame_bytes: limit, buf: [], dropping_oversized: false, }
}

///|
fn decode_line_bytes(
  raw : Array[Byte],
  max_bytes : Int32,
) -> Result[String?, StdioFrameError] {
  let mut end = raw.length()
  if end > 0 && raw[end - 1] == b'\r' {
    end -= 1
  }
  if end > max_bytes {
    return Err(FrameTooLarge(max_bytes~))
  }
  if end == 0 {
    return Ok(None)
  }
  let slice = Bytes::from_array(raw[0:end])
  let decoded = try @utf8.decode(slice, ignore_bom=true) catch {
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
/// and return every decoded frame or per-frame error in exact stream order.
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
        match decode_line_bytes(self.buf, self.max_frame_bytes) {
          Ok(Some(line)) => out.push(Ok(line))
          Ok(None) => ()
          Err(e) => out.push(Err(e))
        }
        self.buf.clear()
      }
    } else if self.dropping_oversized {
      continue
    } else if self.buf.length() > self.max_frame_bytes {
      self.dropping_oversized = true
      self.buf.clear()
    } else if self.buf.length() == self.max_frame_bytes && b != b'\r' {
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
  let res = decode_line_bytes(self.buf, self.max_frame_bytes)
  self.buf.clear()
  res
}

///|
/// Encode a JSON-RPC 2.0 response as a single newline-terminated UTF-8 STDIO frame.
pub fn encode_stdio_frame(payload : Json) -> Bytes {
  @utf8.encode("\{payload.stringify()}\n")
}

///|
/// Lightweight classification of a raw STDIO JSON-RPC line carrying the already
/// parsed `Json` value so concurrent runners avoid double-parsing large frames.
#derive(Debug, Eq)
pub(all) enum StdioPeek {
  CancelNotification(JsonRpcId)
  CancellableRequest(JsonRpcId, Json)
  Other(Json?)
}

///|
/// Parse and classify a raw JSON-RPC line for fast-path cancellation and
/// in-flight registration. Protects `initialize` from cancellation and refuses
/// to treat `notifications/*` with an `id` as a cancellable request.
pub fn peek_stdio_line(line : String) -> StdioPeek {
  let parsed = try @json.parse(line, reject_duplicate_keys=true) catch {
    _ => return Other(None)
  } noraise {
    v => v
  }
  guard parsed is Object(m) else { return Other(Some(parsed)) }
  guard m.get("jsonrpc") == Some(Json::string("2.0")) else {
    return Other(Some(parsed))
  }
  guard m.get("method") is Some(String(rpc_method)) else {
    return Other(Some(parsed))
  }
  if rpc_method == "notifications/cancelled" {
    if m.get("id") is None {
      if classify_cancel_notification(rpc_method, m.get("params"))
        is Some(target_id) {
        return CancelNotification(target_id)
      }
    }
    return Other(Some(parsed))
  }
  match m.get("id") {
    None => Other(Some(parsed))
    Some(raw_id) =>
      if rpc_method == "initialize" || rpc_method.has_prefix("notifications/") {
        Other(Some(parsed))
      } else {
        match parse_rpc_id(raw_id) {
          Some(id) => CancellableRequest(id, parsed)
          None => Other(Some(parsed))
        }
      }
  }
}

///|
/// Generation-tagged lease handle returned by `InFlightRegistry::try_admit` so
/// late completion of a finished request can never evict a newer same-ID entry.
#derive(Debug, Eq)
pub struct InFlightTicket {
  id : JsonRpcId
  priv generation : Int64
}

///|
/// Admission result enforcing both duplicate-ID rejection and bounded
/// concurrent in-flight capacity for STDIO runners.
#derive(Debug, Eq)
pub(all) enum AdmissionResult {
  Admitted(InFlightTicket)
  DuplicateId
  AtCapacity(limit~ : Int32)
}

///|
priv struct InFlightEntry {
  generation : Int64
  mut cancel_fn : (() -> Unit)?
  mut cancelled : Bool
}

///|
/// Bounded per-connection table of cancellable in-flight STDIO requests keyed
/// by `JsonRpcId` with monotonic generation tokens and admission backpressure.
/// Capacity slots remain occupied after `cancel(id)` until the worker exits
/// and calls `complete(ticket)`, preventing overload during `nocancel` cleanup.
pub struct InFlightRegistry {
  max_in_flight : Int32
  priv entries : Map[JsonRpcId, InFlightEntry]
  priv mut next_gen : Int64
}

///|
/// Create an `InFlightRegistry` capping concurrent STDIO requests to `max_in_flight` (`>= 1`).
pub fn InFlightRegistry::new(max_in_flight~ : Int32 = 64) -> InFlightRegistry {
  let limit = if max_in_flight <= 0 { 1 } else { max_in_flight }
  { max_in_flight: limit, entries: Map([]), next_gen: 1L, }
}

///|
/// Reserve an in-flight slot BEFORE spawning a worker task. Fails closed with
/// `DuplicateId` if `id` is already occupied, or `AtCapacity` if `max_in_flight`
/// slots are currently occupied (including tasks still winding down after cancel).
pub fn InFlightRegistry::try_admit(
  self : InFlightRegistry,
  id : JsonRpcId,
  cancel_fn? : () -> Unit,
) -> AdmissionResult {
  if self.entries.contains(id) {
    return DuplicateId
  }
  if self.entries.length() >= self.max_in_flight {
    return AtCapacity(limit=self.max_in_flight)
  }
  let gen = self.next_gen
  self.next_gen += 1L
  self.entries[id] = { generation: gen, cancel_fn, cancelled: false, }
  Admitted({ id, generation: gen, })
}

///|
/// Attach a cancellation callback to an already-admitted ticket after spawning
/// its task. If `cancel(id)` already fired before `attach_cancel`, invokes
/// `cancel_fn` immediately.
pub fn InFlightRegistry::attach_cancel(
  self : InFlightRegistry,
  ticket : InFlightTicket,
  cancel_fn : () -> Unit,
) -> Unit {
  if self.entries.get(ticket.id) is Some(entry) &&
    entry.generation == ticket.generation {
    entry.cancel_fn = Some(cancel_fn)
    if entry.cancelled {
      cancel_fn()
    }
  }
}

///|
/// Release an admitted slot when the worker finishes, only if the stored
/// generation still matches.
pub fn InFlightRegistry::complete(
  self : InFlightRegistry,
  ticket : InFlightTicket,
) -> Unit {
  match self.entries.get(ticket.id) {
    Some(entry) if entry.generation == ticket.generation =>
      self.entries.remove(ticket.id)
    _ => ()
  }
}

///|
/// Trigger cancellation for an active `JsonRpcId` at most once, returning
/// `true` if newly cancelled. The capacity slot stays held until the worker
/// finishes cleanup and calls `complete(ticket)`.
pub fn InFlightRegistry::cancel(
  self : InFlightRegistry,
  id : JsonRpcId,
) -> Bool {
  match self.entries.get(id) {
    Some(entry) if !entry.cancelled => {
      entry.cancelled = true
      if entry.cancel_fn is Some(f) {
        f()
      }
      true
    }
    _ => false
  }
}

///|
/// Return the number of currently occupied in-flight request slots.
pub fn InFlightRegistry::len(self : InFlightRegistry) -> Int32 {
  self.entries.length()
}

///|
/// Action emitted by `StdioSession::handle_line` / `handle_parsed` for the writer loop.
#derive(Debug, Eq)
pub(all) enum StdioStep {
  Write(Bytes)
  NoOutput
  Cancel(JsonRpcId)
}

///|
/// Sans-IO STDIO session stamped strictly with `CredentialMode::StdioLauncher`,
/// tracking the negotiated MCP protocol version across requests.
pub struct StdioSession[Env] {
  server : McpServer[Env]
  principal : @core.Principal
  priv mut protocol_version : String
}

///|
/// Construct a STDIO MCP session, stamping `Principal::from_stdio_launcher`
/// internally so caller-supplied credential modes cannot spoof transport trust.
pub fn[Env] StdioSession::new(
  server : McpServer[Env],
  identity~ : @core.Identity,
) -> StdioSession[Env] {
  let default_ver = if server.config.supported_versions.length() > 0 {
    server.config.supported_versions[0]
  } else {
    "2025-11-25"
  }
  {
    server,
    principal: @core.Principal::from_stdio_launcher(
      subject=identity.subject,
      tenant=identity.tenant,
      scopes=identity.scopes,
    ),
    protocol_version: default_ver,
  }
}

///|
/// Build a `StdioFrameBuffer` pre-configured with `McpConfig.max_stdio_frame_bytes`.
pub fn[Env] StdioSession::frame_buffer(
  self : StdioSession[Env],
) -> StdioFrameBuffer {
  StdioFrameBuffer::new(
    max_frame_bytes=self.server.config.max_stdio_frame_bytes,
  )
}

///|
/// Build a bounded `InFlightRegistry` pre-configured with `McpConfig.max_stdio_in_flight`.
pub fn[Env] StdioSession::in_flight_registry(
  self : StdioSession[Env],
) -> InFlightRegistry {
  InFlightRegistry::new(max_in_flight=self.server.config.max_stdio_in_flight)
}

///|
/// Return the currently active negotiated protocol version for this STDIO session.
pub fn[Env] StdioSession::protocol_version(self : StdioSession[Env]) -> String {
  self.protocol_version
}

///|
fn[Env] StdioSession::maybe_record_negotiated_version(
  self : StdioSession[Env],
  resp : Json,
) -> Unit {
  if resp is Object(m) &&
    m.get("result") is Some(Object(res)) &&
    res.get("protocolVersion") is Some(String(ver)) {
    self.protocol_version = ver
  }
}

///|
/// Handle an already-parsed JSON-RPC message (e.g. from `peek_stdio_line`)
/// without re-parsing, under the session's stamped `StdioLauncher` principal.
pub async fn[Env] StdioSession::handle_json(
  self : StdioSession[Env],
  env : Env,
  msg : Json,
) -> StdioStep {
  match
    self.server.dispatch_json(
      env,
      Some(self.principal),
      msg,
      protocol_version=self.protocol_version,
    ) {
    Response(json) => {
      self.maybe_record_negotiated_version(json)
      Write(encode_stdio_frame(json))
    }
    HttpBadRequest(json) => Write(encode_stdio_frame(json))
    Accepted => NoOutput
    CancelRequested(id) => Cancel(id)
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
  match
    self.server.dispatch_raw(
      env,
      Some(self.principal),
      line,
      protocol_version=self.protocol_version,
    ) {
    Response(json) => {
      self.maybe_record_negotiated_version(json)
      Write(encode_stdio_frame(json))
    }
    HttpBadRequest(json) => Write(encode_stdio_frame(json))
    Accepted => NoOutput
    CancelRequested(id) => Cancel(id)
  }
}

///|
/// Build a JSON-RPC `-32600` or `-32001` overload/duplicate-ID error frame
/// when `InFlightRegistry::try_admit` rejects an incoming STDIO request.
pub fn[Env] StdioSession::rejection_frame(
  _self : StdioSession[Env],
  id : JsonRpcId,
  admission : AdmissionResult,
) -> Bytes? {
  match admission {
    Admitted(_) => None
    DuplicateId =>
      Some(
        encode_stdio_frame(
          jsonrpc_err(
            Some(id),
            -32600,
            "Invalid Request: duplicate in-flight request id",
          ),
        ),
      )
    AtCapacity(limit~) =>
      Some(
        encode_stdio_frame(
          jsonrpc_err(
            Some(id),
            -32001,
            "Server busy: in-flight STDIO request limit (\{limit}) reached",
          ),
        ),
      )
  }
}
