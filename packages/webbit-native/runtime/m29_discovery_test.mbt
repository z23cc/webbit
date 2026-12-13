///|
struct M29DiscoveryAuth {}

///|
impl @wb.Authenticator for M29DiscoveryAuth with fn authenticate(_, input) {
  if input.header("Authorization") == Some("Bearer m29-editor") {
    Authenticated(
      @wb.Identity::new(subject="editor", tenant="acme", scopes=["issues:write"]),
      via=Bearer,
    )
  } else {
    Anonymous
  }
}

///|
async fn m29_llms(
  router : @wb.Router[FakeRepo],
  headers~ : Array[(String, String)] = [],
) -> String {
  let response = router.handle(
    FakeRepo::new(),
    @wb.HttpRequest::new(Get, "/llms.txt", headers~),
  )
  assert_eq(response.status, 200)
  response.body_text().unwrap()
}

///|
async test "M29 anonymous llms discovery advertises authentication and budgets the served text" {
  let app = build_app()
  let auth = M29DiscoveryAuth::{ }
  let router = @wb.Router::new(app, authenticator=auth)
  let anonymous = m29_llms(router)
  let hint = "Authenticate using this host's configured method to discover capabilities available to your identity."
  assert_true(anonymous.contains(hint), msg=anonymous)
  assert_true(anonymous.contains("`system_ping` [GET /ping]"), msg=anonymous)
  for
    hidden in [
      "### issues",
      "issues_rename",
      "/issues/{id}",
      rename_issue_spec().summary,
      "issues:write",
      "Bearer",
    ] {
    assert_false(anonymous.contains(hidden), msg=hidden)
  }

  let openapi = router.handle(
    FakeRepo::new(),
    @wb.HttpRequest::new(Get, "/openapi.json"),
  )
  assert_eq(openapi.status, 200)
  let doc = openapi.body_text().unwrap()
  assert_true(doc.contains(hint))
  assert_false(doc.contains("issues_rename"))
  assert_false(doc.contains("bearerAuth"))

  let no_description = @wb.Router::new(
    app,
    authenticator=auth,
    config=@wb.RouterConfig::new(
      discovery=@wb.DiscoveryConfig::new(description=""),
    ),
  )
  assert_true(m29_llms(no_description).contains("> \{hint}\n"))

  let editor = m29_llms(router, headers=[("Authorization", "Bearer m29-editor")])
  assert_true(
    editor.contains("`issues_rename` [PATCH /issues/{id}]"),
    msg=editor,
  )
  assert_false(editor.contains(hint), msg=editor)
  let auth_free = m29_llms(@wb.Router::new(app))
  assert_false(auth_free.contains(hint), msg=auth_free)
  assert_false(auth_free.contains("issues_rename"), msg=auth_free)

  let length = anonymous.length()
  for
    (limit, expected) in [
      (length, []),
      (length - 1, [("/llms.txt", "verify.llms_budget_exceeded")]),
    ] {
    let budgeted = @wb.Router::new(
      app,
      authenticator=auth,
      config=@wb.RouterConfig::new(
        discovery=@wb.DiscoveryConfig::new(llms_max_chars=limit),
      ),
    )
    let issues = budgeted.verify(strict=true)
    assert_eq(issues.map(issue => (issue.op_name, issue.code)), expected)
  }
}

///|
async test "M29 progressive MCP documents and accepts the replay key beside tool_name" {
  let (app, writes) = m22_replay_app(
    m22_replay_spec(replay=Required, mcp=@wb.McpBind::default()),
  )
  let router = m22_discovery_router(
    app,
    m22_discovery_deps(true, 45_000),
    Progressive(threshold=0),
    authenticator=M22DiscoveryEditor::{ },
  )
  assert_eq(router.verify(strict=true), [])

  let description = m22_discovery_rpc(
    router,
    (),
    f6_call("webbit_describe_op", { "tool_name": "write", "detail": "call" }),
  )
  guard description
    is {
      "structuredContent": {
        "operations": [
          {
            "tool_name": "write",
            "replay": { "guidance": String(guidance), .. } as replay,
            ..
          },
        ],
        ..
      },
      ..
    } else {
    fail(description.stringify())
  }
  m22_assert_replay(replay, "arguments.idempotency_key", true, Some(45_000))
  let location = "params.arguments.idempotency_key beside tool_name"
  assert_true(guidance.contains(location), msg=guidance)

  let listing = m22_discovery_rpc(router, (), f6_rpc("tools/list", {}))
  guard listing is { "tools": Array(tools), .. } else {
    fail(listing.stringify())
  }
  let call_op = f6_named(tools, "name", "webbit_call_op")
  guard call_op is { "description": String(call_guidance), .. } else {
    fail(call_op.stringify())
  }
  assert_true(call_guidance.contains(location), msg=call_guidance)

  let request = f6_call("webbit_call_op", {
    "tool_name": "write",
    "idempotency_key": "m29-write",
    "arguments": { "qty": 1 },
  })
  let first = m22_discovery_rpc(router, (), request)
  f7_assert_tool_replay(first, { "value": 7 }, 7)
  let repeated = m22_discovery_rpc(router, (), request)
  f7_assert_tool_replay(repeated, { "value": 7 }, 7)
  assert_eq(writes.val, 1)
}

///|
async test "M29 MCP rejects explicit null envelopes and non-object tool arguments" {
  let router = m24_router(build_app())
  assert_eq(router.verify(strict=true), [])
  let repo = FakeRepo::new()
  let cases : Array[(Json, Int32, Int32, Json?)] = [
    (
      { "jsonrpc": "2.0", "id": null, "method": "tools/list" },
      400,
      -32600,
      None,
    ),
    (f6_rpc("tools/list", Json::null()), 200, -32602, Some(1)),
    (f6_call("webbit_list_toolsets", Json::null()), 200, -32602, Some(1)),
    (f6_call("webbit_list_toolsets", []), 200, -32602, Some(1)),
  ]
  for (request, status, code, id) in cases {
    let reply = router.handle(
      repo,
      @wb.HttpRequest::json(Post, "/mcp", request),
    )
    let body = reply.body_text().unwrap()
    assert_eq(reply.status, status, msg=body)
    let response = @json.parse(body)
    guard response is Object(fields) &&
      response
      is { "jsonrpc": "2.0", "error": { "code": Number(actual, ..), .. }, .. } else {
      fail(body)
    }
    assert_eq(actual, code.to_double(), msg=body)
    assert_eq(fields.get("id"), id, msg=body)
    assert_false(fields.contains("result"), msg=body)
  }
}
