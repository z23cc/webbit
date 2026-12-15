///|
priv struct FakeRegistered {
  descriptor : ToolDescriptor
  mut disposed : Bool
  on_async_error : (String) -> Unit
}

///|
priv struct FakeModelContextHost {
  available : Bool
  mut deny_reason : String?
  registered : Array[FakeRegistered]
  executors : Map[String, (Json, (Result[Json, @spec.Fault]) -> Unit) -> Unit]
}

///|
fn FakeModelContextHost::new(available~ : Bool = true) -> FakeModelContextHost {
  { available, deny_reason: None, registered: [], executors: Map([]), }
}

///|
impl ModelContextHost for FakeModelContextHost with fn is_available(self) {
  self.available
}

///|
impl ModelContextHost for FakeModelContextHost with fn register(
  self,
  descriptor,
  execute,
  on_async_error,
) {
  if self.deny_reason is Some(reason) {
    return Err(reason)
  }
  let rec : FakeRegistered = { descriptor, disposed: false, on_async_error, }
  self.registered.push(rec)
  self.executors[descriptor.name] = execute
  Ok(fn() {
    rec.disposed = true
    self.executors.remove(descriptor.name)
  })
}

///|
priv struct CapturedFetch {
  verb : @spec.HttpMethod
  url : String
  headers : Array[(String, String)]
  body : Json?
}

///|
priv struct FakeFetchHost {
  calls : Array[CapturedFetch]
  mut next_result : Result[(Int32, Json?), String]
}

///|
fn FakeFetchHost::new(
  next_result : Result[(Int32, Json?), String],
) -> FakeFetchHost {
  { calls: [], next_result, }
}

///|
impl FetchHost for FakeFetchHost with fn fetch_json(
  self,
  verb,
  url,
  headers,
  body,
  on_done,
) {
  self.calls.push({ verb, url, headers, body, })
  on_done(self.next_result)
}

///|
priv struct RenameIn {
  id : String
  title : String
}

///|
#derive(Debug, Eq)
priv struct RenameOut {
  id : String
  title : String
}

///|
priv struct DefaultedOut {
  title : String
}

///|
priv struct SearchIn {
  q : String?
  tags : Array[String]
}

///|
priv struct ReqArrayIn {
  tags : Array[String]
}

///|
priv struct OptArrayIn {
  tags : Array[String]?
}

///|
priv struct NestedQueryIn {
  nested : RenameOut
}

///|
priv struct SecretIn {
  password : String
}

///|
fn rename_in_schema() -> @schema.Schema[RenameIn] {
  @schema.object(b => {
    let id = b.req("id", @schema.string(min_len=1), s => s.id, desc="Item ID")
    let title = b.req(
      "title",
      @schema.string(min_len=3),
      s => s.title,
      desc="New title",
    )
    r => { id: r.get(id), title: r.get(title), }
  })
}

///|
fn rename_out_schema() -> @schema.Schema[RenameOut] {
  @schema.object(b => {
    let id = b.req("id", @schema.string(min_len=1), s => s.id)
    let title = b.req("title", @schema.string(min_len=1), s => s.title)
    r => { id: r.get(id), title: r.get(title), }
  })
}

///|
fn defaulted_out_schema() -> @schema.Schema[DefaultedOut] {
  @schema.object(b => {
    let title = b.req_default(
      "title",
      @schema.string(min_len=1),
      "fallback-title",
      s => s.title,
    )
    r => { title: r.get(title), }
  })
}

///|
fn search_in_schema() -> @schema.Schema[SearchIn] {
  @schema.object(b => {
    let q = b.opt("q", @schema.string(min_len=1), s => s.q, desc="Query")
    let tags = b.req_default(
      "tags",
      @schema.array(@schema.string(min_len=1)),
      [],
      s => s.tags,
      desc="Tags",
    )
    r => { q: r.get(q), tags: r.get(tags), }
  })
}

///|
fn rename_op_spec() -> @spec.OpSpec[RenameIn, RenameOut, Unit] {
  @spec.OpSpec::new(
    name="items_rename",
    summary="Rename an item",
    effect=Mutating,
    idempotent=true,
    input=rename_in_schema(),
    output=rename_out_schema(),
    http=@spec.HttpBind::new(Patch, "/items/{id}"),
    webmcp=@spec.WebMcpBind::named("items_rename", title="Rename item"),
  )
}

