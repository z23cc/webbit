///|
fn is_form_scalar_schema(schema : Json) -> Bool {
  let effective = @schema.unwrap_nullable_schema(schema)
  match effective {
    Object(m) =>
      match m.get("type") {
        Some(String("string"))
        | Some(String("integer"))
        | Some(String("number"))
        | Some(String("boolean")) => true
        _ => false
      }
    _ => false
  }
}

///|
fn is_form_representable_schema(schema : Json) -> Bool {
  if is_form_scalar_schema(schema) {
    return true
  }
  let effective = @schema.unwrap_nullable_schema(schema)
  match effective {
    Object(m) if m.get("type") == Some(Json::string("array")) =>
      match m.get("items") {
        Some(item_schema) => is_form_scalar_schema(item_schema)
        None => false
      }
    _ => false
  }
}

///|
fn unescape_pointer_segment(seg : String) -> String {
  let chars = seg.to_array()
  let sb = StringBuilder()
  let mut i = 0
  while i < chars.length() {
    if chars[i] == '~' && i + 1 < chars.length() {
      if chars[i + 1] == '1' {
        sb.write_char('/')
        i += 2
        continue
      } else if chars[i + 1] == '0' {
        sb.write_char('~')
        i += 2
        continue
      }
    }
    sb.write_char(chars[i])
    i += 1
  }
  sb.to_string()
}

///|
/// Extract the top-level field name from an RFC 6901 JSON Pointer (`/title` ->
/// `Some("title")`, `/labels/0` -> `Some("labels")`, `""` -> `None`).
fn pointer_top_field(pointer : String) -> String? {
  if !pointer.has_prefix("/") || pointer.length() <= 1 {
    return None
  }
  let mut first = true
  for part in pointer.split("/") {
    if first {
      first = false
      continue
    }
    return Some(unescape_pointer_segment(part.to_owned()))
  }
  None
}

///|
fn schema_json_string(m : Map[String, Json], key : String) -> String? {
  match m.get(key) {
    Some(String(s)) => Some(s)
    _ => None
  }
}

///|
fn schema_json_bool(m : Map[String, Json], key : String) -> Bool {
  match m.get(key) {
    Some(True) => true
    _ => false
  }
}

