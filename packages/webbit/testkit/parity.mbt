///|
/// Conformance check failure returned by the three-transport parity and
/// security suites when an invariant is violated.
#derive(Debug, Eq)
pub(all) enum ConformanceFailure {
  VerifyFailed(Array[@core.VerifyIssue])
  TransportError(String)
  OutputMismatch(String)
  FaultMismatch(String)
  TraceMismatch(String)
  MutationCountMismatch(expected~ : Int32, actual~ : Int32)
  SecurityViolation(String)
  PrivacyLeak(String)
}

///|
fn describe_write_outcome(outcome : @spec.WriteOutcome) -> String {
  match outcome {
    Known => "known"
    Unknown => "unknown"
  }
}

///|
fn[O] describe_mcp_failure(outcome : McpCallOutcome[O]) -> String {
  match outcome {
    ToolOk(_) => "unexpected ToolOk"
    ToolFault(fv, _) => "ToolFault(\{fv.code}, status=\{fv.status})"
    ProtocolError(code, msg) => "ProtocolError(\{code}: \{msg})"
    HttpError(status, _, body) => "HttpError(\{status}: \{body})"
    BuildError(msg) => "BuildError(\{msg})"
    DecodeError(msg) => "DecodeError(\{msg})"
  }
}

///|
fn check_leg_trace(
  events : Array[@core.TraceEvent],
  start_idx : Int32,
  op_name : String,
  expected_replayed : Bool,
  leg_label : String,
) -> ConformanceFailure? {
  let matching : Array[@core.TraceEvent] = []
  for i = start_idx; i < events.length(); i = i + 1 {
    if events[i].op_name == op_name {
      matching.push(events[i])
    }
  }
  if matching.length() != 1 {
    return Some(
      TraceMismatch(
        "\{leg_label}: expected 1 trace event for '\{op_name}', observed \{matching.length()}",
      ),
    )
  }
  let ev = matching[0]
  if !ev.succeeded {
    return Some(
      TraceMismatch("\{leg_label}: trace for '\{op_name}' recorded failure"),
    )
  }
  if ev.replayed != expected_replayed {
    return Some(
      TraceMismatch(
        "\{leg_label}: expected replayed=\{expected_replayed} for '\{op_name}', got \{ev.replayed}",
      ),
    )
  }
  None
}

