///|
fn[I] slot_spec(
  input : @schema.Schema[I],
  webmcp? : @spec.WebMcpBind,
) -> @spec.OpSpec[I, Unit, Unit] {
  @spec.OpSpec::new(
    name="slot_example",
    summary="Edit a field",
    effect=ReadOnly,
    input~,
    output=@schema.empty_object(),
    webmcp?,
  )
}

///|
fn[S] slot_field(
  name : String,
  schema : @schema.Schema[S],
) -> @schema.Schema[S] {
  @schema.object(b => {
    let field = b.req(name, schema, x => x, desc="Field help")
    r => r.get(field)
  })
}

///|
fn slot_fault(pointer : String, message : String) -> @spec.Fault {
  @spec.Fault::validation([{ pointer, code: "invalid", message, }])
}

///|
test "custom form field renders a nested object with raw rows and aligned errors" {
  let spec = slot_spec(
    slot_field("detail", slot_field("label", @schema.string())),
  )
  let rows = [" raw first ", "raw second"]
  let captured : Array[FormFieldContext] = []
  let rendered = render_op_form(
    spec,
    action="/edit",
    values=Map([("detail", rows)]),
    fault=slot_fault("/detail/label", "Change the label"),
    render_field=ctx => {
      captured.push(ctx)
      Some(
        el("textarea", attrs=[("name", ctx.name)], children=[text(ctx.value())]),
      )
    },
  )
  guard rendered is Ok(form) else { fail("expected a custom form") }
  assert_eq(captured.length(), 1)
  let ctx = captured[0]
  assert_eq(ctx.name, "detail")
  assert_eq(ctx.pointer, "/detail")
  assert_true(ctx.required)
  assert_false(ctx.write_only)
  assert_false(ctx.is_webmcp)
  assert_eq(ctx.description, Some("Field help"))
  guard ctx.schema_json is Object(schema) else { fail("expected field schema") }
  assert_eq(schema.get("type"), Some(Json::string("object")))
  assert_eq(ctx.values, rows)
  assert_eq(ctx.errors, ["Change the label"])
  assert_true(ctx.has_errors())
  let html = form.render()
  assert_true(
    html.contains(
      "<div class=\"webbit-field\"><textarea name=\"detail\"> raw first </textarea></div>",
    ),
  )
  assert_false(html.contains("Change the label"))
  match render_op_form(spec, action="/edit", render_field=_ => None) {
    Err(f) => {
      assert_eq(f.code, "form.unrepresentable_field")
      assert_eq(f.field_errors[0].pointer, "/detail")
    }
    Ok(_) => fail("expected flat fallback to reject the nested field")
  }
}

///|
fn[I] assert_slots_reject(
  spec : @spec.OpSpec[I, Unit, Unit],
  field : String,
  verb : @spec.HttpMethod,
  code : String,
) -> Unit raise {
  let render : (FormFieldContext) -> Html? = _ => Some(text("custom"))
  for
    (skip_fields, render_field) in [
      (Set([]), Some(render)),
      (Set([field]), None),
      (Set([field]), Some(render)),
    ] {
    match
      render_op_form(spec, action="/edit", verb~, skip_fields~, render_field?) {
      Err(f) => assert_eq(f.code, code)
      Ok(_) => fail("form slots bypassed \{code}")
    }
  }
}

///|
test "neither form slot bypasses reserved, GET write-only, or WebMCP field checks" {
  assert_slots_reject(
    slot_spec(slot_field("_csrf", @schema.string())),
    "_csrf",
    Post,
    "form.reserved_field",
  )
  assert_slots_reject(
    slot_spec(slot_field("password", @schema.string().secret())),
    "password",
    Get,
    "form.secret_in_get",
  )
  assert_slots_reject(
    slot_spec(
      slot_field("detail", slot_field("label", @schema.string())),
      webmcp=@spec.WebMcpBind::default(),
    ),
    "detail",
    Post,
    "form.unrepresentable_field",
  )
}

///|
test "skipped form field never reaches prefill or the renderer and reports errors at form level" {
  let spec = slot_spec(slot_field("n", @schema.int()))
  let rendered = render_op_form(
    spec,
    action="/edit",
    skip_fields=Set(["n"]),
    values=Map([("n", ["invalid-number"])]),
    fault=slot_fault("/n", "Correct the number"),
    render_field=_ => Some(text("unexpected custom control")),
  )
  guard rendered is Ok(form) else {
    fail("expected skipped field to bypass prefill")
  }
  let html = form.render()
  assert_false(html.contains("name=\"n\""))
  assert_false(html.contains("invalid-number"))
  assert_false(html.contains("unexpected custom control"))
  assert_false(html.contains("webbit-field-error"))
  assert_true(
    html.contains(
      "<div class=\"webbit-form-alert\" role=\"alert\"><p>Correct the number</p>",
    ),
  )
}

