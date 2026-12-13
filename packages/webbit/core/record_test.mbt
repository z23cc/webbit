///|
#derive(Debug, Eq)
struct RecordOrderInput {
  left : String
  right : String
}

///|
test "strict app verification catches swapped record constructor parameters" {
  let verify = fn(make : (String) -> (String) -> RecordOrderInput) {
    let input : @schema.Schema[RecordOrderInput] = @schema.record(make, b => {
      b
      .req("left", @schema.string(), v => v.left)
      .req("right", @schema.string(), v => v.right)
    })
    let spec : @spec.OpSpec[RecordOrderInput, Unit, @core.PolicyError] = @spec.OpSpec::new(
      name="record_order",
      summary="Read paired values",
      effect=ReadOnly,
      input~,
      output=@schema.empty_object(),
      input_samples=[{ left: "first", right: "second", }],
      output_samples=[()],
    )
    let app : @core.App[Unit] = @core.App::new()
    app.add(@core.bind(spec, @core.Policy::public_unit(), (_, _) => ()))
    app.verify(strict=true).map(issue => (issue.op_name, issue.code))
  }
  assert_eq(verify(left => right => { left, right, }), [])
  assert_eq(verify(right => left => { left, right, }), [
    ("record_order", "verify.input_roundtrip_mismatch"),
  ])
}
