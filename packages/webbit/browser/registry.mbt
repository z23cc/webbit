///|
/// Read-only W3C WebMCP tool descriptor passed to `ModelContextHost::register`.
#derive(Debug, Eq)
pub struct ToolDescriptor {
  name : String
  description : String
  input_schema : Json
  read_only : Bool
  idempotent : Bool
  destructive : Bool
}

///|
pub fn ToolDescriptor::new(
  name~ : String,
  description~ : String,
  input_schema~ : Json,
  read_only~ : Bool = false,
  idempotent~ : Bool = false,
  destructive~ : Bool = false,
) -> ToolDescriptor {
  { name, description, input_schema, read_only, idempotent, destructive, }
}

///|
/// Serialize as a W3C WebMCP `ModelContextTool` metadata object
/// (`name`, `description`, `inputSchema`, `annotations`).
pub fn ToolDescriptor::to_webmcp_json(self : ToolDescriptor) -> Json {
  let annotations : Map[String, Json] = Map([
    ("readOnlyHint", Json::boolean(self.read_only)),
    ("idempotentHint", Json::boolean(self.idempotent)),
    ("destructiveHint", Json::boolean(self.destructive)),
  ])
  Json::object(
    Map([
      ("name", Json::string(self.name)),
      ("description", Json::string(self.description)),
      ("inputSchema", self.input_schema),
      ("annotations", Json::object(annotations)),
    ]),
  )
}

///|
/// Injectable browser WebMCP host boundary (`document.modelContext` /
/// `navigator.modelContext` in browsers; fake host in Node/native unit tests).
pub(open) trait ModelContextHost {
  fn is_available(Self) -> Bool
  /// Register a tool with an `AbortController`-backed unregister callback.
  fn register(
    Self,
    descriptor : ToolDescriptor,
    execute : (Json, (Result[Json, @spec.Fault]) -> Unit) -> Unit,
  ) -> Result[() -> Unit, String]
}

///|
/// Injectable same-origin JSON `fetch` boundary.
/// Callback receives `Ok((status, parsed_json_or_none))` (`None` for 204 or
/// non-JSON error bodies) or `Err(network_error_message)`.
pub(open) trait FetchHost {
  fn fetch_json(
    Self,
    verb : @spec.HttpMethod,
    url : String,
    headers : Array[(String, String)],
    body : Json?,
    on_done : (Result[(Int32, Json?), String]) -> Unit,
  ) -> Unit
}

///|
/// Idempotent handle returned by tool or declarative-form registration.
/// Calling `dispose()` unregisters the tool (`controller.abort()`) and frees
/// its tool name for subsequent re-registration in the same document.
pub struct ToolHandle {
  priv disposed : Ref[Bool]
  priv dispose_fn : () -> Unit
}

///|
pub fn ToolHandle::dispose(self : ToolHandle) -> Unit {
  if !self.disposed.val {
    self.disposed.val = true
    (self.dispose_fn)()
  }
}

///|
pub fn ToolHandle::is_disposed(self : ToolHandle) -> Bool {
  self.disposed.val
}

///|
/// Single-document WebMCP tool registry tracking active imperative tools and
/// reserved declarative `<form toolname="...">` names to enforce global name
/// uniqueness and one-call `dispose_all()` cleanup on logout / tenant switch.
pub struct WebMcpRegistry {
  priv host : &ModelContextHost
  priv active_names : Set[String]
  priv declared_form_names : Set[String]
  priv handles : Array[ToolHandle]
}

///|
pub fn WebMcpRegistry::new(host : &ModelContextHost) -> WebMcpRegistry {
  { host, active_names: Set([]), declared_form_names: Set([]), handles: [], }
}

///|
pub fn WebMcpRegistry::is_available(self : WebMcpRegistry) -> Bool {
  self.host.is_available()
}

