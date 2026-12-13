///|
fn[T] array_form_spec(
  input : @schema.Schema[T],
) -> @spec.OpSpec[T, SimpleOut, Unit] {
  @spec.OpSpec::new(
    name="edit_tags",
    summary="Edit tags",
    effect=Mutating,
    input~,
    output=simple_out_schema(),
  )
}

///|
fn required_array_form_spec(
  tags : @schema.Schema[Array[String]],
) -> @spec.OpSpec[Array[String], SimpleOut, Unit] {
  array_form_spec(
    @schema.object(b => {
      let field = b.req("tags", tags, s => s)
      r => r.get(field)
    }),
  )
}

///|
fn assert_array_form_controls(
  html : String,
  count : Int32,
) -> Array[StringView] raise {
  let parts = html.split("<input ")
  ignore(parts.next())
  let controls = parts.map(part => part.split(">").next().unwrap()).collect()
  assert_eq(controls.length(), count)
  for idx, control in controls {
    assert_true(control.contains(" id=\"item-\{idx}-tags\""))
    assert_true(control.contains(" name=\"tags\""))
    assert_false(control.contains(" required"))
  }
  controls
}

///|
fn assert_text_array_rows(
  result : Result[Html, @spec.Fault],
  expected : Array[String],
) -> Unit raise {
  let controls = assert_array_form_controls(
    rendered_prefill(result),
    expected.length(),
  )
  for idx, control in controls {
    assert_true(control.contains(" value=\"\{expected[idx]}\""))
  }
}

///|
test "required array renders two blank rows and decodes both on first submit" {
  let spec = required_array_form_spec(
    @schema.array(@schema.string(), min_items=2),
  )
  assert_text_array_rows(
    render_op_form(spec, action="/tags", values=Map([]), draft=false),
    ["", ""],
  )
  let body = @schema.coerce_form_pairs(
    [("tags", "a"), ("tags", "b")],
    spec.input.json_schema(),
  ).unwrap()
  assert_eq(spec.input.decode(body), Ok(["a", "b"]))
}

///|
test "optional array renders two blank rows and accepts blank or filled submission" {
  let tags = @schema.array(@schema.string(), min_items=2)
  let input : @schema.Schema[Array[String]?] = @schema.object(b => {
    let field = b.opt("tags", tags, s => s)
    r => r.get(field)
  })
  let spec = array_form_spec(input)
  assert_text_array_rows(
    render_op_form(spec, action="/tags", values=Map([]), draft=false),
    ["", ""],
  )
  for
    entry in [
      ([("tags", ""), ("tags", "")], None),
      ([("tags", "a"), ("tags", "b")], Some(["a", "b"])),
    ] {
    let (pairs, expected) = entry
    let body = @schema.coerce_form_pairs(pairs, spec.input.json_schema()).unwrap()
    assert_eq(spec.input.decode(body), Ok(expected))
  }
}

///|
test "array row minimum preserves defaults and explicit business prefill" {
  let input : @schema.Schema[Array[String]] = @schema.object(b => {
    let field = b.req_default(
      "tags",
      @schema.array(@schema.string(), min_items=3),
      ["default-a", "default-b", "default-c"],
      s => s,
    )
    r => r.get(field)
  })
  let spec = array_form_spec(input)
  assert_text_array_rows(render_op_form(spec, action="/tags"), [
    "default-a", "default-b", "default-c", "",
  ])
  assert_text_array_rows(
    render_op_form(
      spec,
      action="/tags",
      values=Map([("tags", ["a", "b", "c"])]),
    ),
    ["a", "b", "c", ""],
  )
  assert_text_array_rows(
    render_op_form(spec, action="/tags", values=Map([("tags", ["a"])])),
    ["a", "", ""],
  )
}

///|
test "array row minimum retains draft blanks and pads a short draft" {
  let spec = required_array_form_spec(
    @schema.array(@schema.string(), min_items=3),
  )
  assert_text_array_rows(
    render_op_form(
      spec,
      action="/tags",
      values=Map([("tags", ["a", "", "b", ""])]),
      draft=true,
    ),
    ["a", "", "b", ""],
  )
  assert_text_array_rows(
    render_op_form(
      spec,
      action="/tags",
      values=Map([("tags", ["a"])]),
      draft=true,
    ),
    ["a", "", ""],
  )
}

///|
fn assert_unrepresentable_array(
  result : Result[Html, @spec.Fault],
) -> Unit raise {
  guard result is Err(fault) else {
    fail("expected render_op_form to reject the array")
  }
  assert_eq(fault.code, "form.unrepresentable_field")
  assert_eq(fault.field_errors.map(error => error.pointer), ["/tags"])
}

///|
test "array rejects minItems above maxItems and keeps one row for zero bounds" {
  let zero = required_array_form_spec(
    @schema.array(@schema.string(), min_items=0, max_items=0),
  )
  assert_text_array_rows(render_op_form(zero, action="/tags"), [""])
  for bounds in [(5, 2), (2, 0)] {
    let (min_items, max_items) = bounds
    let spec = required_array_form_spec(
      @schema.array(@schema.string(), min_items~, max_items~),
    )
    assert_unrepresentable_array(render_op_form(spec, action="/tags"))
  }
}

///|
test "array renders 32 automatic rows and requires enough existing rows above the cap" {
  let at_cap = required_array_form_spec(
    @schema.array(@schema.string(), min_items=32),
  )
  assert_text_array_rows(
    render_op_form(at_cap, action="/tags"),
    Array::make(32, ""),
  )
  let above_cap = required_array_form_spec(
    @schema.array(@schema.string(), min_items=35),
  )
  let prefill = Array::makei(35, idx => "tag-\{idx}")
  let expected = [..prefill, ""]
  assert_text_array_rows(
    render_op_form(above_cap, action="/tags", values=Map([("tags", prefill)])),
    expected,
  )
  let huge = required_array_form_spec(
    @schema.array(@schema.string(), min_items=1000000),
  )
  assert_unrepresentable_array(render_op_form(huge, action="/tags"))
  let partial_prefill = Array::makei(33, idx => "tag-\{idx}")
  assert_unrepresentable_array(
    render_op_form(
      above_cap,
      action="/tags",
      values=Map([("tags", partial_prefill)]),
    ),
  )
}

///|
test "secret array minItems renders empty password controls without echoing prefill" {
  let spec = required_array_form_spec(
    @schema.array(@schema.string().secret(), min_items=2),
  )
  let values = Map([("tags", ["private-a", "private-b", "private-c"])])
  for draft in [false, true] {
    let html = rendered_prefill(
      render_op_form(spec, action="/tags", values~, draft~),
    )
    assert_false(html.contains("private-"))
    for control in assert_array_form_controls(html, 2) {
      assert_true(control.has_prefix("type=\"password\" "))
      assert_true(control.contains(" autocomplete=\"off\""))
      assert_false(control.contains(" value="))
    }
  }
}
