///|
#derive(Debug, Eq)
struct F6ValueInt {
  value : Int32
}

///|
#derive(Debug, Eq)
struct F6NullableField {
  value : String?
}

///|
fn f6_value_int_schema() -> @wb.Schema[F6ValueInt] {
  @wb.object(b => {
    let value = b.req("value", @wb.int(), x => x.value)
    r => { value: r.get(value), }
  })
}

///|
fn f6_nullable_record_schema() -> @wb.Schema[F6NullableField?] {
  @wb.nullable(
    @wb.object(b => {
      let value = b.req("value", @wb.nullable(@wb.string()), x => x.value)
      r => { value: r.get(value), }
    }),
  )
}

///|
fn[O] f6_spec(
  name : String,
  output : @wb.Schema[O],
  sample : O,
  effect~ : @wb.Effect = ReadOnly,
) -> @wb.OpSpec[Unit, O, @wb.PolicyError] {
  @wb.OpSpec::new(
    name~,
    toolset="outputs",
    summary="F6 output fixture",
    effect~,
    input=@wb.empty_object(),
    output~,
    mcp=@wb.McpBind::default(),
    input_samples=[()],
    output_samples=[sample],
  )
}

///|
fn[O : Eq] f6_add_constant(
  app : @wb.App[Unit],
  name : String,
  output : @wb.Schema[O],
  value : O,
) -> @wb.OpSpec[Unit, O, @wb.PolicyError] {
  let spec = f6_spec(name, output, value)
  app.add(@wb.bind(spec, @wb.Policy::public_unit(), (_, _) => value))
  spec
}

///|
fn f6_rpc(verb : String, params : Json) -> Json {
  { "jsonrpc": "2.0", "id": 1, "method": Json::string(verb), "params": params }
}

///|
fn f6_call(name : String, arguments : Json) -> Json {
  f6_rpc("tools/call", { "name": Json::string(name), "arguments": arguments })
}

///|
fn f6_target_call(name : String, arguments : Json, progressive : Bool) -> Json {
  if progressive {
    f6_call("webbit_call_op", {
      "tool_name": Json::string(name),
      "arguments": arguments,
    })
  } else {
    f6_call(name, arguments)
  }
}

///|
fn f6_rpc_result(reply : Json) -> Json raise {
  guard reply is { "jsonrpc": "2.0", "id": id, "result": result, .. } else {
    fail("expected JSON-RPC result, got {reply.stringify()}")
  }
  assert_eq(id, Json::number(1.0))
  result
}

///|
async fn f6_stdio_rpc(session : @wb.StdioSession[Unit], request : Json) -> Json {
  guard session.handle_line((), request.stringify()) is Write(frame) else {
    fail("expected a STDIO response for {request.stringify()}")
  }
  @json.parse(@utf8.decode_lossy(frame))
}

///|
async fn f6_http_rpc(harness : @tk.TestHarness[Unit], request : Json) -> Json {
  let response = harness.mcp_http((), request)
  assert_eq(response.status, 200)
  @json.parse(response.body_text().unwrap())
}

///|
fn f6_named(entries : Array[Json], key : String, name : String) -> Json raise {
  for entry in entries {
    if entry is Object(fields) && fields.get(key) == Some(Json::string(name)) {
      return entry
    }
  }
  fail("missing '{name}' in discovery")
}

///|
fn f6_output_declaration(
  descriptor : Json,
  progressive : Bool,
) -> (Json, String) raise {
  guard descriptor
    is { "_meta": { "webbit_output_mode": String(mode), .. }, .. } else {
    fail("missing webbit_output_mode in {descriptor.stringify()}")
  }
  let schema_key = if progressive { "output_schema" } else { "outputSchema" }
  guard descriptor is Object(fields) &&
    fields.get(schema_key) is Some({ "type": "object", .. } as schema) else {
    fail("missing object output schema in {descriptor.stringify()}")
  }
  (schema, mode)
}

///|
/// Interpret a result as a client with only the target's discovery declaration.
fn f6_decode_structured(
  declaration : (Json, String),
  structured : Json,
) -> Json raise {
  guard structured is Object(fields) else { fail("expected structured object") }
  match declaration {
    ({ "type": "object", .. }, "object") => structured
    (
      {
        "type": "object",
        "properties": { "value": _, .. },
        "required": ["value"],
        "additionalProperties": false,
        ..
      },
      "value",
    ) => {
      assert_eq(fields.length(), 1)
      guard fields.get("value") is Some(value) else {
        fail("missing declared value wrapper")
      }
      value
    }
    _ => fail("unexpected output declaration")
  }
}