///|
fn search_op_spec() -> @spec.OpSpec[SearchIn, RenameOut, Unit] {
  @spec.OpSpec::new(
    name="items_search",
    summary="Search items",
    effect=ReadOnly,
    idempotent=true,
    input=search_in_schema(),
    output=rename_out_schema(),
    http=@spec.HttpBind::new(Get, "/items"),
    webmcp=@spec.WebMcpBind::named(
      "items_search",
      title="Search items",
      auto_submit=true,
    ),
  )
}

///|
test "WebMcpRegistry registers server tool, routes typed PATCH, emits consequentialHint, handles async rollback and dispose_all" {
  let host = FakeModelContextHost::new()
  let registry = WebMcpRegistry::new(host as &ModelContextHost)
  assert_true(registry.is_available())

  let fetcher = FakeFetchHost::new(
    Ok(
      (
        200,
        Some(
          Json::object(
            Map([
              ("id", Json::string("ISS/1")),
              ("title", Json::string("Updated Title")),
            ]),
          ),
        ),
      ),
    ),
  )
  let ui_results : Array[Result[RenameOut, @spec.Fault]] = []
  let handle = match
    registry.register_server_tool(
      rename_op_spec(),
      fetcher as &FetchHost,
      csrf_token=() => Some("csrf-tok-1"),
      idempotency_key=() => Some("idem-key-1"),
      on_result=r => ui_results.push(r),
    ) {
    Ok(h) => h
    Err(msg) => fail("expected register_server_tool Ok: \{msg}")
  }
  assert_eq(registry.active_tool_names(), ["items_rename"])
  assert_eq(host.registered[0].descriptor.name, "items_rename")
  assert_eq(host.registered[0].descriptor.read_only, false)
  assert_eq(host.registered[0].descriptor.idempotent, true)

  // Invoke registered tool with path param needing percent-encoding.
  let exec = host.executors.get("items_rename").unwrap()
  let mut tool_out : Result[Json, @spec.Fault]? = None
  exec(
    Json::object(
      Map([
        ("id", Json::string("ISS/1")),
        ("title", Json::string("Updated Title")),
      ]),
    ),
    res => tool_out = Some(res),
  )
  assert_eq(fetcher.calls.length(), 1)
  assert_eq(fetcher.calls[0].verb, Patch)
  assert_eq(fetcher.calls[0].url, "/items/ISS%2F1")
  assert_eq(
    fetcher.calls[0].body,
    Some(Json::object(Map([("title", Json::string("Updated Title"))]))),
  )
  assert_true(fetcher.calls[0].headers.contains(("x-csrf-token", "csrf-tok-1")))
  assert_true(
    fetcher.calls[0].headers.contains(("idempotency-key", "idem-key-1")),
  )
  assert_eq(ui_results, [Ok({ id: "ISS/1", title: "Updated Title", })])
  assert_true(tool_out is Some(Ok(_)))

  // Server 409 RFC 9457 Fault preserves pointer, hint, and suggested_ops.
  let conflict_fault = @spec.Fault::conflict(
    code="title_taken",
    message="title already exists",
    pointer="/title",
    hint="Pick a unique title.",
    suggested_ops=["items_search"],
  )
  fetcher.next_result = Ok((409, Some(conflict_fault.to_json())))
  exec(
    Json::object(
      Map([
        ("id", Json::string("ISS-1")),
        ("title", Json::string("Duplicate Title")),
      ]),
    ),
    res => tool_out = Some(res),
  )
  match tool_out {
    Some(Err(f)) => {
      assert_eq(f.code, "title_taken")
      assert_eq(f.category, Conflict)
      assert_eq(f.pointer, Some("/title"))
      assert_eq(f.hint, Some("Pick a unique title."))
      assert_eq(f.suggested_ops, ["items_search"])
    }
    _ => fail("expected structured Conflict fault")
  }

  // Invalid local input short-circuits before hitting FetchHost.
  let prev_calls = fetcher.calls.length()
  exec(
    Json::object(
      Map([("id", Json::string("ISS-1")), ("title", Json::string("x"))]),
    ),
    res => tool_out = Some(res),
  )
  assert_eq(fetcher.calls.length(), prev_calls)
  match tool_out {
    Some(Err(f)) => assert_eq(f.category, Validation)
    _ => fail("expected local validation fault")
  }

  // Simulate async registerTool rejection: rolls back active_names & marks handle disposed!
  let async_errs : Array[String] = []
  let h_async = registry
    .register_server_tool(
      search_op_spec(),
      fetcher as &FetchHost,
      csrf_token=() => None,
      on_register_error=e => async_errs.push(e),
    )
    .unwrap()
  assert_true(registry.active_tool_names().contains("items_search"))
  (host.registered[1].on_async_error)("NotAllowedError: tools policy denied")
  assert_true(h_async.is_disposed())
  assert_false(registry.active_tool_names().contains("items_search"))
  assert_eq(async_errs, ["NotAllowedError: tools policy denied"])

  // Idempotent dispose frees name and allows clean re-registration.
  handle.dispose()
  handle.dispose()
  assert_true(handle.is_disposed())
  assert_true(host.registered[0].disposed)
  assert_eq(registry.active_tool_names(), [])

  // dispose_all cleans active imperative handles and frees their tool names.
  let handle2 = registry
    .register_server_tool(rename_op_spec(), fetcher as &FetchHost, csrf_token=() => {
      None
    })
    .unwrap()
  registry.dispose_all()
  assert_true(handle2.is_disposed())
  assert_eq(registry.active_tool_names(), [])
}

