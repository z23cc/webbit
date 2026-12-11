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
/// Pure decision function for progressively-enhanced declarative `<form>` submit
/// interception. Coerces submitted form pairs through the exact same
/// `@schema.coerce_form_pairs` rules used by `webbit/http` and `App::verify`,
/// validates locally via `spec.input.decode`, and projects onto a same-origin
/// JSON `fetch` request.
pub fn[I, O, E] decide_form_submit(
  spec : @spec.OpSpec[I, O, E],
  pairs : Array[(String, String)],
  path_params~ : Map[String, String] = Map([]),
  agent_invoked~ : Bool = false,
  csrf_token? : String,
  idempotency_key? : String,
  base_path~ : String = "",
  enhance_human_submit~ : Bool = true,
) -> SubmitAction {
  if !agent_invoked && !enhance_human_submit {
    return NativeSubmit
  }
  guard spec.http is Some(_) else {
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
    csrf_token,
    idempotency_key,
  )
  InterceptFetch(verb~, url~, headers~, body~, respond_to_agent=agent_invoked)
}
