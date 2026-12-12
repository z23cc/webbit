///|
test "F4 dynamic body projection owns its nested JSON" {
  let original : Json = {
    "type": "object",
    "additionalProperties": { "type": "integer" },
    "minProperties": 1,
    "maxProperties": 4,
  }
  let expected = @json.parse(original.stringify())
  guard strip_path_params_from_body_schema(original, Set([]))
    is Some((Object(body), true)) &&
    body.get("additionalProperties") is Some(Object(values)) else {
    fail("expected a required dictionary body")
  }
  body["minProperties"] = 0
  values["type"] = Json::string("string")
  assert_eq(original, expected)
  assert_eq(
    strip_path_params_from_body_schema(original, Set([])),
    Some((expected, true)),
  )
}

///|
test "F4 OpenAPI projection keeps body, path, and response schemas detached from the operation" {
  let input : @schema.Schema[(String, Array[Int32])] = @schema.object(b => {
    let id = b.req("id", @schema.string(), value => value.0)
    let tags = b.req_default("tags", @schema.array(@schema.int()), [1], value => {
      value.1
    })
    r => (r.get(id), r.get(tags))
  })
  let spec : @spec.OpSpec[(String, Array[Int32]), Int32, @core.PolicyError] = @spec.OpSpec::new(
    name="item",
    summary="Read item value",
    effect=ReadOnly,
    input~,
    output=@schema.int(),
    http=@spec.HttpBind::new(Patch, "/items/{id}"),
    mcp=@spec.McpBind::default(),
    input_samples=[("item", [1])],
    output_samples=[1],
  )
  let app : @core.App[Unit] = @core.App::new()
  app.add(
    @core.bind(spec, @core.Policy::public_unit(), (_, value) => value.1.length()),
  )
  assert_eq(app.verify(strict=true), [])
  let meta = app.all_ops()[0]
  let expected_input = @json.parse(meta.input_schema.stringify())
  let expected_output = @json.parse(meta.output_schema.stringify())
  let config = DiscoveryConfig::new()
  let doc = render_openapi_json(app, config)
  let expected_doc = @json.parse(doc.stringify())
  guard doc
    is {
      "paths": {
        "/items/{id}": {
          "patch": {
            "parameters": [{ "schema": Object(path_schema), .. }],
            "requestBody": {
              "content": {
                "application/json": {
                  "schema": { "properties": { "tags": Object(tags), .. }, .. },
                  ..
                },
                ..
              },
              ..
            },
            "responses": {
              "200": {
                "content": {
                  "application/json": { "schema": Object(output), .. },
                  ..
                },
                ..
              },
              ..
            },
            ..
          },
          ..
        },
        ..
      },
      ..
    } &&
    tags.get("default") is Some(Array(default_tags)) else {
    fail("expected path, body, and response schemas in OpenAPI")
  }
  default_tags.push(2)
  assert_eq(meta.input_schema, expected_input)
  tags["type"] = Json::string("string")
  assert_eq(meta.input_schema, expected_input)
  path_schema["type"] = Json::string("integer")
  assert_eq(meta.input_schema, expected_input)
  output["type"] = Json::string("boolean")
  assert_eq(meta.output_schema, expected_output)
  assert_eq(render_openapi_json(app, config), expected_doc)
}
