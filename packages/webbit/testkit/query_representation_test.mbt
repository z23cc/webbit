///|
fn[T] f5_echo_spec(
  name : String,
  input : @schema.Schema[T],
  samples : Array[T],
  http~ : @spec.HttpBind,
) -> @spec.OpSpec[T, T, @core.PolicyError] {
  @spec.OpSpec::new(
    name~,
    summary="Echo filters",
    effect=ReadOnly,
    input~,
    output=input,
    http~,
    input_samples=samples,
    output_samples=samples,
  )
}

///|
fn[T : Eq] f5_echo_app(
  spec : @spec.OpSpec[T, T, @core.PolicyError],
) -> @core.App[Unit] {
  let app : @core.App[Unit] = @core.App::new()
  app.add(@core.bind(spec, @core.Policy::public_unit(), (_, value) => value))
  app
}

///|
fn f5_default_tags(
  default : Array[String],
  secret~ : Bool = false,
) -> @schema.Schema[Array[String]] {
  @schema.object(b => {
    let tags = b.req_default(
      "tags",
      @schema.array(@schema.string()),
      default,
      x => x,
      secret~,
    )
    r => r.get(tags)
  })
}

///|
fn f5_nullable_tags(
  min_items : Int32,
  default : Array[String]?,
  secret~ : Bool = false,
) -> @schema.Schema[Array[String]?] {
  @schema.object(b => {
    let items = @schema.nullable(@schema.array(@schema.string(), min_items~))
    let tags = b.req_default("tags", items, default, x => x, secret~)
    r => r.get(tags)
  })
}

///|
test "F5 Router rejects lossy array defaults with only nonempty samples on GET and DELETE" {
  let results = []
  for verb in [@spec.HttpMethod::Get, Delete] {
    let spec = f5_echo_spec(
      "filter_items",
      f5_default_tags(["open"]),
      [["open"]],
      http=@spec.HttpBind::new(verb, "/items"),
    )
    let router = @http.Router::new(f5_echo_app(spec))
    let issues = router.verify(strict=true)
    results.push(
      issues.map(issue => {
        (
          issue.op_name,
          issue.code,
          issue.message.contains("tags") &&
          issue.message.contains(verb.as_str()),
        )
      }),
    )
  }
  let expected = (
    "filter_items", "verify.query_empty_array_unrepresentable", true,
  )
  assert_eq(results, [[expected], [expected]])
}

///|
test "F5 Router nullable query array matrix distinguishes null from an empty array" {
  let empty_array = "verify.query_empty_array_unrepresentable"
  let unrepresentable = "verify.unrepresentable_query_field"
  let results = []
  for
    (minimum, default) in [
      (0, None),
      (0, Some(["open"])),
      (1, None),
      (1, Some(["open"])),
    ] {
    let spec = f5_echo_spec(
      "filter_nullable",
      f5_nullable_tags(minimum, default),
      [Some(["open"])],
      http=@spec.HttpBind::new(Get, "/items"),
    )
    let router = @http.Router::new(f5_echo_app(spec))
    results.push(
      (minimum, default, router.verify(strict=true).map(issue => issue.code)),
    )
  }
  assert_eq(results, [
    (0, None, [empty_array]),
    (0, Some(["open"]), [empty_array]),
    (1, None, []),
    (1, Some(["open"]), [unrepresentable]),
  ])
}

///|
test "F5 Router rejects required nullable arrays, distinct missing and null, and nullable items" {
  let required : @schema.Schema[Array[String]?] = @schema.object(b => {
    let tags = b.req(
      "tags",
      @schema.nullable(@schema.array(@schema.string(), min_items=1)),
      x => x,
    )
    r => r.get(tags)
  })
  let optional : @schema.Schema[Array[String]??] = @schema.object(b => {
    let tags = b.opt(
      "tags",
      @schema.nullable(@schema.array(@schema.string(), min_items=1)),
      x => x,
    )
    r => r.get(tags)
  })
  let nullable_items : @schema.Schema[Array[String?]] = @schema.object(b => {
    let tags = b.req(
      "tags",
      @schema.array(@schema.nullable(@schema.string()), min_items=1),
      x => x,
    )
    r => r.get(tags)
  })
  let http = @spec.HttpBind::new(Get, "/items")
  let apps = [
    f5_echo_app(f5_echo_spec("required", required, [Some(["open"])], http~)),
    f5_echo_app(
      f5_echo_spec("optional", optional, [Some(Some(["open"]))], http~),
    ),
    f5_echo_app(
      f5_echo_spec("nullable_items", nullable_items, [[Some("open")]], http~),
    ),
  ]
  let actual = apps.map(app => {
    @http.Router::new(app)
    .verify(strict=true)
    .map(issue => (issue.op_name, issue.code, issue.message.contains("tags")))
  })
  let code = "verify.unrepresentable_query_field"
  assert_eq(actual, [
    [("required", code, true)],
    [("optional", code, true)],
    [("nullable_items", code, true)],
  ])
}