///|
test "WebMcpRegistry enforces M7-parity shape gates, exact success_status, W3C consequentialHint, and required empty array fail-closed" {
  let host = FakeModelContextHost::new()
  let registry = WebMcpRegistry::new(host as &ModelContextHost)
  let fetcher = FakeFetchHost::new(Ok((204, None)))

  // 1. Destructive DELETE 204 op emits W3C `consequentialHint: true` and succeeds on 204.
  let del_spec : @spec.OpSpec[Unit, Unit, Unit] = @spec.OpSpec::new(
    name="items_clear",
    summary="Clear items",
    effect=Destructive,
    input=@schema.empty_object(),
    output=@schema.empty_object(),
    http=@spec.HttpBind::new(Delete, "/items", success_status=204),
    webmcp=@spec.WebMcpBind::default(),
  )
  let _del_h = registry
    .register_server_tool(del_spec, fetcher as &FetchHost, csrf_token=() => {
      Some("tok")
    })
    .unwrap()
  let webmcp_json = host.registered[0].descriptor.to_webmcp_json().stringify()
  assert_true(webmcp_json.contains("\"consequentialHint\":true"))
  let mut del_ok = false
  host.executors.get("items_clear").unwrap()(Json::object(Map([])), res => {
    if res is Ok(_) {
      del_ok = true
    }
  })
  assert_true(del_ok)

  // 2. 204 response on a success_status=200 op with defaulted output MUST NOT fabricate Ok!
  let defaulted_spec : @spec.OpSpec[Unit, DefaultedOut, Unit] = @spec.OpSpec::new(
    name="items_defaulted",
    summary="Returns 200 JSON",
    effect=ReadOnly,
    input=@schema.empty_object(),
    output=defaulted_out_schema(),
    http=@spec.HttpBind::new(Get, "/defaulted", success_status=200),
    webmcp=@spec.WebMcpBind::default(),
  )
  let _def_h = registry
    .register_server_tool(defaulted_spec, fetcher as &FetchHost, csrf_token=() => {
      None
    })
    .unwrap()
  fetcher.next_result = Ok((204, None))
  let mut def_code = ""
  host.executors.get("items_defaulted").unwrap()(Json::object(Map([])), res => {
    if res is Err(f) {
      def_code = f.code
    }
  })
  assert_eq(def_code, "browser.unexpected_status")

  // 3. Reject non-object input, dynamic map, HEAD verb, nested-object GET, >64 char name, bad base_path.
  let non_obj_spec : @spec.OpSpec[String, RenameOut, Unit] = @spec.OpSpec::new(
    name="bad_non_obj",
    summary="Non-object",
    effect=ReadOnly,
    input=@schema.string(),
    output=rename_out_schema(),
    http=@spec.HttpBind::new(Get, "/x"),
    webmcp=@spec.WebMcpBind::default(),
  )
  assert_true(
    registry.register_server_tool(non_obj_spec, fetcher as &FetchHost, csrf_token=() => {
      None
    })
    is Err(_),
  )

  let dyn_map_spec : @spec.OpSpec[Map[String, String], RenameOut, Unit] = @spec.OpSpec::new(
    name="bad_dyn_map",
    summary="Dynamic map",
    effect=ReadOnly,
    input=@schema.map(@schema.string()),
    output=rename_out_schema(),
    http=@spec.HttpBind::new(Get, "/x"),
    webmcp=@spec.WebMcpBind::default(),
  )
  assert_true(
    registry.register_server_tool(dyn_map_spec, fetcher as &FetchHost, csrf_token=() => {
      None
    })
    is Err(_),
  )

  let head_spec : @spec.OpSpec[Unit, Unit, Unit] = @spec.OpSpec::new(
    name="bad_head",
    summary="HEAD verb",
    effect=ReadOnly,
    input=@schema.empty_object(),
    output=@schema.empty_object(),
    http=@spec.HttpBind::new(Head, "/x"),
    webmcp=@spec.WebMcpBind::default(),
  )
  assert_true(
    registry.register_server_tool(head_spec, fetcher as &FetchHost, csrf_token=() => {
      None
    })
    is Err(_),
  )

  let nested_get_schema : @schema.Schema[NestedQueryIn] = @schema.object(b => {
    let nested = b.req("nested", rename_out_schema(), s => s.nested)
    r => { nested: r.get(nested), }
  })
  let nested_get_spec : @spec.OpSpec[NestedQueryIn, RenameOut, Unit] = @spec.OpSpec::new(
    name="bad_nested_get",
    summary="Nested GET",
    effect=ReadOnly,
    input=nested_get_schema,
    output=rename_out_schema(),
    http=@spec.HttpBind::new(Get, "/x"),
    webmcp=@spec.WebMcpBind::default(),
  )
  assert_true(
    registry.register_server_tool(nested_get_spec, fetcher as &FetchHost, csrf_token=() => {
      None
    })
    is Err(_),
  )

  // >64-char tool name rejected
  let long_name = "a".repeat(65)
  let long_name_spec : @spec.OpSpec[Unit, Unit, Unit] = @spec.OpSpec::new(
    name=long_name,
    summary="Too long",
    effect=ReadOnly,
    input=@schema.empty_object(),
    output=@schema.empty_object(),
    http=@spec.HttpBind::new(Get, "/long"),
    webmcp=@spec.WebMcpBind::default(),
  )
  assert_true(
    registry.register_server_tool(long_name_spec, fetcher as &FetchHost, csrf_token=() => {
      None
    })
    is Err(_),
  )

  // Bad base_path (`?`, `#`, `..`, `%2e%2e`, trailing `/`) rejected
  for
    bad_base in [
      "/api?next=/evil", "/api#frag", "/api/../x", "/mount/%2e%2e", "/api/",
    ] {
    assert_true(
      registry.register_server_tool(
        search_op_spec(),
        fetcher as &FetchHost,
        csrf_token=() => None,
        base_path=bad_base,
      )
      is Err(_),
    )
  }

  // 4. Empty array on GET fails closed for `req`, non-empty `req_default`, AND `opt(Some([]))`,
  //    while allowing `req_default(..., [])` (provably lossless)!
  let req_arr_schema : @schema.Schema[ReqArrayIn] = @schema.object(b => {
    let tags = b.req("tags", @schema.array(@schema.string(min_len=1)), s => {
      s.tags
    })
    r => { tags: r.get(tags), }
  })
  let req_arr_spec : @spec.OpSpec[ReqArrayIn, RenameOut, Unit] = @spec.OpSpec::new(
    name="req_arr_get",
    summary="Required array GET",
    effect=ReadOnly,
    input=req_arr_schema,
    output=rename_out_schema(),
    http=@spec.HttpBind::new(Get, "/tags"),
    webmcp=@spec.WebMcpBind::default(),
  )
  match build_op_http_request(req_arr_spec, { tags: [], }) {
    Err(f) => assert_eq(f.code, "browser.unrepresentable_empty_array")
    Ok(_) => fail("expected unrepresentable_empty_array on required GET array")
  }

  let non_empty_def_schema : @schema.Schema[ReqArrayIn] = @schema.object(b => {
    let tags = b.req_default(
      "tags",
      @schema.array(@schema.string(min_len=1)),
      ["dflt"],
      s => s.tags,
    )
    r => { tags: r.get(tags), }
  })
  let non_empty_def_spec : @spec.OpSpec[ReqArrayIn, RenameOut, Unit] = @spec.OpSpec::new(
    name="non_empty_def_get",
    summary="Non-empty default array GET",
    effect=ReadOnly,
    input=non_empty_def_schema,
    output=rename_out_schema(),
    http=@spec.HttpBind::new(Get, "/tags"),
    webmcp=@spec.WebMcpBind::default(),
  )
  match build_op_http_request(non_empty_def_spec, { tags: [], }) {
    Err(f) => assert_eq(f.code, "browser.unrepresentable_empty_array")
    Ok(_) =>
      fail(
        "expected unrepresentable_empty_array on req_default with non-empty default",
      )
  }

  let opt_arr_schema : @schema.Schema[OptArrayIn] = @schema.object(b => {
    let tags = b.opt("tags", @schema.array(@schema.string(min_len=1)), s => {
      s.tags
    })
    r => { tags: r.get(tags), }
  })
  let opt_arr_spec : @spec.OpSpec[OptArrayIn, RenameOut, Unit] = @spec.OpSpec::new(
    name="opt_arr_get",
    summary="Optional array GET",
    effect=ReadOnly,
    input=opt_arr_schema,
    output=rename_out_schema(),
    http=@spec.HttpBind::new(Get, "/tags"),
    webmcp=@spec.WebMcpBind::default(),
  )
  match build_op_http_request(opt_arr_spec, { tags: Some([]), }) {
    Err(f) => assert_eq(f.code, "browser.unrepresentable_empty_array")
    Ok(_) => fail("expected unrepresentable_empty_array on opt Some([])")
  }
  assert_true(
    build_op_http_request(search_op_spec(), { q: None, tags: [], }) is Ok(_),
  )

  // 5. ClientTool rejects read_only=true + destructive=true contradiction and sync host denial.
  assert_true(
    registry.register_client_tool(
      name="contradictory_tool",
      description="Contradiction",
      input=search_in_schema(),
      output=rename_out_schema(),
      read_only=true,
      destructive=true,
      _ => Ok({ id: "1", title: "x", }),
    )
    is Err(_),
  )
  host.deny_reason = Some("SecurityError: denied")
  assert_true(
    registry.register_client_tool(
      name="denied_client",
      description="Denied",
      input=search_in_schema(),
      output=rename_out_schema(),
      _ => Ok({ id: "1", title: "x", }),
    )
    is Err(_),
  )
  host.deny_reason = None
  assert_false(registry.active_tool_names().contains("denied_client"))

  // 6. Fault::from_json hardening (413 -> Validation, 408 -> Transient, invalid status/retry_after ignored).
  let f413 = parse_fault_json(
    413,
    Some(
      Json::object(
        Map([
          ("code", Json::string("http.payload_too_large")),
          ("status", Json::number(200.0)),
          ("retry_after_ms", Json::number(-5.0)),
        ]),
      ),
    ),
  )
  assert_eq(f413.category, Validation)
  assert_eq(f413.retry_after_ms, None)
  let f408 = parse_fault_json(408, None)
  assert_eq(f408.category, Transient)
}

