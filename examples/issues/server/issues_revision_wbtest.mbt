///|
fn revision_patch(
  title : String,
  key : String,
  expected_revision? : Int32,
) -> @wb.HttpRequest {
  let body = Map([("title", Json::string(title))])
  if expected_revision is Some(revision) {
    body["expected_revision"] = Json::number(revision.to_double())
  }
  @wb.HttpRequest::json(Patch, "/issues/ISS-2", Json::object(body), headers=[
    ("authorization", "Bearer editor-tok"),
    ("idempotency-key", key),
  ])
}

///|
fn assert_revision_conflict(response : @wb.HttpResponse) -> Unit raise {
  let body = response.body_text().unwrap()
  assert_eq(response.status, 409, msg=body)
  let fault = @wb.Fault::from_json(@json.parse(body), fallback_status=409).unwrap()
  assert_eq(fault.code, "revision_conflict")
  assert_eq(fault.pointer, Some("/expected_revision"))
}

///|
async test "Issues PATCH requires an expected revision and rejects stale ones" {
  assert_eq(build_issues_app().verify(strict=true), [])
  let (router, _) = build_issues_stack()
  let svc = IssueService::new()

  let first = router.handle(
    svc,
    revision_patch("Conditional rename", "conditional", expected_revision=1),
  )
  assert_eq(first.status, 200)
  assert_eq(svc.issues["ISS-2"].title, "Conditional rename")
  assert_eq(svc.issues["ISS-2"].revision, 2)
  assert_eq(svc.mutations, 1)

  let before = svc.issues.copy()
  assert_revision_conflict(
    router.handle(
      svc,
      revision_patch("Stale title", "stale", expected_revision=1),
    ),
  )
  assert_eq(svc.issues, before)
  assert_eq(svc.mutations, 1)

  // No caller may opt out of the version check: an omitted revision is a
  // validation error, never an unconditional overwrite.
  let unconditional = router.handle(
    svc,
    revision_patch("Unconditional rename", "unconditional"),
  )
  let body = unconditional.body_text().unwrap()
  assert_eq(unconditional.status, 422, msg=body)
  let fault = @wb.Fault::from_json(@json.parse(body), fallback_status=422).unwrap()
  assert_eq(fault.field_errors[0].pointer, "/expected_revision")
  assert_eq(svc.issues, before)
  assert_eq(svc.mutations, 1)
}

///|
async test "Issues PATCH checks revisions after the concurrent write delay" {
  let (router, _) = build_issues_stack()
  let svc = IssueService::new()
  svc.set_slow_ms(40)
  let responses : Array[@wb.HttpResponse] = []
  @async.with_task_group(group => {
    group.spawn_bg(() => {
      responses.push(
        router.handle(
          svc,
          revision_patch("First writer", "first", expected_revision=1),
        ),
      )
    })
    group.spawn_bg(() => {
      responses.push(
        router.handle(
          svc,
          revision_patch("Second writer", "second", expected_revision=1),
        ),
      )
    })
  })

  assert_eq(responses.length(), 2)
  let successes = responses.filter(r => r.status == 200)
  assert_eq(successes.length(), 1)
  assert_revision_conflict(responses.filter(r => r.status != 200)[0])
  assert_eq(
    @api.issue_view_schema().decode(
      @json.parse(successes[0].body_text().unwrap()),
    ),
    Ok(svc.issues["ISS-2"]),
  )
  assert_eq(svc.issues["ISS-2"].revision, 2)
  assert_eq(svc.mutations, 1)
}

///|
async test "Issues SSR keeps a stale draft on the latest action and replays a completed form" {
  let (router, _) = build_issues_stack(mount_workbench=true)
  assert_eq(router.verify(strict=true), [])
  let svc = IssueService::new()
  // Each form carries its own replay key, so the reloaded form submits under a
  // key of its own instead of inheriting the stale form's.
  let stale_query = [("revision", "1"), ("key", "r1"), ("status", "closed")]
  let current_query = [("revision", "2"), ("key", "k1"), ("status", "closed")]
  let draft = "Keep this draft"

  let other = router.handle(
    svc,
    revision_patch("Other editor's title", "other", expected_revision=1),
  )
  assert_eq(other.status, 200)
  let before = svc.issues.copy()
  let stale = m21_submit_closed_rename(router, svc, stale_query, draft)
  let html = stale.body_text().unwrap()
  assert_eq(stale.status, 409, msg=html)
  assert_eq(stale.header("content-type"), Some("text/html; charset=utf-8"))
  assert_true(html.contains("changed to revision 2 after revision 1"))
  assert_workbench_rename_input(html, draft)
  // A settled conflict wrote nothing and moved the action to revision 2, so the
  // error page carries a freshly minted key instead of the stale form's.
  assert_true(
    html.contains(
      "action=\"/ui/issues/ISS-2/rename?revision=2&amp;key=k1&amp;status=closed\"",
    ),
  )
  assert_eq(svc.issues, before)
  assert_eq(svc.mutations, 1)

  let submitted = m21_submit_closed_rename(router, svc, current_query, draft)
  assert_eq(submitted.status, 303)
  assert_eq(svc.issues["ISS-2"].title, draft)
  let later = router.handle(
    svc,
    revision_patch("A newer title", "later", expected_revision=3),
  )
  assert_eq(later.status, 200)
  let after = svc.issues.copy()

  let replay = m21_submit_closed_rename(router, svc, current_query, draft)
  assert_eq(replay.status, 303)
  assert_eq(replay.header("location"), submitted.header("location"))
  assert_eq(svc.issues, after)
  assert_eq(svc.mutations, 3)
}

