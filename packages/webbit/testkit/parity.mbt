///|
/// Conformance check failure returned by the three-transport parity and
/// security suites when an invariant is violated.
#derive(Debug, Eq)
pub(all) enum ConformanceFailure {
  VerifyFailed(Array[@core.VerifyIssue])
  TransportError(String)
  OutputMismatch(String)
  MutationCountMismatch(expected~ : Int32, actual~ : Int32)
  SecurityViolation(String)
  PrivacyLeak(String)
}

///|
fn[O] describe_mcp_failure(outcome : McpCallOutcome[O]) -> String {
  match outcome {
    ToolOk(_) => "unexpected ToolOk"
    ToolFault(j) => "ToolFault(\{j.stringify()})"
    ProtocolError(code, msg) => "ProtocolError(\{code}: \{msg})"
    HttpError(status, body) => "HttpError(\{status}: \{body})"
    DecodeError(msg) => "DecodeError(\{msg})"
  }
}

///|
/// Run the decisive three-transport parity check for a mutating `OpSpec`:
/// 1. Execute via HTTP (`Router::handle`) with `replay_key`.
/// 2. Replay the exact same command via Streamable HTTP `POST /mcp`.
/// 3. Replay a third time via STDIO (`StdioSession` with `StdioLauncher`).
/// Asserts all three transports return identical typed `O` and `get_mutations()`
/// incremented by EXACTLY 1 across all three calls.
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
  let before = get_mutations(env)
  let http_out = match
    harness.http_call(spec, env, input, headers=http_headers, replay_key~) {
    Ok(_, v) => v
    Error(st, body) =>
      return Err(TransportError("HTTP call failed (\{st}): \{body}"))
    DecodeError(st, msg) =>
      return Err(TransportError("HTTP decode failed (\{st}): \{msg}"))
  }
  let after_http = get_mutations(env)
  if after_http != before + 1 {
    return Err(MutationCountMismatch(expected=before + 1, actual=after_http))
  }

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
  if mcp_http_out != http_out {
    return Err(
      OutputMismatch("MCP HTTP replay output differed from HTTP output"),
    )
  }
  let after_mcp_http = get_mutations(env)
  if after_mcp_http != before + 1 {
    return Err(
      MutationCountMismatch(expected=before + 1, actual=after_mcp_http),
    )
  }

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
  if stdio_out != http_out {
    return Err(
      OutputMismatch("MCP STDIO replay output differed from HTTP output"),
    )
  }
  let after_stdio = get_mutations(env)
  if after_stdio != before + 1 {
    return Err(MutationCountMismatch(expected=before + 1, actual=after_stdio))
  }
  Ok(http_out)
}

///|
/// Verify unconditional `Origin` enforcement (403 `mcp.origin_forbidden`) on
/// `/mcp` across `POST` (valid + invalid credentials) and `GET`.
pub async fn[Env] check_mcp_origin_enforced(
  harness : TestHarness[Env],
  env : Env,
  evil_origin~ : String = "https://evil.example.com",
  auth_headers~ : Array[(String, String)] = [],
) -> ConformanceFailure? {
  let ping = Json::object(
    Map([
      ("jsonrpc", Json::string("2.0")),
      ("id", Json::number(1.0)),
      ("method", Json::string("ping")),
    ]),
  )
  let post_headers = auth_headers.copy()
  post_headers.push(("origin", evil_origin))
  let post_resp = harness.mcp_http(env, ping, headers=post_headers)
  if post_resp.status != 403 {
    return Some(
      SecurityViolation(
        "POST /mcp with evil Origin returned \{post_resp.status} instead of 403",
      ),
    )
  }

  let invalid_cred_resp = harness.mcp_http(env, ping, headers=[
    ("authorization", "Bearer definitely-invalid-token"),
    ("origin", evil_origin),
  ])
  if invalid_cred_resp.status != 403 {
    return Some(
      SecurityViolation(
        "POST /mcp with evil Origin + invalid Bearer returned \{invalid_cred_resp.status} instead of 403",
      ),
    )
  }

  let get_resp = harness.http(
    env,
    @http.HttpRequest::new(Get, "/mcp", headers=[("origin", evil_origin)]),
  )
  if get_resp.status != 403 {
    return Some(
      SecurityViolation(
        "GET /mcp with evil Origin returned \{get_resp.status} instead of 403",
      ),
    )
  }
  None
}

///|
/// Verify anonymous discovery surfaces (`/llms.txt`, `/openapi.json`, and
/// anonymous MCP `tools/list`) never leak `hidden_name`, while advertising
/// `public_name` when provided.
pub async fn[Env] check_discovery_privacy(
  harness : TestHarness[Env],
  env : Env,
  hidden_name~ : String,
  public_name? : String,
) -> ConformanceFailure? {
  let llms = harness.http(env, @http.HttpRequest::new(Get, "/llms.txt"))
  let llms_text = llms.body_text().unwrap_or("")
  if llms_text.contains(hidden_name) {
    return Some(PrivacyLeak("anonymous /llms.txt leaked '\{hidden_name}'"))
  }
  if public_name is Some(pub_n) && !llms_text.contains(pub_n) {
    return Some(PrivacyLeak("anonymous /llms.txt omitted public '\{pub_n}'"))
  }

  let oa = harness.http(env, @http.HttpRequest::new(Get, "/openapi.json"))
  let oa_text = oa.body_text().unwrap_or("")
  if oa_text.contains(hidden_name) {
    return Some(PrivacyLeak("anonymous /openapi.json leaked '\{hidden_name}'"))
  }

  let tools_list = harness.mcp_http(
    env,
    Json::object(
      Map([
        ("jsonrpc", Json::string("2.0")),
        ("id", Json::number(1.0)),
        ("method", Json::string("tools/list")),
      ]),
    ),
  )
  let tools_text = tools_list.body_text().unwrap_or("")
  if tools_text.contains(hidden_name) {
    return Some(PrivacyLeak("anonymous MCP tools/list leaked '\{hidden_name}'"))
  }
  None
}