///|
test "field context IDs match default markup and secret rows stay private" {
  let spec = slot_spec(slot_field("password", @schema.string().secret()))
  let values = Map([("password", ["submitted secret"])])
  let fault = slot_fault("/password", "Choose a different password")
  let captured : Array[FormFieldContext] = []
  let fallback = render_op_form(
    spec,
    action="/edit",
    values~,
    fault~,
    id_prefix="form A",
    render_field=ctx => {
      captured.push(ctx)
      None
    },
  )
  let original = render_op_form(
    spec,
    action="/edit",
    values~,
    fault~,
    id_prefix="form A",
  )
  guard fallback is Ok(form) && original is Ok(default_form) else {
    fail("expected an ordinary POST password form")
  }
  let html = default_form.render()
  assert_eq(form.render(), html)
  assert_eq(captured.length(), 1)
  let ctx = captured[0]
  assert_true(ctx.write_only)
  assert_eq(ctx.values, [])
  assert_eq(ctx.value(), "")
  assert_eq(ctx.described_by, "\{ctx.help_id} \{ctx.error_id}")
  assert_true(html.contains("for=\"\{ctx.field_id}\""))
  assert_true(html.contains("id=\"\{ctx.field_id}\""))
  assert_true(html.contains("id=\"\{ctx.help_id}\""))
  assert_true(html.contains("id=\"\{ctx.error_id}\""))
  assert_true(html.contains("aria-describedby=\"\{ctx.described_by}\""))
  assert_false(html.contains("submitted secret"))
}

///|
test "omitting form slots preserves the original WebMCP form markup" {
  let spec = slot_spec(
    slot_field("title", @schema.string()),
    webmcp=@spec.WebMcpBind::default(),
  )
  let rendered = render_op_form(
    spec,
    action="/edit",
    csrf_token="csrf-token",
    values=Map([("title", ["A & B"])]),
  )
  guard rendered is Ok(form) else { fail("expected a default form") }
  let expected = [
    "<form method=\"post\" action=\"/edit\" data-webbit-op=\"slot_example\" toolname=\"slot_example\" tooldescription=\"Edit a field\">",
    "<input type=\"hidden\" name=\"_csrf\" value=\"csrf-token\">", "<div class=\"webbit-field\"><label for=\"field-title\">title</label>",
    "<input id=\"field-title\" name=\"title\" required toolparamdescription=\"Field help\" aria-describedby=\"help-title\" type=\"text\" value=\"A &amp; B\">",
    "<small id=\"help-title\" class=\"webbit-field-help\">Field help</small></div>",
    "<button type=\"submit\">Submit</button></form>",
  ].join("")
  assert_eq(form.render(), expected)
}

///|
/// A `.secret()` root object marks the whole input: no field carries the flag,
/// so only the root's own marker can keep its values off the page.
fn secret_root_spec() -> @spec.OpSpec[String, Unit, Unit] {
  slot_spec(slot_field("token", @schema.string()).secret())
}

///|
test "a secret root object is refused on a GET form" {
  guard render_op_form(secret_root_spec(), action="/edit", verb=Get)
    is Err(fault) else {
    fail("expected a GET form carrying a secret input to be refused")
  }
  assert_eq(fault.code, "form.secret_in_get")
  assert_eq(fault.http_status(), 403)
}

///|
test "a secret root object blanks every field of its POST form" {
  let captured : Array[FormFieldContext] = []
  let rendered = render_op_form(
    secret_root_spec(),
    action="/edit",
    values=Map([("token", ["submitted secret"])]),
    draft=true,
    render_field=ctx => {
      captured.push(ctx)
      None
    },
  )
  guard rendered is Ok(form) else { fail("expected a POST form") }
  let html = form.render()
  assert_false(html.contains("submitted secret"))
  assert_false(html.contains("value="))
  assert_true(html.contains("type=\"password\""))
  assert_eq(captured.length(), 1)
  let ctx = captured[0]
  assert_true(ctx.write_only)
  assert_eq(ctx.values, [])
  assert_eq(ctx.value(), "")
  // The slot declining the field must not reveal what the slot was denied.
  guard render_op_form(
      secret_root_spec(),
      action="/edit",
      values=Map([("token", ["submitted secret"])]),
      draft=true,
    )
    is Ok(default_form) else {
    fail("expected the same form without a slot")
  }
  assert_eq(default_form.render(), html)
}

///|
test "a secret field does not blank its non-secret sibling" {
  let spec = slot_spec(
    @schema.object(b => {
      let token = b.req("token", @schema.string().secret(), (
        x : (String, String),
      ) => x.0)
      let name = b.req("name", @schema.string(), (x : (String, String)) => x.1)
      r => (r.get(token), r.get(name))
    }),
  )
  let captured : Map[String, FormFieldContext] = Map([])
  let rendered = render_op_form(
    spec,
    action="/edit",
    values=Map([("token", ["submitted secret"]), ("name", ["Ada"])]),
    draft=true,
    render_field=ctx => {
      captured[ctx.name] = ctx
      None
    },
  )
  guard rendered is Ok(form) else { fail("expected a POST form") }
  let html = form.render()
  assert_false(html.contains("submitted secret"))
  assert_true(html.contains("value=\"Ada\""))
  assert_true(captured.get("token").unwrap().write_only)
  assert_false(captured.get("name").unwrap().write_only)
  assert_eq(captured.get("name").unwrap().values, ["Ada"])
}

///|
test "a reserved _csrf path parameter is refused" {
  let spec : @spec.OpSpec[String, Unit, Unit] = @spec.OpSpec::new(
    name="slot_example",
    summary="Edit a field",
    effect=ReadOnly,
    input=slot_field("_csrf", @schema.string()),
    output=@schema.empty_object(),
    http=@spec.HttpBind::new(Post, "/edit/{_csrf}"),
  )
  guard render_op_form(spec, action="/edit/x", skip_fields=Set(["_csrf"]))
    is Err(fault) else {
    fail("expected a reserved _csrf field to be refused as a path parameter")
  }
  assert_eq(fault.code, "form.reserved_field")
}