///|
/// Run the decisive three-transport parity check for a mutating `OpSpec`:
/// 0. Assert `harness.verify(strict=true) == []` (`VerifyFailed` on any issue).
/// 1. Execute via HTTP (`Router::handle`) with `replay_key`, checking exact
///    `spec.http.success_status` and trace `replayed == false`.
/// 2. Replay via Streamable HTTP `POST /mcp`, checking identical typed `O`,
///    trace `replayed == true`, and `mutations == before + 1`.
/// 3. Replay via STDIO (`StdioSession` with `StdioLauncher`), checking identical
///    typed `O`, trace `replayed == true`, and `mutations == before + 1`.
/// Note: `stdio_identity` must have the same `subject` and `tenant` as the
/// principal authenticated by `http_headers` so all three legs share one replay scope.
pub async fn[Env, I, O : Eq, E] check_three_transport_replay_parity(
  harness : TestHarness[Env],
  spec : @spec.OpSpec[I, O, E],
  env : Env,
  input : I,
  http_headers~ : Array[(String, String)],
  stdio_identity~ : @core.Identity,
  replay_key~ : String,
  get_mutations~ : (Env) -> Int32,
) -> Result[O, ConformanceFailure] {
  let verify_issues = harness.verify(strict=true)
  if verify_issues.length() > 0 {
    return Err(VerifyFailed(verify_issues))
  }
  guard spec.http is Some(http_bind) else {
    return Err(TransportError("operation '\{spec.name}' has no HttpBind"))
  }

  let before = get_mutations(env)
  let trace_idx_1 = harness.trace.events.length()
  let http_out : O? = match
    harness.http_call(spec, env, input, headers=http_headers, replay_key~) {
    Ok(status, v) => {
      if status != http_bind.success_status {
        return Err(
          TransportError(
            "HTTP status \{status} did not match declared success_status \{http_bind.success_status}",
          ),
        )
      }
      Some(v)
    }
    EmptyOk(status) => {
      if status != http_bind.success_status ||
        (status != 204 && http_bind.verb != Head) {
        return Err(
          TransportError("HTTP call returned empty body with status \{status}"),
        )
      }
      None
    }
    HttpFault(st, fv, _) =>
      return Err(TransportError("HTTP call fault (\{st}): \{fv.code}"))
    RawError(st, body) =>
      return Err(TransportError("HTTP call failed (\{st}): \{body}"))
    BuildError(msg) => return Err(TransportError("HTTP build failed: \{msg}"))
    DecodeError(st, msg) =>
      return Err(TransportError("HTTP decode failed (\{st}): \{msg}"))
  }
  if check_leg_trace(
      harness.trace.events,
      trace_idx_1,
      spec.name,
      false,
      "HTTP",
    )
    is Some(err) {
    return Err(err)
  }
  let after_http = get_mutations(env)
  if after_http != before + 1 {
    return Err(MutationCountMismatch(expected=before + 1, actual=after_http))
  }

  let trace_idx_2 = harness.trace.events.length()
  let mcp_http_out = match
    harness.mcp_http_call(spec, env, input, headers=http_headers, replay_key~) {
    ToolOk(v) => v
    other =>
      return Err(
        TransportError(
          "MCP HTTP replay did not succeed: \{describe_mcp_failure(other)}",
        ),
      )
  }
  if http_out is Some(v) && mcp_http_out != v {
    return Err(
      OutputMismatch("MCP HTTP replay output differed from HTTP output"),
    )
  }
  if check_leg_trace(
      harness.trace.events,
      trace_idx_2,
      spec.name,
      true,
      "MCP HTTP",
    )
    is Some(err) {
    return Err(err)
  }
  let after_mcp_http = get_mutations(env)
  if after_mcp_http != before + 1 {
    return Err(
      MutationCountMismatch(expected=before + 1, actual=after_mcp_http),
    )
  }

  let expected_out = http_out.unwrap_or(mcp_http_out)
  let trace_idx_3 = harness.trace.events.length()
  let stdio_out = match
    harness.mcp_stdio_call(
      spec,
      env,
      input,
      identity=stdio_identity,
      replay_key~,
    ) {
    ToolOk(v) => v
    other =>
      return Err(
        TransportError(
          "MCP STDIO replay did not succeed: \{describe_mcp_failure(other)}",
        ),
      )
  }
  if stdio_out != expected_out {
    return Err(
      OutputMismatch("MCP STDIO replay output differed from expected output"),
    )
  }
  if check_leg_trace(
      harness.trace.events,
      trace_idx_3,
      spec.name,
      true,
      "MCP STDIO",
    )
    is Some(err) {
    return Err(err)
  }
  let after_stdio = get_mutations(env)
  if after_stdio != before + 1 {
    return Err(MutationCountMismatch(expected=before + 1, actual=after_stdio))
  }
  Ok(expected_out)
}

