///|
async fn f6_dispatch_result(
  server : @wb.McpServer[Unit],
  request : Json,
) -> Json {
  guard server.dispatch_json((), None, request) is Response(reply) else {
    fail("expected a dispatch_json response")
  }
  f6_rpc_result(reply)
}

///|
async fn f6_discovery_entries(
  server : @wb.McpServer[Unit],
  progressive : Bool,
) -> Array[Json] {
  if progressive {
    let result = f6_dispatch_result(
      server,
      f6_call("webbit_describe_op", { "toolset": "outputs" }),
    )
    guard result
      is { "structuredContent": { "operations": Array(ops), .. }, .. } else {
      fail("missing describe_op operations")
    }
    ops
  } else {
    let result = f6_dispatch_result(server, f6_rpc("tools/list", {}))
    guard result is { "tools": Array(tools), .. } else {
      fail("missing tools/list tools")
    }
    tools
  }
}

///|
fn f6_edit_schema(entry : Json, key : String) -> Unit raise {
  guard entry is Object(fields) &&
    fields.get(key)
    is Some(
      { "properties": { "value": Object(value_schema), .. }, .. } as schema,
    ) &&
    schema is Object(schema_fields) else {
    fail("missing value property in {key}")
  }
  value_schema["type"] = Json::string("string")
  schema_fields["additionalProperties"] = Json::boolean(true)
}

///|
async test "editing discovery input and output schemas never changes later discovery or calls" {
  let app : @wb.App[Unit] = @wb.App::new()
  let object_spec : @wb.OpSpec[F6ValueInt, F6ValueInt, @wb.PolicyError] = @wb.OpSpec::new(
    name="copy_object",
    toolset="outputs",
    summary="Echo an object",
    effect=ReadOnly,
    input=f6_value_int_schema(),
    output=f6_value_int_schema(),
    mcp=@wb.McpBind::default(),
    input_samples=[{ value: 7, }],
    output_samples=[{ value: 7, }],
  )
  let scalar_spec : @wb.OpSpec[F6ValueInt, Int32, @wb.PolicyError] = @wb.OpSpec::new(
    name="copy_value",
    toolset="outputs",
    summary="Echo an object's integer field",
    effect=ReadOnly,
    input=f6_value_int_schema(),
    output=@wb.int(),
    mcp=@wb.McpBind::default(),
    input_samples=[{ value: 7, }],
    output_samples=[7],
  )
  app.add(@wb.bind(object_spec, @wb.Policy::public_unit(), (_, input) => input))
  app.add(
    @wb.bind(scalar_spec, @wb.Policy::public_unit(), (_, input) => input.value),
  )
  let h = @tk.TestHarness::new(app)
  assert_eq(h.verify(strict=true), [])
  let progressive_server = @wb.McpServer::new(
    app,
    config=@wb.McpConfig::new(exposure=Progressive(threshold=0), deps=h.deps),
  )
  assert_eq(progressive_server.verify(), [])
  let modes : Array[(String, String, Json)] = [
    (object_spec.name, "object", { "value": 7 }),
    (scalar_spec.name, "value", 7),
  ]
  for (server, progressive) in [(h.mcp, false), (progressive_server, true)] {
    let first = f6_discovery_entries(server, progressive)
    let original = @json.parse(Json::array(first).stringify())
    let (name_key, input_key, output_key) = if progressive {
      ("tool_name", "input_schema", "output_schema")
    } else {
      ("name", "inputSchema", "outputSchema")
    }
    for (name, _, _) in modes {
      let entry = f6_named(first, name_key, name)
      f6_edit_schema(entry, input_key)
      f6_edit_schema(entry, output_key)
    }
    assert_true(Json::array(first) != original)
    let fresh = f6_discovery_entries(server, progressive)
    assert_eq(Json::array(fresh), original)
    for (name, expected_mode, business) in modes {
      let declaration = f6_output_declaration(
        f6_named(fresh, name_key, name),
        progressive,
      )
      assert_eq(declaration.1, expected_mode)
      let request = f6_target_call(name, { "value": 7 }, progressive)
      let result = f6_dispatch_result(server, request)
      assert_eq(f6_assert_success(result, declaration, business), { "value": 7 })
    }
  }
}

///|
async test "two apps can expose the same MCP name with different output declarations" {
  let left : @wb.App[Unit] = @wb.App::new()
  let right : @wb.App[Unit] = @wb.App::new()
  let scalar = f6_add_constant(left, "same_name", @wb.int(), 7)
  let dictionary = f6_add_constant(
    right,
    "same_name",
    @wb.map(@wb.int()),
    Map([("count", 7)]),
  )
  let left_h = @tk.TestHarness::new(left)
  let right_h = @tk.TestHarness::new(right)
  assert_eq(left_h.verify(strict=true), [])
  assert_eq(right_h.verify(strict=true), [])
  let left_tools = f6_discovery_entries(left_h.mcp, false)
  let right_tools = f6_discovery_entries(right_h.mcp, false)
  let left_decl = f6_output_declaration(
    f6_named(left_tools, "name", scalar.name),
    false,
  )
  let right_decl = f6_output_declaration(
    f6_named(right_tools, "name", dictionary.name),
    false,
  )
  assert_eq(left_decl, (f6_value_schema(scalar.output.json_schema()), "value"))
  assert_eq(right_decl, (dictionary.output.json_schema(), "object"))
  assert_true(left_decl.0 != right_decl.0)
  let request = f6_call("same_name", {})
  assert_eq(
    f6_assert_success(f6_dispatch_result(left_h.mcp, request), left_decl, 7),
    { "value": 7 },
  )
  assert_eq(
    f6_assert_success(f6_dispatch_result(right_h.mcp, request), right_decl, {
      "count": 7,
    }),
    { "count": 7 },
  )
}

