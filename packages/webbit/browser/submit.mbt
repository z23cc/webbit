///|
/// Pure decision emitted for a declarative HTML `<form>` `submit` event.
/// `respond_to_agent` mirrors `SubmitEvent.agentInvoked` strictly as an
/// interaction routing flag (whether to call `e.respondWith(promise)`) — NEVER
/// as an authorization or CSRF bypass signal.
#derive(Debug, Eq)
pub(all) enum SubmitAction {
  NativeSubmit
  InterceptFetch(
    verb~ : @spec.HttpMethod,
    url~ : String,
    headers~ : Array[(String, String)],
    body~ : Json?,
    respond_to_agent~ : Bool,
  )
  RenderLocalFault(@spec.Fault, respond_to_agent~ : Bool)
}

///|
fn extract_hidden_csrf_pair(
  pairs : Array[(String, String)],
) -> Result[String?, @spec.Fault] {
  let mut seen = false
  let mut found : String? = None
  for pair in pairs {
    if pair.0 == "_csrf" {
      if seen {
        return Err(
          @spec.Fault::validation(
            [
              {
                pointer: "/_csrf",
                code: "input.duplicate_conflict",
                message: "duplicate _csrf form field is not allowed",
              },
            ],
            code="input.duplicate_conflict",
            message="duplicate _csrf form field",
          ),
        )
      }
      seen = true
      let trimmed = pair.1.trim().to_owned()
      if trimmed != "" {
        found = Some(trimmed)
      }
    }
  }
  Ok(found)
}

///|
/// Pure decision function for progressively-enhanced declarative `<form>` submit
/// interception.
///
/// Security & correctness invariants:
/// - `agent_invoked=true` enforces full WebMCP fail-closed gates (`spec.webmcp`
///   opt-in, no `secret` fields, no `auto_submit` on non-`ReadOnly` ops) while
///   allowing human progressive enhancement (`agent_invoked=false`) on non-WebMCP forms.
/// - For unsafe HTTP methods, lifts a single non-blank `_csrf` form field into
///   `X-CSRF-Token` when no explicit `csrf_token` provider value is given (while
///   stripping `_csrf` from the JSON body). When `require_csrf=true` (default)
///   and no token is available, falls back to `NativeSubmit` for human submits
///   or fails closed with `RenderLocalFault(auth.csrf_failed)` for agent submits
///   instead of issuing a doomed 403 fetch.
pub fn[I, O, E] decide_form_submit(
  spec : @spec.OpSpec[I, O, E],
  pairs : Array[(String, String)],
  path_params~ : Map[String, String] = Map([]),
  agent_invoked~ : Bool = false,
  csrf_token? : String,
  idempotency_key? : String,
  base_path~ : String = "",
  enhance_human_submit~ : Bool = true,
  require_csrf~ : Bool = true,
) -> SubmitAction {
  if agent_invoked {
    match spec.webmcp {
      None =>
        return RenderLocalFault(
          @spec.Fault::forbidden(
            "operation '\{spec.name}' does not opt into WebMCP",
            code="webmcp.not_enabled",
          ),
          respond_to_agent=true,
        )
      Some(wm) => {
        if wm.auto_submit && spec.effect != ReadOnly {
          return RenderLocalFault(
            @spec.Fault::forbidden(
              "WebMCP auto_submit=true is forbidden on non-ReadOnly operation '\{spec.name}'",
              code="webmcp.unsafe_autosubmit",
            ),
            respond_to_agent=true,
          )
        }
        if spec.input.contains_secret() || spec.output.contains_secret() {
          return RenderLocalFault(
            @spec.Fault::forbidden(
              "WebMCP cannot project secret operation '\{spec.name}'",
              code="webmcp.secret_forbidden",
            ),
            respond_to_agent=true,
          )
        }
      }
    }
  }
  if !agent_invoked && !enhance_human_submit {
    return NativeSubmit
  }
  guard spec.http is Some(http_bind) else {
    if agent_invoked {
      return RenderLocalFault(
        @spec.Fault::validation(
          [
            {
              pointer: "",
              code: "browser.missing_http_bind",
              message: "operation '\{spec.name}' has no HttpBind for JSON fetch interception",
            },
          ],
          code="browser.missing_http_bind",
          message="operation '\{spec.name}' has no HttpBind",
        ),
        respond_to_agent=true,
      )
    }
    return NativeSubmit
  }
  if http_bind.verb == Head || http_bind.verb == Options {
    if agent_invoked {
      return RenderLocalFault(
        @spec.Fault::validation(
          [
            {
              pointer: "",
              code: "browser.unsupported_verb",
              message: "operation '\{spec.name}' verb \{http_bind.verb.as_str()} is unsupported for form fetch",
            },
          ],
          code="browser.unsupported_verb",
          message="unsupported HTTP verb for form fetch",
        ),
        respond_to_agent=true,
      )
    }
    return NativeSubmit
  }
  if spec.effect != ReadOnly && http_bind.verb.is_safe() {
    return RenderLocalFault(
      @spec.Fault::forbidden(
        "non-ReadOnly operation '\{spec.name}' cannot execute over safe HTTP method \{http_bind.verb.as_str()}",
        code="browser.unsafe_effect_on_safe_method",
      ),
      respond_to_agent=agent_invoked,
    )
  }

  let effective_csrf : String? = if http_bind.verb.is_safe() {
    None
  } else {
    let explicit_opt : String? = match csrf_token {
      Some(t) => {
        let trimmed = t.trim().to_owned()
        if trimmed == "" {
          None
        } else {
          Some(trimmed)
        }
      }
      None => None
    }
    match explicit_opt {
      Some(t) => Some(t)
      None =>
        match extract_hidden_csrf_pair(pairs) {
          Ok(v) => v
          Err(fault) =>
            return RenderLocalFault(fault, respond_to_agent=agent_invoked)
        }
    }
  }
  if !http_bind.verb.is_safe() && require_csrf && effective_csrf is None {
    if agent_invoked {
      return RenderLocalFault(
        @spec.Fault::forbidden(
          "missing CSRF token for unsafe form submission",
          code="auth.csrf_failed",
        ),
        respond_to_agent=true,
      )
    }
    return NativeSubmit
  }

  let coerced = match
    @schema.coerce_form_pairs(pairs, spec.input.json_schema(), path_params~) {
    Ok(j) => j
    Err(errs) =>
      return RenderLocalFault(
        @spec.Fault::validation(errs),
        respond_to_agent=agent_invoked,
      )
  }
  let decoded = match spec.input.decode(coerced) {
    Ok(v) => v
    Err(errs) =>
      return RenderLocalFault(
        @spec.Fault::validation(errs),
        respond_to_agent=agent_invoked,
      )
  }
  let (verb, url, body) = match
    build_op_http_request(spec, decoded, base_path~) {
    Ok(built) => built
    Err(fault) => return RenderLocalFault(fault, respond_to_agent=agent_invoked)
  }
  let headers = build_fetch_headers(
    verb,
    spec.effect,
    effective_csrf,
    idempotency_key,
  )
  InterceptFetch(verb~, url~, headers~, body~, respond_to_agent=agent_invoked)
}