///|
/// Verify structured fault / revocation / self-healing parity across HTTP,
/// Streamable HTTP MCP, and STDIO MCP:
/// - `harness.verify(strict=true)` passes (`VerifyFailed` otherwise).
/// - All three transports return completely equal `FaultView` values (code,
///   status, retryable, retry_after_ms, hint, pointer, field_errors,
///   suggested_ops, write_outcome) with `code == expected_code` and HTTP wire
///   status matching `fault.status`. An agent therefore reads the same
///   settlement marker (safe retry vs. reconcile first) on every transport.
/// - `get_mutations(env)` remains completely unchanged across all three calls.
pub async fn[Env, I, O, E] check_three_transport_fault_parity(
  harness : TestHarness[Env],
  spec : @spec.OpSpec[I, O, E],
  env : Env,
  input : I,
  http_headers~ : Array[(String, String)],
  stdio_identity~ : @core.Identity,
  expected_code~ : String,
  replay_key? : String,
  get_mutations~ : (Env) -> Int32,
) -> Result[FaultView, ConformanceFailure] {
  let verify_issues = harness.verify(strict=true)
  if verify_issues.length() > 0 {
    return Err(VerifyFailed(verify_issues))
  }
  let before = get_mutations(env)

  let (http_status, http_fv) = match
    harness.http_call(spec, env, input, headers=http_headers, replay_key?) {
    HttpFault(st, fv, _) => (st, fv)
    Ok(st, _) =>
      return Err(
        FaultMismatch(
          "HTTP expected fault '\{expected_code}' but succeeded with \{st}",
        ),
      )
    EmptyOk(st) =>
      return Err(
        FaultMismatch(
          "HTTP expected fault '\{expected_code}' but returned EmptyOk(\{st})",
        ),
      )
    RawError(st, body) =>
      return Err(
        TransportError("HTTP returned non-Fault error (\{st}): \{body}"),
      )
    BuildError(msg) => return Err(TransportError("HTTP build failed: \{msg}"))
    DecodeError(st, msg) =>
      return Err(TransportError("HTTP decode failed (\{st}): \{msg}"))
  }
  if http_status != http_fv.status {
    return Err(
      FaultMismatch(
        "HTTP wire status \{http_status} != problem status \{http_fv.status}",
      ),
    )
  }
  if http_fv.code != expected_code {
    return Err(
      FaultMismatch(
        "HTTP fault code '\{http_fv.code}' != expected '\{expected_code}'",
      ),
    )
  }

  let mcp_http_fv = match
    harness.mcp_http_call(spec, env, input, headers=http_headers, replay_key?) {
    ToolFault(fv, _) => fv
    HttpError(st, Some(fv), _) => {
      if st != fv.status {
        return Err(
          FaultMismatch(
            "MCP HTTP wire status \{st} != problem status \{fv.status}",
          ),
        )
      }
      fv
    }
    other =>
      return Err(
        FaultMismatch(
          "MCP HTTP expected fault '\{expected_code}', got \{describe_mcp_failure(other)}",
        ),
      )
  }
  if mcp_http_fv != http_fv {
    return Err(
      FaultMismatch(
        "MCP HTTP FaultView differed from HTTP FaultView (code='\{mcp_http_fv.code}' vs '\{http_fv.code}', status=\{mcp_http_fv.status} vs \{http_fv.status}, write_outcome=\{describe_write_outcome(mcp_http_fv.write_outcome)} vs \{describe_write_outcome(http_fv.write_outcome)})",
      ),
    )
  }

  let stdio_fv = match
    harness.mcp_stdio_call(
      spec,
      env,
      input,
      identity=stdio_identity,
      replay_key?,
    ) {
    ToolFault(fv, _) => fv
    other =>
      return Err(
        FaultMismatch(
          "MCP STDIO expected fault '\{expected_code}', got \{describe_mcp_failure(other)}",
        ),
      )
  }
  if stdio_fv != http_fv {
    return Err(
      FaultMismatch(
        "MCP STDIO FaultView differed from HTTP FaultView (code='\{stdio_fv.code}' vs '\{http_fv.code}', status=\{stdio_fv.status} vs \{http_fv.status}, write_outcome=\{describe_write_outcome(stdio_fv.write_outcome)} vs \{describe_write_outcome(http_fv.write_outcome)})",
      ),
    )
  }

  let after = get_mutations(env)
  if after != before {
    return Err(MutationCountMismatch(expected=before, actual=after))
  }
  Ok(http_fv)
}

///|
fn assert_origin_forbidden(
  resp : @http.HttpResponse,
  label : String,
) -> ConformanceFailure? {
  let body = resp.body_text().unwrap_or("")
  if resp.status != 403 {
    return Some(
      SecurityViolation("\{label} returned \{resp.status} instead of 403"),
    )
  }
  match parse_fault_from_text(body) {
    Some(fv) if fv.code == "mcp.origin_forbidden" => None
    Some(fv) =>
      Some(
        SecurityViolation(
          "\{label} returned 403 with code '\{fv.code}' instead of 'mcp.origin_forbidden'",
        ),
      )
    None =>
      Some(
        SecurityViolation(
          "\{label} returned 403 without RFC 9457 mcp.origin_forbidden problem JSON",
        ),
      )
  }
}

///|
fn assert_ping_ok(
  resp : @http.HttpResponse,
  label : String,
  expected_id : @mcp.JsonRpcId,
) -> ConformanceFailure? {
  let body = resp.body_text().unwrap_or("")
  if resp.status != 200 {
    return Some(
      SecurityViolation(
        "\{label} positive control returned \{resp.status}: \{body}",
      ),
    )
  }
  match validate_rpc_result_object(body, expected_id, label) {
    Ok(_) => None
    Err(msg) =>
      Some(SecurityViolation("\{label} positive control invalid: \{msg}"))
  }
}

