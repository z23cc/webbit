///|
/// Trusted transport credential mode determined strictly by ingress, never by
/// client-supplied headers or arguments.
#derive(Debug, Eq)
pub(all) enum CredentialMode {
  BearerToken
  SessionCookieCsrfVerified
  StdioLauncher
}

///|
/// Verified caller identity injected by the ingress adapter.
#derive(Debug, Eq)
pub(all) struct Principal {
  subject : String
  tenant : String
  scopes : Array[String]
  credential_mode : CredentialMode
}

///|
/// Checked authorization failure raised by `Policy::grant`.
/// Kept narrow so async cancellation bypasses `PolicyError` cleanly.
#derive(Debug, Eq)
pub(all) suberror PolicyError {
  Unauthenticated(String)
  Forbidden(String)
}

///|
pub impl @contract.IntoFault for PolicyError with fn fault(self) {
  match self {
    Unauthenticated(msg) => @contract.Fault::unauthorized(msg)
    Forbidden(msg) => @contract.Fault::forbidden(msg)
  }
}

///|
/// Explicit authorization boundary: static `scopes` are checked pre-decode and
/// published to discovery; `grant` constructs the handler's typed capability `C`.
pub struct Policy[Env, C] {
  scopes : Array[String]
  require_auth : Bool
  grant : async (Env, Principal) -> C raise PolicyError
}

///|
pub fn[Env, C] Policy::new(
  scopes~ : Array[String] = [],
  require_auth~ : Bool = true,
  grant~ : async (Env, Principal) -> C raise PolicyError,
) -> Policy[Env, C] {
  { scopes, require_auth, grant, }
}

///|
/// Stored outcome for cross-transport idempotent replay.
#derive(Debug, Eq)
pub(all) struct StoredReplay {
  digest : String
  output : Json
}

///|
/// First-class core trait for cross-transport idempotency storage.
/// Ships with an in-memory default for zero-port tests; production apps plug
/// in a transactional SQL/KV store without changing core or handlers.
pub(open) trait IdempotencyStore {
  async fn lookup(Self, String) -> StoredReplay?
  async fn record(Self, String, StoredReplay) -> Unit
}

///|
/// Zero-dependency in-memory `IdempotencyStore` for deterministic tests.
pub struct MemoryIdempotencyStore {
  priv entries : Map[String, StoredReplay]
}

///|
pub fn MemoryIdempotencyStore::new() -> MemoryIdempotencyStore {
  { entries: Map([]), }
}

///|
pub impl IdempotencyStore for MemoryIdempotencyStore with fn lookup(self, key) {
  self.entries.get(key)
}

///|
pub impl IdempotencyStore for MemoryIdempotencyStore with fn record(
  self,
  key,
  entry,
) {
  self.entries[key] = entry
}

///|
/// Machine-readable execution trace emitted for every invocation (redacted).
#derive(Debug, Eq)
pub(all) struct TraceEvent {
  op_name : String
  subject : String?
  redacted_input : Json?
  succeeded : Bool
  replayed : Bool
  fault_code : String?
}

///|
/// First-class core trait for structured observability consumed by debugging agents.
pub(open) trait TraceSink {
  fn emit(Self, TraceEvent) -> Unit
}

///|
pub struct MemoryTraceSink {
  events : Array[TraceEvent]
}

///|
pub fn MemoryTraceSink::new() -> MemoryTraceSink {
  { events: [], }
}

///|
pub impl TraceSink for MemoryTraceSink with fn emit(self, event) {
  self.events.push(event)
}

///|
#derive(Debug, Eq)
pub(all) struct VerifyIssue {
  op_name : String
  code : String
  message : String
}

///|
/// Public metadata view for progressive discovery, OpenAPI, MCP, and `/llms.txt`.
#derive(Debug, Eq)
pub(all) struct OpMeta {
  name : String
  toolset : String
  summary : String
  effect : @contract.Effect
  idempotent : Bool
  scopes : Array[String]
  input_schema : Json
  output_schema : Json
  http : @contract.HttpBind?
  mcp : @contract.McpBind?
  fault_catalog : Array[@contract.Fault]
}

///|
/// Erased runtime invocation options (cross-transport replay key + pluggable traits).
pub struct CallOptions {
  replay_key : String?
  idempotency : &IdempotencyStore?
  trace : &TraceSink?
}

///|
pub fn CallOptions::default() -> CallOptions {
  { replay_key: None, idempotency: None, trace: None, }
}

