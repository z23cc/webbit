///|
fn m24_router(
  app : @wb.App[FakeRepo],
  authenticator? : &@wb.Authenticator,
) -> @wb.Router[FakeRepo] {
  let deps = m22_discovery_deps(true, 45_000)
  m22_discovery_router(app, deps, Progressive(threshold=0), authenticator?)
}

///|
async fn m24_describe(
  router : @wb.Router[FakeRepo],
  repo : FakeRepo,
  args : Json,
) -> (Array[Json], Int32) {
  let request = f6_call("webbit_describe_op", args)
  let result = m22_discovery_rpc(router, repo, request)
  guard result
    is { "structuredContent": { "operations": Array(ops), .. } as payload, .. } else {
    fail("describe_op \{args.stringify()}: \{result.stringify()}")
  }
  ignore(f6_assert_success(result, ({ "type": "object" }, "object"), payload))
  (ops, result.stringify().length())
}

///|
async test "M24 describe_op advertises optional string detail levels" {
  let router = m24_router(build_app())
  let request = f6_rpc("tools/list", {})
  let listing = m22_discovery_rpc(router, FakeRepo::new(), request)
  guard listing is { "tools": Array(tools), .. } else {
    fail(listing.stringify())
  }
  let schema = f4_json_field(
    f6_named(tools, "name", "webbit_describe_op"),
    "inputSchema",
  )
  guard schema
    is {
      "type": "object",
      "properties": {
        "detail": { "type": "string", "enum": Array(levels), .. },
        "tool_name": { "type": "string", .. },
        "toolset": { "type": "string", .. },
        ..
      },
      "additionalProperties": false,
      ..
    } else {
    fail(schema.stringify())
  }
  assert_eq(levels.length(), 3)
  for level in ["full", "call", "summary"] {
    assert_true(levels.contains(Json::string(level)), msg=level)
  }
  if schema is { "required": Array(required), .. } {
    assert_false(required.contains(Json::string("detail")))
  }
}

///|
async test "M24 describe_op detail levels preserve the call contract and reduce the response size" {
  let auth = M22DiscoveryEditor::{ }
  let router = m24_router(build_app(), authenticator=auth)
  assert_eq(router.verify(strict=true), [])
  let repo = FakeRepo::new()
  let (default_ops, _) = m24_describe(router, repo, {
    "tool_name": "issues_rename",
  })
  guard default_ops is [Object(full_fields) as default_op] &&
    default_op
    is {
      "input_schema": { "type": "object", .. },
      "output_schema": { "type": "object", .. },
      "fault_catalog": [_, ..],
      "_meta": { "webbit_output_mode": "object", .. },
      "replay": { "guidance": String(guidance), .. } as replay,
      ..
    } else {
    fail(Json::array(default_ops).stringify())
  }
  m22_assert_replay(replay, "arguments.idempotency_key", false, Some(45_000))
  assert_true(guidance.contains("arguments.idempotency_key"), msg=guidance)
  let (call_ops, call_size) = m24_describe(router, repo, {
    "tool_name": "issues_rename",
    "detail": "call",
  })
  let expected_call = full_fields.copy()
  expected_call.remove("output_schema")
  expected_call.remove("fault_catalog")
  assert_eq(call_ops, [Json::object(expected_call)])
  let (summary_ops, summary_size) = m24_describe(router, repo, {
    "tool_name": "issues_rename",
    "detail": "summary",
  })
  assert_eq(summary_ops, [
    {
      "tool_name": "issues_rename",
      "toolset": "issues",
      "summary": Json::string(rename_issue_spec().summary),
      "effect": "mutating",
    },
  ])
  let (full_ops, full_size) = m24_describe(router, repo, {
    "tool_name": "issues_rename",
    "detail": "full",
  })
  assert_eq(full_ops, default_ops)
  assert_true(
    summary_size < call_size && call_size < full_size,
    msg="summary=\{summary_size}, call=\{call_size}, full=\{full_size}",
  )
}

///|
async test "M24 describe_op applies both filters and caller visibility at every detail level" {
  let app = build_app()
  let auth = M22DiscoveryEditor::{ }
  let editor = m24_router(app, authenticator=auth)
  let anonymous = m24_router(app)
  let repo = FakeRepo::new()
  for level in ["call", "summary", "full"] {
    let detail = Json::string(level)
    let matching : Json = {
      "detail": detail,
      "tool_name": "issues_rename",
      "toolset": "issues",
    }
    let (visible, _) = m24_describe(editor, repo, matching)
    assert_true(visible is [{ "tool_name": "issues_rename", .. }], msg=level)
    let (mismatched, _) = m24_describe(editor, repo, {
      "detail": detail,
      "tool_name": "issues_rename",
      "toolset": "system",
    })
    assert_eq(mismatched, [], msg=level)
    let (hidden, _) = m24_describe(anonymous, repo, matching)
    assert_eq(hidden, [], msg=level)
    let (public, _) = m24_describe(anonymous, repo, { "detail": detail })
    assert_true(public is [{ "tool_name": "system_ping", .. }], msg=level)
  }
}

///|
async test "M24 describe_op reports invalid detail and preserves argument validation" {
  let router = m24_router(build_app())
  let repo = FakeRepo::new()
  let cases : Array[(Json, String)] = [
    ({ "detail": 42 }, "/detail"),
    ({ "detail": null }, "/detail"),
    ({ "detail": "unknown" }, "/detail"),
    ({ "detail": "call", "tool_name": false }, "/tool_name"),
    ({ "detail": "summary", "toolset": null }, "/toolset"),
    ({ "detail": "full", "extra": true }, "/extra"),
  ]
  for (args, pointer) in cases {
    let request = f6_call("webbit_describe_op", args)
    let result = m22_discovery_rpc(router, repo, request)
    guard result
      is {
        "isError": true,
        "_meta": {
          "webbit_fault": {
            "code": "input.invalid",
            "field_errors": [
              { "pointer": String(actual), "code": String(code), .. },
            ],
            ..
          } as fault,
          ..
        },
        "content": [{ "type": "text", "text": String(text), .. }],
        ..
      } else {
      fail("describe_op \{args.stringify()}: \{result.stringify()}")
    }
    assert_eq(@json.parse(text), fault, msg=args.stringify())
    assert_eq(actual, pointer, msg=args.stringify())
    match pointer {
      "/detail" =>
        assert_false(code == "object.unknown_key", msg=fault.stringify())
      "/extra" => assert_eq(code, "object.unknown_key", msg=args.stringify())
      _ => assert_eq(code, "type.expected_string", msg=args.stringify())
    }
  }
}
