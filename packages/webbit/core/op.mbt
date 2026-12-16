///|
/// Static contract violation reported by `App::verify`, `Router::verify`, or `McpServer::verify`.
#derive(Debug, Eq)
pub struct VerifyIssue {
  op_name : String
  code : String
  message : String
}

///|
/// Construct a `VerifyIssue` identifying an offending `op_name`, diagnostic `code`, and `message`.
pub fn VerifyIssue::new(
  op_name~ : String,
  code~ : String,
  message~ : String,
) -> VerifyIssue {
  { op_name, code, message, }
}

///|
/// Read-only public metadata view for discovery, OpenAPI, MCP, and `/llms.txt`.
#derive(Debug, Eq)
pub struct OpMeta {
  name : String
  toolset : String
  summary : String
  access : @spec.Access
  effect : @spec.Effect
  idempotent : Bool
  replay : @spec.ReplayPolicy
  input_schema : Json
  output_schema : Json
  http : @spec.HttpBind?
  mcp : @spec.McpBind?
  webmcp : @spec.WebMcpBind?
  fault_catalog : Array[@spec.Fault]
  reconcile_ops : Array[String]
  revision_pointer : String?
  /// Whether this binding can reject a caller on authorization grounds, from
  /// either its `Policy` grant or a per-record `authorize`. Read `access` for
  /// who may call; read this for whether `auth.*` is reachable.
  priv can_raise_auth_fault : Bool
}

///|
/// Server-scoped runtime infrastructure wired once per server / harness.
pub struct RuntimeDeps {
  idempotency : &IdempotencyStore?
  trace : &TraceSink?
  replay_ttl_ms : Int32
  priv deadline_expired : (() -> Bool)?
}

///|
/// Construct empty `RuntimeDeps` with no idempotency store, no trace sink, and a 24h replay TTL.
pub fn RuntimeDeps::default() -> RuntimeDeps {
  RuntimeDeps::new()
}

///|
/// Construct `RuntimeDeps` wiring optional `idempotency`, `trace`, and `replay_ttl_ms` (default 24h).
pub fn RuntimeDeps::new(
  idempotency? : &IdempotencyStore,
  trace? : &TraceSink,
  replay_ttl_ms~ : Int32 = 86_400_000,
) -> RuntimeDeps {
  { idempotency, trace, replay_ttl_ms, deadline_expired: None, }
}

///|
/// Attach a host deadline signal to one invocation. If the host cancels a
/// running handler after expiry, its pending write needs reconciliation.
pub fn RuntimeDeps::with_deadline(
  self : RuntimeDeps,
  expired : (() -> Bool)?,
) -> RuntimeDeps {
  match expired {
    None => self
    Some(_) => { ..self, deadline_expired: expired, }
  }
}

///|
fn unknown_write_outcome(reconcile_ops : Array[String]) -> @spec.Fault {
  @spec.Fault::outcome_unknown(
    message="the previous write has no confirmed result",
    suggested_ops=reconcile_ops.copy(),
  )
}

///|
/// Reverse `@schema.escape_pointer_token`: `~1` -> `/` and `~0` -> `~`.
/// RFC 6901 allows `~` only in those two escapes, so a bare `~` (including a
/// trailing one) is a malformed pointer rather than a literal tilde. Returning
/// the reason instead of silently passing it through keeps a typo from
/// resolving to some other field, or to none at all.
fn unescape_pointer_token(token : String) -> Result[String, String] {
  let buf = StringBuilder()
  let chars = token.to_array()
  let mut i = 0
  while i < chars.length() {
    if chars[i] == '~' {
      if i + 1 >= chars.length() {
        return Err("ends with a bare '~'")
      }
      match chars[i + 1] {
        '0' => buf.write_char('~')
        '1' => buf.write_char('/')
        other =>
          return Err(
            "contains '~\{other}', but RFC 6901 allows only '~0' and '~1'",
          )
      }
      i += 2
      continue
    }
    buf.write_char(chars[i])
    i += 1
  }
  Ok(buf.to_string())
}

