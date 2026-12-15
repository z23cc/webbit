///|
test "F2 strict WebMCP verification rejects a multiline title sample" {
  let input = @api.rename_issue_input_schema()
  for title in ["East  Wing", "East\nWing"] {
    let sample : @api.RenameIssueInput = {
      id: "ISS-1",
      title,
      expected_revision: 1,
    }
    let roundtrip = input.roundtrips_via_form(sample, Set(["id"]))
    let spec : @wb.OpSpec[
      @api.RenameIssueInput,
      @api.PingOutput,
      @api.IssueError,
    ] = @wb.OpSpec::new(
      name="verify_title_prefill",
      summary="Verify title prefill",
      effect=Mutating,
      input~,
      output=@api.ping_output_schema(),
      http=@wb.HttpBind::new(Patch, "/issues/{id}"),
      webmcp=@wb.WebMcpBind::default(),
      input_samples=[sample],
      output_samples=[{ status: "ok", }],
    )
    let app : @wb.App[Unit] = @wb.App::new()
    app.add(
      @wb.bind(spec, @wb.Policy::public_unit(), (_, _) => { status: "ok", }),
    )
    let issues = app.verify(strict=true)
    if title.contains("\n") {
      guard roundtrip is Err(message) else {
        fail("expected multiline title to fail form round-trip")
      }
      assert_true(message.contains("'/title'"))
      assert_eq(issues.map(i => i.code), [
        "verify.webmcp_form_roundtrip_mismatch",
      ])
      assert_eq(issues[0].op_name, "verify_title_prefill")
      assert_true(issues[0].message.contains("'/title'"))
    } else {
      assert_eq(roundtrip, Ok(()))
      assert_eq(issues, [])
    }
  }
}

///|
fn assert_workbench_rename_input(html : String, title : String) -> Unit raise {
  let inputs = html
    .split("<input ")
    .filter(tag => tag.has_prefix("id=\"rename-field-title\" name=\"title\""))
    .collect()
  assert_eq(inputs.length(), 1)
  let control = inputs[0].split(">").next().unwrap()
  if title == "" {
    assert_false(control.contains(" value="))
  } else {
    assert_true(control.contains(" value=\"\{title}\""))
  }
}

///|
fn assert_workbench_replacement(
  html : String,
  draft : String,
  revision : Int32,
  nonce~ : String,
) -> Unit raise {
  assert_true(
    html.contains(
      "<pre class=\"webbit-original-value\" data-original-for=\"title\">East &lt;Wing&gt;\nWest &amp; Hall</pre>",
    ),
  )
  assert_true(html.contains("class=\"webbit-replace-note\""))
  assert_true(
    html.contains(
      "<a href=\"/\" class=\"webbit-abandon-replace\">Abandon replacement</a>",
    ),
  )
  assert_true(
    html.contains(
      "action=\"/ui/issues/ISS-1/rename?revision=\{revision}&amp;key=\{nonce}\"",
    ),
  )
  assert_true(html.contains(">Replace title of ISS-1</button>"))
  assert_eq(html.split("toolname=\"issues_rename\"").count(), 2)
  assert_workbench_rename_input(html, draft)
}

///|
async test "F2 workbench replaces multiline titles only after a valid explicit submit" {
  let (router, _) = build_issues_stack(mount_workbench=true)
  assert_eq(router.verify(strict=true), [])
  let svc = IssueService::new()
  let original = "East <Wing>\nWest & Hall"
  let app = build_issues_app()
  let seed = app.call(
    @api.rename_issue_spec(),
    svc,
    { id: "ISS-1", title: original, expected_revision: 1, },
    principal=@wb.Principal::from_bearer(
      @wb.Identity::new(subject="agent-alice", scopes=["issues:write"]),
    ),
  )
  let stored = match seed {
    Ok(issue) => issue
    Err(f) => fail("could not store multiline title: \{f.code}: \{f.message}")
  }
  assert_eq(stored.title, original)
  let before = svc.issues.copy()
  let mutations = svc.mutations
  let headers = [("cookie", "sid=editor-cookie")]
  let selected = @wb.HttpRequest::new(
    Get,
    "/",
    query=[("selected", "ISS-1")],
    headers~,
  )
  let workbench = router.handle(svc, selected)
  assert_eq(workbench.status, 200)
  assert_workbench_replacement(
    workbench.body_text().unwrap(),
    "",
    stored.revision,
    nonce="k1",
  )

  let replacement = "东区  展厅"
  // Every error page mints its own retry key, so no two submissions share one.
  let cases = [
    ("", 422, "k2"),
    (before["ISS-2"].title, 409, "k3"),
    (replacement, 303, ""),
  ]
  for entry in cases {
    let (title, status, retry_nonce) = entry
    let response = router.handle(
      svc,
      @wb.HttpRequest::form(
        Post,
        "/ui/issues/ISS-1/rename",
        [("_csrf", DEMO_EDITOR_CSRF), ("title", title)],
        query=[("revision", stored.revision.to_string()), ("key", "r1")],
        headers=[..headers, ("origin", "https://app.example.com")],
      ),
    )
    assert_eq(response.status, status)
    if status == 303 {
      assert_eq(response.header("location"), Some("/?selected=ISS-1"))
      let expected = before.copy()
      expected["ISS-1"] = {
        ..stored,
        title: replacement,
        revision: stored.revision + 1,
      }
      assert_eq(svc.issues, expected)
      assert_eq(svc.mutations, mutations + 1)
    } else {
      assert_eq(svc.issues, before)
      assert_eq(svc.mutations, mutations)
      let html = response.body_text().unwrap()
      assert_true(html.contains("role=\"alert\""))
      assert_workbench_replacement(
        html,
        title,
        stored.revision,
        nonce=retry_nonce,
      )
    }
  }

  let ordinary = router.handle(svc, selected)
  assert_eq(ordinary.status, 200)
  let html = ordinary.body_text().unwrap()
  assert_workbench_rename_input(html, replacement)
  assert_true(html.contains(">Rename ISS-1</button>"))
  assert_false(html.contains("webbit-original-value"))
  assert_false(html.contains("webbit-replace-note"))
  assert_false(html.contains("webbit-abandon-replace"))
}

///|
async test "F2 workbench keeps the GET filter form with a trailing blank draft tag" {
  let (router, _) = build_issues_stack(mount_workbench=true)
  let response = router.handle(
    IssueService::new(),
    @wb.HttpRequest::new(Get, "/", query=[("tags", "x"), ("tags", "")], headers=[
      ("cookie", "sid=editor-cookie"),
    ]),
  )
  assert_eq(response.status, 200)
  let html = response.body_text().unwrap()
  assert_true(
    html
    .split("<input ")
    .any(row => {
      let attrs = row.split(">").next().unwrap()
      attrs.contains("name=\"limit\"") && attrs.contains("value=\"20\"")
    }),
  )
  assert_true(html.contains("toolname=\"issues_list\""))
  assert_true(
    html.contains("id=\"filter-item-0-tags\" name=\"tags\" value=\"x\""),
  )
  assert_true(
    html.contains("id=\"filter-item-1-tags\" name=\"tags\" value=\"\""),
  )
  assert_false(html.contains("id=\"filter-item-2-tags\""))
  assert_false(html.contains("role=\"alert\""))
}
