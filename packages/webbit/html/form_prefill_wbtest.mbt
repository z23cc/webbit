///|
fn prefill_html_spec() -> @spec.OpSpec[CreateItemInput, SimpleOut, Unit] {
  @spec.OpSpec::new(
    name="prefill_item",
    summary="Edit an item",
    effect=Mutating,
    input=create_item_schema(),
    output=simple_out_schema(),
    http=@spec.HttpBind::new(Patch, "/items/{id}"),
  )
}

///|
fn rendered_prefill(result : Result[Html, @spec.Fault]) -> String raise {
  match result {
    Ok(html) => html.render()
    Err(f) => fail("expected form HTML, got \{f.code}: \{f.message}")
  }
}

///|
fn assert_prefill_fault(
  result : Result[Html, @spec.Fault],
  pointer : String,
  private_text : String,
) -> Unit raise {
  guard result is Err(f) else {
    fail("expected form.lossy_prefill at \{pointer}")
  }
  assert_eq((f.code, f.pointer), ("form.lossy_prefill", Some(pointer)))
  assert_eq(f.field_errors.length(), 1)
  let field = f.field_errors[0]
  assert_eq((field.code, field.pointer), ("form.lossy_prefill", pointer))
  assert_false(f.message.contains(private_text))
  assert_false(field.message.contains(private_text))
}

///|
test "F2 render_op_form rejects CR LF and NUL in title controls without echoing them" {
  let spec = prefill_html_spec()
  for draft in [false, true] {
    for raw in ["East\nWing", "East\rWing", "East\r\nWing", "East\u{0000}Wing"] {
      assert_prefill_fault(
        render_op_form(
          spec,
          action="/items/1",
          values=Map([("title", [raw])]),
          draft~,
        ),
        "/title",
        "East",
      )
    }
    for title in ["East Wing", "East  Wing", "东区  展厅", " ", "  "] {
      let html = rendered_prefill(
        render_op_form(
          spec,
          action="/items/1",
          values=Map([("title", [title])]),
          draft~,
        ),
      )
      assert_true(html.contains("value=\"\{title}\""))
    }
  }
}

///|
test "F2 render_op_form displays published defaults only for business prefill" {
  let input : @schema.Schema[(String, Array[String])] = @schema.object(b => {
    let label = b.req_default("label", @schema.string(), "N/A", s => s.0)
    let tags = b.req_default(
      "tags",
      @schema.array(@schema.string()),
      ["open", "review"],
      s => s.1,
    )
    r => (r.get(label), r.get(tags))
  })
  let spec : @spec.OpSpec[(String, Array[String]), SimpleOut, Unit] = @spec.OpSpec::new(
    name="prefill_defaults",
    summary="Edit defaults",
    effect=Mutating,
    input~,
    output=simple_out_schema(),
  )
  let business = rendered_prefill(render_op_form(spec, action="/items"))
  assert_true(business.contains("value=\"N/A\""))
  assert_true(
    business.contains("id=\"item-0-tags\" name=\"tags\" value=\"open\""),
  )
  assert_true(
    business.contains("id=\"item-1-tags\" name=\"tags\" value=\"review\""),
  )
  assert_true(business.contains("id=\"item-2-tags\" name=\"tags\" value=\"\""))
  let draft = rendered_prefill(
    render_op_form(spec, action="/items", draft=true),
  )
  assert_false(draft.contains("value=\"N/A\""))
  assert_false(draft.contains("value=\"open\""))
  assert_false(draft.contains("value=\"review\""))
  assert_true(draft.contains("id=\"item-0-tags\" name=\"tags\" value=\"\""))
  assert_false(draft.contains("id=\"item-1-tags\""))
}

///|
test "F2 render_op_form keeps draft array row order and uses the last blank as its placeholder" {
  let spec = prefill_html_spec()
  for entry in [(["a", ""], ["a", ""]), (["a", "", "b"], ["a", "", "b", ""])] {
    let (raw, expected) = entry
    let html = rendered_prefill(
      render_op_form(
        spec,
        action="/items/1",
        values=Map([("labels", raw)]),
        draft=true,
      ),
    )
    let inputs = html
      .split("<input ")
      .filter(tag => tag.has_prefix("type=\"text\" id=\"item-"))
      .collect()
    assert_eq(inputs.length(), expected.length())
    for idx, row in expected {
      assert_true(
        inputs[idx].has_prefix(
          "type=\"text\" id=\"item-\{idx}-labels\" name=\"labels\" value=\"\{row}\"",
        ),
      )
    }
    assert_false(html.contains("<option value=\"medium\" selected>"))
  }
}

///|
test "F2 render_op_form rejects unknown business enum values and selects a placeholder in drafts" {
  let spec = prefill_html_spec()
  let values = Map([("priority", ["private-unknown-priority"])])
  assert_prefill_fault(
    render_op_form(spec, action="/items/1", values~),
    "/priority",
    "private-unknown-priority",
  )
  let html = rendered_prefill(
    render_op_form(spec, action="/items/1", values~, draft=true),
  )
  assert_true(
    html.contains("<option value=\"\" selected>-- Select --</option>"),
  )
  assert_false(html.contains("<option value=\"medium\" selected>"))
}

///|
test "F2 render_op_form skips path parameters and never echoes secret rows" {
  let spec : @spec.OpSpec[SecretLoginInput, SimpleOut, Unit] = @spec.OpSpec::new(
    name="login",
    summary="Enter credentials",
    effect=Mutating,
    input=secret_login_schema(),
    output=simple_out_schema(),
    http=@spec.HttpBind::new(Post, "/users/{username}/login"),
  )
  let values = Map([
    ("username", ["private\npath-value"]),
    ("password", ["private\rpassword"]),
    ("backup_codes", ["private\u{0000}code"]),
  ])
  for draft in [false, true] {
    let html = rendered_prefill(
      render_op_form(spec, action="/users/1/login", values~, draft~),
    )
    assert_false(html.contains("name=\"username\""))
    assert_false(html.contains("private"))
    let controls = html
      .split("<input ")
      .map(part => part.split(">").next().unwrap())
      .filter(tag => tag.contains("type=\"password\""))
      .collect()
    assert_eq(controls.length(), 2)
    assert_true(controls.any(tag => tag.contains("name=\"password\"")))
    assert_true(controls.any(tag => tag.contains("name=\"backup_codes\"")))
    for control in controls {
      assert_true(control.contains("autocomplete=\"off\""))
      assert_false(control.contains(" value="))
    }
  }
}
