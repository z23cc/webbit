///|
fn f7_add_op(
  app : @core.App[Unit],
  name : String,
  http? : @spec.HttpBind,
  tool? : String,
  summary~ : String = "Read status",
) -> Unit {
  let spec : @spec.OpSpec[Unit, Unit, @core.PolicyError] = @spec.OpSpec::new(
    name~,
    summary~,
    effect=ReadOnly,
    input=@schema.empty_object(),
    output=@schema.empty_object(),
    http?,
    mcp?=tool.map(name => @spec.McpBind::named(name)),
    input_samples=[()],
    output_samples=[()],
  )
  app.add(@core.bind(spec, @core.Policy::public_unit(), (_, _) => ()))
}

///|
fn f7_raw(
  path : String,
  reason~ : String = "Static page",
) -> @http.RawRoute[Unit] {
  @http.RawRoute::new(Get, path, reason~, access=Public, handler=(_, _, _, _) => {
    @http.HttpResponse::text(200, "text/plain", "Home")
  })
}

///|
fn f7_mounted(
  app : @core.App[Unit],
  target : @core.App[Unit],
  config~ : @mcp.McpConfig = @mcp.McpConfig::new(),
  deps~ : @core.RuntimeDeps = @core.RuntimeDeps::new(),
  discovery~ : @http.DiscoveryConfig = @http.DiscoveryConfig::new(),
) -> @http.Router[Unit] {
  let mcp = @mcp.McpServer::new(target, config~)
  @http.Router::new(
    app,
    config=@http.RouterConfig::new(
      discovery~,
      deps~,
      mcp_mount=mcp.http_mount(),
    ),
  )
}

///|
fn f7_issues(issues : Array[@core.VerifyIssue]) -> Array[(String, String)] {
  let pairs = issues.map(issue => (issue.op_name, issue.code))
  pairs.sort()
  pairs
}

///|
test "F7 registry identity distinguishes independently built identical apps" {
  let app : @core.App[Unit] = @core.App::new()
  let other = @core.App::new()
  for registered in [app, other] {
    f7_add_op(registered, "status", tool="status")
  }
  let app_ref = @http.Router::new(app).app
  assert_true(app.same_registry(app_ref))
  assert_false(app.same_registry(other))
}

///|
test "F7 App declarations and sibling Routers have separate raw route scopes" {
  let app : @core.App[Unit] = @core.App::new()
  let first = @http.Router::new(app)
  let second = @http.Router::new(app)
  first.raw_route(f7_raw("/home"))
  second.raw_route(f7_raw("/home"))
  assert_eq(f7_issues(app.verify(strict=true)), [])

  let decl = f7_raw("/home").decl
  app.register_raw_decl(decl)
  app.register_raw_decl(decl)
  assert_eq(f7_issues(app.verify(strict=true)), [
    ("/home", "verify.duplicate_http_route"),
  ])
  assert_eq(f7_issues(first.verify(strict=true)), [])
  assert_eq(f7_issues(second.verify(strict=true)), [])
}

///|
test "F7 malformed, reasonless and reserved RawRoutes are verified by their owner" {
  let app : @core.App[Unit] = @core.App::new()
  let router = @http.Router::new(app)
  router.raw_route(f7_raw("relative"))
  router.raw_route(f7_raw("/blank", reason=" "))
  router.raw_route(f7_raw("/openapi.json"))
  assert_eq(f7_issues(router.verify(strict=true)), [
    ("/blank", "verify.raw_route_missing_reason"),
    ("relative", "verify.invalid_http_path"),
    ("/openapi.json", "verify.reserved_http_path"),
  ])
  assert_eq(f7_issues(@http.Router::new(app).verify(strict=true)), [])
}

///|
test "F7 a Router rejects Raw/Raw, Raw/Op and Op/Op collisions" {
  let app : @core.App[Unit] = @core.App::new()
  let router = @http.Router::new(app)
  router.raw_route(f7_raw("/pages/{page}"))
  router.raw_route(f7_raw("/{section}/index"))
  router.raw_route(f7_raw("/home"))
  router.raw_route(f7_raw("/home"))
  router.raw_route(f7_raw("/status"))
  let status = @spec.HttpBind::new(Get, "/status")
  f7_add_op(app, "status_one", http=status, tool="status_one")
  f7_add_op(app, "status_two", http=status, tool="status_two")
  assert_eq(f7_issues(router.verify(strict=true)), [
    ("/home", "verify.duplicate_http_route"),
    ("/status", "verify.duplicate_http_route"),
    ("/status", "verify.duplicate_http_route"),
    ("status_two", "verify.duplicate_http_route"),
    ("/{section}/index", "verify.ambiguous_http_route"),
  ])
  assert_eq(f7_issues(app.verify(strict=true)), [
    ("status_two", "verify.duplicate_http_route"),
  ])
  assert_eq(f7_issues(f7_mounted(@core.App::new(), app).verify(strict=true)), [])
}

