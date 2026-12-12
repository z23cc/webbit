///|
fn trim_fidelity_spec() -> @spec.OpSpec[
  (String, Array[String]),
  SimpleOut,
  Unit,
] {
  let input : @schema.Schema[(String, Array[String])] = @schema.object(b => {
    let note = b.req("note", @schema.string(trim=true), s => s.0)
    let tags = b.req("tags", @schema.array(@schema.string(trim=true)), s => s.1)
    r => (r.get(note), r.get(tags))
  })
  @spec.OpSpec::new(
    name="trim_fidelity",
    summary="Edit a note and its tags",
    effect=Mutating,
    input~,
    output=simple_out_schema(),
  )
}

///|
fn number_fidelity_spec() -> @spec.OpSpec[
  (Double, Array[Double]),
  SimpleOut,
  Unit,
] {
  let input : @schema.Schema[(Double, Array[Double])] = @schema.object(b => {
    let price = b.req("price", @schema.double(), s => s.0)
    let prices = b.req("prices", @schema.array(@schema.double()), s => s.1)
    r => (r.get(price), r.get(prices))
  })
  @spec.OpSpec::new(
    name="number_fidelity",
    summary="Edit prices",
    effect=Mutating,
    input~,
    output=simple_out_schema(),
  )
}

///|
fn fidelity_input_type_and_value(
  html : String,
  id : String,
  input_type : String,
  value : String,
) -> (Bool, Bool) {
  let control = html
    .split("<input ")
    .map(input => input.split(">").next().unwrap())
    .filter(input => input.contains("id=\"\{id}\""))
    .next()
  match control {
    Some(input) =>
      (
        input.contains("type=\"\{input_type}\""),
        input.contains("value=\"\{value}\""),
      )
    None => (false, false)
  }
}

///|
test "F2 business prefill rejects outer whitespace in a partial trim-enabled scalar" {
  let raw = "  East  Wing  "
  assert_prefill_fault(
    render_op_form(
      trim_fidelity_spec(),
      action="/note",
      values=Map([("note", [raw])]),
    ),
    "/note",
    raw,
  )
}

///|
test "F2 business prefill identifies the trim-enabled array row with outer whitespace" {
  let raw = "  East  Wing  "
  assert_prefill_fault(
    render_op_form(
      trim_fidelity_spec(),
      action="/note",
      values=Map([("tags", ["North  Hall", raw])]),
    ),
    "/tags/1",
    raw,
  )
}

///|
test "F2 trim-enabled controls keep internal spaces and display raw draft whitespace" {
  let spec = trim_fidelity_spec()
  for draft in [false, true] {
    let note = if draft { "  East  Wing  " } else { "East  Wing" }
    let tag = if draft { "  West  Hall  " } else { "West  Hall" }
    let html = rendered_prefill(
      render_op_form(
        spec,
        action="/note",
        id_prefix="trim",
        values=Map([("note", [note]), ("tags", ["North  Hall", tag])]),
        draft~,
      ),
    )
    assert_eq(
      fidelity_input_type_and_value(html, "trim-field-note", "text", note),
      (true, true),
    )
    assert_eq(
      fidelity_input_type_and_value(html, "trim-item-1-tags", "text", tag),
      (true, true),
    )
  }
}

///|
test "F2 business prefill rejects non-HTML doubles with scalar and array pointers" {
  let spec = number_fidelity_spec()
  let cases = []
  for raw in ["+5", "5.", "1_000"] {
    cases.push((raw, Map([("price", [raw])]), "/price"))
    cases.push((raw, Map([("prices", [".75", raw])]), "/prices/1"))
  }
  let outcomes = cases.map(entry => {
    let (raw, values, expected_pointer) = entry
    match render_op_form(spec, action="/price", values~) {
      Err(f) => (raw, expected_pointer, f.code, f.pointer)
      Ok(_) => (raw, expected_pointer, "rendered", None)
    }
  })
  assert_eq(
    outcomes,
    cases.map(entry => (entry.0, entry.2, "form.lossy_prefill", Some(entry.2))),
  )
}

///|
test "F2 business prefill accepts HTML doubles with leading dots and signed exponents" {
  let spec = number_fidelity_spec()
  for raw in [".75", "-5.1e+3"] {
    let html = rendered_prefill(
      render_op_form(
        spec,
        action="/price",
        id_prefix="number",
        values=Map([("price", [raw]), ("prices", [raw])]),
      ),
    )
    assert_eq(
      fidelity_input_type_and_value(html, "number-field-price", "number", raw),
      (true, true),
    )
    assert_eq(
      fidelity_input_type_and_value(html, "number-item-0-prices", "number", raw),
      (true, true),
    )
  }
}

///|
test "F2 invalid double drafts use text controls and keep the submitted spelling" {
  let spec = number_fidelity_spec()
  let outcomes = ["foo", "+5"].map(raw => {
    let html = rendered_prefill(
      render_op_form(
        spec,
        action="/price",
        id_prefix="number",
        values=Map([("price", [raw]), ("prices", [".75", raw])]),
        draft=true,
      ),
    )
    (
      raw,
      fidelity_input_type_and_value(html, "number-field-price", "text", raw),
      fidelity_input_type_and_value(html, "number-item-1-prices", "text", raw),
    )
  })
  assert_eq(outcomes, [
    ("foo", (true, true), (true, true)),
    ("+5", (true, true), (true, true)),
  ])
}