///|
/// Return active imperative tool names currently registered in this document.
pub fn WebMcpRegistry::active_tool_names(
  self : WebMcpRegistry,
) -> Array[String] {
  let out : Array[String] = []
  for name in self.active_names {
    out.push(name)
  }
  out
}

///|
/// Reserve a declarative `<form toolname="...">` name in this document so
/// imperative registrations cannot collide with it.
pub fn WebMcpRegistry::reserve_declarative_name(
  self : WebMcpRegistry,
  name : String,
) -> Result[Unit, String] {
  if !@core.is_wire_safe_tool_name(name) {
    return Err("declarative WebMCP tool name '\{name}' is not wire-safe")
  }
  if self.active_names.contains(name) || self.declared_form_names.contains(name) {
    return Err(
      "duplicate WebMCP tool name '\{name}' in document (already registered)",
    )
  }
  self.declared_form_names.insert(name)
  Ok(())
}

///|
pub fn WebMcpRegistry::release_declarative_name(
  self : WebMcpRegistry,
  name : String,
) -> Unit {
  self.declared_form_names.remove(name)
}

///|
/// Dispose every active imperative tool handle (e.g. on logout or tenant switch).
pub fn WebMcpRegistry::dispose_all(self : WebMcpRegistry) -> Unit {
  for handle in self.handles {
    handle.dispose()
  }
  self.handles.clear()
  self.active_names.clear()
}

///|
fn is_safe_same_origin_base(base_path : String) -> Bool {
  if base_path == "" {
    return true
  }
  for ch in base_path {
    let code = ch.to_int()
    if code < 0x20 || code == 0x7f {
      return false
    }
  }
  base_path.has_prefix("/") &&
  !base_path.has_prefix("//") &&
  !base_path.has_prefix("/\\")
}

///|
fn url_hex_char(n : Int32) -> Char {
  if n < 10 {
    Int32::unsafe_to_char('0'.to_int() + n)
  } else {
    Int32::unsafe_to_char('A'.to_int() + (n - 10))
  }
}

///|
fn is_rfc3986_unreserved(b : Byte) -> Bool {
  let v = b.to_int()
  (v >= 'A'.to_int() && v <= 'Z'.to_int()) ||
  (v >= 'a'.to_int() && v <= 'z'.to_int()) ||
  (v >= '0'.to_int() && v <= '9'.to_int()) ||
  v == '-'.to_int() ||
  v == '.'.to_int() ||
  v == '_'.to_int() ||
  v == '~'.to_int()
}

///|
fn percent_encode_component(raw : String) -> String {
  let bytes = @utf8.encode(raw)
  let sb = StringBuilder()
  for b in bytes {
    if is_rfc3986_unreserved(b) {
      sb.write_char(Int32::unsafe_to_char(b.to_int()))
    } else {
      let v = b.to_int()
      sb.write_char('%')
      sb.write_char(url_hex_char((v >> 4) & 0x0f))
      sb.write_char(url_hex_char(v & 0x0f))
    }
  }
  sb.to_string()
}

///|
fn json_scalar_to_string(v : Json) -> String? {
  match v {
    String(s) => Some(s)
    True => Some("true")
    False => Some("false")
    Number(n, ..) => {
      let i = n.to_int()
      if i.to_double() == n {
        Some(i.to_string())
      } else {
        Some(n.to_string())
      }
    }
    _ => None
  }
}

