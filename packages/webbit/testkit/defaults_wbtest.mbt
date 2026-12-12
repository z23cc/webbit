///|
test "verification checks unused input and output defaults without leaking values" {
  let input : @schema.Schema[Int32] = @schema.object(b => {
    let filter = b.req(
      "filter",
      @schema.object(c => {
        let n = c.req_default("t/~", @schema.int(max=10), 20, x => x)
        r => r.get(n)
      }),
      x => x,
    )
    r => r.get(filter)
  })
  let output : @schema.Schema[String] = @schema.object(b => {
    let token = b.req_default(
      "token",
      @schema.string().refine(code="bad.token", message="sensitive-message", x => {
        x == "valid"
      }),
      "hidden-value",
      x => x,
      secret=true,
    )
    r => r.get(token)
  })
  let wrapped = @schema.nullable(@schema.array(@schema.map(input))).describe(
    "filters",
  )
  assert_eq(wrapped.default_errors(), [("/filter/t~1~0", "number.max")])
  let app : @core.App[Unit] = @core.App::new()
  let spec : @spec.OpSpec[Int32, String, @core.PolicyError] = @spec.OpSpec::new(
    name="check_defaults",
    summary="Check defaults",
    effect=ReadOnly,
    input~,
    output~,
    input_samples=[1],
    output_samples=["valid"],
  )
  app.add(@core.bind(spec, @core.Policy::public_unit(), (_, _) => "valid"))
  let h = TestHarness::new(app)
  let issues = h.verify(strict=true)
  assert_eq(issues, app.verify(strict=false))
  assert_eq(issues.length(), 2)
  for issue in issues {
    assert_eq(issue.op_name, "check_defaults")
    assert_eq(issue.code, "verify.invalid_default")
    assert_false(issue.message.contains("hidden-value"))
    assert_false(issue.message.contains("sensitive-message"))
  }
  assert_true(issues[0].message.contains("input"))
  assert_true(issues[0].message.contains("/filter/t~1~0"))
  assert_true(issues[0].message.contains("number.max"))
  assert_true(issues[1].message.contains("output"))
  assert_true(issues[1].message.contains("/token"))
  assert_true(issues[1].message.contains("bad.token"))
  assert_false(output.json_schema().stringify().contains("hidden-value"))
}
