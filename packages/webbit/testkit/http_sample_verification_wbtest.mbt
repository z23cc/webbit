///|
fn[T : Eq] m18_add_http_op(
  app : @core.App[Unit],
  name : String,
  input : @schema.Schema[T],
  samples : Array[T],
  http~ : @spec.HttpBind,
  mcp? : @spec.McpBind,
) -> Unit {
  let spec : @spec.OpSpec[T, Unit, @core.PolicyError] = @spec.OpSpec::new(
    name~,
    summary="Use a book sample",
    effect=ReadOnly,
    input~,
    output=@schema.empty_object(),
    http~,
    mcp?,
    input_samples=samples,
    output_samples=[()],
  )
  app.add(
    @core.bind(spec, @core.Policy::public_unit(), (_, _) => {
      abort("sample verification must not invoke the handler")
    }),
  )
}

///|
fn m18_book_app(
  samples : Array[String],
  path~ : String = "/books/{slug}",
) -> @core.App[Unit] {
  let app = @core.App::new()
  let input : @schema.Schema[String] = @schema.object(b => {
    let slug = b.req("slug", @schema.string(), x => x)
    r => r.get(slug)
  })
  m18_add_http_op(
    app,
    "read_book",
    input,
    samples,
    http=@spec.HttpBind::new(Get, path),
    mcp=@spec.McpBind::named("read_book"),
  )
  app
}

///|
test "M18 App Router and TestHarness reject a sample shadowed by a static Op" {
  let sample = "latest"
  let app = m18_book_app([sample])
  m18_add_http_op(
    app,
    "recent_books",
    @schema.empty_object(),
    [()],
    http=@spec.HttpBind::new(Get, "/books/latest"),
  )
  let results = [
    app.verify(strict=true),
    @http.Router::new(app).verify(strict=true),
    TestHarness::new(app).verify(strict=true),
  ]
  let expected = [("read_book", "verify.http_sample_shadowed")]
  assert_eq(results.map(f7_issues), [expected, expected, expected])
  for issues in results {
    assert_false(issues[0].message.contains(sample))
  }
}

///|
test "M18 a RawRoute shadows a sample only in its host" {
  let sample = "latest"
  let app = m18_book_app([sample])
  let harness = TestHarness::new(app)
  let raw = @http.RawRoute::new(
    Get,
    "/books/latest",
    reason="Static page",
    access=Public,
    handler=(_, _, _, _) => {
      abort("sample verification must not invoke a raw handler")
    },
  )
  harness.router.raw_route(raw)
  let sibling = @http.Router::new(app)
  assert_eq(app.verify(strict=true), [])
  assert_eq(sibling.verify(strict=true), [])
  let expected = [("read_book", "verify.http_sample_shadowed")]
  let router_issues = harness.router.verify(strict=true)
  let harness_issues = harness.verify(strict=true)
  app.register_raw_decl(raw.decl)
  let results = [router_issues, harness_issues, app.verify(strict=true)]
  assert_eq(results.map(f7_issues), [expected, expected, expected])
  for issues in results {
    assert_false(issues[0].message.contains(sample))
  }
  assert_eq(sibling.verify(strict=true), [])
}

///|
test "M18 dynamic path samples may be shadowed by reserved mounts" {
  let app = m18_book_app(["mcp", "llms.txt", "openapi.json"], path="/{slug}")
  let issues = TestHarness::new(app).verify(strict=true)
  let shadowed = ("read_book", "verify.http_sample_shadowed")
  assert_eq(f7_issues(issues), [shadowed, shadowed, shadowed])
}

///|
test "M18 MCP verification is independent of HTTP sample shadowing" {
  let app = m18_book_app(["latest"])
  f7_add_op(app, "recent_books", http=@spec.HttpBind::new(Get, "/books/latest"))
  assert_eq(app.verify_mcp(strict=true), [])
  assert_eq(f7_mounted(@core.App::new(), app).verify(strict=true), [])
}

///|
test "M18 a slash percent and Unicode round-trip in a path sample" {
  assert_eq(TestHarness::new(m18_book_app(["書/a%2Fb"])).verify(strict=true), [])
}

///|
fn m18_body_app(slug : String?) -> @core.App[Unit] {
  let app : @core.App[Unit] = @core.App::new()
  let input : @schema.Schema[(String?, String)] = @schema.object(b => {
    let slug = b.req("slug", @schema.nullable(@schema.string()), x => x.0)
    let details = b.req(
      "details",
      @schema.object(nested => {
        let title = nested.req("title", @schema.string(), x => x)
        r => r.get(title)
      }),
      x => x.1,
    )
    r => (r.get(slug), r.get(details))
  })
  let bindings : Array[(@spec.HttpMethod, String)] = [
    (Post, "create_book"),
    (Put, "replace_book"),
    (Patch, "change_book"),
  ]
  for (verb, name) in bindings {
    m18_add_http_op(
      app,
      name,
      input,
      [(slug, "private-title-sample")],
      http=@spec.HttpBind::new(verb, "/books/{slug}"),
    )
  }
  app
}

///|
test "M18 POST PUT PATCH reject null empty and dot path samples" {
  let invalid = [None, Some(""), Some("."), Some("..")]
  let results = invalid.map(slug => {
    TestHarness::new(m18_body_app(slug)).verify(strict=true)
  })
  let code = "verify.http_roundtrip_mismatch"
  let expected = [
    ("change_book", code),
    ("create_book", code),
    ("replace_book", code),
  ]
  assert_eq(results.map(f7_issues), [expected, expected, expected, expected])
  for issues in results {
    for issue in issues {
      assert_false(issue.message.contains("private-title-sample"))
    }
  }
}

///|
test "M18 POST PUT PATCH round-trip concrete path samples with nested bodies" {
  let app = m18_body_app(Some("書/a%2Fb"))
  assert_eq(TestHarness::new(app).verify(strict=true), [])
}

///|
test "M18 discovery paths shadow samples only when discovery is enabled" {
  let app = m18_book_app(["llms.txt", "openapi.json"], path="/{slug}")
  assert_eq(TestHarness::new(app, mount_discovery=false).verify(), [])
  let shadowed = ("read_book", "verify.http_sample_shadowed")
  assert_eq(f7_issues(TestHarness::new(app).verify()), [shadowed, shadowed])
}