///|
test "decide_form_submit lifts hidden _csrf, enforces agent WebMCP/secret gates, and protects same-origin" {
  let spec = rename_op_spec()

  // 1. Human submit with enhancement disabled -> NativeSubmit
  assert_eq(
    decide_form_submit(
      spec,
      [("_csrf", "tok-1"), ("title", "Valid Title")],
      path_params=Map([("id", "ISS-1")]),
      agent_invoked=false,
      enhance_human_submit=false,
    ),
    NativeSubmit,
  )

  // 2. Hidden _csrf field lifted into X-CSRF-Token header when csrf_token provider is omitted
  //    AND stripped from the JSON body!
  match
    decide_form_submit(
      spec,
      [("_csrf", "tok-from-hidden"), ("title", "Agent Title")],
      path_params=Map([("id", "ISS-1")]),
      agent_invoked=true,
    ) {
    InterceptFetch(verb~, url~, headers~, body~, respond_to_agent~) => {
      assert_eq(verb, Patch)
      assert_eq(url, "/items/ISS-1")
      assert_true(headers.contains(("x-csrf-token", "tok-from-hidden")))
      assert_eq(
        body,
        Some(Json::object(Map([("title", Json::string("Agent Title"))]))),
      )
      assert_true(respond_to_agent)
    }
    _ => fail("expected InterceptFetch with lifted _csrf header")
  }

  // 2b. Duplicate _csrf is rejected in BOTH orders ([blank, tok] and [tok, blank])!
  for
    dup_pairs in [
      [("_csrf", ""), ("_csrf", "tok-1"), ("title", "Agent Title")],
      [("_csrf", "tok-1"), ("_csrf", ""), ("title", "Agent Title")],
    ] {
    match
      decide_form_submit(
        spec,
        dup_pairs,
        path_params=Map([("id", "ISS-1")]),
        agent_invoked=true,
      ) {
      RenderLocalFault(f, ..) => assert_eq(f.code, "input.duplicate_conflict")
      _ => fail("expected input.duplicate_conflict for duplicate _csrf")
    }
  }

  // 3. Unsafe verb with NO csrf token (neither header nor hidden _csrf):
  //    human falls back to NativeSubmit; agent fails closed with RenderLocalFault(auth.csrf_failed)!
  assert_eq(
    decide_form_submit(
      spec,
      [("title", "Human No Token")],
      path_params=Map([("id", "ISS-1")]),
      agent_invoked=false,
      csrf_token="   ",
    ),
    NativeSubmit,
  )
  match
    decide_form_submit(
      spec,
      [("title", "Agent No Token")],
      path_params=Map([("id", "ISS-1")]),
      agent_invoked=true,
      csrf_token="   ",
    ) {
    RenderLocalFault(f, respond_to_agent~) => {
      assert_eq(f.code, "auth.csrf_failed")
      assert_true(respond_to_agent)
    }
    _ =>
      fail("expected auth.csrf_failed RenderLocalFault for agent without token")
  }

  // 4. agent_invoked=true MUST fail closed on non-WebMCP and secret ops, while human works!
  let secret_schema : @schema.Schema[SecretIn] = @schema.object(b => {
    let pw = b.req(
      "password",
      @schema.string(min_len=8),
      s => s.password,
      secret=true,
    )
    r => { password: r.get(pw), }
  })
  let secret_plain_op : @spec.OpSpec[SecretIn, RenameOut, Unit] = @spec.OpSpec::new(
    name="auth_login",
    summary="Login",
    effect=Mutating,
    input=secret_schema,
    output=rename_out_schema(),
    http=@spec.HttpBind::new(Post, "/login"),
  )
  match
    decide_form_submit(
      secret_plain_op,
      [("_csrf", "tok-1"), ("password", "supersecretpw")],
      agent_invoked=true,
    ) {
    RenderLocalFault(f, respond_to_agent~) => {
      assert_eq(f.code, "webmcp.not_enabled")
      assert_true(respond_to_agent)
    }
    _ =>
      fail(
        "expected webmcp.not_enabled rejection on agent_invoked non-WebMCP op",
      )
  }
  assert_true(
    decide_form_submit(
      secret_plain_op,
      [("_csrf", "tok-1"), ("password", "supersecretpw")],
      agent_invoked=false,
    )
    is InterceptFetch(..),
  )

  // 5. Cross-origin base_path rejected fail-closed.
  match
    decide_form_submit(
      spec,
      [("_csrf", "tok-1"), ("title", "Valid Title")],
      path_params=Map([("id", "ISS-1")]),
      base_path="https://evil.example.com",
    ) {
    RenderLocalFault(fault, ..) =>
      assert_eq(fault.code, "browser.unsafe_base_path")
    _ => fail("expected unsafe_base_path fault")
  }
}