///|
test "F7 duplicate MCP names are verified only for the mounted target" {
  let duplicate : @core.App[Unit] = @core.App::new()
  f7_add_op(duplicate, "one", tool="shared")
  f7_add_op(duplicate, "two", tool="shared")
  let clean = @core.App::new()
  f7_add_op(clean, "other", tool="shared")
  let expected = [("two", "verify.duplicate_mcp_tool_name")]
  assert_eq(f7_issues(duplicate.verify(strict=true)), expected)
  assert_eq(f7_issues(@http.Router::new(duplicate).verify(strict=true)), [])
  assert_eq(
    f7_issues(f7_mounted(duplicate, duplicate).verify(strict=true)),
    expected,
  )
  assert_eq(f7_issues(f7_mounted(duplicate, clean).verify(strict=true)), [])
  assert_eq(
    f7_issues(f7_mounted(clean, duplicate).verify(strict=true)),
    expected,
  )
}

///|
test "F7 mounted configuration and common issues are checked per App" {
  let host : @core.App[Unit] = @core.App::new()
  let external = @core.App::new()
  for app in [host, external] {
    f7_add_op(app, "status", tool="status", summary="")
  }
  let config = @mcp.McpConfig::new(allowed_origins=["example.com"])
  let common = ("status", "verify.empty_summary")
  let bad_origin = ("mcp.config", "verify.invalid_mcp_origin")
  assert_eq(f7_issues(@http.Router::new(host).verify(strict=true)), [common])
  assert_eq(f7_issues(f7_mounted(host, host, config~).verify(strict=true)), [
    common, bad_origin,
  ])
  assert_eq(
    f7_issues(f7_mounted(host, external, config~).verify(strict=true)),
    [common, common, bad_origin],
  )
}

///|
test "F7 TestHarness verifies full declarations and mount configuration once" {
  let app : @core.App[Unit] = @core.App::new()
  f7_add_op(app, "one", tool="shared", summary="")
  f7_add_op(app, "two", tool="shared")
  app.register_raw_decl(f7_raw("/explicit", reason="").decl)
  let harness = TestHarness::new(app, allowed_mcp_origins=["example.com"])
  harness.router.raw_route(f7_raw("/local", reason=""))
  assert_eq(f7_issues(harness.verify(strict=true)), [
    ("one", "verify.empty_summary"),
    ("two", "verify.duplicate_mcp_tool_name"),
    ("/local", "verify.raw_route_missing_reason"),
    ("/explicit", "verify.raw_route_missing_reason"),
    ("mcp.config", "verify.invalid_mcp_origin"),
  ])
}

///|
test "F7 llms budget uses the link without labels for an external App" {
  let host : @core.App[Unit] = @core.App::new()
  let external = @core.App::new()
  for app in [host, external] {
    f7_add_op(
      app,
      "status",
      http=@spec.HttpBind::new(Get, "/status"),
      tool="status",
    )
  }
  let base = @http.render_llms_txt(host, @http.DiscoveryConfig::new())
  let limit = base.length() + "- MCP Streamable HTTP: `POST /mcp`\n".length()
  let discovery = @http.DiscoveryConfig::new(llms_max_chars=limit)
  let budget_issue = [("/llms.txt", "verify.llms_budget_exceeded")]
  assert_eq(
    f7_issues(f7_mounted(host, host, discovery~).verify(strict=true)),
    budget_issue,
  )
  assert_eq(
    f7_issues(f7_mounted(host, external, discovery~).verify(strict=true)),
    [],
  )
  let shorter = @http.DiscoveryConfig::new(llms_max_chars=limit - 1)
  assert_eq(
    f7_issues(f7_mounted(host, external, discovery=shorter).verify(strict=true)),
    budget_issue,
  )
}

///|
test "F7 external mounts reject separate views of the same replay store" {
  let host : @core.App[Unit] = @core.App::new()
  let target : @core.App[Unit] = @core.App::new()
  let store = @core.MemoryIdempotencyStore::new(now_ms=() => 0L)
  let independent = @core.MemoryIdempotencyStore::new(now_ms=() => 0L)
  let deps = @core.RuntimeDeps::new(
    idempotency=store as &@core.IdempotencyStore,
  )
  let shared = @mcp.McpConfig::new(
    deps=@core.RuntimeDeps::new(idempotency=store as &@core.IdempotencyStore),
  )
  let isolated = @mcp.McpConfig::new(
    deps=@core.RuntimeDeps::new(
      idempotency=independent as &@core.IdempotencyStore,
    ),
  )
  let shared_mount = f7_mounted(host, target, deps~, config=shared)
  let self_mount = f7_mounted(host, host, deps~, config=shared)
  let isolated_mount = f7_mounted(host, target, deps~, config=isolated)
  assert_eq(f7_issues(self_mount.verify(strict=true)), [])
  assert_eq(f7_issues(isolated_mount.verify(strict=true)), [])
  assert_eq(shared_mount.verify(strict=true).map(issue => issue.code), [
    "verify.shared_replay_store",
  ])
}
