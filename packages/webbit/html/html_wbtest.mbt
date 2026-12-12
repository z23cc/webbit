///|
priv struct CreateItemInput {
  id : String
  title : String
  priority : String
  urgent : Bool?
  labels : Array[String]
}

///|
priv struct SecretLoginInput {
  username : String
  password : String
  backup_codes : Array[String]
}

///|
priv struct WhitespaceFieldInput {
  spaced : String
  underscored : String
  level : String
}

///|
priv struct SimpleOut {
  ok : Bool
}

///|
fn create_item_schema() -> @schema.Schema[CreateItemInput] {
  @schema.object(b => {
    let id = b.req("id", @schema.string(min_len=1), s => s.id, desc="Item ID")
    let title = b.req(
      "title",
      @schema.string(min_len=3, max_len=80),
      s => s.title,
      desc="Human-readable item title",
    )
    let priority = b.req_default(
      "priority",
      @schema.enum_str([("low", "low"), ("medium", "medium"), ("high", "high")]),
      "medium",
      s => s.priority,
      desc="Priority tier",
    )
    let urgent = b.opt(
      "urgent",
      @schema.boolean(),
      s => s.urgent,
      desc="Whether item is urgent",
    )
    let labels = b.req_default(
      "labels",
      @schema.array(@schema.string(min_len=1)),
      [],
      s => s.labels,
      desc="Classification labels",
    )
    r => {
      id: r.get(id),
      title: r.get(title),
      priority: r.get(priority),
      urgent: r.get(urgent),
      labels: r.get(labels),
    }
  })
}

///|
fn simple_out_schema() -> @schema.Schema[SimpleOut] {
  @schema.object(b => {
    let ok = b.req("ok", @schema.boolean(), s => s.ok, desc="Success flag")
    r => { ok: r.get(ok), }
  })
}

///|
fn secret_login_schema() -> @schema.Schema[SecretLoginInput] {
  @schema.object(b => {
    let username = b.req(
      "username",
      @schema.string(min_len=1),
      s => s.username,
      desc="Login name",
    )
    let password = b.req(
      "password",
      @schema.string(min_len=8),
      s => s.password,
      desc="Account password",
      secret=true,
    )
    let backup_codes = b.req_default(
      "backup_codes",
      @schema.array(@schema.string(min_len=4).secret()),
      [],
      s => s.backup_codes,
      desc="Backup recovery codes",
    )
    r => {
      username: r.get(username),
      password: r.get(password),
      backup_codes: r.get(backup_codes),
    }
  })
}

///|
fn whitespace_field_schema() -> @schema.Schema[WhitespaceFieldInput] {
  @schema.object(b => {
    let spaced = b.req(
      "my field",
      @schema.string(min_len=1),
      s => s.spaced,
      desc="Spaced name",
    )
    let underscored = b.req(
      "my_field",
      @schema.string(min_len=1),
      s => s.underscored,
      desc="Underscored name",
    )
    let level = b.req(
      "level",
      @schema.enum_str([("low", "low"), ("high", "high")]),
      s => s.level,
      desc="Required level",
    )
    r => {
      spaced: r.get(spaced),
      underscored: r.get(underscored),
      level: r.get(level),
    }
  })
}

