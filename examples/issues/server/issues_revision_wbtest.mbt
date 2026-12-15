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
  let current_query = [("revision", "2"), ("key", "r2"), ("status", "closed")]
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
  assert_true(
    html.contains(
      "action=\"/ui/issues/ISS-2/rename?revision=2&amp;key=r1&amp;status=closed\"",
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