///|
/// A write whose result the browser cannot read must never be published as a
/// proven no-op: the server may already have committed it.
test "an unreadable result leaves a write unresolved and a read untouched" {
  let write = rename_op_spec()
  let read = search_op_spec()
  let failures : Array[(String, Result[(Int32, Json?), String])] = [
    // 1. The connection dropped, so the request may or may not have arrived.
    ("browser.network_error", Err("TypeError: Failed to fetch")),
    // 2. A gateway answered 504 with no Problem body, proving nothing.
    ("http.transient", Ok((504, None))),
    // 3. The server reported success but the payload does not match the output schema.
    ("browser.output_decode", Ok((200, Some({ "id": "ISS-1" })))),
  ]
  for failure in failures {
    let (code, result) = failure
    for
      (spec_effect, spec_name, expected) in [
        (@spec.Effect::Mutating, "items_rename", @spec.WriteOutcome::Unknown),
        (ReadOnly, "items_search", Known),
      ] {
      let host = FakeModelContextHost::new()
      let fetcher = FakeFetchHost::new(result)
      let registry = WebMcpRegistry::new(host)
      let seen : Ref[@spec.Fault?] = Ref(None)
      let registered = if spec_effect == ReadOnly {
        registry.register_server_tool(
          read,
          fetcher as &FetchHost,
          csrf_token=() => None,
          on_result=res => if res is Err(f) { seen.val = Some(f) },
        )
      } else {
        registry.register_server_tool(
          write,
          fetcher as &FetchHost,
          csrf_token=() => Some("tok"),
          on_result=res => if res is Err(f) { seen.val = Some(f) },
        )
      }
      let _ = registered.unwrap()
      let args : Json = if spec_effect == ReadOnly {
        { "tags": ["open"] }
      } else {
        { "id": "ISS-1", "title": "Renamed" }
      }
      host.executors.get(spec_name).unwrap()(args, _ => ())
      guard seen.val is Some(fault) else {
        fail("\{spec_name} should have failed on \{code}")
      }
      // The published code and category never change; only the retry advice does.
      assert_eq(fault.code, code, msg="\{spec_name} \{fault.message}")
      assert_eq(fault.write_outcome, expected, msg="\{spec_name} \{code}")
      if expected == Unknown {
        assert_eq(fault.retryable, false, msg="\{spec_name} \{code}")
        assert_eq(fault.retry_after_ms, None, msg="\{spec_name} \{code}")
        assert_true(fault.hint is Some(_), msg="\{spec_name} \{code}")
      }
    }
  }
}

