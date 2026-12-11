///|
priv struct FakeRegistered {
  descriptor : ToolDescriptor
  mut disposed : Bool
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
) {
  if self.deny_reason is Some(reason) {
    return Err(reason)
  }
  let rec : FakeRegistered = { descriptor, disposed: false, }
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
priv struct SearchIn {
  q : String?
  tags : Array[String]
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
test "WebMcpRegistry registers server tool, routes typed PATCH with CSRF/Idempotency, maps 422 Fault, and disposes cleanly" {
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

  // Idempotent dispose frees name and allows clean re-registration.
  handle.dispose()
  handle.dispose()
  assert_true(handle.is_disposed())
  assert_true(host.registered[0].disposed)
  assert_eq(registry.active_tool_names(), [])

  let handle2 = registry
    .register_server_tool(rename_op_spec(), fetcher as &FetchHost, csrf_token=() => {
      None
    })
    .unwrap()
  assert_eq(registry.active_tool_names(), ["items_rename"])
  assert_eq(host.registered[0].descriptor.name, "items_rename")
  assert_eq(host.registered[0].descriptor.read_only, false)
  assert_eq(host.registered[0].descriptor.idempotent, true)
  registry.dispose_all()
  assert_true(handle2.is_disposed())
  assert_eq(registry.active_tool_names(), [])
}

///|
test "WebMcpRegistry enforces fail-closed security gates, ReadOnly header discipline, 204 DELETE, and ClientTool" {
  let host = FakeModelContextHost::new()
  let registry = WebMcpRegistry::new(host as &ModelContextHost)
  let fetcher = FakeFetchHost::new(
    Ok(
      (
        200,
        Some(
          Json::object(
            Map([("id", Json::string("1")), ("title", Json::string("Hit"))]),
          ),
        ),
      ),
    ),
  )

  // 1. ReadOnly GET tool encodes query string and NEVER sends X-CSRF-Token or Idempotency-Key.
  let _h = registry
    .register_server_tool(
      search_op_spec(),
      fetcher as &FetchHost,
      csrf_token=() => Some("should-not-send"),
      idempotency_key=() => Some("should-not-send-either"),
    )
    .unwrap()
  let search_exec = host.executors.get("items_search").unwrap()
  search_exec(
    Json::object(
      Map([
        ("q", Json::string("bug fix")),
        ("tags", Json::array([Json::string("p1"), Json::string("ui")])),
      ]),
    ),
    _ => (),
  )
  assert_eq(fetcher.calls[0].verb, Get)
  assert_eq(fetcher.calls[0].url, "/items?q=bug%20fix&tags=p1&tags=ui")
  assert_eq(fetcher.calls[0].body, None)
  assert_false(fetcher.calls[0].headers.any(h => h.0 == "x-csrf-token"))
  assert_false(fetcher.calls[0].headers.any(h => h.0 == "idempotency-key"))

  // 2. Duplicate tool name (imperative vs imperative AND imperative vs declarative) rejected.
  assert_true(
    registry.register_server_tool(search_op_spec(), fetcher as &FetchHost, csrf_token=() => {
      None
    })
    is Err(_),
  )
  assert_true(registry.reserve_declarative_name("items_rename") is Ok(_))
  assert_true(
    registry.register_server_tool(rename_op_spec(), fetcher as &FetchHost, csrf_token=() => {
      None
    })
    is Err(_),
  )
  registry.release_declarative_name("items_rename")

  // 3. Reject missing WebMcpBind, unsafe auto_submit, and secret-bearing schema.
  let no_webmcp : @spec.OpSpec[RenameIn, RenameOut, Unit] = @spec.OpSpec::new(
    name="no_wm",
    summary="No WebMCP",
    effect=Mutating,
    input=rename_in_schema(),
    output=rename_out_schema(),
    http=@spec.HttpBind::new(Post, "/items"),
  )
  assert_true(
    registry.register_server_tool(no_webmcp, fetcher as &FetchHost, csrf_token=() => {
      None
    })
    is Err(_),
  )
  let bad_auto : @spec.OpSpec[RenameIn, RenameOut, Unit] = @spec.OpSpec::new(
    name="bad_auto",
    summary="Bad auto",
    effect=Mutating,
    input=rename_in_schema(),
    output=rename_out_schema(),
    http=@spec.HttpBind::new(Post, "/items"),
    webmcp=@spec.WebMcpBind::default(auto_submit=true),
  )
  assert_true(
    registry.register_server_tool(bad_auto, fetcher as &FetchHost, csrf_token=() => {
      None
    })
    is Err(_),
  )
  let secret_schema : @schema.Schema[SecretIn] = @schema.object(b => {
    let pw = b.req(
      "password",
      @schema.string(min_len=8),
      s => s.password,
      secret=true,
    )
    r => { password: r.get(pw), }
  })
  let secret_op : @spec.OpSpec[SecretIn, RenameOut, Unit] = @spec.OpSpec::new(
    name="secret_op",
    summary="Secret",
    effect=Mutating,
    input=secret_schema,
    output=rename_out_schema(),
    http=@spec.HttpBind::new(Post, "/login"),
    webmcp=@spec.WebMcpBind::default(),
  )
  assert_true(
    registry.register_server_tool(secret_op, fetcher as &FetchHost, csrf_token=() => {
      None
    })
    is Err(_),
  )

  // 4. 204 No Content DELETE op decodes Unit / empty_object cleanly.
  let del_spec : @spec.OpSpec[Unit, Unit, Unit] = @spec.OpSpec::new(
    name="items_clear",
    summary="Clear items",
    effect=Destructive,
    input=@schema.empty_object(),
    output=@schema.empty_object(),
    http=@spec.HttpBind::new(Delete, "/items", success_status=204),
    webmcp=@spec.WebMcpBind::default(),
  )
  fetcher.next_result = Ok((204, None))
  let _del_h = registry
    .register_server_tool(del_spec, fetcher as &FetchHost, csrf_token=() => {
      Some("tok")
    })
    .unwrap()
  let mut del_ok = false
  host.executors.get("items_clear").unwrap()(Json::object(Map([])), res => {
    if res is Ok(_) {
      del_ok = true
    }
  })
  assert_true(del_ok)

  // 5. Permissions-Policy / host rejection leaves active_names clean.
  host.deny_reason = Some("SecurityError: Permissions-Policy blocks WebMCP")
  assert_true(
    registry.register_client_tool(
      name="tab_filter",
      description="Filter locally",
      input=search_in_schema(),
      output=rename_out_schema(),
      _ => Ok({ id: "local", title: "filtered", }),
    )
    is Err(_),
  )
  assert_false(registry.active_tool_names().contains("tab_filter"))

  // 6. ClientTool executes purely locally with zero fetch calls.
  host.deny_reason = None
  let fetch_before = fetcher.calls.length()
  let _client_h = registry
    .register_client_tool(
      name="tab_filter",
      description="Filter locally",
      input=search_in_schema(),
      output=rename_out_schema(),
      inp => Ok({ id: "local", title: inp.q.unwrap_or("all"), }),
    )
    .unwrap()
  let mut client_out : Result[Json, @spec.Fault]? = None
  host.executors.get("tab_filter").unwrap()(
    Json::object(Map([("q", Json::string("urgent"))])),
    res => client_out = Some(res),
  )
  assert_eq(fetcher.calls.length(), fetch_before)
  assert_eq(
    client_out,
    Some(
      Ok(
        Json::object(
          Map([("id", Json::string("local")), ("title", Json::string("urgent"))]),
        ),
      ),
    ),
  )
}

///|
test "decide_form_submit enforces same-origin, CSRF, local validation, and non-privilege agentInvoked routing" {
  let spec = rename_op_spec()

  // 1. Human submit with enhancement disabled -> NativeSubmit
  assert_eq(
    decide_form_submit(
      spec,
      [("title", "Valid Title")],
      path_params=Map([("id", "ISS-1")]),
      agent_invoked=false,
      enhance_human_submit=false,
    ),
    NativeSubmit,
  )

  // 2. Agent submit -> InterceptFetch with respond_to_agent=true and X-CSRF-Token
  match
    decide_form_submit(
      spec,
      [("_csrf", "ignored-by-json"), ("title", "Agent Title")],
      path_params=Map([("id", "ISS-1")]),
      agent_invoked=true,
      csrf_token="csrf-hdr",
    ) {
    InterceptFetch(verb~, url~, headers~, body~, respond_to_agent~) => {
      assert_eq(verb, Patch)
      assert_eq(url, "/items/ISS-1")
      assert_true(headers.contains(("x-csrf-token", "csrf-hdr")))
      assert_eq(
        body,
        Some(Json::object(Map([("title", Json::string("Agent Title"))]))),
      )
      assert_true(respond_to_agent)
    }
    _ => fail("expected InterceptFetch")
  }

  // 3. Invalid short title -> RenderLocalFault (zero network round-trip)
  match
    decide_form_submit(
      spec,
      [("title", "x")],
      path_params=Map([("id", "ISS-1")]),
      agent_invoked=true,
    ) {
    RenderLocalFault(fault, respond_to_agent~) => {
      assert_eq(fault.category, Validation)
      assert_true(respond_to_agent)
    }
    _ => fail("expected RenderLocalFault")
  }

  // 4. Cross-origin base_path rejected fail-closed.
  match
    decide_form_submit(
      spec,
      [("title", "Valid Title")],
      path_params=Map([("id", "ISS-1")]),
      base_path="https://evil.example.com",
    ) {
    RenderLocalFault(fault, ..) =>
      assert_eq(fault.code, "browser.unsafe_base_path")
    _ => fail("expected unsafe_base_path fault")
  }
}
