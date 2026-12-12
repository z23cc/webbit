///|
fn f4_json_field(node : Json, key : String) -> Json raise {
  guard node is Object(fields) && fields.get(key) is Some(value) else {
    fail("missing JSON field '\{key}' in \{node.stringify()}")
  }
  value
}

///|
async fn f4_openapi(harness : @tk.TestHarness[Unit]) -> Json {
  let response = harness.http((), @wb.HttpRequest::new(Get, "/openapi.json"))
  assert_eq(response.status, 200)
  @json.parse(response.body_text().unwrap())
}

///|
fn f4_operation(doc : Json, verb : @wb.HttpMethod, path : String) -> Json raise {
  let item = f4_json_field(f4_json_field(doc, "paths"), path)
  f4_json_field(item, verb.as_str().to_lower())
}

///|
fn f4_body_schema(body : Json) -> Json raise {
  f4_json_field(
    f4_json_field(f4_json_field(body, "content"), "application/json"),
    "schema",
  )
}

///|
async fn f4_mcp_input_schema(
  harness : @tk.TestHarness[Unit],
  name : String,
) -> Json {
  let response = harness.mcp_http((), {
    "jsonrpc": "2.0",
    "id": 1,
    "method": "tools/list",
  })
  assert_eq(response.status, 200)
  let envelope = @json.parse(response.body_text().unwrap())
  guard envelope is { "result": { "tools": Array(tools), .. }, .. } else {
    fail("missing MCP tools/list result")
  }
  for tool in tools {
    if tool is { "name": String(tool_name), "inputSchema": input, .. } &&
      tool_name == name {
      return input
    }
  }
  fail("missing MCP inputSchema for '\{name}'")
}

///|
fn f4_total_app(
  verb : @wb.HttpMethod,
  path : String,
  min_keys : Int32?,
) -> @wb.App[Unit] {
  let spec : @wb.OpSpec[Map[String, Int32], Int32, @wb.PolicyError] = @wb.OpSpec::new(
    name="total",
    summary="Total the values in a dictionary",
    effect=ReadOnly,
    input=@wb.map(@wb.int(), min_keys?, max_keys=4),
    output=@wb.int(),
    http=@wb.HttpBind::new(verb, path),
    mcp=@wb.McpBind::default(),
    input_samples=[Map([("red", 3)])],
    output_samples=[3],
  )
  let app = @wb.App::new()
  app.add(
    @wb.bind(spec, @wb.Policy::public_unit(), (_, entries) => {
      let mut total = 0
      for _, value in entries {
        total += value
      }
      total
    }),
  )
  app
}

///|
async test "F4 dynamic dictionary OpenAPI and HTTP agree for POST, PUT, and PATCH" {
  let verbs : Array[@wb.HttpMethod] = [Post, Put, Patch]
  for verb in verbs {
    for min_keys in [Some(0), Some(1), None] {
      let min_label = min_keys.map(n => n.to_string()).unwrap_or("unset")
      let context = "\{verb.as_str()} /total min_keys=\{min_label}"
      let harness = @tk.TestHarness::new(f4_total_app(verb, "/total", min_keys))
      assert_eq(harness.verify(strict=true), [], msg=context)
      let mcp_before = f4_mcp_input_schema(harness, "total")
      let doc = f4_openapi(harness)
      let op = f4_operation(doc, verb, "/total")
      let body = f4_json_field(op, "requestBody")
      assert_eq(
        f4_json_field(body, "required"),
        Json::boolean(min_keys == Some(1)),
        msg=context,
      )
      let expected : Map[String, Json] = Map([
        ("type", "object"),
        ("additionalProperties", { "type": "integer" }),
        ("maxProperties", 4),
      ])
      if min_keys is Some(minimum) {
        expected["minProperties"] = Json(minimum)
      }
      assert_eq(f4_body_schema(body), Json::object(expected), msg=context)
      assert_eq(mcp_before, Json::object(expected), msg=context)
      assert_eq(f4_mcp_input_schema(harness, "total"), mcp_before, msg=context)

      let response = harness.http(
        (),
        @wb.HttpRequest::json(verb, "/total", { "red": 3 }),
      )
      assert_eq(response.status, 200, msg=context)
      assert_eq(@json.parse(response.body_text().unwrap()), 3, msg=context)

      let omitted = harness.http((), @wb.HttpRequest::new(verb, "/total"))
      if min_keys == Some(1) {
        assert_eq(omitted.status, 422, msg=context)
      } else {
        assert_eq(omitted.status, 200, msg=context)
        assert_eq(@json.parse(omitted.body_text().unwrap()), 0, msg=context)
      }

      let over_limit = harness.http(
        (),
        @wb.HttpRequest::json(verb, "/total", {
          "red": 1,
          "blue": 2,
          "green": 3,
          "yellow": 4,
          "purple": 5,
        }),
      )
      assert_eq(over_limit.status, 422, msg=context)
    }
  }
}

///|
test "F4 dynamic dictionary roots cannot bind path parameters" {
  let verbs : Array[@wb.HttpMethod] = [Post, Put, Patch]
  for verb in verbs {
    let harness = @tk.TestHarness::new(
      f4_total_app(verb, "/items/{id}", Some(1)),
    )
    let issues = harness.verify(strict=true)
    assert_eq(
      issues.map(issue => (issue.op_name, issue.code)),
      [("total", "verify.unbound_path_param")],
      msg=verb.as_str(),
    )
  }
}