///|
test "a server-sent problem and a pre-dispatch refusal keep their own verdict" {
  let write = rename_op_spec()
  let cases : Array[(Int32, Json?, String, @spec.WriteOutcome, Bool)] = [
    // The server spoke for itself: trust its explicit marker over any inference.
    (
      409,
      Some({
        "code": "revision_conflict",
        "status": 409,
        "retryable": false,
        "write_outcome": "known",
      }),
      "revision_conflict",
      Known,
      false,
    ),
    // Refused before the handler could run, so nothing was written.
    (403, None, "auth.forbidden", Known, false),
    (429, None, "http.rate_limited", Known, true),
  ]
  for entry in cases {
    let (status, body, code, expected, retryable) = entry
    let host = FakeModelContextHost::new()
    let fetcher = FakeFetchHost::new(Ok((status, body)))
    let registry = WebMcpRegistry::new(host)
    let seen : Ref[@spec.Fault?] = Ref(None)
    let _ = registry
      .register_server_tool(
        write,
        fetcher as &FetchHost,
        csrf_token=() => Some("tok"),
        on_result=res => if res is Err(f) { seen.val = Some(f) },
      )
      .unwrap()
    host.executors.get("items_rename").unwrap()(
      { "id": "ISS-1", "title": "Renamed" },
      _ => (),
    )
    guard seen.val is Some(fault) else {
      fail("expected a fault for \{status}")
    }
    assert_eq(
      (fault.code, fault.write_outcome, fault.retryable),
      (code, expected, retryable),
      msg=status.to_string(),
    )
  }
}