///|
/// True when this exact node carries the secret marker, ignoring its subtree.
/// A container is crossable even when a *sibling* below it is secret, because
/// the server redacts only the marked field, so the subtree is not consulted.
fn is_write_only_node(node : Json) -> Bool {
  match node {
    Object(m) => m.get("writeOnly") == Some(Json::boolean(true))
    _ => false
  }
}

///|
/// Resolve an RFC 6901 pointer against a declared input JSON Schema, descending
/// through `properties` and unwrapping `nullable(...)` branches on the way.
/// Returns the reason the pointer is unusable, or `None` when it names a
/// readable field an agent can re-pin after an optimistic-lock conflict.
fn revision_pointer_defect(input_schema : Json, pointer : String) -> String? {
  if pointer == "" {
    return Some("must name a field, not the input root")
  }
  if !pointer.has_prefix("/") {
    return Some("must be an RFC 6901 pointer starting with '/'")
  }
  let mut node = input_schema
  let mut first = true
  for part in pointer.split("/") {
    if first {
      first = false
      continue
    }
    let token = match unescape_pointer_token(part.to_owned()) {
      Ok(t) => t
      Err(reason) => return Some(reason)
    }
    if token == "" {
      return Some("contains an empty reference token")
    }
    // `nullable(x).secret()` marks the `anyOf` wrapper, not the branch inside
    // it, so the wrapper has to be inspected before unwrapping discards it.
    let unwrapped = @schema.unwrap_nullable_schema(node)
    if is_write_only_node(node) || is_write_only_node(unwrapped) {
      return Some("crosses write-only field, so it can never be read back")
    }
    guard unwrapped is Object(m) else {
      return Some("'\{token}' has no declared parent schema")
    }
    guard m.get("properties") is Some(Object(props)) else {
      return Some("'\{token}' is not a declared object property")
    }
    guard props.get(token) is Some(child) else {
      return Some("'\{token}' is not a declared object property")
    }
    node = child
  }
  if @schema.json_contains_write_only(node) {
    return Some("names a write-only field, so it can never be read back")
  }
  None
}

///|
fn collect_reconcile_ops(
  explicit : Array[String],
  fault_catalog : Array[@spec.Fault],
) -> Array[String] {
  let out : Array[String] = []
  let seen : Set[String] = Set([])
  for op_name in explicit {
    let trimmed = op_name.trim().to_owned()
    if trimmed != "" && seen.insert_and_check(trimmed) {
      out.push(trimmed)
    }
  }
  if out.is_empty() {
    for f in fault_catalog {
      if f.write_outcome == Unknown {
        for op_name in f.suggested_ops {
          let trimmed = op_name.trim().to_owned()
          if trimmed != "" && seen.insert_and_check(trimmed) {
            out.push(trimmed)
          }
        }
      }
    }
  }
  out
}

///|
/// Per-request metadata carried into `App::invoke`.
#derive(Debug, Eq)
pub struct RequestMeta {
  replay_key : String?
}

///|
/// Construct empty `RequestMeta` with no idempotency replay key.
pub fn RequestMeta::default() -> RequestMeta {
  { replay_key: None, }
}

///|
/// Construct `RequestMeta` with an optional client-supplied `replay_key`.
pub fn RequestMeta::new(replay_key? : String) -> RequestMeta {
  { replay_key, }
}

///|
/// Opaque, type-erased operation stored in `App[Env]`.
pub struct Op[Env] {
  meta : OpMeta
  priv describe : () -> OpMeta
  priv call_erased : async (
    Env,
    Principal?,
    () -> Result[Json, @spec.Fault],
    RuntimeDeps,
    () -> Result[RequestMeta, @spec.Fault],
  ) -> Result[Json, @spec.Fault]
  priv self_check : (Bool, Set[String], Projections, RouteChecks) -> Array[
    VerifyIssue,
  ]
}

///|
/// Return an independent snapshot of the bound declaration.
pub fn[Env] Op::meta(self : Op[Env]) -> OpMeta {
  (self.describe)()
}