///|
test "html builder blocks raw-text/active tags, dangerous attrs, javascript URLs, and srcset attacks" {
  // Blocked raw-text and active elements fail closed to empty HTML.
  assert_eq(el("script", children=[text("alert(1)")]).render(), "")
  assert_eq(el("STYLE", children=[text("body{color:red}")]).render(), "")
  assert_eq(
    el("iframe", attrs=[("srcdoc", "<script>alert(1)</script>")]).render(),
    "",
  )
  assert_eq(el("svg", children=[text("x")]).render(), "")

  let bad_link = el(
    "a",
    attrs=[
      ("href", "javascript:alert('xss')"),
      ("xlink:href", "javascript:alert(2)"),
      ("onclick", "steal()"),
      ("style", "background:url(javascript:alert(3))"),
      ("srcdoc", "<script>1</script>"),
      ("title", "a\"b'c&<d>"),
    ],
    children=[text("<script>alert(1)</script>")],
  ).render()
  assert_true(bad_link.contains("href=\"#\""))
  assert_true(bad_link.contains("xlink:href=\"#\""))
  assert_false(bad_link.contains("javascript:"))
  assert_false(bad_link.contains("onclick"))
  assert_false(bad_link.contains("style="))
  assert_false(bad_link.contains("srcdoc"))
  assert_true(bad_link.contains("title=\"a&quot;b&#39;c&amp;&lt;d&gt;\""))
  assert_true(bad_link.contains("&lt;script&gt;alert(1)&lt;/script&gt;"))

  let bad_img = el("img", attrs=[
    ("src", "/ok.png"),
    ("srcset", "/a.png 1x, javascript:alert(1) 2x"),
  ]).render()
  assert_true(bad_img.contains("src=\"/ok.png\""))
  assert_false(bad_img.contains("srcset"))

  let good_img = el("img", attrs=[
    ("srcset", "/a.png 1x, https://cdn.example.com/b.png 2x"),
  ]).render()
  assert_true(
    good_img.contains("srcset=\"/a.png 1x, https://cdn.example.com/b.png 2x\""),
  )

  // Meta http-equiv refresh blocked; safe meta charset allowed.
  let meta_refresh = el("meta", attrs=[
    ("http-equiv", "refresh"),
    ("content", "0;url=javascript:alert(1)"),
  ]).render()
  assert_false(meta_refresh.contains("http-equiv"))

  assert_false(is_safe_url("data:text/html,<script>alert(1)</script>"))
  assert_false(is_safe_url("//evil.example.com/phish"))
  assert_false(is_safe_url("/\\evil.example.com"))
  assert_false(is_safe_url(" javascript:alert(1)"))
  assert_true(is_safe_url("/issues/new"))
  assert_true(is_safe_url("https://example.com/issues"))
  assert_true(is_safe_url("#details"))
}

///|
test "render_op_form projects WebMCP attributes, excludes path params, aligns single Fault.pointer, and uses select for enum/boolean" {
  let spec : @spec.OpSpec[CreateItemInput, SimpleOut, Unit] = @spec.OpSpec::new(
    name="items.rename",
    summary="Update item fields",
    effect=Mutating,
    idempotent=true,
    input=create_item_schema(),
    output=simple_out_schema(),
    http=@spec.HttpBind::new(Patch, "/items/{id}"),
    webmcp=@spec.WebMcpBind::named("items_rename", title="Rename an item"),
  )
  let values : Map[String, Array[String]] = Map([
    ("title", ["Taken Title"]),
    ("priority", ["high"]),
    ("urgent", ["true"]),
    ("labels", ["bug", "p1"]),
  ])
  let fault = @spec.Fault::conflict(
    code="items.title_taken",
    message="title already exists",
    pointer="/title",
    hint="Choose another unique title.",
  )
  let html = match
    render_op_form(
      spec,
      action="/items/item-1/edit",
      values~,
      fault~,
      csrf_token="tok-123",
      submit_label="Save",
    ) {
    Ok(h) => h.render()
    Err(f) => fail("unexpected render_op_form error: \{f.code}: \{f.message}")
  }
  assert_true(html.contains("toolname=\"items_rename\""))
  assert_true(html.contains("tooldescription=\"Rename an item\""))
  assert_false(html.contains("toolautosubmit"))
  assert_true(html.contains("name=\"_csrf\" value=\"tok-123\""))
  // Path param `id` must NOT be rendered as an editable input.
  assert_false(html.contains("name=\"id\""))
  // `title` has description -> toolparamdescription AND inline error from Fault.pointer="/title".
  assert_true(
    html.contains("toolparamdescription=\"Human-readable item title\""),
  )
  assert_true(html.contains("aria-invalid=\"true\""))
  assert_true(html.contains("title already exists"))
  assert_true(html.contains("Choose another unique title."))
  // `priority` and `urgent` both render as <select> with preserved selection.
  assert_true(html.contains("<select id=\"field-priority\" name=\"priority\""))
  assert_true(html.contains("<option value=\"high\" selected>high</option>"))
  assert_true(html.contains("<select id=\"field-urgent\" name=\"urgent\""))
  assert_true(html.contains("<option value=\"true\" selected>true</option>"))
  // `labels` array renders submitted values plus a trailing blank input.
  assert_true(html.contains("value=\"bug\""))
  assert_true(html.contains("value=\"p1\""))
  assert_true(html.contains("id=\"item-2-labels\" name=\"labels\" value=\"\""))
}