///|
/// Project a typed `OpSpec` input value onto its same-origin HTTP `(verb, url, body?)`
/// matching `webbit/http`'s `merge_http_input` wire contract:
/// - `{param}` segments are percent-encoded strictly (rejecting empty, `.`, or `..`).
/// - Safe / bodyless methods (`GET`, `HEAD`, `DELETE`) encode remaining scalar/array
///   fields into the URL query string with `body = None`.
/// - Body methods (`POST`, `PUT`, `PATCH`) send remaining fields as a JSON object body.
pub fn[I, O, E] build_op_http_request(
  spec : @spec.OpSpec[I, O, E],
  input : I,
  base_path~ : String = "",
) -> Result[(@spec.HttpMethod, String, Json?), @spec.Fault] {
  guard spec.http is Some(http_bind) else {
    return Err(
      @spec.Fault::validation(
        [
          {
            pointer: "",
            code: "browser.missing_http_bind",
            message: "operation '\{spec.name}' has no HttpBind",
          },
        ],
        code="browser.missing_http_bind",
        message="operation '\{spec.name}' has no HttpBind",
      ),
    )
  }
  if !is_safe_same_origin_base(base_path) {
    return Err(
      @spec.Fault::validation(
        [
          {
            pointer: "",
            code: "browser.unsafe_base_path",
            message: "base_path must be empty or a relative same-origin path starting with '/'",
          },
        ],
        code="browser.unsafe_base_path",
        message="base_path must be a same-origin relative path",
      ),
    )
  }
  let segments = match @spec.parse_route_path(http_bind.path) {
    Ok(segs) => segs
    Err(msg) =>
      return Err(
        @spec.Fault::validation(
          [{ pointer: "", code: "browser.invalid_route_path", message: msg, }],
          code="browser.invalid_route_path",
          message=msg,
        ),
      )
  }
  let encoded = spec.input.encode(input)
  guard encoded is Object(fields) else {
    return Err(
      @spec.Fault::validation([
        {
          pointer: "",
          code: "type.expected_object",
          message: "HTTP-bound operation input must encode as a JSON object",
        },
      ]),
    )
  }
  let path_keys : Set[String] = Set([])
  let path_parts : Array[String] = []
  for seg in segments {
    match seg {
      Static(lit) => path_parts.push(lit)
      Param(param) => {
        path_keys.insert(param)
        let raw_val = match fields.get(param) {
          Some(v) =>
            match json_scalar_to_string(v) {
              Some(s) => s
              None =>
                return Err(
                  @spec.Fault::validation([
                    {
                      pointer: @schema.join_pointer("", param),
                      code: "browser.non_scalar_path_param",
                      message: "path parameter '\{param}' must be a scalar value",
                    },
                  ]),
                )
            }
          None =>
            return Err(
              @spec.Fault::validation([
                {
                  pointer: @schema.join_pointer("", param),
                  code: "field.required",
                  message: "missing required path parameter '\{param}'",
                },
              ]),
            )
        }
        if raw_val == "" || raw_val == "." || raw_val == ".." {
          return Err(
            @spec.Fault::validation([
              {
                pointer: @schema.join_pointer("", param),
                code: "browser.invalid_path_param",
                message: "path parameter '\{param}' must not be empty, '.', or '..'",
              },
            ]),
          )
        }
        path_parts.push(percent_encode_component(raw_val))
      }
    }
  }
  let normalized_base = if base_path.has_suffix("/") {
    let chars = base_path.to_array()
    let sb = StringBuilder()
    for i = 0; i < chars.length() - 1; i = i + 1 {
      sb.write_char(chars[i])
    }
    sb.to_string()
  } else {
    base_path
  }
  let concrete_path = if path_parts.is_empty() {
    if normalized_base == "" {
      "/"
    } else {
      normalized_base
    }
  } else {
    "\{normalized_base}/" + path_parts.join("/")
  }

  let uses_body = http_bind.verb == Post ||
    http_bind.verb == Put ||
    http_bind.verb == Patch
  if uses_body {
    let body_map : Map[String, Json] = Map([])
    for k, v in fields {
      if !path_keys.contains(k) {
        body_map[k] = v
      }
    }
    Ok((http_bind.verb, concrete_path, Some(Json::object(body_map))))
  } else {
    let query_parts : Array[String] = []
    for k, v in fields {
      if path_keys.contains(k) {
        continue
      }
      let enc_k = percent_encode_component(k)
      match v {
        Array(items) =>
          for item in items {
            match json_scalar_to_string(item) {
              Some(s) =>
                query_parts.push("\{enc_k}=\{percent_encode_component(s)}")
              None =>
                return Err(
                  @spec.Fault::validation([
                    {
                      pointer: @schema.join_pointer("", k),
                      code: "browser.unrepresentable_query_param",
                      message: "query array field '\{k}' contains non-scalar item",
                    },
                  ]),
                )
            }
          }
        other =>
          match json_scalar_to_string(other) {
            Some(s) =>
              query_parts.push("\{enc_k}=\{percent_encode_component(s)}")
            None =>
              return Err(
                @spec.Fault::validation([
                  {
                    pointer: @schema.join_pointer("", k),
                    code: "browser.unrepresentable_query_param",
                    message: "query field '\{k}' cannot be encoded as a URL query parameter",
                  },
                ]),
              )
          }
      }
    }
    let full_url = if query_parts.is_empty() {
      concrete_path
    } else {
      "\{concrete_path}?" + query_parts.join("&")
    }
    Ok((http_bind.verb, full_url, None))
  }
}

