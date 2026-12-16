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

///|
fn[I : Eq] ir_schema_probe(
  input : @schema.Schema[I],
  sample : I,
  revision_pointer? : String,
) -> @core.App[Unit] {
  let app : @core.App[Unit] = @core.App::new()
  let spec : @spec.OpSpec[I, Int32, @core.PolicyError] = @spec.OpSpec::new(
    name="schema_probe",
    summary="Probe input schema",
    effect=ReadOnly,
    input~,
    output=@schema.int(),
    revision_pointer?,
    input_samples=[sample],
    output_samples=[1],
  )
  app.add(@core.bind(spec, @core.Policy::public_unit(), (_, _) => 1))
  app
}

///|
fn[I : Eq] ir_schema_input(input : @schema.Schema[I], sample : I) -> Json raise {
  let app = ir_schema_probe(input, sample)
  assert_eq(app.verify(strict=true), [])
  let ir = render_contract_ir(app, DiscoveryConfig::new())
  guard ir_operations(ir) is [{ "input_schema": schema, .. }] else {
    fail("expected one operation with an input schema")
  }
  schema
}

///|
fn ir_text_field(
  name : String,
  field : @schema.Schema[String],
) -> @schema.Schema[String] {
  @schema.object(b => {
    let key = b.req(name, field, value => value)
    r => r.get(key)
  })
}

///|
test "Contract IR preserves secret locations in input schemas" {
  let leaf = @schema.string().secret()
  let nullable = ir_schema_input(@schema.nullable(leaf), Some("hidden"))
  guard nullable
    is {
      "anyOf": [
        { "type": "string", "writeOnly": true, .. },
        { "type": "null", .. },
      ],
      ..
    } &&
    nullable is Object(wrapper) else {
    fail("expected writeOnly on the non-null branch")
  }
  assert_false(wrapper.contains("writeOnly"))

  let array = ir_schema_input(@schema.array(leaf), ["hidden"])
  guard array
    is {
      "type": "array",
      "items": { "type": "string", "writeOnly": true, .. },
      ..
    } &&
    array is Object(container) else {
    fail("expected writeOnly on the array item schema")
  }
  assert_false(container.contains("writeOnly"))

  let root = ir_schema_input(
    ir_text_field("title", @schema.string()).secret(),
    "hidden",
  )
  guard root
    is {
      "type": "object",
      "writeOnly": true,
      "properties": { "title": Object(title), .. },
      ..
    } else {
    fail("expected writeOnly on the root object")
  }
  assert_false(title.contains("writeOnly"))

  let nested = ir_schema_input(ir_text_field("note", leaf), "hidden")
  guard nested
    is {
      "type": "object",
      "properties": { "note": { "type": "string", "writeOnly": true, .. }, .. },
      ..
    } &&
    nested is Object(container) else {
    fail("expected writeOnly on the nested field")
  }
  assert_false(container.contains("writeOnly"))
}

///|
fn[I : Eq] assert_invalid_ir_revision_pointer(
  input : @schema.Schema[I],
  sample : I,
  pointer : String,
  reason : String,
) -> Unit raise {
  let app = ir_schema_probe(input, sample, revision_pointer=pointer)
  assert_eq(app.verify(strict=true), [
    @core.VerifyIssue::new(
      op_name="schema_probe",
      code="verify.invalid_revision_pointer",
      message="revision_pointer '\{pointer}' \{reason}",
    ),
  ])
}

///|
test "revision pointers cannot cross a secret nullable object" {
  let parent = @schema.nullable(ir_text_field("rev", @schema.string())).secret()
  let input : @schema.Schema[String?] = @schema.object(b => {
    let key = b.req("parent", parent, value => value)
    r => r.get(key)
  })
  assert_invalid_ir_revision_pointer(
    input,
    Some("r1"),
    "/parent/rev",
    "crosses write-only field, so it can never be read back",
  )
}

///|
test "the contract IR includes unbound operations with neither HTTP nor MCP bindings" {
  let app : @core.App[Unit] = @core.App::new()
  app.add(
    @core.bind(
      ir_probe_spec(
        name="probe_http",
        http=@spec.HttpBind::new(Get, "/probe/http"),
      ),
      @core.Policy::public_unit(),
      (_, value) => value.length(),
    ),
  )
  app.add(
    @core.bind(
      ir_probe_spec(
        name="probe_mcp_only",
        mcp=@spec.McpBind::named("probe_mcp"),
      ),
      @core.Policy::public_unit(),
      (_, value) => value.length(),
    ),
  )
  app.add(
    @core.bind(
      ir_probe_spec(name="probe_unbound"),
      @core.Policy::public_unit(),
      (_, value) => value.length(),
    ),
  )
  assert_eq(app.verify(strict=true), [])
  let config = DiscoveryConfig::new()
  let ir = render_contract_ir(app, config)
  assert_eq(ir_op_names(ir), ["probe_http", "probe_mcp_only", "probe_unbound"])
  guard ir_operations(ir)[2] is Object(unbound) else {
    fail("the unbound operation must be an object")
  }
  assert_eq(unbound.get("http"), Some(Json::null()))
  assert_eq(unbound.get("mcp"), Some(Json::null()))
  assert_eq(unbound.get("webmcp"), Some(Json::null()))

  // OpenAPI only projects the single HTTP-bound operation.
  guard render_openapi_json(app, config) is { "paths": Object(paths), .. } else {
    fail("OpenAPI must carry a paths object")
  }
  assert_eq(paths.length(), 1)
  assert_true(paths.contains("/probe/http"))
}

///|
test "the contract IR orders operations by code point regardless of registration order" {
  // Confirm shortlex (`String::compare`) genuinely disagrees with code-point
  // ordering on these pairs so the test cannot pass accidentally under shortlex.
  assert_true("tasks_get".compare("tasks_create") < 0)
  assert_true("op_z".compare("op_alpha") < 0)

  let build_ir = fn(names : Array[String]) -> Json raise {
    let app : @core.App[Unit] = @core.App::new()
    for name in names {
      app.add(
        @core.bind(
          ir_probe_spec(name~, mcp=@spec.McpBind::default()),
          @core.Policy::public_unit(),
          (_, value) => value.length(),
        ),
      )
    }
    assert_eq(app.verify(strict=true), [])
    render_contract_ir(app, DiscoveryConfig::new())
  }

  let expected_order = ["op_alpha", "op_z", "tasks_create", "tasks_get"]
  let from_shortlex = build_ir(["op_z", "op_alpha", "tasks_get", "tasks_create"])
  let from_reverse = build_ir(["tasks_get", "tasks_create", "op_z", "op_alpha"])
  let from_mixed = build_ir(["tasks_create", "op_z", "tasks_get", "op_alpha"])

  assert_eq(ir_op_names(from_shortlex), expected_order)
  assert_eq(ir_op_names(from_reverse), expected_order)
  assert_eq(ir_op_names(from_mixed), expected_order)
  assert_eq(from_shortlex, from_reverse)
  assert_eq(from_shortlex, from_mixed)
}