///|
async test "Issues SSR owns the revision and rejects a form body override" {
  let (router, _) = build_issues_stack(mount_workbench=true)
  let svc = IssueService::new()
  let page = m21_get_workbench(router, svc, [("selected", "ISS-2")])
  let html = page.body_text().unwrap()
  assert_eq(page.status, 200)
  assert_true(
    html.contains("action=\"/ui/issues/ISS-2/rename?revision=1&amp;key=k1\""),
  )
  assert_false(html.contains("name=\"expected_revision\""))

  let before = svc.issues.copy()
  let response = router.handle(
    svc,
    @wb.HttpRequest::form(
      Post,
      "/ui/issues/ISS-2/rename",
      [
        ("_csrf", DEMO_EDITOR_CSRF),
        ("title", "Forged revision"),
        ("expected_revision", "1"),
      ],
      query=[("revision", "1"), ("key", "r1")],
      headers=[
        ("cookie", "sid=editor-cookie"),
        ("origin", "https://app.example.com"),
      ],
    ),
  )
  let error_html = response.body_text().unwrap()
  assert_eq(response.status, 422, msg=error_html)
  assert_true(error_html.contains("supplied in both path and form body"))
  assert_true(error_html.contains("expected_revision"))
  assert_eq(svc.issues, before)
  assert_eq(svc.mutations, 0)
}

///|
test "rename samples round-trip through the form projection that hides the revision" {
  let spec = @api.rename_issue_spec()
  assert_false(spec.input_samples.is_empty())
  for sample in spec.input_samples {
    // Mandatory, so no caller can submit an unconditional rename.
    assert_true(sample.expected_revision > 0)
    // Exactly the two values the SSR route and the WebMCP bridge supply out of
    // band; the form itself only carries `title`.
    assert_eq(
      spec.input.roundtrips_via_form(sample, Set(["id", "expected_revision"])),
      Ok(()),
    )
  }
}

///|
async fn mcp_rename_fault(
  router : @wb.Router[IssueService],
  svc : IssueService,
  arguments : Json,
  replay_key : String,
) -> @tk.FaultView {
  let payload : Json = {
    "jsonrpc": "2.0",
    "id": 1,
    "method": "tools/call",
    "params": {
      "name": "issues_rename",
      "arguments": arguments,
      "_meta": { "idempotencyKey": Json::string(replay_key) },
    },
  }
  let response = router.handle(
    svc,
    @wb.HttpRequest::json(Post, "/mcp", payload, headers=[
      ("authorization", "Bearer editor-tok"),
      ("mcp-protocol-version", "2025-11-25"),
    ]),
  )
  assert_eq(response.status, 200)
  let body = parse_json_body(response)
  guard body
    is {
      "result": { "isError": True, "_meta": { "webbit_fault": raw, .. }, .. },
      ..
    } else {
    fail("expected a structured MCP tool fault: \{body.stringify()}")
  }
  @tk.FaultView::from_json(raw).unwrap()
}

///|
async test "Issues MCP rename requires an expected revision" {
  let (router, _) = build_issues_stack()
  let svc = IssueService::new()
  let before = svc.issues.copy()
  let fault = mcp_rename_fault(
    router,
    svc,
    { "id": "ISS-2", "title": "Missing revision" },
    "missing-revision",
  )
  assert_eq(fault.status, 422)
  assert_eq(fault.code, "input.invalid")
  assert_true(
    fault.field_errors.any(error => error.pointer == "/expected_revision"),
  )
  assert_eq(svc.issues, before)
  assert_eq(svc.mutations, 0)
}

///|
/// The replay key of the single rename form a page rendered, asserting it
/// stands at `revision`.
fn rendered_rename_nonce_at(
  page : @wb.HttpResponse,
  revision : Int32,
) -> String raise {
  let html = page.body_text().unwrap()
  let action = "action=\"/ui/issues/ISS-2/rename?revision=\{revision}&amp;key="
  let parts = html.split(action).collect()
  assert_eq(parts.length(), 2, msg=html)
  let nonce = parts[1].split("&amp;status=closed\"").collect()
  assert_eq(nonce.length(), 2)
  let key = nonce[0].to_owned()
  assert_true(@ui.is_form_nonce(key))
  key
}

///|
fn rendered_rename_nonce(page : @wb.HttpResponse) -> String raise {
  assert_eq(page.status, 200)
  rendered_rename_nonce_at(page, 1)
}