///|
pub fn CallOptions::new(
  replay_key? : String,
  idempotency? : &IdempotencyStore,
  trace? : &TraceSink,
) -> CallOptions {
  { replay_key, idempotency, trace, }
}

///|
/// Opaque, type-erased operation stored in `App[Env]`.
/// Domain errors are returned as `Err(Fault)`; async cancellation and
/// infrastructure errors propagate via `raise`.
pub struct Op[Env] {
  meta : OpMeta
  priv call_erased : async (Env, Principal?, Json, CallOptions) -> Result[
    Json,
    @contract.Fault,
  ]
  priv self_check : (Bool) -> Array[VerifyIssue]
}

///|
pub fn[Env] Op::meta(self : Op[Env]) -> OpMeta {
  self.meta
}

///|
fn emit_trace(sink : &TraceSink?, event : TraceEvent) -> Unit {
  if sink is Some(s) {
    s.emit(event)
  }
}

///|
/// Canonical bounded generic constructor that ties `OpSpec[I, O, E]`,
/// `Policy[Env, C]`, and narrow handler `async (C, I) -> O raise E` together,
/// then erases them into an opaque `Op[Env]`.
pub fn[Env, C, I : Eq, O : Eq, E : Error + @contract.IntoFault] bind(
  spec : @contract.OpSpec[I, O, E],
  policy : Policy[Env, C],
  run : async (C, I) -> O raise E,
) -> Op[Env] {
  let fault_catalog = spec.error_samples.map(e => @contract.IntoFault::fault(e))
  let meta : OpMeta = {
    name: spec.name,
    toolset: spec.toolset,
    summary: spec.summary,
    effect: spec.effect,
    idempotent: spec.idempotent,
    scopes: policy.scopes,
    input_schema: spec.input.json_schema(),
    output_schema: spec.output.json_schema(),
    http: spec.http,
    mcp: spec.mcp,
    fault_catalog,
  }
  let self_check = fn(strict : Bool) -> Array[VerifyIssue] {
    let issues : Array[VerifyIssue] = []
    if strict && spec.input_samples.length() == 0 {
      issues.push({
        op_name: spec.name,
        code: "verify.missing_input_sample",
        message: "strict verification requires at least one input sample",
      })
    }
    if strict && spec.output_samples.length() == 0 {
      issues.push({
        op_name: spec.name,
        code: "verify.missing_output_sample",
        message: "strict verification requires at least one output sample",
      })
    }
    for sample in spec.input_samples {
      let encoded = spec.input.encode(sample)
      match spec.input.decode(encoded) {
        Ok(decoded) =>
          if decoded != sample {
            issues.push({
              op_name: spec.name,
              code: "verify.input_roundtrip_mismatch",
              message: "input sample did not round-trip identically",
            })
          }
        Err(_) =>
          issues.push({
            op_name: spec.name,
            code: "verify.input_roundtrip_failed",
            message: "encoded input sample failed schema decoding",
          })
      }
    }
    for sample in spec.output_samples {
      let encoded = spec.output.encode(sample)
      match spec.output.decode(encoded) {
        Ok(decoded) =>
          if decoded != sample {
            issues.push({
              op_name: spec.name,
              code: "verify.output_roundtrip_mismatch",
              message: "output sample did not round-trip identically",
            })
          }
        Err(_) =>
          issues.push({
            op_name: spec.name,
            code: "verify.output_roundtrip_failed",
            message: "encoded output sample failed schema decoding",
          })
      }
    }
    let seen_codes : Array[String] = []
    for f in fault_catalog {
      if f.code.trim().to_owned() == "" {
        issues.push({
          op_name: spec.name,
          code: "verify.empty_fault_code",
          message: "fault sample has an empty code",
        })
      } else if seen_codes.contains(f.code) {
        issues.push({
          op_name: spec.name,
          code: "verify.duplicate_fault_code",
          message: "duplicate fault code '\{f.code}' in error samples",
        })
      } else {
        seen_codes.push(f.code)
      }
      if f.hint is None {
        issues.push({
          op_name: spec.name,
          code: "verify.missing_fault_hint",
          message: "fault '\{f.code}' should provide a remediation hint",
        })
      }
    }
    issues
  }
  let call_erased : async (Env, Principal?, Json, CallOptions) -> Result[
    Json,
    @contract.Fault,
  ] = async fn(env, principal_opt, raw_json, opts) {
    let principal = match principal_opt {
      None => {
        let fault = @contract.Fault::unauthorized(
          "authentication required for '\{spec.name}'",
        )
        emit_trace(opts.trace, {
          op_name: spec.name,
          subject: None,
          redacted_input: None,
          succeeded: false,
          replayed: false,
          fault_code: Some(fault.code),
        })
        return Err(fault)
      }
      Some(p) => p
    }
    for req_scope in policy.scopes {
      if !principal.scopes.contains(req_scope) {
        let fault = @contract.Fault::forbidden(
          "missing scope '\{req_scope}'",
          required_scope=req_scope,
        )
        emit_trace(opts.trace, {
          op_name: spec.name,
          subject: Some(principal.subject),
          redacted_input: None,
          succeeded: false,
          replayed: false,
          fault_code: Some(fault.code),
        })
        return Err(fault)
      }
    }

    let cap = (policy.grant)(env, principal) catch {
      e => {
        let fault = @contract.IntoFault::fault(e)
        emit_trace(opts.trace, {
          op_name: spec.name,
          subject: Some(principal.subject),
          redacted_input: None,
          succeeded: false,
          replayed: false,
          fault_code: Some(fault.code),
        })
        return Err(fault)
      }
    }

    let input = match spec.input.decode(raw_json) {
      Err(field_errors) => {
        let fault = @contract.Fault::validation(field_errors)
        emit_trace(opts.trace, {
          op_name: spec.name,
          subject: Some(principal.subject),
          redacted_input: None,
          succeeded: false,
          replayed: false,
          fault_code: Some(fault.code),
        })
        return Err(fault)
      }
      Ok(v) => v
    }
    let redacted_in = spec.input.redact(input)

    let replay_slot : (String, String, &IdempotencyStore)? = match
      (opts.replay_key, opts.idempotency) {
      (Some(key), Some(store)) => {
        let scope_key = "\{principal.tenant}:\{principal.subject}:\{spec.name}:\{key}"
        let digest = spec.input.encode(input).stringify()
        match store.lookup(scope_key) {
          Some(stored) =>
            if stored.digest != digest {
              let fault = @contract.Fault::conflict(
                code="idempotency.digest_mismatch",
                message="replay key reused with different arguments",
                retryable=false,
                hint="Generate a fresh idempotency key for different arguments.",
              )
              emit_trace(opts.trace, {
                op_name: spec.name,
                subject: Some(principal.subject),
                redacted_input: Some(redacted_in),
                succeeded: false,
                replayed: false,
                fault_code: Some(fault.code),
              })
              return Err(fault)
            } else {
              emit_trace(opts.trace, {
                op_name: spec.name,
                subject: Some(principal.subject),
                redacted_input: Some(redacted_in),
                succeeded: true,
                replayed: true,
                fault_code: None,
              })
              return Ok(stored.output)
            }
          None => Some((scope_key, digest, store))
        }
      }
      _ => None
    }

    let outcome : Result[O, @contract.Fault] = try run(cap, input) catch {
      e => Err(@contract.IntoFault::fault(e))
    } noraise {
      out => Ok(out)
    }

    match outcome {
      Err(fault) => {
        emit_trace(opts.trace, {
          op_name: spec.name,
          subject: Some(principal.subject),
          redacted_input: Some(redacted_in),
          succeeded: false,
          replayed: false,
          fault_code: Some(fault.code),
        })
        Err(fault)
      }
      Ok(out) => {
        let encoded = spec.output.encode(out)
        if replay_slot is Some((scope_key, digest, store)) {
          store.record(scope_key, { digest, output: encoded, })
        }
        emit_trace(opts.trace, {
          op_name: spec.name,
          subject: Some(principal.subject),
          redacted_input: Some(redacted_in),
          succeeded: true,
          replayed: false,
          fault_code: None,
        })
        Ok(encoded)
      }
    }
  }
  { meta, call_erased, self_check, }
}