///|
fn status_to_fault_category(status : Int32) -> @spec.FaultCategory {
  match status {
    400 | 422 => Validation
    401 => Unauthorized
    403 => Forbidden
    404 => NotFound
    405 => MethodNotAllowed
    409 => Conflict
    429 => RateLimited
    502 | 503 | 504 => Transient
    _ => Internal
  }
}

///|
/// Parse an RFC 9457 `application/problem+json` response into a structured
/// `@spec.Fault`, falling back cleanly to a status-derived `Fault` when the
/// body is absent or non-JSON (such as a proxy 502 page).
pub fn parse_fault_json(status : Int32, raw_opt : Json?) -> @spec.Fault {
  if raw_opt is Some(raw) {
    if @spec.Fault::from_json(raw, fallback_status=status) is Some(fault) {
      return fault
    }
  }
  match status_to_fault_category(status) {
    Validation =>
      @spec.Fault::validation(
        [],
        code="http.validation_failed",
        message="HTTP \{status} validation error",
      )
    Unauthorized =>
      @spec.Fault::unauthorized("HTTP \{status} authentication required")
    Forbidden => @spec.Fault::forbidden("HTTP \{status} forbidden")
    NotFound =>
      @spec.Fault::not_found(
        code="http.not_found",
        message="HTTP \{status} not found",
      )
    MethodNotAllowed => @spec.Fault::method_not_allowed([])
    Conflict =>
      @spec.Fault::conflict(
        code="http.conflict",
        message="HTTP \{status} conflict",
      )
    RateLimited =>
      @spec.Fault::rate_limited(
        "HTTP \{status} rate limited",
        code="http.rate_limited",
      )
    Transient =>
      @spec.Fault::transient(
        code="http.transient",
        message="HTTP \{status} transient server error",
      )
    Internal => @spec.Fault::internal("HTTP \{status} internal server error")
  }
}

///|
/// Parse a UTF-8 JSON string into `Json?` without raising (shared helper for
/// JS FFI bridges and pure tests).
pub fn parse_json_opt(raw : String) -> Json? {
  try @json.parse(raw) catch {
    _ => None
  } noraise {
    v => Some(v)
  }
}

///|
fn build_fetch_headers(
  verb : @spec.HttpMethod,
  effect : @spec.Effect,
  csrf_token : String?,
  idempotency_key : String?,
) -> Array[(String, String)] {
  let headers : Array[(String, String)] = [("accept", "application/json")]
  if !verb.is_safe() {
    if csrf_token is Some(tok) {
      let trimmed = tok.trim().to_owned()
      if trimmed != "" {
        headers.push(("x-csrf-token", trimmed))
      }
    }
  }
  if effect != ReadOnly {
    if idempotency_key is Some(k) {
      let trimmed = k.trim().to_owned()
      if trimmed != "" {
        headers.push(("idempotency-key", trimmed))
      }
    }
  }
  headers
}

