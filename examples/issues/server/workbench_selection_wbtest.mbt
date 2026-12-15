///|
async fn m21_get_workbench(
  router : @wb.Router[IssueService],
  svc : IssueService,
  query : Array[(String, String)],
) -> @wb.HttpResponse {
  router.handle(
    svc,
    @wb.HttpRequest::new(Get, "/", query~, headers=[
      ("cookie", "sid=editor-cookie"),
    ]),
  )
}

///|
async fn m21_submit_closed_rename(
  router : @wb.Router[IssueService],
  svc : IssueService,
  query : Array[(String, String)],
  title : String,
) -> @wb.HttpResponse {
  router.handle(
    svc,
    @wb.HttpRequest::form(
      Post,
      "/ui/issues/ISS-2/rename",
      [("_csrf", DEMO_EDITOR_CSRF), ("title", title)],
      query~,
      headers=[
        ("cookie", "sid=editor-cookie"),
        ("origin", "https://app.example.com"),
      ],
    ),
  )
}

///|
fn m21_assert_selected_closed(
  html : String,
  issue : @api.IssueView,
  nonce~ : String,
) -> Unit raise {
  assert_eq(html.split("toolname=\"issues_rename\"").count(), 2)
  assert_true(html.contains("data-selected=\"ISS-2\""))
  assert_true(html.contains("ISS-2: \{issue.title}"))
  assert_workbench_rename_input(html, issue.title)
  assert_true(
    html.contains(
      "action=\"/ui/issues/ISS-2/rename?revision=\{issue.revision}&amp;key=\{nonce}&amp;status=closed\"",
    ),
  )
}

///|
async test "M21 workbench lists issues without selecting a rename target" {
  let (router, _) = build_issues_stack(mount_workbench=true)
  assert_eq(router.verify(strict=true), [])
  let svc = IssueService::new()
  let all = m21_get_workbench(router, svc, [])
  assert_eq(all.status, 200)
  let all_html = all.body_text().unwrap()
  assert_eq(all_html.split("data-issue-id=").count(), 3)
  assert_false(all_html.contains("toolname=\"issues_rename\""))
  assert_false(all_html.contains("data-selected="))

  let closed = m21_get_workbench(router, svc, [("status", "closed")])
  assert_eq(closed.status, 200)
  let closed_html = closed.body_text().unwrap()
  assert_eq(closed_html.split("data-issue-id=").count(), 2)
  assert_true(closed_html.contains("data-issue-id=\"ISS-2\""))
  assert_true(
    closed_html.contains("href=\"/?status=closed&amp;selected=ISS-2\""),
  )
  assert_false(closed_html.contains("toolname=\"issues_rename\""))
  assert_false(closed_html.contains("data-selected="))
}

///|
async test "M21 workbench accepts exactly one selected issue in the current results" {
  let (router, _) = build_issues_stack(mount_workbench=true)
  assert_eq(router.verify(strict=true), [])
  let svc = IssueService::new()
  let selected = m21_get_workbench(router, svc, [
    ("status", "closed"),
    ("selected", "ISS-2"),
  ])
  assert_eq(selected.status, 200)
  // Each rendered form mints its own replay nonce; this is the service's first.
  m21_assert_selected_closed(
    selected.body_text().unwrap(),
    svc.issues["ISS-2"],
    nonce="k1",
  )

  for
    selection in [
      [("selected", "ISS-2"), ("selected", "ISS-2")],
      [("selected", "")],
      [("selected", "ISS-1")],
    ] {
    let rejected = m21_get_workbench(
      router,
      svc,
      [("status", "closed"), ..selection],
    )
    let html = rejected.body_text().unwrap()
    assert_eq(rejected.status, 422, msg=html)
    assert_false(html.contains("toolname=\"issues_rename\""))
    assert_false(html.contains("/rename?revision="))
  }
}

///|
async test "M21 selected workbench rename replays the same write and refreshes its revision" {
  let (router, _) = build_issues_stack(mount_workbench=true)
  assert_eq(router.verify(strict=true), [])
  let svc = IssueService::new()
  let before = svc.issues.copy()
  let mutations = svc.mutations
  let revision = before["ISS-2"].revision
  let query = [
    ("revision", revision.to_string()),
    ("key", "r1"),
    ("status", "closed"),
  ]
  let title = "Closed ticket updated"
  for _ in 0..<2 {
    let response = m21_submit_closed_rename(router, svc, query, title)
    assert_eq(response.status, 303)
    assert_eq(
      response.header("location"),
      Some("/?status=closed&selected=ISS-2"),
    )
    assert_eq(svc.mutations, mutations + 1)
  }
  let conflict = m21_submit_closed_rename(router, svc, query, "Different title")
  assert_eq(conflict.status, 409)
  assert_eq(svc.mutations, mutations + 1)
  let expected = before.copy()
  expected["ISS-2"] = { ..before["ISS-2"], title, revision: revision + 1, }
  assert_eq(svc.issues, expected)

  let refreshed = m21_get_workbench(router, svc, [
    ("status", "closed"),
    ("selected", "ISS-2"),
  ])
  assert_eq(refreshed.status, 200)
  // The conflicting third submit already consumed a retry key for its error page.
  m21_assert_selected_closed(
    refreshed.body_text().unwrap(),
    expected["ISS-2"],
    nonce="k2",
  )
}

///|
async test "M21 workbench rename requires a revision, a replay key and a target in the submitted filter" {
  let (router, _) = build_issues_stack(mount_workbench=true)
  assert_eq(router.verify(strict=true), [])
  let svc = IssueService::new()
  let before = svc.issues.copy()
  let mutations = svc.mutations
  let revision = before["ISS-2"].revision.to_string()
  for
    query in [
      [("status", "closed"), ("key", "r1")],
      [("revision", revision), ("key", "r1"), ("status", "open")],
      [("revision", revision), ("status", "closed")],
      [("revision", revision), ("key", "bad key"), ("status", "closed")],
      [
        ("revision", revision),
        ("key", "r1"),
        ("key", "r2"),
        ("status", "closed"),
      ],
    ] {
    let response = m21_submit_closed_rename(
      router, svc, query, "Rejected rename",
    )
    assert_eq(response.status, 422)
    assert_eq(svc.issues, before)
    assert_eq(svc.mutations, mutations)
  }
}
