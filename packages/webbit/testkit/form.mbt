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
fn is_html_space(ch : Char) -> Bool {
  ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r' || ch == '\u{0c}'
}

///|
fn is_html_name_char(ch : Char) -> Bool {
  (ch >= 'a' && ch <= 'z') ||
  (ch >= 'A' && ch <= 'Z') ||
  (ch >= '0' && ch <= '9') ||
  ch == '-' ||
  ch == '_' ||
  ch == ':'
}

///|
fn hex_digit_val(ch : Char) -> Int32? {
  if ch >= '0' && ch <= '9' {
    Some(ch.to_int() - '0'.to_int())
  } else if ch >= 'a' && ch <= 'f' {
    Some(ch.to_int() - 'a'.to_int() + 10)
  } else if ch >= 'A' && ch <= 'F' {
    Some(ch.to_int() - 'A'.to_int() + 10)
  } else {
    None
  }
}

///|
/// Decode named and numeric HTML character references (`&amp;`, `&lt;`, `&gt;`,
/// `&quot;`, `&apos;`, `&#NNN;`, `&#xHHH;`) for contract attribute comparison
/// and URL scheme inspection.
fn decode_html_entities(s : String) -> String {
  let chars = s.to_array()
  let n = chars.length()
  let sb = StringBuilder()
  let mut i = 0
  while i < n {
    if chars[i] != '&' {
      sb.write_char(chars[i])
      i += 1
      continue
    }
    if i + 1 < n && chars[i + 1] == '#' {
      let mut j = i + 2
      let is_hex = j < n && (chars[j] == 'x' || chars[j] == 'X')
      if is_hex {
        j += 1
      }
      let start = j
      let mut cp = 0
      let mut valid = true
      while j < n && chars[j] != ';' {
        if is_hex {
          match hex_digit_val(chars[j]) {
            Some(d) => {
              if cp <= 0x10ffff {
                cp = (cp << 4) | d
              }
              j += 1
            }
            None => {
              valid = false
              break
            }
          }
        } else if chars[j] >= '0' && chars[j] <= '9' {
          if cp <= 0x10ffff {
            cp = cp * 10 + (chars[j].to_int() - '0'.to_int())
          }
          j += 1
        } else {
          valid = false
          break
        }
      }
      if j > start && (valid || (j < n && chars[j] == ';')) {
        if j < n && chars[j] == ';' {
          j += 1
        }
        if cp > 0 && cp <= 0x10ffff && !(cp >= 0xd800 && cp <= 0xdfff) {
          sb.write_char(Int32::unsafe_to_char(cp))
          i = j
          continue
        }
      }
    }
    let mut k = i + 1
    let name_sb = StringBuilder()
    while k < n && k - i <= 10 && chars[k] != ';' && is_html_name_char(chars[k]) {
      name_sb.write_char(chars[k])
      k += 1
    }
    if k < n && chars[k] == ';' {
      let entity = name_sb.to_string().to_lower()
      let decoded : Char? = match entity {
        "amp" => Some('&')
        "lt" => Some('<')
        "gt" => Some('>')
        "quot" => Some('"')
        "apos" => Some('\'')
        _ => None
      }
      if decoded is Some(ch) {
        sb.write_char(ch)
        i = k + 1
        continue
      }
    }
    sb.write_char('&')
    i += 1
  }
  sb.to_string()
}

///|
fn is_unsafe_url_value(val : String) -> Bool {
  // Strip ASCII control characters and whitespace when checking scheme prefixes
  // (browsers strip tabs/newlines inside scheme names).
  let sb = StringBuilder()
  for ch in val {
    let code = ch.to_int()
    if code <= 0x20 || code == 0x7f {
      continue
    }
    sb.write_char(ch)
  }
  let compact = sb.to_string().to_lower()
  compact.has_prefix("javascript:") ||
  compact.has_prefix("vbscript:") ||
  compact.has_prefix("data:")
}

///|
priv struct ParsedTag {
  name : String
  is_close : Bool
  attrs : Map[String, String]
}