///|
fn[I : Eq] f4_register_object(
  app : @wb.App[Unit],
  verb : @wb.HttpMethod,
  name : String,
  path : String,
  input : @wb.Schema[I],
  sample : I,
) -> Unit {
  let spec : @wb.OpSpec[I, Unit, @wb.PolicyError] = @wb.OpSpec::new(
    name~,
    summary="Discover object request body",
    effect=ReadOnly,
    input~,
    output=@wb.empty_object(),
    http=@wb.HttpBind::new(verb, path),
    mcp=@wb.McpBind::default(),
    input_samples=[sample],
    output_samples=[()],
  )
  app.add(@wb.bind(spec, @wb.Policy::public_unit(), (_, _) => ()))
}

///|
fn f4_path_only_schema(strict : Bool) -> @wb.Schema[String] {
  @wb.object(strict~, b => {
    let id = b.req("id", @wb.string(), value => value)
    r => r.get(id)
  })
}

///|
fn f4_optional_body_schema(
  strict : Bool,
) -> @wb.Schema[(String, String?, Int32)] {
  @wb.object(strict~, b => {
    let id = b.req("id", @wb.string(), value => value.0)
    let note = b.opt("note", @wb.string(), value => value.1)
    let count = b.req_default("count", @wb.int(), 2, value => value.2)
    r => (r.get(id), r.get(note), r.get(count))
  })
}

///|
fn f4_assert_path_parameter(op : Json, context : String) -> Unit raise {
  assert_eq(
    f4_json_field(op, "parameters"),
    [
      {
        "name": "id",
        "in": "path",
        "required": true,
        "schema": { "type": "string" },
      },
    ],
    msg=context,
  )
}

///|
async test "F4 fixed object request bodies subtract path fields for POST, PUT, and PATCH" {
  let labels_schema : @wb.Schema[(String, Map[String, Int32])] = @wb.object(b => {
    let id = b.req("id", @wb.string(), value => value.0)
    let labels = b.req("labels", @wb.map(@wb.int()), value => value.1)
    r => (r.get(id), r.get(labels))
  })
  let verbs : Array[@wb.HttpMethod] = [Post, Put, Patch]
  for verb in verbs {
    let app = @wb.App::new()
    f4_register_object(app, verb, "empty", "/empty", @wb.empty_object(), ())
    f4_register_object(
      app,
      verb,
      "path_only",
      "/items/{id}",
      f4_path_only_schema(true),
      "item",
    )
    f4_register_object(
      app,
      verb,
      "loose_path",
      "/loose-items/{id}",
      f4_path_only_schema(false),
      "item",
    )
    f4_register_object(
      app,
      verb,
      "optional",
      "/optional/{id}",
      f4_optional_body_schema(true),
      ("item", None, 2),
    )
    f4_register_object(
      app,
      verb,
      "loose_optional",
      "/loose-optional/{id}",
      f4_optional_body_schema(false),
      ("item", None, 2),
    )
    f4_register_object(
      app,
      verb,
      "labels",
      "/labels/{id}",
      labels_schema,
      ("item", Map([("red", 3)])),
    )
    let harness = @tk.TestHarness::new(app)
    assert_eq(harness.verify(strict=true), [], msg=verb.as_str())
    let mcp_before = f4_mcp_input_schema(harness, "labels")
    assert_true(
      mcp_before is { "properties": { "id": _, "labels": _, .. }, .. },
    )
    let doc = f4_openapi(harness)
    for path in ["/empty", "/items/{id}", "/loose-items/{id}"] {
      let context = "\{verb.as_str()} \{path}"
      let op = f4_operation(doc, verb, path)
      guard op is Object(fields) else { fail("expected OpenAPI operation") }
      assert_eq(fields.get("requestBody"), None, msg=context)
      if path != "/empty" {
        f4_assert_path_parameter(op, context)
      }
    }
    for variant in [("/optional/{id}", true), ("/loose-optional/{id}", false)] {
      let (path, strict) = variant
      let context = "\{verb.as_str()} \{path}"
      let op = f4_operation(doc, verb, path)
      f4_assert_path_parameter(op, context)
      let body = f4_json_field(op, "requestBody")
      assert_eq(
        f4_json_field(body, "required"),
        Json::boolean(false),
        msg=context,
      )
      let expected : Map[String, Json] = Map([
        ("type", "object"),
        (
          "properties",
          {
            "note": { "type": "string" },
            "count": { "type": "integer", "default": 2 },
          },
        ),
      ])
      if strict {
        expected["additionalProperties"] = Json::boolean(false)
      }
      assert_eq(f4_body_schema(body), Json::object(expected), msg=context)
    }

    let context = "\{verb.as_str()} /labels/{id}"
    let labels = f4_operation(doc, verb, "/labels/{id}")
    f4_assert_path_parameter(labels, context)
    let body = f4_json_field(labels, "requestBody")
    assert_eq(f4_json_field(body, "required"), Json::boolean(true), msg=context)
    assert_eq(
      f4_body_schema(body),
      {
        "type": "object",
        "properties": {
          "labels": {
            "type": "object",
            "additionalProperties": { "type": "integer" },
          },
        },
        "required": ["labels"],
        "additionalProperties": false,
      },
      msg=context,
    )
    assert_eq(f4_mcp_input_schema(harness, "labels"), mcp_before, msg=context)
  }
}
