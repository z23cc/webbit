///|
fn assert_filtered_replacement(
  html : String,
  revision : String,
  nonce~ : String,
) -> Unit raise {
  assert_true(
    html.contains(
      "action=\"/ui/issues/ISS-51/rename?revision=\{revision}&amp;key=\{nonce}&amp;tags=last\"",
    ),
  )
  assert_eq(
    (
      html.contains(
        "<pre class=\"webbit-original-value\" data-original-for=\"title\">East &lt;Wing&gt;\nWest &amp; Hall</pre>",
      ),
      html.contains(">Replace title of ISS-51</button>"),
      html.contains(
        "<a href=\"/\" class=\"webbit-abandon-replace\">Abandon replacement</a>",
      ),
    ),
    (true, true, true),
    msg="expected the full original title, the replacement button, and the abandon link",
  )
}

///|
async fn check_filtered_rename_failure(
  draft : String,
  expected_status : Int32,
) -> Unit {
  let (router, _) = build_issues_stack(mount_workbench=true)
  assert_eq(router.verify(strict=true), [])
  let svc = IssueService::new()
  for i in 3..<51 {
    let id = "ISS-\{i}"
    svc.issues[id] = {
      id,
      title: "Issue \{i}",
      tags: [],
      status: Open,
      revision: 1,
    }
  }
  svc.issues["ISS-51"] = {
    id: "ISS-51",
    title: "East <Wing>\nWest & Hall",
    tags: ["last"],
    status: Open,
    revision: 1,
  }
  let revision = svc.issues["ISS-51"].revision.to_string()
  let before = svc.issues.copy()
  let mutations = svc.mutations
  let headers = [("cookie", "sid=editor-cookie")]
  let initial = router.handle(
    svc,
    @wb.HttpRequest::new(
      Get,
      "/",
      query=[("tags", "last"), ("selected", "ISS-51")],
      headers~,
    ),
  )
  assert_eq(initial.status, 200)
  let initial_html = initial.body_text().unwrap()
  assert_eq(initial_html.split("data-issue-id=").count(), 2)
  assert_true(initial_html.contains("data-issue-id=\"ISS-51\""))
  assert_filtered_replacement(initial_html, revision, nonce="k1")

  let response = router.handle(
    svc,
    @wb.HttpRequest::form(
      Post,
      "/ui/issues/ISS-51/rename",
      [("_csrf", DEMO_EDITOR_CSRF), ("title", draft)],
      query=[("revision", revision), ("key", "r1"), ("tags", "last")],
      headers=[..headers, ("origin", "https://app.example.com")],
    ),
  )
  assert_eq(response.status, expected_status)
  assert_eq(svc.issues, before)
  assert_eq(svc.mutations, mutations)
  let html = response.body_text().unwrap()
  assert_workbench_rename_input(html, draft)
  assert_filtered_replacement(html, revision, nonce="k2")
}

///|
async test "F2 workbench keeps a filtered ISS-51 replacement after a conflict" {
  check_filtered_rename_failure("Initial issue", 409)
}

///|
async test "F2 workbench keeps a filtered ISS-51 replacement after invalid input" {
  check_filtered_rename_failure("x", 422)
}
