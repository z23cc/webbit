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
fn is_plain_form_representable_schema(schema : Json) -> Bool {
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
fn hex_nibble(n : Int32) -> Char {
  if n < 10 {
    Int32::unsafe_to_char('0'.to_int() + n)
  } else {
    Int32::unsafe_to_char('a'.to_int() + (n - 10))
  }
}

///|
/// Injective HTML-safe ID token encoding: ASCII `[A-Za-z0-9-]` pass through,
/// while `_` and every other character (whitespace, `/`, punctuation, non-ASCII)
/// are encoded as `_<hex>_`. Guarantees collision-free, whitespace-free `id`,
/// `for`, and `aria-describedby` tokens for arbitrary JSON property names.
fn encode_html_id_token(raw : String) -> String {
  let sb = StringBuilder()
  for ch in raw {
    if is_ascii_alnum(ch) || ch == '-' {
      sb.write_char(ch)
    } else {
      let mut cp = ch.to_int()
      sb.write_char('_')
      if cp == 0 {
        sb.write_char('0')
      } else {
        let digits : Array[Char] = []
        while cp > 0 {
          digits.push(hex_nibble(cp & 0x0f))
          cp = cp >> 4
        }
        for i = digits.length() - 1; i >= 0; i = i - 1 {
          sb.write_char(digits[i])
        }
      }
      sb.write_char('_')
    }
  }
  sb.to_string()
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
/// Bound automatic expansion independently of supplied prefill and draft rows.
let max_auto_array_rows : Int32 = 32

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
fn unrepresentable_field_fault(prop_name : String) -> @spec.Fault {
  @spec.Fault::validation(
    [
      {
        pointer: @schema.join_pointer("", prop_name),
        code: "form.unrepresentable_field",
        message: "field '\{prop_name}' cannot be represented losslessly as a flat HTML form control",
      },
    ],
    code="form.unrepresentable_field",
    message="field '\{prop_name}' is not HTML-form-representable",
  )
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
fn form_input_type(
  ty : String,
  secret : Bool,
  draft : Bool,
  value : String,
) -> String {
  if secret {
    "password"
  } else if (ty == "integer" || ty == "number") &&
    (!draft || @schema.form_number_control_accepts(value)) {
    "number"
  } else {
    "text"
  }
}

///|
/// Read-only description of one rendered input property, handed to the
/// `render_op_form(..., render_field=...)` slot so an application can own a
/// field's markup while webbit keeps owning the form's invariants.
///
/// `values` carries the rows the default control would show (business prefill,
/// or the raw draft rows when `draft=true`), always empty for a `write_only`
/// field so a custom control cannot echo a secret. For a field that is not flat
/// HTML-form representable, webbit cannot prove a lossless round-trip, so
/// `values` carries the caller's own rows for `name` unchanged.
///
/// `described_by` is the ready-to-use `aria-describedby` attribute value
/// (`""` when the field has neither a description nor an error).
pub struct FormFieldContext {
  name : String
  pointer : String
  required : Bool
  write_only : Bool
  description : String?
  schema_json : Json
  values : Array[String]
  errors : Array[String]
  field_id : String
  error_id : String
  help_id : String
  described_by : String
  is_webmcp : Bool
}

///|
/// The single row a scalar control would show (`""` when absent or secret).
pub fn FormFieldContext::value(self : FormFieldContext) -> String {
  if self.values.is_empty() {
    ""
  } else {
    self.values[0]
  }
}

///|
/// Whether `Fault.field_errors` or `Fault.pointer` named this field.
pub fn FormFieldContext::has_errors(self : FormFieldContext) -> Bool {
  !self.errors.is_empty()
}

///|
/// Render an accessible, XSS-safe, progressively-enhanced HTML `<form>` directly
/// from an `OpSpec[I, O, E]`.
///
/// Security & correctness invariants (enforced fail-closed at runtime):
/// - `verb` must be `Get` or `Post`; `Get` forbids non-`ReadOnly` ops, forbids
///   `csrf_token`, and forbids any rendered secret (`writeOnly`) field.
/// - `action` must pass `is_safe_url` (no `javascript:`, `data:`, `//`, or `#`).
/// - When `spec.webmcp` is `Some(wm)`:
///   - `wm.auto_submit == true` with `spec.effect != ReadOnly` returns `Err(Fault)`.
///   - Any `secret=true` (`writeOnly`) field in input or output returns `Err(Fault)`.
///   - Tool name must pass `@core.is_wire_safe_tool_name`.
///   - Every rendered input property must pass `@schema.is_webmcp_form_bindable_schema`
///     (rejecting `nullable`, nested objects, arrays of objects, and `_csrf`).
///   - Emits `toolname`, `tooldescription`, optional `toolautosubmit`, and per-field `toolparamdescription`.
/// - For non-WebMCP SSR forms with `writeOnly` fields (scalar OR array of secret),
///   renders `<input type="password" autocomplete="off">` and NEVER echoes submitted `values`.
/// - Aligns both `Fault.field_errors` and top-level `Fault.pointer` (e.g. `TitleTaken`
///   with `pointer=Some("/title")`) to inline `aria-invalid` / `role="alert"` field errors.
/// - `values` are business values by default: a missing key shows the field's default,
///   and a value that an unedited submission would change returns `form.lossy_prefill`
///   with the field pointer (see `@schema.form_prefill_rows`). Pass `draft=true` to
///   redisplay a failed submission's raw rows (`form_pairs_to_values`) unchanged.
/// - Pad arrays to their declared minimum. A minimum above 32 requires enough
///   existing visible rows or an application-specific form.
///
/// Application slots (both default to today's rendering):
/// - `skip_fields` hides input properties the form carries out of band (a
///   revision in the action query, a tenant from the session). A hidden field
///   never renders a control, never prefills, and reports its `Fault`
///   `field_errors` on the form alert instead of inline.
/// - `render_field` is consulted for every rendered property. `Some(html)`
///   replaces the default control inside the standard `webbit-field` wrapper;
///   `None` falls back to the default control and its flat-representability
///   check. A field that is not flat representable renders ONLY through this
///   slot, which exempts it from the whole-form `form.unrepresentable_field`
///   rejection while still receiving its aligned `Fault.field_errors`.
///
/// Neither slot can bypass a fail-closed invariant: a declared `_csrf`
/// property, a secret (`writeOnly`) field in a `GET` form, and a WebMCP form's
/// `@schema.is_webmcp_form_bindable_schema` contract are rejected whether a
/// field is skipped, custom-rendered, or both.
pub fn[I, O, E] render_op_form(
  spec : @spec.OpSpec[I, O, E],
  action~ : String,
  verb~ : @spec.HttpMethod = Post,
  values~ : Map[String, Array[String]] = Map([]),
  draft~ : Bool = false,
  fault? : @spec.Fault,
  csrf_token? : String,
  submit_label~ : String = "Submit",
  id_prefix~ : String = "",
  skip_fields~ : Set[String] = Set([]),
  render_field? : (FormFieldContext) -> Html?,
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
    if !@core.is_wire_safe_tool_name(wm.resolved_name(spec.name)) {
      return Err(
        @spec.Fault::validation(
          [
            {
              pointer: "",
              code: "webmcp.invalid_tool_name",
              message: "WebMCP tool name '\{wm.resolved_name(spec.name)}' is not wire-safe",
            },
          ],
          code="webmcp.invalid_tool_name",
          message="WebMCP tool name is not wire-safe",
        ),
      )
    }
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
  // A `.secret()` root object marks the whole input, so every field inherits it
  // even though none carries the flag. Read the root's own flag only: recursing
  // here would let one secret child blank its non-secret siblings.
  let root_write_only = schema_map.get("writeOnly") == Some(Json::boolean(true))
  if verb == Get && root_write_only {
    return Err(
      @spec.Fault::forbidden(
        "GET form cannot include secret (writeOnly) input for op '\{spec.name}'",
        code="form.secret_in_get",
      ),
    )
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

  let is_webmcp = spec.webmcp is Some(_)
  // Validate representability and GET-secret rules of every rendered property fail-closed.
  let rendered_props : Set[String] = Set([])
  // Properties a `render_field` slot must own because no flat control can hold them.
  let custom_only : Set[String] = Set([])
  for prop_name, prop_json in props {
    // Reserved before skipped: `_csrf` is this renderer's own hidden field, so a
    // path parameter or caller-supplied skip of that name must not slip past it.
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
    if path_params.contains(prop_name) {
      continue
    }
    if verb == Get && @schema.json_contains_write_only(prop_json) {
      return Err(
        @spec.Fault::forbidden(
          "GET form cannot include secret (writeOnly) field '\{prop_name}' for op '\{spec.name}'",
          code="form.secret_in_get",
        ),
      )
    }
    // A WebMCP agent fills flat pairs, so its bindability contract holds even
    // for a skipped or custom-rendered field.
    if is_webmcp && !@schema.is_webmcp_form_bindable_schema(prop_json) {
      return Err(unrepresentable_field_fault(prop_name))
    }
    if skip_fields.contains(prop_name) {
      continue
    }
    if !is_webmcp && !is_plain_form_representable_schema(prop_json) {
      if render_field is None {
        return Err(unrepresentable_field_fault(prop_name))
      }
      custom_only.insert(prop_name)
    }
    rendered_props.insert(prop_name)
  }
  // A hidden field never prefills, and a custom-rendered field has no flat
  // control whose round-trip webbit could verify.
  let prefill_skip : Set[String] = Set([])
  for name in path_params {
    prefill_skip.insert(name)
  }
  for name in skip_fields {
    prefill_skip.insert(name)
  }
  for name in custom_only {
    prefill_skip.insert(name)
  }
  if root_write_only {
    // No field of a secret input shows a value, so none has a round-trip to
    // verify, and a value nobody renders must not fail the form on its drift.
    for name, _ in props {
      prefill_skip.insert(name)
    }
  }
  let prefill = match
    @schema.form_prefill_rows(spec.input, values, draft~, skip=prefill_skip) {
    Ok(rows) => rows
    Err(fe) =>
      return Err(
        @spec.Fault::validation(
          [fe],
          code="form.lossy_prefill",
          message="op '\{spec.name}' form cannot show a prefilled value without changing it",
        ),
      )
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

  let safe_prefix = if id_prefix == "" {
    ""
  } else {
    encode_html_id_token(id_prefix) + "-"
  }
  for prop_name, prop_json in props {
    if path_params.contains(prop_name) || skip_fields.contains(prop_name) {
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
    // Recursive writeOnly check catches top-level, nullable, AND array-of-secret
    // fields; a `.secret()` root object makes every one of its fields secret.
    let write_only = root_write_only ||
      @schema.json_contains_write_only(prop_json)
    let encoded_prop = encode_html_id_token(prop_name)
    // Role prefixes (`field-`, `help-`, `error-`, `item-<idx>-`) precede the
    // injective encoded property token so derived IDs are pairwise disjoint for
    // every possible pair of property names (e.g. `a` vs `a-help`, `labels` vs `labels-0`).
    let field_id = "\{safe_prefix}field-\{encoded_prop}"
    let err_id = "\{safe_prefix}error-\{encoded_prop}"
    let help_id = "\{safe_prefix}help-\{encoded_prop}"
    let f_errs = field_err_map.get(prop_name).unwrap_or([])
    let has_err = !f_errs.is_empty()
    let described_ids : Array[String] = []
    if desc is Some(_) {
      described_ids.push(help_id)
    }
    if has_err {
      described_ids.push(err_id)
    }
    let rows = if custom_only.contains(prop_name) {
      if write_only {
        []
      } else {
        values.get(prop_name).unwrap_or([]).copy()
      }
    } else {
      prefill.get(prop_name).unwrap_or([])
    }
    let single_val = if write_only || rows.is_empty() { "" } else { rows[0] }

    if render_field is Some(render) {
      let ctx : FormFieldContext = {
        name: prop_name,
        pointer: @schema.join_pointer("", prop_name),
        required: is_req,
        write_only,
        description: desc,
        schema_json: prop_json,
        values: if write_only {
          []
        } else {
          rows
        },
        errors: f_errs,
        field_id,
        error_id: err_id,
        help_id,
        described_by: described_ids.join(" "),
        is_webmcp,
      }
      if render(ctx) is Some(custom) {
        form_children.push(
          el("div", attrs=[("class", "webbit-field")], children=[custom]),
        )
        continue
      }
    }
    if custom_only.contains(prop_name) {
      return Err(unrepresentable_field_fault(prop_name))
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
      let fs_children : Array[Html] = [el("legend", children=[text(prop_name)])]
      let render_item_input = fn(idx : Int32, val : String) -> Html {
        let input_type = form_input_type(item_ty, write_only, draft, val)
        let attrs : Array[(String, String)] = [
          ("type", input_type),
          ("id", "\{safe_prefix}item-\{idx}-\{encoded_prop}"),
          ("name", prop_name),
        ]
        if write_only {
          attrs.push(("autocomplete", "off"))
        } else {
          attrs.push(("value", val))
        }
        if input_type == "number" {
          if item_ty == "integer" {
            attrs.push(("step", "1"))
          } else if item_ty == "number" {
            attrs.push(("step", "any"))
          }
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
      let visible = if write_only { [] } else { rows }
      let minimum = match eff_meta.get("minItems") {
        Some(Number(n, ..)) => n.to_int().max(0)
        _ => 0
      }
      let inconsistent = eff_meta.get("maxItems") is Some(Number(limit, ..)) &&
        limit < minimum.to_double()
      if inconsistent ||
        (minimum > max_auto_array_rows && visible.length() < minimum) {
        let message = if inconsistent {
          "array minimum exceeds its maximum"
        } else {
          "array needs more than \{max_auto_array_rows} rows. Supply enough rows or use a custom form."
        }
        return Err(
          @spec.Fault::validation(
            [
              {
                pointer: @schema.join_pointer("", prop_name),
                code: "form.unrepresentable_field",
                message,
              },
            ],
            code="form.unrepresentable_field",
            message~,
          ),
        )
      }
      for idx in 0..<visible.length().max(minimum).max(1) {
        fs_children.push(render_item_input(idx, visible.get(idx).unwrap_or("")))
      }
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
          let valid_selected = variants.contains(single_val)
          if !is_req || !valid_selected {
            let opt_attrs : Array[(String, String)] = [("value", "")]
            if !valid_selected {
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
            let valid_bool = single_val == "true" || single_val == "false"
            if !is_req || !valid_bool {
              let opt_attrs : Array[(String, String)] = [("value", "")]
              if !valid_bool {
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
            let input_type = form_input_type(ty, write_only, draft, single_val)
            control_attrs.push(("type", input_type))
            if write_only {
              control_attrs.push(("autocomplete", "off"))
            } else if single_val != "" {
              control_attrs.push(("value", single_val))
            }
            if input_type == "number" {
              if ty == "integer" {
                control_attrs.push(("step", "1"))
              } else if ty == "number" {
                control_attrs.push(("step", "any"))
              }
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