///|
/// Verify unconditional `Origin` enforcement (`403` + `code == "mcp.origin_forbidden"`)
/// on `/mcp` across `POST` (valid + invalid credentials) and `GET`, plus positive
/// controls confirming non-Origin (and `allowed_origin`) pings return `200`.
/// When `auth_headers` carries a `Cookie` header, CSRF requires a trusted Origin
/// so the no-Origin positive control runs anonymously and `allowed_origin` is required
/// to verify the authenticated Cookie+CSRF path.
pub async fn[Env] check_mcp_origin_enforced(
  harness : TestHarness[Env],
  env : Env,
  evil_origin~ : String = "https://evil.example.com",
  auth_headers~ : Array[(String, String)] = [],
  allowed_origin? : String,
) -> ConformanceFailure? {
  let ping_id : @mcp.JsonRpcId = Int(1L)
  let ping = Json::object(
    Map([
      ("jsonrpc", Json::string("2.0")),
      ("id", ping_id.to_json()),
      ("method", Json::string("ping")),
    ]),
  )

  let post_headers = replace_header(auth_headers, "origin", evil_origin)
  let post_resp = harness.mcp_http(env, ping, headers=post_headers)
  if assert_origin_forbidden(post_resp, "POST /mcp with evil Origin") is Some(f) {
    return Some(f)
  }

  let invalid_cred_resp = harness.mcp_http(env, ping, headers=[
    ("authorization", "Bearer definitely-invalid-token"),
    ("origin", evil_origin),
  ])
  if assert_origin_forbidden(
      invalid_cred_resp, "POST /mcp with evil Origin + invalid Bearer",
    )
    is Some(f) {
    return Some(f)
  }

  let get_resp = harness.http(
    env,
    @http.HttpRequest::new(Get, "/mcp", headers=[("origin", evil_origin)]),
  )
  if assert_origin_forbidden(get_resp, "GET /mcp with evil Origin") is Some(f) {
    return Some(f)
  }

  if has_header(auth_headers, "cookie") {
    let no_origin_anon = harness.mcp_http(env, ping)
    if assert_ping_ok(
        no_origin_anon, "POST /mcp without Origin (anon)", ping_id,
      )
      is Some(f) {
      return Some(f)
    }
    match allowed_origin {
      Some(good_origin) => {
        let allowed_headers = replace_header(
          auth_headers, "origin", good_origin,
        )
        let allowed_ok = harness.mcp_http(env, ping, headers=allowed_headers)
        if assert_ping_ok(
            allowed_ok, "POST /mcp with allowed Origin + Cookie", ping_id,
          )
          is Some(f) {
          return Some(f)
        }
      }
      None =>
        return Some(
          SecurityViolation(
            "cookie-authenticated check_mcp_origin_enforced requires allowed_origin for positive control",
          ),
        )
    }
  } else {
    let clean_auth_headers = strip_header(auth_headers, "origin")
    let no_origin_ok = harness.mcp_http(env, ping, headers=clean_auth_headers)
    if assert_ping_ok(no_origin_ok, "POST /mcp without Origin", ping_id)
      is Some(f) {
      return Some(f)
    }
    if allowed_origin is Some(good_origin) {
      let allowed_headers = replace_header(auth_headers, "origin", good_origin)
      let allowed_ok = harness.mcp_http(env, ping, headers=allowed_headers)
      if assert_ping_ok(allowed_ok, "POST /mcp with allowed Origin", ping_id)
        is Some(f) {
        return Some(f)
      }
    }
  }
  None
}

///|
fn extract_llms_op_names(llms_text : String) -> Set[String] {
  let names : Set[String] = Set([])
  for line_view in llms_text.split("\n") {
    let line = line_view.to_owned()
    if line.has_prefix("- `") {
      let rest = line[3:].to_owned()
      match rest.find("`") {
        Some(idx) => names.insert(rest[0:idx].to_owned())
        None => ()
      }
    }
  }
  names
}