///|
/// Register a server-backed `OpSpec[I, O, E]` as an imperative W3C WebMCP tool
/// backed by same-origin typed JSON `fetch`.
///
/// Enforces all Phase 2 D3 runtime fail-closed gates:
/// - Explicit `spec.webmcp` opt-in and `spec.http` binding required.
/// - Rejects `auto_submit=true` on non-`ReadOnly` ops.
/// - Rejects any `secret=true` (`writeOnly`) field in input or output.
/// - Rejects non-wire-safe or duplicate tool names across the document.
/// - Only attaches `X-CSRF-Token` on unsafe HTTP methods and `Idempotency-Key`
///   on non-`ReadOnly` ops when explicitly supplied.
pub fn[I, O, E] WebMcpRegistry::register_server_tool(
  self : WebMcpRegistry,
  spec : @spec.OpSpec[I, O, E],
  fetcher : &FetchHost,
  csrf_token~ : () -> String?,
  idempotency_key~ : () -> String? = () => None,
  base_path~ : String = "",
  on_result~ : (Result[O, @spec.Fault]) -> Unit = _ => (),
) -> Result[ToolHandle, String] {
  guard spec.webmcp is Some(wm) else {
    return Err(
      "operation '\{spec.name}' does not opt into WebMCP (webmcp is None)",
    )
  }
  guard spec.http is Some(_) else {
    return Err(
      "operation '\{spec.name}' requires HttpBind to register as a server-backed WebMCP tool",
    )
  }
  if !is_safe_same_origin_base(base_path) {
    return Err(
      "base_path must be empty or a relative same-origin path starting with '/'",
    )
  }
  if wm.auto_submit && spec.effect != ReadOnly {
    return Err(
      "WebMCP auto_submit=true is forbidden on non-ReadOnly operation '\{spec.name}'",
    )
  }
  if spec.input.contains_secret() || spec.output.contains_secret() {
    return Err(
      "WebMCP tool cannot expose operation '\{spec.name}' containing secret (writeOnly) fields",
    )
  }
  let tool_name = wm.resolved_name(spec.name)
  if !@core.is_wire_safe_tool_name(tool_name) {
    return Err("WebMCP tool name '\{tool_name}' is not wire-safe")
  }
  if self.active_names.contains(tool_name) ||
    self.declared_form_names.contains(tool_name) {
    return Err(
      "duplicate WebMCP tool name '\{tool_name}' in document (already registered)",
    )
  }
  if !self.host.is_available() {
    return Err("WebMCP modelContext is unavailable in this environment")
  }

  let descriptor = ToolDescriptor::new(
    name=tool_name,
    description=wm.title.unwrap_or(spec.summary),
    input_schema=spec.input.json_schema(),
    read_only=spec.effect == ReadOnly,
    idempotent=spec.idempotent,
    destructive=spec.effect == Destructive,
  )

  let execute = fn(
    raw_args : Json,
    on_done : (Result[Json, @spec.Fault]) -> Unit,
  ) {
    let decoded_input = match spec.input.decode(raw_args) {
      Ok(v) => v
      Err(errs) => {
        let f = @spec.Fault::validation(errs)
        on_result(Err(f))
        on_done(Err(f))
        return
      }
    }
    let (verb, url, body) = match
      build_op_http_request(spec, decoded_input, base_path~) {
      Ok(built) => built
      Err(f) => {
        on_result(Err(f))
        on_done(Err(f))
        return
      }
    }
    let headers = build_fetch_headers(
      verb,
      spec.effect,
      csrf_token(),
      idempotency_key(),
    )
    fetcher.fetch_json(verb, url, headers, body, fn(res) {
      match res {
        Err(net_msg) => {
          let f = @spec.Fault::transient(
            code="browser.network_error",
            message=net_msg,
          )
          on_result(Err(f))
          on_done(Err(f))
        }
        Ok((status, body_opt)) =>
          if status >= 200 && status < 300 {
            let decode_target = if status == 204 {
              Json::object(Map([]))
            } else {
              match body_opt {
                Some(j) => j
                None => {
                  let f = @spec.Fault::internal(
                    "expected JSON response body for HTTP \{status}",
                    code="browser.invalid_response",
                  )
                  on_result(Err(f))
                  on_done(Err(f))
                  return
                }
              }
            }
            match spec.output.decode(decode_target) {
              Ok(out_val) => {
                on_result(Ok(out_val))
                on_done(Ok(spec.output.encode(out_val)))
              }
              Err(_) => {
                let f = @spec.Fault::internal(
                  "server response did not match output schema for '\{spec.name}'",
                  code="browser.output_decode",
                )
                on_result(Err(f))
                on_done(Err(f))
              }
            }
          } else {
            let f = parse_fault_json(status, body_opt)
            on_result(Err(f))
            on_done(Err(f))
          }
      }
    })
  }

  match self.host.register(descriptor, execute) {
    Err(err) => Err(err)
    Ok(host_dispose) => {
      self.active_names.insert(tool_name)
      let handle : ToolHandle = {
        disposed: { val: false, },
        dispose_fn: fn() {
          self.active_names.remove(tool_name)
          host_dispose()
        },
      }
      self.handles.push(handle)
      Ok(handle)
    }
  }
}