///|
fn schema_json_number_str(m : Map[String, Json], key : String) -> String? {
  match m.get(key) {
    Some(Number(n, ..)) => {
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
fn schema_enum_strings(m : Map[String, Json]) -> Array[String]? {
  guard m.get("enum") is Some(Array(items)) else { return None }
  let out : Array[String] = []
  for item in items {
    match item {
      String(s) => out.push(s)
      _ => return None
    }
  }
  if out.length() > 0 {
    Some(out)
  } else {
    None
  }
}

///|
fn schema_default_str(m : Map[String, Json]) -> String? {
  match m.get("default") {
    Some(String(s)) => Some(s)
    Some(True) => Some("true")
    Some(False) => Some("false")
    Some(Number(n, ..)) => {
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
fn is_safe_form_action(action : String) -> Bool {
  is_safe_url(action) && !action.has_prefix("#")
}

///|
fn push_field_error(
  map : Map[String, Array[String]],
  field : String,
  msg : String,
) -> Unit {
  match map.get(field) {
    Some(arr) => arr.push(msg)
    None => map[field] = [msg]
  }
}

///|
/// Render an accessible, XSS-safe, progressively-enhanced HTML `<form>` directly
/// from an `OpSpec[I, O, E]`.
///
/// Security & correctness invariants (enforced fail-closed at runtime):
/// - `verb` must be `Get` or `Post`; `Get` forbids non-`ReadOnly` ops and forbids
///   `csrf_token` (so CSRF tokens are never leaked into URL query strings).
/// - `action` must pass `is_safe_url` (no `javascript:`, `data:`, `//`, or `#`).
/// - When `spec.webmcp` is `Some(wm)`:
///   - `wm.auto_submit == true` with `spec.effect != ReadOnly` returns `Err(Fault)`.
///   - Any `secret=true` (`writeOnly`) field in input or output returns `Err(Fault)`.
///   - Non-form-representable input properties (nested objects, reserved `_csrf`) return `Err(Fault)`.
///   - Emits `toolname`, `tooldescription`, optional `toolautosubmit`, and per-field `toolparamdescription`.
/// - For non-WebMCP SSR forms with `writeOnly` fields (e.g. password login), renders
///   `<input type="password" autocomplete="off">` and NEVER echoes submitted `values`.
/// - Aligns both `Fault.field_errors` and top-level `Fault.pointer` (e.g. `TitleTaken`
///   with `pointer=Some("/title")`) to inline `aria-invalid` / `role="alert"` field errors.
pub fn[I, O, E] render_op_form(
  spec : @spec.OpSpec[I, O, E],
  action~ : String,
  verb~ : @spec.HttpMethod = Post,
  values~ : Map[String, Array[String]] = Map([]),
  fault? : @spec.Fault,
  csrf_token? : String,
  submit_label~ : String = "Submit",
  id_prefix~ : String = "",
) -> Result[Html, @spec.Fault] {
  if verb != Get && verb != Post {
    return Err(
      @spec.Fault::validation(
        [
          {
            pointer: "",
            code: "form.invalid_method",
            message: "HTML <form> only supports GET or POST",
          },
        ],
        code="form.invalid_method",
        message="HTML <form> only supports GET or POST",
      ),
    )
  }
  if verb == Get && spec.effect != ReadOnly {
    return Err(
      @spec.Fault::forbidden(
        "GET form is forbidden for non-ReadOnly op '\{spec.name}'",
        code="form.unsafe_get",
      ),
    )
  }
  if verb == Get && csrf_token is Some(_) {
    return Err(
      @spec.Fault::forbidden(
        "csrf_token must not be placed in a GET form for op '\{spec.name}'",
        code="form.csrf_in_get",
      ),
    )
  }
  if !is_safe_form_action(action) {
    return Err(
      @spec.Fault::validation(
        [
          {
            pointer: "",
            code: "form.unsafe_action",
            message: "form action URL '\{action}' is not allowed",
          },
        ],
        code="form.unsafe_action",
        message="form action URL is not allowed",
      ),
    )
  }
  if !spec.input.is_object() || spec.input.is_dynamic_map() {
    return Err(
      @spec.Fault::validation(
        [
          {
            pointer: "",
            code: "form.non_object_input",
            message: "op '\{spec.name}' input schema must be a fixed object for HTML form rendering",
          },
        ],
        code="form.non_object_input",
        message="input schema must be a fixed object",
      ),
    )
  }
  if spec.webmcp is Some(wm) {
    if wm.auto_submit && spec.effect != ReadOnly {
      return Err(
        @spec.Fault::forbidden(
          "WebMCP toolautosubmit is forbidden on non-ReadOnly op '\{spec.name}'",
          code="webmcp.unsafe_autosubmit",
        ),
      )
    }
    if spec.input.contains_secret() || spec.output.contains_secret() {
      return Err(
        @spec.Fault::forbidden(
          "WebMCP form cannot project op '\{spec.name}' containing secret fields",
          code="webmcp.secret_forbidden",
        ),
      )
    }
  }

  let input_schema = spec.input.json_schema()
  guard input_schema is Object(schema_map) else {
    return Err(
      @spec.Fault::validation([
        {
          pointer: "",
          code: "form.non_object_input",
          message: "input schema must be an object",
        },
      ]),
    )
  }
  let props : Map[String, Json] = match schema_map.get("properties") {
    Some(Object(p)) => p
    _ => Map([])
  }
  let required : Set[String] = Set([])
  if schema_map.get("required") is Some(Array(req_arr)) {
    for item in req_arr {
      if item is String(name) {
        required.insert(name)
      }
    }
  }

  let path_params : Set[String] = Set([])
  if spec.http is Some(http_bind) {
    if @spec.parse_route_path(http_bind.path) is Ok(segs) {
      for seg in segs {
        if seg is Param(name) {
          path_params.insert(name)
        }
      }
    }
  }

  // Validate representability of every rendered property fail-closed.
  let rendered_props : Set[String] = Set([])
  for prop_name, prop_json in props {
    if path_params.contains(prop_name) {
      continue
    }
    if prop_name == "_csrf" {
      return Err(
        @spec.Fault::validation(
          [
            {
              pointer: "/_csrf",
              code: "form.reserved_field",
              message: "op '\{spec.name}' declares reserved form field '_csrf'",
            },
          ],
          code="form.reserved_field",
          message="op declares reserved form field '_csrf'",
        ),
      )
    }
    if !is_form_representable_schema(prop_json) {
      return Err(
        @spec.Fault::validation(
          [
            {
              pointer: @schema.join_pointer("", prop_name),
              code: "form.unrepresentable_field",
              message: "field '\{prop_name}' cannot be represented as a flat HTML form control",
            },
          ],
          code="form.unrepresentable_field",
          message="field '\{prop_name}' is not HTML-form-representable",
        ),
      )
    }
    rendered_props.insert(prop_name)
  }

  // Align both Fault.field_errors and single Fault.pointer to rendered fields.
  let field_err_map : Map[String, Array[String]] = Map([])
  let form_errors : Array[String] = []
  let mut fault_hint : String? = None
  if fault is Some(f) {
    fault_hint = f.hint
    for fe in f.field_errors {
      match pointer_top_field(fe.pointer) {
        Some(fname) if rendered_props.contains(fname) =>
          push_field_error(field_err_map, fname, fe.message)
        _ => form_errors.push(fe.message)
      }
    }
    if f.pointer is Some(ptr) {
      match pointer_top_field(ptr) {
        Some(fname) if rendered_props.contains(fname) =>
          if !field_err_map.contains(fname) {
            push_field_error(field_err_map, fname, f.message)
          }
        _ => if form_errors.is_empty() { form_errors.push(f.message) }
      }
    } else if f.field_errors.is_empty() {
      form_errors.push(f.message)
    }
  }

  let form_attrs : Array[(String, String)] = [
    ("method", if verb == Get { "get" } else { "post" }),
    ("action", action),
    ("data-webbit-op", spec.name),
  ]
  if spec.http is Some(http_bind) {
    form_attrs.push(("data-webbit-http-verb", http_bind.verb.as_str()))
    form_attrs.push(("data-webbit-http-path", http_bind.path))
  }
  if spec.webmcp is Some(wm) {
    form_attrs.push(("toolname", wm.resolved_name(spec.name)))
    form_attrs.push(("tooldescription", wm.title.unwrap_or(spec.summary)))
    if wm.auto_submit {
      form_attrs.push(("toolautosubmit", ""))
    }
  }

  let form_children : Array[Html] = []

  if !form_errors.is_empty() || fault_hint is Some(_) {
    let alert_children : Array[Html] = []
    for msg in form_errors {
      alert_children.push(el("p", children=[text(msg)]))
    }
    if fault_hint is Some(h) {
      alert_children.push(
        el("p", attrs=[("class", "webbit-form-hint")], children=[text(h)]),
      )
    }
    form_children.push(
      el(
        "div",
        attrs=[("class", "webbit-form-alert"), ("role", "alert")],
        children=alert_children,
      ),
    )
  }

  if verb == Post && csrf_token is Some(tok) {
    form_children.push(
      el("input", attrs=[("type", "hidden"), ("name", "_csrf"), ("value", tok)]),
    )
  }

  let is_webmcp = spec.webmcp is Some(_)
  for prop_name, prop_json in props {
    if path_params.contains(prop_name) {
      continue
    }
    let is_req = required.contains(prop_name)
    let raw_meta = match prop_json {
      Object(m) => m
      _ => Map([])
    }
    let effective = @schema.unwrap_nullable_schema(prop_json)
    let eff_meta = match effective {
      Object(m) => m
      _ => Map([])
    }
    let desc = match schema_json_string(raw_meta, "description") {
      Some(d) => Some(d)
      None => schema_json_string(eff_meta, "description")
    }
    let write_only = schema_json_bool(raw_meta, "writeOnly") ||
      schema_json_bool(eff_meta, "writeOnly")
    let field_id = if id_prefix == "" {
      "field-\{prop_name}"
    } else {
      "\{id_prefix}-field-\{prop_name}"
    }
    let err_id = "\{field_id}-error"
    let help_id = "\{field_id}-help"
    let f_errs = field_err_map.get(prop_name).unwrap_or([])
    let has_err = !f_errs.is_empty()
    let described_ids : Array[String] = []
    if desc is Some(_) {
      described_ids.push(help_id)
    }
    if has_err {
      described_ids.push(err_id)
    }
    let submitted = if write_only {
      []
    } else {
      values.get(prop_name).unwrap_or([])
    }
    let single_val = if write_only {
      ""
    } else if !submitted.is_empty() {
      submitted[0]
    } else {
      match schema_default_str(raw_meta) {
        Some(v) => v
        None => schema_default_str(eff_meta).unwrap_or("")
      }
    }

    let ty = schema_json_string(eff_meta, "type").unwrap_or("string")
    let field_nodes : Array[Html] = []

    if ty == "array" {
      let item_schema = eff_meta.get("items").unwrap_or(Json::object(Map([])))
      let item_eff = @schema.unwrap_nullable_schema(item_schema)
      let item_ty = match item_eff {
        Object(im) => schema_json_string(im, "type").unwrap_or("string")
        _ => "string"
      }
      let input_type = if item_ty == "integer" || item_ty == "number" {
        "number"
      } else {
        "text"
      }
      let legend_children : Array[Html] = [text(prop_name)]
      let fs_children : Array[Html] = [el("legend", children=legend_children)]
      let non_empty_vals : Array[String] = []
      for v in submitted {
        if v != "" {
          non_empty_vals.push(v)
        }
      }
      let render_item_input = fn(idx : Int32, val : String) -> Html {
        let attrs : Array[(String, String)] = [
          ("type", input_type),
          ("id", "\{field_id}-\{idx}"),
          ("name", prop_name),
          ("value", val),
        ]
        if item_ty == "integer" {
          attrs.push(("step", "1"))
        } else if item_ty == "number" {
          attrs.push(("step", "any"))
        }
        if is_webmcp && desc is Some(d) && idx == 0 {
          attrs.push(("toolparamdescription", d))
        }
        if has_err {
          attrs.push(("aria-invalid", "true"))
        }
        if !described_ids.is_empty() {
          attrs.push(("aria-describedby", described_ids.join(" ")))
        }
        el("input", attrs~)
      }
      for idx, val in non_empty_vals {
        fs_children.push(render_item_input(idx, val))
      }
      // Always include one trailing empty input for adding a new item without JS.
      fs_children.push(render_item_input(non_empty_vals.length(), ""))
      if desc is Some(d) {
        fs_children.push(
          el("small", attrs=[("id", help_id), ("class", "webbit-field-help")], children=[
            text(d),
          ]),
        )
      }
      if has_err {
        fs_children.push(
          el(
            "p",
            attrs=[
              ("id", err_id),
              ("class", "webbit-field-error"),
              ("role", "alert"),
            ],
            children=[text(f_errs.join("; "))],
          ),
        )
      }
      field_nodes.push(
        el(
          "fieldset",
          attrs=[("class", "webbit-field-group")],
          children=fs_children,
        ),
      )
    } else {
      field_nodes.push(
        el("label", attrs=[("for", field_id)], children=[text(prop_name)]),
      )
      let control_attrs : Array[(String, String)] = [
        ("id", field_id),
        ("name", prop_name),
      ]
      if is_req {
        control_attrs.push(("required", ""))
      }
      if is_webmcp && desc is Some(d) {
        control_attrs.push(("toolparamdescription", d))
      }
      if has_err {
        control_attrs.push(("aria-invalid", "true"))
      }
      if !described_ids.is_empty() {
        control_attrs.push(("aria-describedby", described_ids.join(" ")))
      }

      match schema_enum_strings(eff_meta) {
        Some(variants) => {
          let options : Array[Html] = []
          if !is_req || single_val == "" {
            let opt_attrs : Array[(String, String)] = [("value", "")]
            if single_val == "" {
              opt_attrs.push(("selected", ""))
            }
            options.push(
              el("option", attrs=opt_attrs, children=[text("-- Select --")]),
            )
          }
          for variant in variants {
            let opt_attrs : Array[(String, String)] = [("value", variant)]
            if variant == single_val {
              opt_attrs.push(("selected", ""))
            }
            options.push(
              el("option", attrs=opt_attrs, children=[text(variant)]),
            )
          }
          field_nodes.push(el("select", attrs=control_attrs, children=options))
        }
        None =>
          if ty == "boolean" {
            let options : Array[Html] = []
            if !is_req || (single_val != "true" && single_val != "false") {
              let opt_attrs : Array[(String, String)] = [("value", "")]
              if single_val != "true" && single_val != "false" {
                opt_attrs.push(("selected", ""))
              }
              options.push(
                el("option", attrs=opt_attrs, children=[text("-- Select --")]),
              )
            }
            for bval in ["true", "false"] {
              let opt_attrs : Array[(String, String)] = [("value", bval)]
              if single_val == bval {
                opt_attrs.push(("selected", ""))
              }
              options.push(el("option", attrs=opt_attrs, children=[text(bval)]))
            }
            field_nodes.push(
              el("select", attrs=control_attrs, children=options),
            )
          } else {
            let input_type = if write_only {
              "password"
            } else if ty == "integer" || ty == "number" {
              "number"
            } else {
              "text"
            }
            control_attrs.push(("type", input_type))
            if write_only {
              control_attrs.push(("autocomplete", "off"))
            } else if single_val != "" {
              control_attrs.push(("value", single_val))
            }
            if ty == "integer" {
              control_attrs.push(("step", "1"))
            } else if ty == "number" {
              control_attrs.push(("step", "any"))
            }
            if schema_json_number_str(eff_meta, "minLength") is Some(v) {
              control_attrs.push(("minlength", v))
            }
            if schema_json_number_str(eff_meta, "maxLength") is Some(v) {
              control_attrs.push(("maxlength", v))
            }
            if schema_json_number_str(eff_meta, "minimum") is Some(v) {
              control_attrs.push(("min", v))
            }
            if schema_json_number_str(eff_meta, "maximum") is Some(v) {
              control_attrs.push(("max", v))
            }
            field_nodes.push(el("input", attrs=control_attrs))
          }
      }

      if desc is Some(d) {
        field_nodes.push(
          el("small", attrs=[("id", help_id), ("class", "webbit-field-help")], children=[
            text(d),
          ]),
        )
      }
      if has_err {
        field_nodes.push(
          el(
            "p",
            attrs=[
              ("id", err_id),
              ("class", "webbit-field-error"),
              ("role", "alert"),
            ],
            children=[text(f_errs.join("; "))],
          ),
        )
      }
    }

    form_children.push(
      el("div", attrs=[("class", "webbit-field")], children=field_nodes),
    )
  }

  form_children.push(
    el("button", attrs=[("type", "submit")], children=[text(submit_label)]),
  )

  Ok(el("form", attrs=form_attrs, children=form_children))
}