///|
fn extract_openapi_operation_ids(
  oa_text : String,
) -> Result[Set[String], String] {
  let parsed = try @json.parse(oa_text) catch {
    _ => return Err("/openapi.json body is not valid JSON")
  } noraise {
    v => v
  }
  guard parsed is Object(doc) else {
    return Err("/openapi.json root is not a JSON object")
  }
  guard doc.get("paths") is Some(Object(paths)) else {
    return Err("/openapi.json missing paths object")
  }
  let ids : Set[String] = Set([])
  for _, item in paths {
    if item is Object(verbs) {
      for _, op in verbs {
        if op is Object(op_map) &&
          op_map.get("operationId") is Some(String(op_id)) {
          ids.insert(op_id)
        }
      }
    }
  }
  Ok(ids)
}

///|
fn[Env] find_op_meta(app : @core.App[Env], op_name : String) -> @core.OpMeta? {
  for op in app.all_ops() {
    if op.name == op_name {
      return Some(op)
    }
  }
  None
}

///|
/// Verify anonymous discovery surfaces (`/llms.txt`, `/openapi.json`, and
/// anonymous MCP `tools/list` + `webbit_describe_op` when Progressive is active):
/// - All three surfaces must return `200` with valid structured documents.
/// - `hidden_name` (and its MCP alias, if any) must be ABSENT using exact
///   identifier matching (never raw substring matching).
/// - If `public_name` is supplied, it must be PRESENT on every surface to which
///   that operation is bound (`/llms.txt`, `/openapi.json`, and MCP discovery).
pub async fn[Env] check_discovery_privacy(
  harness : TestHarness[Env],
  env : Env,
  hidden_name~ : String,
  public_name? : String,
) -> ConformanceFailure? {
  let hidden_meta = match find_op_meta(harness.app, hidden_name) {
    Some(m) => m
    None =>
      return Some(
        PrivacyLeak(
          "hidden_name '\{hidden_name}' is not a registered operation",
        ),
      )
  }
  let hidden_mcp_name = match hidden_meta.mcp {
    Some(mb) => mb.resolved_name(hidden_meta.name)
    None => hidden_name
  }

  let llms = harness.http(env, @http.HttpRequest::new(Get, "/llms.txt"))
  if llms.status != 200 {
    return Some(
      TransportError("anonymous GET /llms.txt returned \{llms.status}"),
    )
  }
  let llms_text = llms.body_text().unwrap_or("")
  if !llms_text.has_prefix("# ") ||
    !llms_text.contains("## Discovery Endpoints\n") ||
    !llms_text.contains("## Operations\n") {
    return Some(
      TransportError(
        "anonymous GET /llms.txt did not return a valid Webbit /llms.txt document",
      ),
    )
  }
  let llms_names = extract_llms_op_names(llms_text)
  if llms_names.contains(hidden_name) {
    return Some(PrivacyLeak("anonymous /llms.txt leaked '\{hidden_name}'"))
  }

  let oa = harness.http(env, @http.HttpRequest::new(Get, "/openapi.json"))
  if oa.status != 200 {
    return Some(
      TransportError("anonymous GET /openapi.json returned \{oa.status}"),
    )
  }
  let oa_ids = match
    extract_openapi_operation_ids(oa.body_text().unwrap_or("")) {
    Ok(ids) => ids
    Err(msg) => return Some(TransportError(msg))
  }
  if oa_ids.contains(hidden_name) {
    return Some(PrivacyLeak("anonymous /openapi.json leaked '\{hidden_name}'"))
  }

  let list_id : @mcp.JsonRpcId = Int(1L)
  let tools_resp = harness.mcp_http(
    env,
    Json::object(
      Map([
        ("jsonrpc", Json::string("2.0")),
        ("id", list_id.to_json()),
        ("method", Json::string("tools/list")),
      ]),
    ),
  )
  if tools_resp.status != 200 {
    return Some(
      TransportError("anonymous MCP tools/list returned \{tools_resp.status}"),
    )
  }
  let mcp_names_arr = match
    extract_tools_list_names(tools_resp.body_text().unwrap_or(""), list_id) {
    Ok(names) => names
    Err(msg) => return Some(TransportError(msg))
  }
  let mcp_direct_names : Set[String] = Set([])
  let mcp_leaked_names : Set[String] = Set([])
  for n in mcp_names_arr {
    mcp_direct_names.insert(n)
    mcp_leaked_names.insert(n)
  }

  let is_progressive = mcp_direct_names.contains("webbit_describe_op")
  let mcp_progressive_pairs : Array[(String, String)] = []
  if is_progressive {
    let desc_id : @mcp.JsonRpcId = Int(2L)
    let desc_resp = harness.mcp_http(
      env,
      Json::object(
        Map([
          ("jsonrpc", Json::string("2.0")),
          ("id", desc_id.to_json()),
          ("method", Json::string("tools/call")),
          (
            "params",
            Json::object(
              Map([
                ("name", Json::string("webbit_describe_op")),
                ("arguments", Json::object(Map([]))),
              ]),
            ),
          ),
        ]),
      ),
    )
    if desc_resp.status != 200 {
      return Some(
        TransportError(
          "anonymous MCP webbit_describe_op returned \{desc_resp.status}",
        ),
      )
    }
    let desc_res = match
      validate_rpc_result_object(
        desc_resp.body_text().unwrap_or(""),
        desc_id,
        "webbit_describe_op",
      ) {
      Ok(r) => r
      Err(msg) => return Some(TransportError(msg))
    }
    match desc_res.get("isError") {
      None | Some(False) => ()
      _ =>
        return Some(
          TransportError("anonymous webbit_describe_op returned isError"),
        )
    }
    if desc_res.get("structuredContent") is Some(Object(sc)) &&
      sc.get("operations") is Some(Array(ops)) {
      for op_j in ops {
        if op_j is Object(om) {
          let op_name_opt : String? = match om.get("op_name") {
            Some(String(n)) => {
              mcp_leaked_names.insert(n)
              Some(n)
            }
            _ => None
          }
          let tool_name_opt : String? = match om.get("tool_name") {
            Some(String(tn)) => {
              mcp_leaked_names.insert(tn)
              Some(tn)
            }
            _ => None
          }
          if op_name_opt is Some(on) && tool_name_opt is Some(tn) {
            mcp_progressive_pairs.push((on, tn))
          }
          if om.get("fault_catalog") is Some(Array(faults)) {
            for f_j in faults {
              if f_j is Object(fm) &&
                fm.get("suggested_ops") is Some(Array(sops)) {
                for s_j in sops {
                  if s_j is String(sn) {
                    mcp_leaked_names.insert(sn)
                  }
                }
              }
            }
          }
        }
      }
    } else {
      return Some(
        TransportError(
          "anonymous webbit_describe_op returned malformed payload",
        ),
      )
    }
  }

  if mcp_leaked_names.contains(hidden_name) ||
    mcp_leaked_names.contains(hidden_mcp_name) {
    return Some(PrivacyLeak("anonymous MCP discovery leaked '\{hidden_name}'"))
  }

  if public_name is Some(pub_n) {
    match find_op_meta(harness.app, pub_n) {
      None =>
        return Some(
          PrivacyLeak("public_name '\{pub_n}' is not a registered operation"),
        )
      Some(pub_meta) => {
        if !(pub_meta.access is Public) {
          return Some(PrivacyLeak("public_name '\{pub_n}' is not public"))
        }
        // The harness mounts its own App for MCP as well as HTTP.
        let listed = pub_meta.http is Some(_) || pub_meta.mcp is Some(_)
        if listed != llms_names.contains(pub_n) {
          return Some(
            PrivacyLeak(
              "anonymous /llms.txt visibility disagrees with the bindings for '\{pub_n}'",
            ),
          )
        }
        if pub_meta.http is Some(_) && !oa_ids.contains(pub_n) {
          return Some(
            PrivacyLeak(
              "anonymous /openapi.json omitted public HTTP op '\{pub_n}'",
            ),
          )
        }
        if pub_meta.mcp is Some(mb) {
          let resolved = mb.resolved_name(pub_n)
          let advertised = if is_progressive {
            mcp_progressive_pairs.contains((pub_n, resolved))
          } else {
            mcp_direct_names.contains(resolved)
          }
          if !advertised {
            return Some(
              PrivacyLeak(
                "anonymous MCP discovery omitted public MCP tool '\{resolved}'",
              ),
            )
          }
        }
      }
    }
  }
  None
}