///|
/// Explicit, loudly labelled HTTP-only escape hatch (pages, SSE streams,
/// raw webhooks). Invisible to MCP and audited by `App::verify`.
#derive(Debug, Eq)
pub(all) struct RawRoute {
  verb : @contract.HttpMethod
  path : String
  reason : String
}

///|
/// Core Sans-IO application registry and dispatcher.
pub struct App[Env] {
  priv ops : Array[Op[Env]]
  priv raw_routes : Array[RawRoute]
}

///|
pub fn[Env] App::new() -> App[Env] {
  { ops: [], raw_routes: [], }
}

///|
pub fn[Env] App::add(self : App[Env], op : Op[Env]) -> Unit {
  self.ops.push(op)
}

///|
pub fn[Env] App::raw_route(self : App[Env], route : RawRoute) -> Unit {
  self.raw_routes.push(route)
}

///|
fn is_wire_safe_tool_name(name : String) -> Bool {
  if name.length() == 0 {
    return false
  }
  for ch in name {
    let ok = (ch >= 'a' && ch <= 'z') ||
      (ch >= 'A' && ch <= 'Z') ||
      (ch >= '0' && ch <= '9') ||
      ch == '_' ||
      ch == '-'
    if !ok {
      return false
    }
  }
  true
}

///|
/// Static graph verification executed inside `moon test` with zero ports.
pub fn[Env] App::verify(
  self : App[Env],
  strict~ : Bool = true,
) -> Array[VerifyIssue] {
  let issues : Array[VerifyIssue] = []
  let seen_names : Array[String] = []
  let seen_mcp_names : Array[String] = []

  for op in self.ops {
    let m = op.meta
    if m.name.trim().to_owned() == "" {
      issues.push({
        op_name: m.name,
        code: "verify.empty_name",
        message: "op name must not be empty",
      })
    } else if seen_names.contains(m.name) {
      issues.push({
        op_name: m.name,
        code: "verify.duplicate_name",
        message: "duplicate op name '\{m.name}'",
      })
    } else {
      seen_names.push(m.name)
    }
    if m.summary.trim().to_owned() == "" {
      issues.push({
        op_name: m.name,
        code: "verify.empty_summary",
        message: "op summary must not be empty",
      })
    }
    if m.mcp is Some(mcp) {
      if !is_wire_safe_tool_name(mcp.tool_name) {
        issues.push({
          op_name: m.name,
          code: "verify.invalid_mcp_tool_name",
          message: "MCP tool name '\{mcp.tool_name}' must match [A-Za-z0-9_-]+ (no dots)",
        })
      } else if seen_mcp_names.contains(mcp.tool_name) {
        issues.push({
          op_name: m.name,
          code: "verify.duplicate_mcp_tool_name",
          message: "duplicate MCP tool name '\{mcp.tool_name}'",
        })
      } else {
        seen_mcp_names.push(mcp.tool_name)
      }
    }
    for issue in (op.self_check)(strict) {
      issues.push(issue)
    }
  }

  for route in self.raw_routes {
    if route.reason.trim().to_owned() == "" {
      issues.push({
        op_name: route.path,
        code: "verify.raw_route_missing_reason",
        message: "RawRoute must state why it cannot be an Op",
      })
    }
  }
  issues
}