///|
test "render_op_form enforces runtime fail-closed gates, array(secret) no-echo, GET secret rejection, enum invalid placeholder, and injective HTML IDs" {
  // 1. auto_submit on non-ReadOnly op rejected at runtime
  let unsafe_autosubmit : @spec.OpSpec[CreateItemInput, SimpleOut, Unit] = @spec.OpSpec::new(
    name="items_bad_auto",
    summary="Bad auto submit",
    effect=Mutating,
    input=create_item_schema(),
    output=simple_out_schema(),
    webmcp=@spec.WebMcpBind::default(auto_submit=true),
  )
  match render_op_form(unsafe_autosubmit, action="/items/bad") {
    Err(f) => assert_eq(f.code, "webmcp.unsafe_autosubmit")
    Ok(_) => fail("expected unsafe_autosubmit rejection")
  }

  // 1b. Non-wire-safe WebMCP tool name rejected at runtime
  let bad_tool_name : @spec.OpSpec[CreateItemInput, SimpleOut, Unit] = @spec.OpSpec::new(
    name="items.dot_name",
    summary="Bad tool name",
    effect=ReadOnly,
    input=create_item_schema(),
    output=simple_out_schema(),
    webmcp=@spec.WebMcpBind::default(),
  )
  match render_op_form(bad_tool_name, action="/items/bad") {
    Err(f) => assert_eq(f.code, "webmcp.invalid_tool_name")
    Ok(_) => fail("expected webmcp.invalid_tool_name rejection")
  }

  // 2. WebMCP on secret-bearing schema rejected at runtime
  let secret_webmcp : @spec.OpSpec[SecretLoginInput, SimpleOut, Unit] = @spec.OpSpec::new(
    name="auth_login_webmcp",
    summary="Login",
    effect=Mutating,
    input=secret_login_schema(),
    output=simple_out_schema(),
    webmcp=@spec.WebMcpBind::default(),
  )
  match render_op_form(secret_webmcp, action="/login") {
    Err(f) => assert_eq(f.code, "webmcp.secret_forbidden")
    Ok(_) => fail("expected webmcp.secret_forbidden rejection")
  }

  // 3. Non-WebMCP SSR login form renders scalar AND array(secret) as password & NEVER echoes either!
  let plain_login : @spec.OpSpec[SecretLoginInput, SimpleOut, Unit] = @spec.OpSpec::new(
    name="auth.login",
    summary="Login",
    effect=Mutating,
    input=secret_login_schema(),
    output=simple_out_schema(),
  )
  let login_html = match
    render_op_form(
      plain_login,
      action="/login",
      values=Map([
        ("username", ["alice"]),
        ("password", ["my-secret-pw"]),
        ("backup_codes", ["secret-code-1", "secret-code-2"]),
      ]),
      csrf_token="csrf-1",
    ) {
    Ok(h) => h.render()
    Err(f) => fail("plain login form should render: \{f.code}")
  }
  assert_true(login_html.contains("type=\"password\""))
  assert_true(login_html.contains("autocomplete=\"off\""))
  assert_true(login_html.contains("value=\"alice\""))
  assert_false(login_html.contains("my-secret-pw"))
  assert_false(login_html.contains("secret-code-1"))
  assert_false(login_html.contains("secret-code-2"))

  // 4. ReadOnly GET form with secret field rejected at runtime
  let readonly_secret : @spec.OpSpec[SecretLoginInput, SimpleOut, Unit] = @spec.OpSpec::new(
    name="auth.check",
    summary="Check secret",
    effect=ReadOnly,
    input=secret_login_schema(),
    output=simple_out_schema(),
  )
  match render_op_form(readonly_secret, action="/check", verb=Get) {
    Err(f) => assert_eq(f.code, "form.secret_in_get")
    Ok(_) => fail("expected form.secret_in_get rejection")
  }

  // 5. GET form forbids non-ReadOnly ops, and action forbids javascript:
  match render_op_form(plain_login, action="/login", verb=Get) {
    Err(f) => assert_eq(f.code, "form.unsafe_get")
    Ok(_) => fail("expected GET non-ReadOnly rejection")
  }
  match render_op_form(plain_login, action="javascript:alert(1)") {
    Err(f) => assert_eq(f.code, "form.unsafe_action")
    Ok(_) => fail("expected unsafe action rejection")
  }

  // 6. Required enum with out-of-range value selects placeholder (not first variant)
  //    AND whitespace field names produce collision-free whitespace-free HTML IDs.
  let ws_spec : @spec.OpSpec[WhitespaceFieldInput, SimpleOut, Unit] = @spec.OpSpec::new(
    name="ws.test",
    summary="Whitespace and enum test",
    effect=Mutating,
    input=whitespace_field_schema(),
    output=simple_out_schema(),
  )
  let ws_html = match
    render_op_form(
      ws_spec,
      action="/ws",
      values=Map([("level", ["bogus"])]),
      draft=true,
    ) {
    Ok(h) => h.render()
    Err(f) => fail("expected ws_spec render Ok: \{f.code}")
  }
  assert_true(
    ws_html.contains("<option value=\"\" selected>-- Select --</option>"),
  )
  assert_false(ws_html.contains("<option value=\"low\" selected>"))
  // "my field" -> field-my_20_field, "my_field" -> field-my_5f_field (injective, zero spaces)
  assert_true(ws_html.contains("id=\"field-my_20_field\""))
  assert_true(ws_html.contains("for=\"field-my_20_field\""))
  assert_true(ws_html.contains("id=\"field-my_5f_field\""))
  assert_true(ws_html.contains("for=\"field-my_5f_field\""))
  assert_false(ws_html.contains("id=\"field-my field\""))
}

