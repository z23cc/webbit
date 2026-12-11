///|
/// Execute an SSR `GET` page request against `self.router`.
pub async fn[Env] TestHarness::page_get(
  self : TestHarness[Env],
  env : Env,
  path : String,
  query~ : Array[(String, String)] = [],
  headers~ : Array[(String, String)] = [],
) -> @http.HttpResponse {
  let req = @http.HttpRequest::new(Get, path, query~, headers~)
  self.router.handle(env, req)
}

///|
/// Execute a zero-JS `application/x-www-form-urlencoded` `POST` form submission
/// against `self.router` with optional `Origin` and `Sec-Fetch-Site` headers.
pub async fn[Env] TestHarness::form_post(
  self : TestHarness[Env],
  env : Env,
  path : String,
  fields : Array[(String, String)],
  query~ : Array[(String, String)] = [],
  headers~ : Array[(String, String)] = [],
  origin? : String,
  sec_fetch_site? : String,
) -> @http.HttpResponse {
  let all_headers : Array[(String, String)] = []
  for h in headers {
    all_headers.push(h)
  }
  if origin is Some(o) {
    all_headers.push(("origin", o))
  }
  if sec_fetch_site is Some(sfs) {
    all_headers.push(("sec-fetch-site", sfs))
  }
  let req = @http.HttpRequest::form(
    Post,
    path,
    fields,
    query~,
    headers=all_headers,
  )
  self.router.handle(env, req)
}

///|
fn extract_matching_form_block(
  html : String,
  escaped_op : String,
  escaped_action : String,
) -> String? {
  let op_attr = "data-webbit-op=\"\{escaped_op}\""
  let action_attr = "action=\"\{escaped_action}\""
  let parts : Array[String] = []
  for part in html.split("<form ") {
    parts.push(part.to_owned())
  }
  // Skip prefix before first `<form `
  for i = 1; i < parts.length(); i = i + 1 {
    let seg = parts[i]
    let form_body = match seg.split("</form>").head() {
      Some(before_close) => "<form " + before_close.to_owned() + "</form>"
      None => continue
    }
    let open_tag = match form_body.split(">").head() {
      Some(tag) => tag.to_owned()
      None => continue
    }
    if open_tag.contains(op_attr) && open_tag.contains(action_attr) {
      return Some(form_body)
    }
  }
  None
}

///|
/// Assert that a rendered HTML document or fragment contains a `<form>` block
/// matching `spec` and `action` that satisfies the declarative WebMCP & form
/// contract. Scoping assertions to the specific `<form>...</form>` block allows
/// multi-form SSR pages without cross-matching sibling forms.
/// Returns `[]` when all contract checks pass.
pub fn[I, O, E] check_webmcp_form_contract(
  html : String,
  spec : @spec.OpSpec[I, O, E],
  action~ : String,
  require_csrf~ : Bool = false,
) -> Array[String] {
  let errs : Array[String] = []
  if html.to_lower().contains("javascript:") {
    errs.push("HTML contains forbidden javascript: URI")
  }
  let escaped_action = @html.escape_html(action)
  let escaped_op = @html.escape_html(spec.name)
  let form_html = match
    extract_matching_form_block(html, escaped_op, escaped_action) {
    Some(block) => block
    None => {
      errs.push(
        "missing <form> element with data-webbit-op=\"\{escaped_op}\" and action=\"\{escaped_action}\"",
      )
      return errs
    }
  }
  let open_tag = match form_html.split(">").head() {
    Some(tag) => tag.to_owned()
    None => ""
  }
  if require_csrf && !form_html.contains("type=\"hidden\" name=\"_csrf\"") {
    errs.push("missing hidden _csrf input inside form")
  }

  let path_params : Set[String] = Set([])
  if spec.http is Some(http_bind) {
    if @spec.parse_route_path(http_bind.path) is Ok(segs) {
      for seg in segs {
        if seg is Param(p) {
          path_params.insert(p)
        }
      }
    }
  }

  if spec.webmcp is Some(wm) {
    let tool_name = @html.escape_html(wm.resolved_name(spec.name))
    let tool_desc = @html.escape_html(wm.title.unwrap_or(spec.summary))
    if !open_tag.contains("toolname=\"\{tool_name}\"") {
      errs.push("missing toolname=\"\{tool_name}\"")
    }
    if !open_tag.contains("tooldescription=\"\{tool_desc}\"") {
      errs.push("missing tooldescription=\"\{tool_desc}\"")
    }
    let has_autosubmit = open_tag.contains("toolautosubmit")
    if wm.auto_submit && spec.effect == ReadOnly {
      if !has_autosubmit {
        errs.push("expected toolautosubmit for ReadOnly auto_submit=true op")
      }
    } else if has_autosubmit {
      errs.push(
        "unexpected toolautosubmit attribute when auto_submit is false or op is not ReadOnly",
      )
    }
  } else if open_tag.contains("toolname=") ||
    open_tag.contains("toolautosubmit") {
    errs.push("unexpected WebMCP attributes on op without WebMcpBind")
  }

  if spec.input.json_schema() is Object(root_m) &&
    root_m.get("properties") is Some(Object(props)) {
    for prop_name, prop_json in props {
      let escaped_name = @html.escape_html(prop_name)
      if path_params.contains(prop_name) {
        if form_html.contains("name=\"\{escaped_name}\"") {
          errs.push(
            "path parameter '\{prop_name}' must not be rendered as an editable form input",
          )
        }
        continue
      }
      if !form_html.contains("name=\"\{escaped_name}\"") {
        errs.push("missing form control with name=\"\{escaped_name}\"")
      }
      if spec.webmcp is Some(_) {
        let desc_opt : String? = match prop_json {
          Object(pm) =>
            match pm.get("description") {
              Some(String(d)) => Some(d)
              _ =>
                match @schema.unwrap_nullable_schema(prop_json) {
                  Object(um) =>
                    match um.get("description") {
                      Some(String(d)) => Some(d)
                      _ => None
                    }
                  _ => None
                }
            }
          _ => None
        }
        if desc_opt is Some(desc) {
          let escaped_desc = @html.escape_html(desc)
          if !form_html.contains("toolparamdescription=\"\{escaped_desc}\"") {
            errs.push("missing toolparamdescription for field '\{prop_name}'")
          }
        }
      }
    }
  }

  errs
}
