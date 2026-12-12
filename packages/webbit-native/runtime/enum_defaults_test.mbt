///|
async test "unregistered nullable enum default rejects omission but accepts explicit null" {
  let input : @wb.Schema[String?] = @wb.object(b => {
    let modes = @wb.nullable(
      @wb.enum_str([("open", "open"), ("closed", "closed")]),
    )
    let mode = b.req_default("mode", modes, Some("archived"), x => x)
    r => r.get(mode)
  })
  let spec : @wb.OpSpec[String?, String, @wb.PolicyError] = @wb.OpSpec::new(
    name="set_mode",
    summary="Set mode",
    effect=Mutating,
    input~,
    output=@wb.string(),
    input_samples=[Some("open"), None],
    output_samples=["cleared"],
  )
  let app : @wb.App[Unit] = @wb.App::new()
  let mut writes = 0
  app.add(
    @wb.bind(spec, @wb.Policy::public_unit(), (_, mode) => {
      writes += 1
      mode.unwrap_or("cleared")
    }),
  )
  let h = @tk.TestHarness::new(app)
  let actor = Some(
    @wb.Principal::from_bearer(@wb.Identity::new(subject="editor")),
  )
  let req = @wb.RequestMeta::new(replay_key="set-mode")
  let missing = app.invoke("set_mode", (), actor, {}, deps=h.deps, req~)
  let writes_after_omission = writes
  let cleared = app.invoke(
    "set_mode",
    (),
    actor,
    { "mode": null },
    deps=h.deps,
    req~,
  )
  assert_eq(h.verify(strict=true).map(issue => issue.code), [
    "verify.invalid_default",
  ])
  guard input.json_schema()
    is { "properties": { "mode": Object(mode), .. }, .. } else {
    fail("missing mode schema")
  }
  assert_false(mode.contains("default"))
  assert_true(missing is Err({ code: "input.invalid", .. }))
  assert_eq(writes_after_omission, 0)
  assert_eq(cleared, Ok(Json::string("cleared")))
  assert_eq(writes, 1)
}

///|
async test "array enum defaults and explicit selections are isolated across requests" {
  let active = ["open"]
  let default_tags = ["open"]
  let presets = @wb.enum_str([("active", active), ("resolved", ["closed"])])
  let input : @wb.Schema[Array[String]] = @wb.object(b => {
    let tags = b.req_default("preset", presets, default_tags, x => x)
    r => r.get(tags)
  })
  let spec : @wb.OpSpec[Array[String], Array[String], @wb.PolicyError] = @wb.OpSpec::new(
    name="update_tags",
    summary="Update tags",
    effect=Mutating,
    input~,
    output=@wb.array(@wb.string()),
    input_samples=[["open"]],
    output_samples=[["open", "saved"]],
  )
  let app : @wb.App[Unit] = @wb.App::new()
  let mut writes = 0
  app.add(
    @wb.bind(spec, @wb.Policy::public_unit(), (_, tags) => {
      writes += 1
      tags.push("saved")
      tags
    }),
  )
  let omitted = Json::empty_object()
  let explicit : Json = { "preset": "active" }
  input.decode(omitted).unwrap().push("changed default result")
  input.decode(explicit).unwrap().push("changed explicit result")
  active.push("changed enum source")
  default_tags.push("changed default source")
  let expected : Json = ["open", "saved"]
  let results = []
  for body in [omitted, explicit, omitted, explicit] {
    results.push(app.invoke("update_tags", (), None, body))
  }
  assert_eq(results, [Ok(expected), Ok(expected), Ok(expected), Ok(expected)])
  assert_eq(writes, 4)
  assert_eq(input.decode(omitted), Ok(["open"]))
  assert_eq(input.decode(explicit), Ok(["open"]))
  assert_eq(app.verify(strict=true), [])
}