///|
fn parse_html_tags(html : String) -> Array[ParsedTag] {
  let chars = html.to_array()
  let n = chars.length()
  let tags : Array[ParsedTag] = []
  let mut i = 0
  while i < n {
    if chars[i] != '<' {
      i += 1
      continue
    }
    // Skip HTML comments <!-- ... -->
    if i + 3 < n &&
      chars[i + 1] == '!' &&
      chars[i + 2] == '-' &&
      chars[i + 3] == '-' {
      i += 4
      while i + 2 < n &&
            !(chars[i] == '-' && chars[i + 1] == '-' && chars[i + 2] == '>') {
        i += 1
      }
      i = if i + 2 < n { i + 3 } else { n }
      continue
    }
    // Skip <!DOCTYPE ...> or <?...?>
    if i + 1 < n && (chars[i + 1] == '!' || chars[i + 1] == '?') {
      while i < n && chars[i] != '>' {
        i += 1
      }
      i += 1
      continue
    }
    let mut j = i + 1
    let mut is_close = false
    if j < n && chars[j] == '/' {
      is_close = true
      j += 1
    }
    let name_sb = StringBuilder()
    while j < n && is_html_name_char(chars[j]) {
      name_sb.write_char(chars[j])
      j += 1
    }
    let name = name_sb.to_string().to_lower()
    if name == "" {
      i += 1
      continue
    }
    let attrs : Map[String, String] = Map([])
    while j < n {
      while j < n && is_html_space(chars[j]) {
        j += 1
      }
      if j >= n {
        break
      }
      if chars[j] == '>' {
        j += 1
        break
      }
      if chars[j] == '/' {
        j += 1
        if j < n && chars[j] == '>' {
          j += 1
          break
        }
        continue
      }
      let attr_sb = StringBuilder()
      while j < n &&
            !is_html_space(chars[j]) &&
            chars[j] != '=' &&
            chars[j] != '>' &&
            chars[j] != '/' {
        attr_sb.write_char(chars[j])
        j += 1
      }
      let attr_name = attr_sb.to_string().to_lower()
      while j < n && is_html_space(chars[j]) {
        j += 1
      }
      let mut attr_val = ""
      if j < n && chars[j] == '=' {
        j += 1
        while j < n && is_html_space(chars[j]) {
          j += 1
        }
        if j < n && (chars[j] == '"' || chars[j] == '\'') {
          let quote = chars[j]
          j += 1
          let val_sb = StringBuilder()
          while j < n && chars[j] != quote {
            val_sb.write_char(chars[j])
            j += 1
          }
          if j < n && chars[j] == quote {
            j += 1
          }
          attr_val = decode_html_entities(val_sb.to_string())
        } else {
          let val_sb = StringBuilder()
          while j < n && !is_html_space(chars[j]) && chars[j] != '>' {
            val_sb.write_char(chars[j])
            j += 1
          }
          attr_val = decode_html_entities(val_sb.to_string())
        }
      }
      if attr_name != "" && !attrs.contains(attr_name) {
        attrs[attr_name] = attr_val
      }
    }
    tags.push({ name, is_close, attrs, })
    i = j
  }
  tags
}

///|
priv struct ParsedForm {
  open_tag : ParsedTag
  inner_tags : Array[ParsedTag]
}

///|
fn extract_parsed_forms(html : String) -> Array[ParsedForm] {
  let tags = parse_html_tags(html)
  let forms : Array[ParsedForm] = []
  let mut current_open : ParsedTag? = None
  let mut current_inner : Array[ParsedTag] = []
  for tag in tags {
    if tag.name == "form" && !tag.is_close {
      if current_open is Some(prev) {
        forms.push({ open_tag: prev, inner_tags: current_inner, })
      }
      current_open = Some(tag)
      current_inner = []
    } else if tag.name == "form" && tag.is_close {
      if current_open is Some(prev) {
        forms.push({ open_tag: prev, inner_tags: current_inner, })
        current_open = None
        current_inner = []
      }
    } else if current_open is Some(_) {
      current_inner.push(tag)
    }
  }
  if current_open is Some(prev) {
    forms.push({ open_tag: prev, inner_tags: current_inner, })
  }
  forms
}

///|
fn is_form_control_tag(tag : ParsedTag) -> Bool {
  if tag.is_close {
    return false
  }
  tag.name == "input" || tag.name == "select" || tag.name == "textarea"
}

///|
/// A named submit button can contribute a value even though it is not editable.
fn submits_named_value(tag : ParsedTag) -> Bool {
  if tag.is_close {
    return false
  }
  is_form_control_tag(tag) || tag.name == "button"
}

///|
fn is_editable_enabled_control(tag : ParsedTag) -> Bool {
  if !is_form_control_tag(tag) || tag.attrs.contains("disabled") {
    return false
  }
  if tag.name == "input" {
    let ty = tag.attrs.get("type").unwrap_or("text").to_lower()
    if ty == "hidden" || ty == "submit" || ty == "button" || ty == "reset" {
      return false
    }
  }
  true
}

///|
fn check_tag_safety(tag : ParsedTag, errs : Array[String]) -> Unit {
  if tag.is_close {
    return
  }
  if tag.name == "script" || tag.name == "style" || tag.name == "iframe" {
    errs.push("form contains forbidden <\{tag.name}> element")
  }
  for k, v in tag.attrs {
    if k.has_prefix("on") {
      errs.push("tag <\{tag.name}> contains forbidden event handler '\{k}'")
    }
    if k == "srcdoc" {
      errs.push("tag <\{tag.name}> contains forbidden srcdoc attribute")
    }
    if k == "href" ||
      k == "action" ||
      k == "src" ||
      k == "formaction" ||
      k == "xlink:href" ||
      k == "poster" ||
      k == "cite" ||
      k == "data" ||
      k == "background" ||
      k == "ping" {
      if is_unsafe_url_value(v) {
        errs.push(
          "tag <\{tag.name}> attribute '\{k}' contains forbidden URI scheme",
        )
      }
    }
    if k == "srcset" || k == "imagesrcset" {
      for part in v.split(",") {
        let cand = part.trim().to_owned()
        if cand != "" {
          let mut url_tok = ""
          for ch in cand {
            if is_html_space(ch) {
              break
            }
            url_tok = url_tok + ch.to_string()
          }
          if is_unsafe_url_value(url_tok) {
            errs.push(
              "tag <\{tag.name}> attribute '\{k}' contains forbidden URI scheme",
            )
          }
        }
      }
    }
  }
}