///|
fn copy_access(access : @spec.Access) -> @spec.Access {
  match access {
    Public => Public
    Authenticated(scopes) => Authenticated(scopes.copy())
  }
}

///|
/// Validate the encoded result before reporting success. A write that returns
/// normally is settled even if its output violates the contract. Raising or
/// cancellation before return requires app rollback. Host deadline cancellation
/// retains the claim for reconciliation. Other cancellations attempt release.
///
/// Canonical bounded generic constructor tying `OpSpec[I, O, E]`, `Policy[Env, C]`,
/// and narrow handler `async (C, I) -> O raise E` into an erased `Op[Env]`.
/// Optional `authorize` runs after input decoding and `Policy` grant, and before
/// `IdempotencyStore::begin`, so resource-level revocations block replays too.
pub fn[Env, C, I : Eq, O : Eq, E : Error + @spec.IntoFault] bind(
  spec : @spec.OpSpec[I, O, E],
  policy : Policy[Env, C],
  run : async (C, I) -> O raise E,
  authorize? : async (C, I) -> Unit raise PolicyError,
) -> Op[Env] {
  let access = copy_access(policy.access)
  let invalid_replay = spec.replay == Required &&
    (spec.effect == ReadOnly || access is Public)
  let fault_catalog = spec.error_samples.map(e => {
    @spec.IntoFault::fault(e).copy()
  })
  let effective_reconcile_ops = collect_reconcile_ops(
    spec.reconcile_ops,
    fault_catalog,
  )
  let describe = fn() -> OpMeta {
    {
      name: spec.name,
      toolset: spec.toolset,
      summary: spec.summary,
      access: copy_access(access),
      effect: spec.effect,
      idempotent: spec.idempotent,
      replay: spec.replay,
      input_schema: spec.input.json_schema(),
      output_schema: spec.output.json_schema(),
      http: spec.http,
      mcp: spec.mcp,
      webmcp: spec.webmcp,
      fault_catalog: fault_catalog.map(f => f.copy()),
      reconcile_ops: effective_reconcile_ops.copy(),
      revision_pointer: spec.revision_pointer,
      can_raise_auth_fault: policy.can_reject || authorize is Some(_),
    }
  }
  let self_check = fn(
    strict : Bool,
    all_op_names : Set[String],
    targets : Projections,
    checks : RouteChecks,
  ) -> Array[VerifyIssue] {
    let issues : Array[VerifyIssue] = []
    let push_issue = fn(code : String, message : String) {
      issues.push({ op_name: spec.name, code, message, })
    }
    if invalid_replay {
      push_issue(
        "verify.invalid_replay_policy", "required replay needs a write operation and an authenticated policy",
      )
    }
    for
      (direction, errors) in [
        ("input", spec.input.default_errors()),
        ("output", spec.output.default_errors()),
      ] {
      for (pointer, code) in errors {
        push_issue(
          "verify.invalid_default",
          "invalid \{direction} default at \{pointer} (\{code})",
        )
      }
    }
    let check_http = !(targets is McpOnly)
    let http_bound = check_http &&
      (spec.http is Some(_) || spec.webmcp is Some(_))
    let mcp_bound = !(targets is HttpOnly) && spec.mcp is Some(_)
    if (http_bound || mcp_bound) && !spec.input.is_object() {
      push_issue(
        "verify.non_object_input", "HTTP, MCP, and WebMCP bound operations must declare an object root input schema",
      )
    }
    let path_params : Set[String] = Set([])
    if check_http && spec.http is Some(http) {
      if spec.effect != ReadOnly && http.verb.is_safe() {
        push_issue(
          "verify.unsafe_effect_on_safe_method",
          "non-ReadOnly operation cannot bind to safe HTTP method \{http.verb.as_str()}",
        )
      }
      if @spec.parse_route_path(http.path) is Ok(segments) {
        let mut path_bound = true
        for seg in segments {
          if seg is Param(param) {
            path_params.insert(param)
            if !spec.input.has_scalar_property(param) {
              path_bound = false
              push_issue(
                "verify.unbound_path_param",
                "path parameter '{\{param}}' must exist as a scalar top-level field in input schema",
              )
            }
          }
        }
        let body = http.verb is (Post | Put | Patch)
        if strict &&
          path_bound &&
          spec.input.is_object() &&
          (body || !path_params.is_empty()) {
          checks.check_samples(
            http,
            segments,
            spec.input,
            spec.input_samples,
            push_issue,
          )
        }
        if !body {
          if spec.input.is_dynamic_map() {
            push_issue(
              "verify.unrepresentable_query_field",
              "dynamic map root input on \{http.verb.as_str()} route cannot be represented as typed URL query parameters",
            )
          }
          let errors = spec.input.query_errors(path_params)
          for (field, code) in errors {
            let hint = if code == "verify.query_empty_array_unrepresentable" {
              "use POST, default to [] or require at least one item"
            } else {
              "use POST or a lossless scalar representation"
            }
            push_issue(
              code,
              "field '\{field}' on \{http.verb.as_str()} cannot be represented in a query: \{hint}",
            )
          }
          if errors.is_empty() && !spec.input.is_dynamic_map() {
            for index, sample in spec.input_samples {
              if spec.input.roundtrips_via_query(sample, path_params)
                is Err(msg) {
                push_issue(
                  "verify.query_roundtrip_mismatch",
                  "\{http.verb.as_str()} sample \{index}: \{msg}",
                )
              }
            }
          }
        }
      }
    }
    if check_http && spec.webmcp is Some(wm) {
      if wm.auto_submit && spec.effect != ReadOnly {
        push_issue(
          "verify.webmcp_unsafe_autosubmit", "WebMCP auto_submit=true is forbidden for non-ReadOnly operations",
        )
      }
      if spec.input.contains_secret() || spec.output.contains_secret() {
        push_issue(
          "verify.webmcp_secret_schema", "WebMCP bound operations must not carry secret (writeOnly) input or output fields",
        )
      }
      if spec.input.is_dynamic_map() {
        push_issue(
          "verify.webmcp_unrepresentable_input", "WebMCP dynamic map root input cannot be projected to declarative HTML forms",
        )
      }
      for bad_field in spec.input.unrepresentable_webmcp_properties(path_params) {
        push_issue(
          "verify.webmcp_unrepresentable_input",
          "WebMCP field '\{bad_field}' cannot be represented losslessly in declarative HTML form controls",
        )
      }
      if spec.input.json_schema() is Object(root_m) &&
        root_m.get("properties") is Some(Object(props)) {
        for fname, fschema in props {
          if fname == "_csrf" {
            push_issue(
              "verify.webmcp_reserved_field", "field name '_csrf' is reserved for form CSRF protection",
            )
          }
          if path_params.contains(fname) {
            continue
          }
          let has_desc = match fschema {
            Object(fm) =>
              match fm.get("description") {
                Some(String(d)) => d.trim().to_owned() != ""
                _ =>
                  match fm.get("anyOf") {
                    Some(Array(branches)) => {
                      let mut ok = false
                      for branch in branches {
                        if branch is Object(bm) &&
                          bm.get("type") != Some(Json::string("null")) &&
                          bm.get("description") is Some(String(d)) &&
                          d.trim().to_owned() != "" {
                          ok = true
                        }
                      }
                      ok
                    }
                    _ => false
                  }
              }
            _ => false
          }
          if !has_desc {
            push_issue(
              "verify.webmcp_missing_field_desc",
              "WebMCP field '\{fname}' must declare a non-empty desc for toolparamdescription and form labels",
            )
          }
        }
      }
      for sample in spec.input_samples {
        if spec.input.roundtrips_via_form(sample, path_params) is Err(msg) {
          push_issue("verify.webmcp_form_roundtrip_mismatch", msg)
        }
      }
    }
    if strict && spec.input_samples.length() == 0 {
      push_issue(
        "verify.missing_input_sample", "strict verification requires at least one input sample",
      )
    }
    if strict && spec.output_samples.length() == 0 {
      push_issue(
        "verify.missing_output_sample", "strict verification requires at least one output sample",
      )
    }
    for sample in spec.input_samples {
      match spec.input.decode(spec.input.encode(sample)) {
        Ok(decoded) =>
          if decoded != sample {
            push_issue(
              "verify.input_roundtrip_mismatch", "input sample did not round-trip identically",
            )
          }
        Err(_) =>
          push_issue(
            "verify.input_roundtrip_failed", "encoded input sample failed schema decoding",
          )
      }
    }
    for sample in spec.output_samples {
      match spec.output.decode(spec.output.encode(sample)) {
        Ok(decoded) =>
          if decoded != sample {
            push_issue(
              "verify.output_roundtrip_mismatch", "output sample did not round-trip identically",
            )
          }
        Err(_) =>
          push_issue(
            "verify.output_roundtrip_failed", "encoded output sample failed schema decoding",
          )
      }
    }
    let seen_codes : Set[String] = Set([])
    for f in fault_catalog {
      if f.code.trim().to_owned() == "" {
        push_issue("verify.empty_fault_code", "fault sample has an empty code")
      } else if !seen_codes.insert_and_check(f.code) {
        push_issue(
          "verify.duplicate_fault_code",
          "duplicate fault code '\{f.code}' in error samples",
        )
      }
      if f.hint is None {
        push_issue(
          "verify.missing_fault_hint",
          "fault '\{f.code}' should provide a remediation hint",
        )
      }
      for suggested in f.suggested_ops {
        if !all_op_names.contains(suggested) {
          push_issue(
            "verify.unknown_suggested_op",
            "fault '\{f.code}' suggests unregistered op '\{suggested}'",
          )
        }
      }
    }
    if spec.revision_pointer is Some(rev_pointer) {
      if revision_pointer_defect(spec.input.json_schema(), rev_pointer)
        is Some(reason) {
        push_issue(
          "verify.invalid_revision_pointer",
          "revision_pointer '\{rev_pointer}' \{reason}",
        )
      }
    }
    for reconcile in spec.reconcile_ops {
      if !all_op_names.contains(reconcile) {
        push_issue(
          "verify.unknown_reconcile_op",
          "reconcile_ops references unregistered op '\{reconcile}'",
        )
      }
    }
    issues
  }
  let call_erased : async (
    Env,
    Principal?,
    () -> Result[Json, @spec.Fault],
    RuntimeDeps,
    () -> Result[RequestMeta, @spec.Fault],
  ) -> Result[Json, @spec.Fault] = async fn(
    env,
    principal_opt,
    load_input,
    deps,
    load_req,
  ) {
    let tenant = match principal_opt {
      Some(p) => Some(p.tenant)
      None => None
    }
    let subject = match principal_opt {
      Some(p) => Some(p.subject)
      None => None
    }
    let trace_result = fn(
      redacted_input : Json?,
      replayed : Bool,
      result : Result[Json, @spec.Fault],
      cause_code : String?,
    ) -> Result[Json, @spec.Fault] {
      emit_trace(deps.trace, {
        op_name: spec.name,
        tenant,
        subject,
        redacted_input,
        succeeded: result is Ok(_),
        replayed,
        cause_code,
        fault_code: match result {
          Ok(_) => None
          Err(fault) => Some(fault.code)
        },
      })
      result
    }
    let trace_fail = fn(redacted_input : Json?, fault : @spec.Fault) {
      trace_result(redacted_input, false, Err(fault), None)
    }

    if check_access(access, principal_opt, spec.name) is Some(fault) {
      return trace_fail(None, fault)
    }
    if invalid_replay {
      return trace_fail(
        None,
        @spec.Fault::internal(
          "invalid replay policy for '\{spec.name}'",
          code="internal.invalid_replay_policy",
          hint="The operation must be an authenticated write. Contact the service operator.",
        ),
      )
    }

    let cap = (policy.grant_fn)(env, principal_opt) catch {
      e => return trace_fail(None, @spec.IntoFault::fault(e))
    }

    let req = match load_req() {
      Err(fault) => return trace_fail(None, fault)
      Ok(meta) => meta
    }
    let replay_key = match spec.replay {
      // Existing in-process keys are opaque. Trimming them could miss a saved result.
      Optional => req.replay_key
      Required => {
        let key = req.replay_key.unwrap_or("").trim()
        guard key.iter().any(c => !c.is_whitespace()) else {
          return trace_fail(
            None,
            @spec.Fault::validation(
              [],
              code="idempotency.key_required",
              message="this write requires a non-empty idempotency key",
              hint="Choose one key before submitting this write. Reuse it with unchanged arguments for retries.",
            ),
          )
        }
        Some(key.to_owned())
      }
    }

    let raw_json = match load_input() {
      Err(fault) => return trace_fail(None, fault)
      Ok(j) => j
    }

    let input = match spec.input.decode(raw_json) {
      Err(field_errors) =>
        return trace_fail(None, @spec.Fault::validation(field_errors))
      Ok(v) => v
    }
    let redacted_in = spec.input.redact(input)

    if authorize is Some(check) {
      check(cap, input) catch {
        e => return trace_fail(Some(redacted_in), @spec.IntoFault::fault(e))
      }
    }

    let finish = fn(outcome : ReplayOutcome, replayed : Bool) {
      let result = match outcome {
        Succeeded(json) => Ok(json)
        OutputContractViolation =>
          // A non-ReadOnly operation reaches this point only after the handler
          // returned, so the mutation may already have committed.
          Err(
            if spec.effect == ReadOnly {
              @spec.Fault::internal(
                "operation '\{spec.name}' violated its output contract",
                code="internal.output_contract",
                hint="Report this output contract violation to the application owner.",
              )
            } else {
              @spec.Fault::outcome_unknown(
                code="internal.output_contract",
                message="operation '\{spec.name}' violated its output contract",
                category=Internal,
                hint="The write may have taken effect. Check the current state before proceeding. Do not retry with a new key.",
              )
            },
          )
      }
      trace_result(Some(redacted_in), replayed, result, None)
    }
    let active_lease : (ReplayLease, String, &IdempotencyStore)? = match
      (spec.effect, replay_key) {
      (ReadOnly, _) | (_, None) => None
      (_, Some(key)) => {
        guard principal_opt is Some(p) else {
          return trace_fail(
            Some(redacted_in),
            @spec.Fault::unauthorized(
              "idempotent replay requires an authenticated principal",
              code="idempotency.auth_required",
            ),
          )
        }
        guard deps.idempotency is Some(store) else {
          return trace_fail(
            Some(redacted_in),
            @spec.Fault::internal(
              "replay_key supplied but no IdempotencyStore is configured",
              code="idempotency.store_not_configured",
              hint="Replay is unavailable on this host. Stop and contact the service operator. Do not remove the key to retry.",
            ),
          )
        }
        let scope = ReplayScope::new(
          tenant=p.tenant,
          subject=p.subject,
          op_name=spec.name,
          key~,
        )
        let digest_sha256 = canonical_json_sha256(spec.input.encode(input))
        // An inner store may publish a claim before the outer begin returns.
        scope.acquiring = true
        defer {
          scope.acquiring = false
        }
        let claim = store.begin(scope, digest_sha256, deps.replay_ttl_ms) catch {
          _ =>
            return trace_fail(
              Some(redacted_in),
              @spec.Fault::transient(
                code="idempotency.store_unavailable",
                message="could not confirm replay claim",
                hint="Retry with the same idempotency key and unchanged arguments.",
              ),
            )
        }
        match claim {
          Replay(stored) => {
            // A durable receipt can outlive the output schema that produced it.
            if stored.outcome is Succeeded(json) &&
              spec.output.decode(json) is Err(_) {
              return finish(OutputContractViolation, true)
            }
            return finish(stored.outcome, true)
          }
          DigestMismatch =>
            return trace_fail(
              Some(redacted_in),
              @spec.Fault::conflict(
                code="idempotency.digest_mismatch",
                message="replay key reused with different arguments",
                retryable=false,
                hint="For a retry, restore the original arguments and keep the key. Use a fresh key only for a separate write.",
              ),
            )
          InFlight =>
            return trace_fail(
              Some(redacted_in),
              @spec.Fault::conflict(
                code="idempotency.in_flight",
                message="an identical request with this replay key is currently in progress",
                retryable=true,
                retry_after_ms=1000,
                hint="Wait briefly and retry with the same idempotency key.",
              ),
            )
          Uncertain =>
            return trace_fail(
              Some(redacted_in),
              unknown_write_outcome(effective_reconcile_ops),
            )
          CapacityExhausted =>
            return trace_fail(
              Some(redacted_in),
              @spec.Fault::transient(
                code="idempotency.capacity_exhausted",
                message="the replay capacity limit prevents claiming a new key",
                retryable=false,
                hint="The handler did not run. Keep the original key and unchanged arguments. Stop automatic retries until capacity is available.",
              ),
            )
          Claimed(lease) => {
            lease.active = true
            Some((lease, digest_sha256, store))
          }
        }
      }
    }

    let mut handler_exited = false
    let mut entered_complete = false
    defer (if active_lease is Some((lease, _, store)) {
      lease.active = false
      // Cancellation bypasses the handler's typed catch. A failed cleanup
      // must not replace the cancellation or leave the owner marked live.
      if !handler_exited && !entered_complete {
        // Once a required write starts, cancellation alone cannot prove
        // that a business transaction rolled back.
        if spec.replay == Required ||
          (deps.deadline_expired is Some(expired) && expired()) {
          let cause = match lease.abandon_claim(store) {
            Some(f) => Some(f.code)
            None => None
          }
          ignore(
            trace_result(
              Some(redacted_in),
              false,
              Err(unknown_write_outcome(effective_reconcile_ops)),
              cause,
            ),
          )
        } else if lease.release(store) is Some(fault) {
          ignore(trace_fail(Some(redacted_in), fault))
        }
      }
    })

    let outcome : Result[O, @spec.Fault] = try run(cap, input) catch {
      e => Err(@spec.IntoFault::fault(e))
    } noraise {
      out => Ok(out)
    }

    handler_exited = true
    match outcome {
      Err(fault) => {
        if active_lease is Some((lease, _, store)) {
          lease.active = false
          if fault.write_outcome == Unknown {
            let cause = match lease.abandon_claim(store) {
              Some(abandon_fault) => Some(abandon_fault.code)
              None => None
            }
            return trace_result(Some(redacted_in), false, Err(fault), cause)
          } else if lease.release(store) is Some(release_fault) {
            return trace_result(
              Some(redacted_in),
              false,
              Err(release_fault),
              Some(fault.code),
            )
          }
        }
        trace_fail(Some(redacted_in), fault)
      }
      Ok(out) => {
        // The handler may already have committed. Never release or abandon this
        // claim, even if validation fails or the store cannot confirm completion.
        let encoded = spec.output.encode(out)
        let terminal : ReplayOutcome = match spec.output.decode(encoded) {
          Ok(decoded) if decoded == out => Succeeded(encoded)
          _ => OutputContractViolation
        }
        if active_lease is Some((lease, digest_sha256, store)) {
          entered_complete = true
          store.complete(
            lease,
            StoredReplay::new(digest_sha256~, outcome=terminal),
          ) catch {
            _ =>
              return trace_fail(
                Some(redacted_in),
                @spec.Fault::outcome_unknown(
                  code="idempotency.settle_failed",
                  message="could not confirm idempotency settlement",
                  category=Internal,
                  hint="The write may have taken effect. Stop automatic retries and check the current state.",
                  suggested_ops=effective_reconcile_ops.copy(),
                ),
              )
          }
        }
        finish(terminal, false)
      }
    }
  }
  { meta: describe(), describe, call_erased, self_check, }
}
