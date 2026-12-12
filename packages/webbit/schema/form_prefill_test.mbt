///|
priv struct PrefillInput {
  note : String?
  label : String
  tags : Array[String]
}

///|
fn prefill_input_schema(
  tags_default : Array[String],
) -> @schema.Schema[PrefillInput] {
  @schema.object(b => {
    let note = b.opt("note", @schema.string(), s => s.note)
    let label = b.req_default("label", @schema.string(), "N/A", s => s.label)
    let tags = b.req_default(
      "tags",
      @schema.array(@schema.string()),
      tags_default,
      s => s.tags,
    )
    r => { note: r.get(note), label: r.get(label), tags: r.get(tags), }
  })
}

///|
test "F2 schema business prefill rejects empty values lost on submit" {
  let schema = prefill_input_schema(["open"])
  let cases : Array[(String, Array[String], String)] = [
    ("note", [""], "/note"),
    ("label", [""], "/label"),
    ("tags", [], "/tags"),
    ("tags", ["a", ""], "/tags/1"),
    ("tags", [""], "/tags/0"),
  ]
  for entry in cases {
    let (key, rows, pointer) = entry
    guard @schema.form_prefill_rows(schema, Map([(key, rows)])) is Err(f) else {
      fail("expected form.lossy_prefill at \{pointer}")
    }
    assert_eq((f.code, f.pointer), ("form.lossy_prefill", pointer))
  }
}

///|
test "F2 schema business prefill uses defaults and checks array default controls" {
  let schema = prefill_input_schema(["open", "review"])
  let business = @schema.form_prefill_rows(schema, Map([])).unwrap()
  assert_eq(business.get("label"), Some(["N/A"]))
  assert_eq(business.get("tags"), Some(["open", "review", ""]))

  let no_scalar_row = @schema.form_prefill_rows(schema, Map([("label", [])])).unwrap()
  assert_eq(no_scalar_row, business)

  let explicit = @schema.form_prefill_rows(
    schema,
    Map([("label", ["explicit"]), ("tags", ["ready"])]),
  ).unwrap()
  assert_eq(explicit.get("label"), Some(["explicit"]))
  assert_eq(explicit.get("tags"), Some(["ready", ""]))

  let bad_default = prefill_input_schema(["East\nWing"])
  guard @schema.form_prefill_rows(bad_default, Map([])) is Err(f) else {
    fail("expected the first default array item to be rejected")
  }
  assert_eq((f.code, f.pointer), ("form.lossy_prefill", "/tags/0"))
}

///|
test "F2 schema draft keeps raw rows and leaves defaults absent" {
  let schema = prefill_input_schema(["open"])
  let cases : Array[(Array[String], Array[String])] = [
    ([], [""]),
    (["a", ""], ["a", ""]),
    (["a", "", "b"], ["a", "", "b", ""]),
    (["a", "", ""], ["a", "", ""]),
  ]
  for entry in cases {
    let (rows, expected) = entry
    let draft = @schema.form_prefill_rows(
      schema,
      Map([("tags", rows), ("note", [""])]),
      draft=true,
    ).unwrap()
    assert_eq(draft.get("note"), Some([""]))
    assert_eq(draft.get("label"), Some([]))
    assert_eq(draft.get("tags"), Some(expected))
  }
}

///|
test "F2 select values must survive the form transport" {
  let doc : @schema.Schema[String] = @schema.object(b => {
    let region = b.req(
      "region",
      @schema.enum_str([("East\nWing", "a"), ("East", "b")]),
      s => s,
    )
    r => r.get(region)
  })
  for draft in [true, false] {
    guard @schema.form_prefill_rows(
        doc,
        Map([("region", ["East\nWing"])]),
        draft~,
      )
      is Err(f) else {
      fail("select values with newlines cannot round-trip unchanged")
    }
    assert_eq((f.code, f.pointer), ("form.lossy_prefill", "/region"))
    assert_eq(
      @schema.form_prefill_rows(doc, Map([("region", ["East"])]), draft~)
      .unwrap()
      .get("region"),
      Some(["East"]),
    )
  }
}