///|
/// Progressive discovery: list distinct toolsets without dumping full schemas.
pub fn[Env] App::list_toolsets(self : App[Env]) -> Array[String] {
  let out : Array[String] = []
  for op in self.ops {
    if !out.contains(op.meta.toolset) {
      out.push(op.meta.toolset)
    }
  }
  out
}

///|
/// Progressive discovery: list ops filtered by toolset and caller scopes.
pub fn[Env] App::discover(
  self : App[Env],
  toolset? : String,
  principal? : Principal,
) -> Array[OpMeta] {
  let out : Array[OpMeta] = []
  for op in self.ops {
    let m = op.meta
    if toolset is Some(ts) && m.toolset != ts {
      continue
    }
    let allowed = match principal {
      None => m.scopes.length() == 0
      Some(p) => m.scopes.iter().all(s => p.scopes.contains(s))
    }
    if allowed {
      out.push(m)
    }
  }
  out
}

///|
/// Invoke a registered operation directly in memory (used by HTTP/MCP adapters
/// and zero-port deterministic tests).
pub async fn[Env] App::invoke(
  self : App[Env],
  op_name : String,
  env : Env,
  principal : Principal?,
  raw_json : Json,
  options~ : CallOptions = CallOptions::default(),
) -> Result[Json, @contract.Fault] {
  for op in self.ops {
    if op.meta.name == op_name {
      return (op.call_erased)(env, principal, raw_json, options)
    }
  }
  Err(
    @contract.Fault::not_found(
      code="op.not_found",
      message="unknown operation '\{op_name}'",
      hint="Discover available operations via App::discover or /llms.txt.",
    ),
  )
}