///|
priv struct CollidingNamesInput {
  a : String
  a_help : String
  labels : Array[String]
  labels_0 : String
}

///|
test "render_op_form derived field/help/error/item IDs are disjoint even for colliding names like a + a-help and labels + labels-0" {
  let schema : @schema.Schema[CollidingNamesInput] = @schema.object(b => {
    let a = b.req(
      "a",
      @schema.string(min_len=1),
      s => s.a,
      desc="Primary field",
    )
    let a_help = b.req(
      "a-help",
      @schema.string(min_len=1),
      s => s.a_help,
      desc="Sibling field named a-help",
    )
    let labels = b.req(
      "labels",
      @schema.array(@schema.string(min_len=1)),
      s => s.labels,
      desc="Array field",
    )
    let labels_0 = b.req(
      "labels-0",
      @schema.string(min_len=1),
      s => s.labels_0,
      desc="Sibling field named labels-0",
    )
    r => {
      a: r.get(a),
      a_help: r.get(a_help),
      labels: r.get(labels),
      labels_0: r.get(labels_0),
    }
  })
  let spec : @spec.OpSpec[CollidingNamesInput, SimpleOut, Unit] = @spec.OpSpec::new(
    name="collide_ids",
    summary="Disjoint ID regression",
    effect=Mutating,
    input=schema,
    output=simple_out_schema(),
  )
  let fault = @spec.Fault::validation([
    { pointer: "/a", code: "string.min_length", message: "bad a", },
    { pointer: "/a-help", code: "string.min_length", message: "bad a-help", },
  ])
  let rendered = match render_op_form(spec, action="/collide", fault~) {
    Ok(h) => h.render()
    Err(f) => fail("unexpected render error: \{f.code}")
  }
  assert_true(rendered.contains("id=\"field-a\""))
  assert_true(rendered.contains("id=\"help-a\""))
  assert_true(rendered.contains("id=\"error-a\""))
  assert_true(rendered.contains("id=\"field-a-help\""))
  assert_true(rendered.contains("id=\"help-a-help\""))
  assert_true(rendered.contains("id=\"error-a-help\""))
  assert_true(rendered.contains("id=\"item-0-labels\""))
  assert_true(rendered.contains("id=\"field-labels-0\""))
  // Verify every `id="..."` attribute in the rendered HTML is strictly unique.
  let seen_ids : Set[String] = Set([])
  let mut first = true
  for part in rendered.split(" id=\"") {
    if first {
      first = false
      continue
    }
    let id_val = match part.split("\"").head() {
      Some(v) => v.to_owned()
      None => ""
    }
    assert_false(seen_ids.contains(id_val))
    seen_ids.insert(id_val)
  }
  assert_true(seen_ids.length() >= 8)
}