///|
async test "Independent SSR rename forms reject a stale revision across HTML, HTTP, and MCP" {
  let (router, _) = build_issues_stack(mount_workbench=true)
  let svc = IssueService::new()
  let selection = [("selected", "ISS-2"), ("status", "closed")]
  let first_key = rendered_rename_nonce(
    m21_get_workbench(router, svc, selection),
  )
  let second_key = rendered_rename_nonce(
    m21_get_workbench(router, svc, selection),
  )
  assert_true(first_key != second_key)
  assert_eq(svc.mutations, 0)

  let first = m21_submit_closed_rename(
    router,
    svc,
    [("revision", "1"), ("key", first_key), ("status", "closed")],
    "First form wins",
  )
  assert_eq(first.status, 303, msg=first.body_text().unwrap_or(""))
  assert_eq(svc.issues["ISS-2"].title, "First form wins")
  assert_eq(svc.issues["ISS-2"].revision, 2)
  assert_eq(svc.mutations, 1)

  let before = svc.issues.copy()
  let second = m21_submit_closed_rename(
    router,
    svc,
    [("revision", "1"), ("key", second_key), ("status", "closed")],
    "Second form is stale",
  )
  let error_html = second.body_text().unwrap()
  assert_eq(second.status, 409, msg=error_html)
  assert_eq(second.header("content-type"), Some("text/html; charset=utf-8"))
  assert_true(error_html.contains("changed to revision 2 after revision 1"))
  assert_eq(svc.issues, before)
  assert_eq(svc.mutations, 1)

  assert_revision_conflict(
    router.handle(
      svc,
      revision_patch("Stale HTTP draft", "stale-http", expected_revision=1),
    ),
  )
  assert_eq(svc.issues, before)
  assert_eq(svc.mutations, 1)

  let fault = mcp_rename_fault(
    router,
    svc,
    { "id": "ISS-2", "title": "Stale MCP draft", "expected_revision": 1 },
    "stale-mcp",
  )
  assert_eq(fault.status, 409)
  assert_eq(fault.code, "revision_conflict")
  assert_eq(fault.pointer, Some("/expected_revision"))
  assert_eq(fault.write_outcome, Known)
  assert_eq(svc.issues, before)
  assert_eq(svc.mutations, 1)
}

///|
test "rename nonce rejects empty, separator, whitespace, and overlength strings" {
  let max_nonce = "a".repeat(64)
  assert_true(@ui.is_form_nonce("aZ09-"))
  assert_true(@ui.is_form_nonce(max_nonce))
  for nonce in ["", "a b", "a/b", "a&b", max_nonce + "a"] {
    assert_false(@ui.is_form_nonce(nonce), msg=nonce)
  }
}

///|
async test "An SSR validation failure redraws the draft at its starting revision" {
  // With the browser bundle served, the page must also tell hydration which
  // revision the rendered form stands at.
  let (router, _) = build_issues_stack(
    mount_workbench=true,
    web_asset_js=b"// stub",
  )
  let svc = IssueService::new()
  let selection = [("selected", "ISS-2"), ("status", "closed")]
  let key = rendered_rename_nonce(m21_get_workbench(router, svc, selection))

  // Another writer moves the issue on while this draft is being typed.
  let other = router.handle(
    svc,
    revision_patch("Other editor's title", "other", expected_revision=1),
  )
  assert_eq(other.status, 200)
  assert_eq(svc.issues["ISS-2"].revision, 2)
  let before = svc.issues.copy()

  // Too short for `title`, so nothing is written and nothing about the
  // concurrent write is shown.
  let invalid = m21_submit_closed_rename(
    router,
    svc,
    [("revision", "1"), ("key", key), ("status", "closed")],
    "ab",
  )
  let html = invalid.body_text().unwrap()
  assert_eq(invalid.status, 422, msg=html)
  assert_workbench_rename_input(html, "ab")
  assert_false(html.contains("changed to revision 2"))
  assert_eq(svc.issues, before)
  assert_eq(svc.mutations, 1)

  // The correction is still written against revision 1: adopting revision 2
  // here would let it overwrite a title its author was never shown.
  let retry_key = rendered_rename_nonce_at(invalid, 1)
  assert_true(retry_key != key)
  assert_eq(html.split("data-pinned-revision=\"1\"").collect().length(), 2)
  let corrected = m21_submit_closed_rename(
    router,
    svc,
    [("revision", "1"), ("key", retry_key), ("status", "closed")],
    "A corrected title",
  )
  assert_eq(corrected.status, 409, msg=corrected.body_text().unwrap())
  assert_eq(svc.issues, before)
  assert_eq(svc.mutations, 1)

  // Only the conflict tells the person the issue moved on, so only its redraw
  // starts from the revision they just read.
  let conflict_html = corrected.body_text().unwrap()
  assert_true(conflict_html.contains("changed to revision 2 after revision 1"))
  let resume_key = rendered_rename_nonce_at(corrected, 2)
  let resumed = m21_submit_closed_rename(
    router,
    svc,
    [("revision", "2"), ("key", resume_key), ("status", "closed")],
    "A corrected title",
  )
  assert_eq(resumed.status, 303, msg=resumed.body_text().unwrap_or(""))
  assert_eq(svc.issues["ISS-2"].title, "A corrected title")
  assert_eq(svc.mutations, 2)
}
