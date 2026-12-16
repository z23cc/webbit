///|
fn ir_probe_spec(
  name~ : String,
  http? : @spec.HttpBind,
  mcp? : @spec.McpBind,
) -> @spec.OpSpec[String, Int32, @core.PolicyError] {
  let input : @schema.Schema[String] = @schema.object(b => {
    let id = b.req("id", @schema.string(), value => value)
    r => r.get(id)
  })
  @spec.OpSpec::new(
    name~,
    summary="Probe operation",
    effect=ReadOnly,
    input~,
    output=@schema.int(),
    http?,
    mcp?,
    input_samples=["probe"],
    output_samples=[1],
  )
}

///|
fn ir_probe_app() -> @core.App[Unit] {
  let app : @core.App[Unit] = @core.App::new()
  // Deliberately registered out of order, and named so that shortlex ordering
  // (shorter name first) disagrees with code-point ordering.
  for
    entry in [
      ("probe_list", @spec.HttpBind::new(Get, "/probe")),
      ("probe_alpha", @spec.HttpBind::new(Get, "/probe/alpha")),
    ] {
    app.add(
      @core.bind(
        ir_probe_spec(name=entry.0, http=entry.1, mcp=@spec.McpBind::default()),
        @core.Policy::public_unit(),
        (_, value) => value.length(),
      ),
    )
  }
  app.add(
    @core.bind(
      ir_probe_spec(
        name="probe_tool_only",
        mcp=@spec.McpBind::named("probe_tool"),
      ),
      @core.Policy::public_unit(),
      (_, value) => value.length(),
    ),
  )
  app
}

///|
fn ir_operations(doc : Json) -> Array[Json] {
  guard doc is Object(m) && m.get("operations") is Some(Array(ops)) else {
    return []
  }
  ops
}

///|
fn ir_op_names(doc : Json) -> Array[String] {
  let names : Array[String] = []
  for op in ir_operations(doc) {
    if op is Object(m) && m.get("name") is Some(String(name)) {
      names.push(name)
    }
  }
  names
}

///|
test "the contract IR carries MCP-only operations that /openapi.json cannot describe" {
  let app = ir_probe_app()
  assert_eq(app.verify(strict=true), [])
  let config = DiscoveryConfig::new()
  let ir = render_contract_ir(app, config)
  // Code-point order, not registration order and not shortlex order.
  assert_eq(ir_op_names(ir), ["probe_alpha", "probe_list", "probe_tool_only"])
  guard ir_operations(ir)[2] is Object(tool_only) else {
    fail("the MCP-only operation must be an object")
  }
  assert_eq(tool_only.get("http"), Some(Json::null()))
  assert_eq(
    tool_only.get("mcp"),
    Some(
      Json::object(
        Map([("tool_name", Json::string("probe_tool")), ("title", Json::null())]),
      ),
    ),
  )
  // The same operation is invisible to the HTTP-shaped projection.
  guard render_openapi_json(app, config) is { "paths": Object(paths), .. } else {
    fail("OpenAPI must carry a paths object")
  }
  assert_eq(paths.length(), 2)
}

///|
test "the contract IR never shares mutable JSON with the registry" {
  let app = ir_probe_app()
  let config = DiscoveryConfig::new()
  let ir = render_contract_ir(app, config)
  let expected = @json.parse(ir.stringify())
  guard ir_operations(ir)[0] is Object(first) &&
    first.get("input_schema") is Some(Object(input_schema)) else {
    fail("each operation must carry an object input schema")
  }
  input_schema["type"] = Json::string("tampered")
  assert_eq(render_contract_ir(app, config), expected)
}