///|
fn f6_assert_success(
  result : Json,
  declaration : (Json, String),
  business : Json,
) -> Json raise {
  guard result
    is {
      "isError": false,
      "structuredContent": structured,
      "content": [{ "type": "text", "text": String(text), .. }],
      ..
    } else {
    fail("expected successful MCP result, got {result.stringify()}")
  }
  assert_eq(f6_decode_structured(declaration, structured), business)
  assert_eq(@json.parse(text), business)
  structured
}

///|
fn f6_value_schema(inner : Json) -> Json {
  {
    "type": "object",
    "properties": { "value": inner },
    "required": ["value"],
    "additionalProperties": false,
  }
}

///|
fn f6_assert_fixed_meta_tools(tools : Array[Json]) -> Unit raise {
  assert_eq(tools.length(), 3)
  for
    (name, key, item) in [
      ("webbit_list_toolsets", "toolsets", "string"),
      ("webbit_describe_op", "operations", "object"),
    ] {
    let tool = f6_named(tools, "name", name)
    let (schema, mode) = f6_output_declaration(tool, false)
    assert_eq(mode, "object")
    let expected : Json = {
      "type": "object",
      "properties": Json::object(
        Map([
          (key, { "type": "array", "items": { "type": Json::string(item) } }),
        ]),
      ),
      "required": [Json::string(key)],
      "additionalProperties": false,
    }
    assert_eq(schema, expected)
  }
  guard f6_named(tools, "name", "webbit_call_op")
    is { "outputSchema": output_schema, .. } else {
    fail("missing webbit_call_op outputSchema")
  }
  assert_eq(output_schema, { "type": "object" })
}

///|
async fn[I, O : Eq] f6_assert_typed(
  h : @tk.TestHarness[Unit],
  identity : @wb.Identity,
  stdio : Bool,
  spec : @wb.OpSpec[I, O, @wb.PolicyError],
  input : I,
  expected : O,
) -> Unit {
  let outcome = if stdio {
    h.mcp_stdio_call(spec, (), input, identity~)
  } else {
    h.mcp_http_call(spec, (), input)
  }
  guard outcome is ToolOk(value) else {
    fail("expected typed ToolOk for {spec.name}")
  }
  assert_true(value == expected, msg=spec.name)
}