///|
/// Register a pure client-side (tab-local) WebMCP tool sharing the same
/// `@schema.Schema[I]` / `@schema.Schema[O]` validation and redaction model,
/// with zero backend network round-trip.
pub fn[I, O] WebMcpRegistry::register_client_tool(
  self : WebMcpRegistry,
  name~ : String,
  description~ : String,
  input~ : @schema.Schema[I],
  output~ : @schema.Schema[O],
  read_only~ : Bool = true,
  idempotent~ : Bool = true,
  destructive~ : Bool = false,
  run : (I) -> Result[O, @spec.Fault],
) -> Result[ToolHandle, String] {
  if !@core.is_wire_safe_tool_name(name) {
    return Err("WebMCP client tool name '\{name}' is not wire-safe")
  }
  if input.contains_secret() || output.contains_secret() {
    return Err(
      "WebMCP client tool '\{name}' cannot carry secret (writeOnly) fields",
    )
  }
  if !input.is_object() {
    return Err("WebMCP client tool '\{name}' input schema must be an object")
  }
  if self.active_names.contains(name) || self.declared_form_names.contains(name) {
    return Err(
      "duplicate WebMCP tool name '\{name}' in document (already registered)",
    )
  }
  if !self.host.is_available() {
    return Err("WebMCP modelContext is unavailable in this environment")
  }
  let descriptor = ToolDescriptor::new(
    name~,
    description~,
    input_schema=input.json_schema(),
    read_only~,
    idempotent~,
    destructive~,
  )
  let execute = fn(
    raw_args : Json,
    on_done : (Result[Json, @spec.Fault]) -> Unit,
  ) {
    match input.decode(raw_args) {
      Err(errs) => on_done(Err(@spec.Fault::validation(errs)))
      Ok(decoded) =>
        match run(decoded) {
          Ok(out_val) => on_done(Ok(output.encode(out_val)))
          Err(fault) => on_done(Err(fault))
        }
    }
  }
  match self.host.register(descriptor, execute) {
    Err(err) => Err(err)
    Ok(host_dispose) => {
      self.active_names.insert(name)
      let handle : ToolHandle = {
        disposed: { val: false, },
        dispose_fn: fn() {
          self.active_names.remove(name)
          host_dispose()
        },
      }
      self.handles.push(handle)
      Ok(handle)
    }
  }
}