///|
test "F5 samples check path values after static query verification skips path fields" {
  let input : @schema.Schema[String?] = @schema.object(b => {
    let item = b.req("item", @schema.nullable(@schema.string()), x => x)
    r => r.get(item)
  })
  let spec = f5_echo_spec(
    "get_item",
    input,
    [Some("open"), None],
    http=@spec.HttpBind::new(Get, "/items/{item}"),
  )
  let issues = @http.Router::new(f5_echo_app(spec)).verify(strict=true)
  assert_eq(issues.map(issue => (issue.op_name, issue.code)), [
    ("get_item", "verify.query_roundtrip_mismatch"),
  ])
  assert_true(issues[0].message.contains("item"))
  assert_true(issues[0].message.contains("GET"))
  assert_true(issues[0].message.contains("sample"))
  assert_true(issues[0].message.contains("1"))
}

///|
test "F5 Router diagnoses a hidden nonempty default without disclosing its value" {
  let hidden = "private-default"
  let input = f5_default_tags([hidden], secret=true)
  assert_false(input.json_schema().stringify().contains(hidden))
  let spec = f5_echo_spec(
    "hidden_tags",
    input,
    [["open"]],
    http=@spec.HttpBind::new(Get, "/items"),
  )
  let issues = @http.Router::new(f5_echo_app(spec)).verify(strict=true)
  assert_eq(issues.map(issue => issue.code), [
    "verify.query_empty_array_unrepresentable",
  ])
  assert_false(issues[0].message.contains(hidden))
}

///|
test "F5 testkit omits lawful empty and null query values and sends nonempty DELETE groups" {
  let empty = f5_echo_spec(
    "empty_tags",
    f5_default_tags([], secret=true),
    [[], ["open"]],
    http=@spec.HttpBind::new(Get, "/items"),
  )
  let nullable = f5_echo_spec(
    "nullable_tags",
    f5_nullable_tags(1, None, secret=true),
    [None, Some(["open"])],
    http=@spec.HttpBind::new(Delete, "/items"),
  )
  let empty_h = @testkit.TestHarness::new(f5_echo_app(empty))
  let nullable_h = @testkit.TestHarness::new(f5_echo_app(nullable))
  assert_eq(empty_h.verify(strict=true), [])
  assert_eq(nullable_h.verify(strict=true), [])
  assert_eq(@testkit.build_http_request(empty, []).unwrap().query, [])
  assert_eq(@testkit.build_http_request(nullable, None).unwrap().query, [])
  let tags = Some(["closed", "", "open"])
  let req = @testkit.build_http_request(nullable, tags).unwrap()
  assert_eq(req.verb, Delete)
  assert_eq(req.query, [("tags", "closed"), ("tags", ""), ("tags", "open")])
}

///|
test "F5 testkit rejects omission that replaces explicit empty or null with a nonempty default" {
  let http = @spec.HttpBind::new(Get, "/items")
  let array = f5_echo_spec(
    "array",
    f5_default_tags(["open"]),
    [["open"]],
    http~,
  )
  let nullable = f5_echo_spec(
    "nullable",
    f5_nullable_tags(1, Some(["open"])),
    [Some(["open"])],
    http~,
  )
  for
    result in [
      @testkit.build_http_request(array, []),
      @testkit.build_http_request(nullable, None),
    ] {
    match result {
      Err(message) => assert_true(message.contains("tags"))
      Ok(_) => fail("lossy omission unexpectedly built an HTTP request")
    }
  }
}