///|
test "decode_form_pairs and decode_form_input handle empty optional fields, unknown empty fields, path/body conflicts, and zero secret reflection" {
  let encoded = @http.encode_form_pairs([
    ("_csrf", "tok-abc"),
    ("title", "Hello World + 100%"),
    ("priority", ""),
    ("urgent", ""),
    ("labels", "bug"),
    ("labels", ""),
    ("labels", "ui"),
  ])
  let pairs = match @http.decode_form_pairs(@utf8.encode(encoded)) {
    Ok(p) => p
    Err(f) => fail("unexpected decode_form_pairs error: \{f.message}")
  }
  assert_eq(
    @http.extract_single_form_field(pairs, "_csrf"),
    Ok(Some("tok-abc")),
  )

  let schema = create_item_schema()
  let json_input = match
    @http.decode_form_input(
      pairs,
      schema.json_schema(),
      path_params=Map([("id", "issue-42")]),
    ) {
    Ok(j) => j
    Err(f) => fail("unexpected decode_form_input error: \{f.message}")
  }
  match schema.decode(json_input) {
    Ok(v) => {
      assert_eq(v.id, "issue-42")
      assert_eq(v.title, "Hello World + 100%")
      assert_eq(v.priority, "medium")
      assert_eq(v.urgent, None)
      assert_eq(v.labels, ["bug", "ui"])
    }
    Err(es) => fail("unexpected schema decode errors: \{es.length()}")
  }

  // Blank body field colliding with path param MUST fail with input.duplicate_conflict.
  let conflict_res = @http.decode_form_input(
    [("id", ""), ("title", "Valid Title")],
    schema.json_schema(),
    path_params=Map([("id", "issue-42")]),
  )
  match conflict_res {
    Err(f) =>
      assert_true(f.field_errors.any(e => e.code == "input.duplicate_conflict"))
    Ok(_) =>
      fail(
        "expected duplicate_conflict when blank id= conflicts with path param",
      )
  }

  // Unknown empty field MUST be preserved so strict schema decode reports field.unknown.
  let unknown_json = match
    @http.decode_form_input(
      [("typo", "")],
      @schema.empty_object().json_schema(),
    ) {
    Ok(j) => j
    Err(f) => fail("unexpected coercion error: \{f.message}")
  }
  match @schema.empty_object().decode(unknown_json) {
    Err(es) => assert_true(es.any(e => e.code == "field.unknown"))
    Ok(_) => fail("expected field.unknown for undeclared empty field typo=")
  }

  // Malformed percent-encoding in secret value MUST NOT echo raw key or value!
  match @http.decode_form_pairs(@utf8.encode("secret_pw=hunter2%ZZ")) {
    Err(f) => {
      assert_eq(f.code, "form.invalid_encoding")
      assert_false(f.message.contains("hunter2"))
      assert_false(f.message.contains("secret_pw"))
    }
    Ok(_) => fail("expected form.invalid_encoding")
  }
}