///|
async fn f6_check_wire(progressive : Bool, stdio : Bool) -> Unit {
  let app : @wb.App[Unit] = @wb.App::new()
  let nullable : @wb.OpSpec[Bool, F6NullableField?, @wb.PolicyError] = @wb.OpSpec::new(
    name="nullable_record",
    toolset="outputs",
    summary="Optional record with a nullable value field",
    effect=ReadOnly,
    input=@wb.object(b => {
      let present = b.req("present", @wb.boolean(), x => x)
      r => r.get(present)
    }),
    output=f6_nullable_record_schema(),
    mcp=@wb.McpBind::default(),
    input_samples=[false, true],
    output_samples=[None, Some({ value: None, })],
  )
  app.add(
    @wb.bind(nullable, @wb.Policy::public_unit(), (_, present) => {
      if present {
        Some({ value: None, })
      } else {
        None
      }
    }),
  )
  let number = f6_add_constant(app, "number", @wb.int(), 7)
  let object = f6_add_constant(app, "value_object", f6_value_int_schema(), {
    value: 7,
  })
  let flag = f6_add_constant(app, "flag", @wb.boolean(), false)
  let array = f6_add_constant(app, "empty_array", @wb.array(@wb.int()), [])
  let empty = f6_add_constant(app, "empty_object", @wb.empty_object(), ())
  let dictionary = f6_add_constant(
    app,
    "dictionary",
    @wb.map(@wb.int()),
    Map([("alpha", 3), ("beta", 5)]),
  )
  let string = f6_add_constant(app, "string", @wb.string(), "hello")
  let invalid = f6_spec("invalid", @wb.int(min=0), 0)
  app.add(@wb.bind(invalid, @wb.Policy::public_unit(), (_, _) => -1))
  let exposure = if progressive {
    @wb.ExposureMode::Progressive(threshold=0)
  } else {
    Direct
  }
  let h = @tk.TestHarness::new(app, exposure~)
  assert_eq(h.verify(strict=true), [])
  let identity = @wb.Identity::new(subject="f6-client")
  let session = @wb.StdioSession::new(h.mcp, identity~)
  let rpc : async (Json) -> Json = request => {
    if stdio {
      f6_stdio_rpc(session, request)
    } else {
      f6_http_rpc(h, request)
    }
  }
  guard f6_rpc_result(rpc(f6_rpc("tools/list", {})))
    is { "tools": Array(tools), .. } else {
    fail("missing tools/list results")
  }
  let entries = if progressive {
    f6_assert_fixed_meta_tools(tools)
    let described = f6_rpc_result(
      rpc(f6_call("webbit_describe_op", { "toolset": "outputs" })),
    )
    guard described
      is {
        "structuredContent": { "operations": Array(ops), .. } as payload,
        ..
      } else {
      fail("missing described operations")
    }
    let describe_tool = f6_named(tools, "name", "webbit_describe_op")
    ignore(
      f6_assert_success(
        described,
        f6_output_declaration(describe_tool, false),
        payload,
      ),
    )
    let list_tool = f6_named(tools, "name", "webbit_list_toolsets")
    let listed = f6_rpc_result(rpc(f6_call("webbit_list_toolsets", {})))
    ignore(
      f6_assert_success(listed, f6_output_declaration(list_tool, false), {
        "toolsets": ["outputs"],
      }),
    )
    ops
  } else {
    tools
  }
  let name_key = if progressive { "tool_name" } else { "name" }
  let declarations : Map[String, (Json, String)] = Map([])
  for
    (name, expected, mode) in [
      (nullable.name, f6_value_schema(nullable.output.json_schema()), "value"),
      (number.name, f6_value_schema(number.output.json_schema()), "value"),
      (object.name, object.output.json_schema(), "object"),
      (flag.name, f6_value_schema(flag.output.json_schema()), "value"),
      (array.name, f6_value_schema(array.output.json_schema()), "value"),
      (empty.name, empty.output.json_schema(), "object"),
      (dictionary.name, dictionary.output.json_schema(), "object"),
      (string.name, f6_value_schema(string.output.json_schema()), "value"),
      (invalid.name, f6_value_schema(invalid.output.json_schema()), "value"),
    ] {
    let declaration = f6_output_declaration(
      f6_named(entries, name_key, name),
      progressive,
    )
    assert_eq(declaration, (expected, mode), msg=name)
    declarations[name] = declaration
  }
  assert_eq(declarations[number.name].0, declarations[object.name].0)
  let cases : Array[(String, Json, Json, Json)] = [
    (nullable.name, { "present": false }, null, { "value": null }),
    (
      nullable.name,
      { "present": true },
      { "value": null },
      { "value": { "value": null } },
    ),
    (number.name, {}, 7, { "value": 7 }),
    (object.name, {}, { "value": 7 }, { "value": 7 }),
    (flag.name, {}, false, { "value": false }),
    (array.name, {}, [], { "value": [] }),
    (empty.name, {}, {}, {}),
    (dictionary.name, {}, { "alpha": 3, "beta": 5 }, { "alpha": 3, "beta": 5 }),
    (string.name, {}, "hello", { "value": "hello" }),
  ]
  for (name, args, business, expected_structured) in cases {
    let result = f6_rpc_result(rpc(f6_target_call(name, args, progressive)))
    assert_eq(
      f6_assert_success(result, declarations[name], business),
      expected_structured,
      msg=name,
    )
  }
  let invalid_reply = f6_rpc_result(
    rpc(f6_target_call(invalid.name, {}, progressive)),
  )
  guard invalid_reply
    is {
      "isError": true,
      "_meta": {
        "webbit_fault": { "code": "internal.output_contract", .. } as fault,
        ..
      },
      "content": [{ "type": "text", "text": String(fault_text), .. }],
      ..
    } &&
    invalid_reply is Object(fields) else {
    fail("expected invalid output to be an MCP tool fault")
  }
  assert_false(fields.contains("structuredContent"))
  assert_eq(@json.parse(fault_text), fault)

  f6_assert_typed(h, identity, stdio, nullable, false, None)
  f6_assert_typed(h, identity, stdio, nullable, true, Some({ value: None, }))
  f6_assert_typed(h, identity, stdio, number, (), 7)
  f6_assert_typed(h, identity, stdio, object, (), { value: 7, })
}

///|
async test "MCP HTTP structured output follows direct discovery" {
  f6_check_wire(false, false)
}

///|
async test "MCP HTTP structured output follows progressive discovery" {
  f6_check_wire(true, false)
}

///|
async test "MCP STDIO structured output follows direct discovery" {
  f6_check_wire(false, true)
}

///|
async test "MCP STDIO structured output follows progressive discovery" {
  f6_check_wire(true, true)
}