///|
/// Assert that a rendered HTML document or fragment contains a `<form>` block
/// matching `spec` and `action` that satisfies the declarative WebMCP & form
/// contract. Uses a lightweight HTML tag/attribute/entity parser so checks are
/// insensitive to attribute ordering or quoting style, catch entity-encoded
/// `javascript:` URIs, bind field assertions to real enabled form controls,
/// and never cross-match sibling forms or page prose.
/// Returns `[]` when all contract checks pass.
///
/// `skip_fields` mirrors `render_op_form(..., skip_fields=...)`: a field the
/// page carries out of band is checked like a route path parameter, so it must
/// NOT appear as a form control.
pub fn[I, O, E] check_webmcp_form_contract(
  html : String,
  spec : @spec.OpSpec[I, O, E],
  action~ : String,
  require_csrf~ : Bool = false,
  skip_fields~ : Set[String] = Set([]),
) -> Array[String] {
  let errs : Array[String] = []
  let matched : Array[ParsedForm] = []
  for form in extract_parsed_forms(html) {
    if form.open_tag.attrs.get("data-webbit-op") == Some(spec.name) &&
      form.open_tag.attrs.get("action") == Some(action) {
      matched.push(form)
    }
  }
  if matched.is_empty() {
    errs.push(
      "missing <form> element with data-webbit-op=\"\{spec.name}\" and action=\"\{action}\"",
    )
    return errs
  }
  if matched.length() > 1 {
    errs.push(
      "duplicate <form> elements matching data-webbit-op=\"\{spec.name}\" and action=\"\{action}\"",
    )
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

  for form in matched {
    check_tag_safety(form.open_tag, errs)
    for inner in form.inner_tags {
      check_tag_safety(inner, errs)
    }

    if require_csrf {
      let mut found_valid_csrf = false
      for inner in form.inner_tags {
        if !inner.is_close &&
          inner.name == "input" &&
          !inner.attrs.contains("disabled") &&
          inner.attrs.get("type").unwrap_or("").to_lower() == "hidden" &&
          inner.attrs.get("name") == Some("_csrf") &&
          inner.attrs.get("value").unwrap_or("").trim().to_owned() != "" {
          found_valid_csrf = true
          break
        }
      }
      if !found_valid_csrf {
        errs.push("missing enabled non-empty hidden _csrf <input> inside form")
      }
    }

    if spec.webmcp is Some(wm) {
      let tool_name = wm.resolved_name(spec.name)
      let tool_desc = wm.title.unwrap_or(spec.summary)
      if form.open_tag.attrs.get("toolname") != Some(tool_name) {
        errs.push("missing or mismatched toolname=\"\{tool_name}\"")
      }
      if form.open_tag.attrs.get("tooldescription") != Some(tool_desc) {
        errs.push("missing or mismatched tooldescription=\"\{tool_desc}\"")
      }
      let has_autosubmit = form.open_tag.attrs.contains("toolautosubmit")
      if wm.auto_submit && spec.effect == ReadOnly {
        if !has_autosubmit {
          errs.push("expected toolautosubmit for ReadOnly auto_submit=true op")
        }
      } else if has_autosubmit {
        errs.push(
          "unexpected toolautosubmit attribute when auto_submit is false or op is not ReadOnly",
        )
      }
    } else if form.open_tag.attrs.contains("toolname") ||
      form.open_tag.attrs.contains("toolautosubmit") {
      errs.push("unexpected WebMCP attributes on op without WebMcpBind")
    }

    if spec.input.json_schema() is Object(root_m) &&
      root_m.get("properties") is Some(Object(props)) {
      for prop_name, prop_json in props {
        if path_params.contains(prop_name) || skip_fields.contains(prop_name) {
          let role = if path_params.contains(prop_name) {
            "path parameter"
          } else {
            "hidden field"
          }
          for inner in form.inner_tags {
            if submits_named_value(inner) &&
              inner.attrs.get("name") == Some(prop_name) {
              errs.push(
                "\{role} '\{prop_name}' must not be rendered as a form control",
              )
              break
            }
          }
          continue
        }
        let matching_controls : Array[ParsedTag] = []
        for inner in form.inner_tags {
          if is_editable_enabled_control(inner) &&
            inner.attrs.get("name") == Some(prop_name) {
            matching_controls.push(inner)
          }
        }
        if matching_controls.is_empty() {
          errs.push(
            "missing enabled form control (<input>/<select>/<textarea>) with name=\"\{prop_name}\"",
          )
          continue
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
            let mut has_desc = false
            for ctrl in matching_controls {
              if ctrl.attrs.get("toolparamdescription") == Some(desc) {
                has_desc = true
                break
              }
            }
            if !has_desc {
              errs.push(
                "missing toolparamdescription=\"\{desc}\" on enabled control for field '\{prop_name}'",
              )
            }
          }
        }
      }
    }
  }

  errs
}