///|
struct F6ReplayAuthenticator {}

///|
impl @wb.Authenticator for F6ReplayAuthenticator with fn authenticate(_, _) {
  Authenticated(@wb.Identity::new(subject="f6-replay"), via=Bearer)
}

///|
async test "direct MCP HTTP and progressive STDIO share replayed structured output in both directions" {
  let spec = f6_spec(
    "mutate",
    f6_nullable_record_schema(),
    Some({ value: None, }),
    effect=Mutating,
  )
  let identity = @wb.Identity::new(subject="f6-replay")
  let direct_request = f6_rpc("tools/call", {
    "name": "mutate",
    "arguments": {},
    "_meta": { "idempotencyKey": "same-key" },
  })
  let progressive_request = f6_call("webbit_call_op", {
    "tool_name": "mutate",
    "arguments": {},
    "idempotency_key": "same-key",
  })
  for progressive_first in [false, true] {
    let app : @wb.App[Unit] = @wb.App::new()
    let mut executions = 0
    app.add(
      @wb.bind(spec, @wb.Policy::public_unit(), (_, _) => {
        executions += 1
        Some({ value: None, })
      }),
    )
    let h = @tk.TestHarness::new(app, authenticator=F6ReplayAuthenticator::{ })
    assert_eq(h.verify(strict=true), [])
    let progressive_server = @wb.McpServer::new(
      app,
      config=@wb.McpConfig::new(exposure=Progressive(threshold=0), deps=h.deps),
    )
    assert_eq(progressive_server.verify(), [])
    let session = @wb.StdioSession::new(progressive_server, identity~)
    let direct_tools = f6_discovery_entries(h.mcp, false)
    let declaration = f6_output_declaration(
      f6_named(direct_tools, "name", spec.name),
      false,
    )
    let progressive_ops = f6_discovery_entries(progressive_server, true)
    let progressive_decl = f6_output_declaration(
      f6_named(progressive_ops, "tool_name", spec.name),
      true,
    )
    assert_eq(progressive_decl, declaration)
    for
      via_progressive in [
        progressive_first,
        progressive_first,
        !progressive_first,
        !progressive_first,
      ] {
      let reply = if via_progressive {
        f6_stdio_rpc(session, progressive_request)
      } else {
        f6_http_rpc(h, direct_request)
      }
      let structured = f6_assert_success(f6_rpc_result(reply), declaration, {
        "value": null,
      })
      assert_eq(structured, { "value": { "value": null } })
      assert_eq(executions, 1)
    }
  }
}

///|
async test "public schema edits cannot change MCP declarations or cross-transport replay" {
  let app : @wb.App[Unit] = @wb.App::new()
  let spec = f6_spec(
    "lookup",
    f6_nullable_record_schema(),
    None,
    effect=Mutating,
  )
  let mut runs = 0
  let op = @wb.bind(spec, @wb.Policy::public_unit(), (_, _) => {
    runs += 1
    None
  })
  guard op.meta.output_schema is Object(public_doc) else {
    fail("expected schema")
  }
  public_doc["type"] = Json::string("object")
  app.add(op)
  let h = @tk.TestHarness::new(app, authenticator=F6ReplayAuthenticator::{ })
  let progressive = @wb.McpServer::new(
    app,
    config=@wb.McpConfig::new(exposure=Progressive(threshold=0), deps=h.deps),
  )
  let session = @wb.StdioSession::new(
    progressive,
    identity=@wb.Identity::new(subject="f6-replay"),
  )
  assert_eq(h.verify(strict=true), [])
  assert_eq(progressive.verify(), [])
  let req = f6_rpc("tools/call", {
    "name": "lookup",
    "arguments": {},
    "_meta": { "idempotencyKey": "sample" },
  })
  let other_req = f6_call("webbit_call_op", {
    "tool_name": "lookup",
    "arguments": {},
    "idempotency_key": "sample",
  })
  let first = f6_rpc_result(f6_http_rpc(h, req))
  guard first is { "structuredContent": { "value": Null, .. }, .. } else {
    fail("nullable records must be wrapped")
  }
  let control = f6_rpc_result(f6_stdio_rpc(session, other_req))
  assert_eq(control, first)
  for meta in [op.meta(), app.discover(mcp_only=true)[0], app.all_ops()[0]] {
    guard meta.output_schema is Object(doc) else { fail("expected schema") }
    doc["type"] = Json::string("object")
    guard meta.input_schema is Object(input) else { fail("expected schema") }
    input["type"] = Json::string("string")
  }
  let fresh = app.discover(mcp_only=true)[0]
  assert_eq(fresh.output_schema, spec.output.json_schema())
  assert_eq(fresh.input_schema, spec.input.json_schema())
  for (server, indirect) in [(h.mcp, false), (progressive, true)] {
    let entry = f6_discovery_entries(server, indirect)[0]
    assert_eq(f6_output_declaration(entry, indirect).1, "value")
  }
  let direct = f6_rpc_result(f6_http_rpc(h, req))
  let other = f6_rpc_result(f6_stdio_rpc(session, other_req))
  assert_eq(runs, 1)
  assert_eq(direct, other)
  assert_eq(first, direct)
}
