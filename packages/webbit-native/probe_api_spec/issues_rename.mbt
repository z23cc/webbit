///|
#derive(Debug, Eq)
pub(all) struct RenameIssueInput {
  id : String
  title : String
  audit_token : String?
}

///|
#derive(Debug, Eq)
pub(all) struct IssueView {
  id : String
  title : String
  revision : Int32
}

///|
#derive(Debug, Eq)
pub(all) struct PingOutput {
  status : String
}

///|
#derive(Debug, Eq)
pub(all) suberror RenameIssueError {
  TitleTaken(title~ : String)
  NotFound(id~ : String)
}

///|
pub impl @wb.IntoFault for RenameIssueError with fn fault(self) {
  match self {
    TitleTaken(title~) =>
      @wb.Fault::conflict(
        code="title_taken",
        message="title '\{title}' is already used by another issue",
        pointer="/title",
        retryable=false,
        hint="Choose another title or inspect existing titles via issues_list.",
        suggested_ops=["issues_list"],
      )
    NotFound(id~) =>
      @wb.Fault::not_found(
        code="issue_not_found",
        message="issue '\{id}' was not found",
        pointer="/id",
        hint="Verify the issue id via issues_list.",
        suggested_ops=["issues_list"],
      )
  }
}

///|
pub fn rename_issue_input_schema() -> @wb.Schema[RenameIssueInput] {
  @wb.object(desc="Rename an existing issue", b => {
    let id = b.req(
      "id",
      @wb.string(min_len=1, trim=true),
      s => s.id,
      desc="Target issue identifier",
    )
    let title = b.req(
      "title",
      @wb.string(min_len=3, max_len=120, trim=true),
      s => s.title,
      desc="Replacement issue title",
    )
    let audit_token = b.opt(
      "audit_token",
      @wb.string(min_len=4),
      s => s.audit_token,
      desc="Optional sensitive audit token",
      secret=true,
    )
    r => {
      id: r.get(id),
      title: r.get(title),
      audit_token: r.get(audit_token),
    }
  })
}

///|
pub fn issue_view_schema() -> @wb.Schema[IssueView] {
  @wb.object(desc="Issue snapshot", b => {
    let id = b.req("id", @wb.string(min_len=1), s => s.id)
    let title = b.req("title", @wb.string(min_len=1), s => s.title)
    let revision = b.req("revision", @wb.int(min=1), s => s.revision)
    r => { id: r.get(id), title: r.get(title), revision: r.get(revision), }
  })
}

///|
pub fn ping_output_schema() -> @wb.Schema[PingOutput] {
  @wb.object(desc="Service liveness response", b => {
    let status = b.req("status", @wb.string(min_len=1), s => s.status)
    r => { status: r.get(status), }
  })
}

///|
pub fn rename_issue_spec() -> @wb.OpSpec[
  RenameIssueInput,
  IssueView,
  RenameIssueError,
] {
  @wb.OpSpec::new(
    name="issues_rename",
    toolset="issues",
    summary="Rename an existing issue owned by the caller's tenant",
    effect=Mutating,
    idempotent=false,
    input=rename_issue_input_schema(),
    output=issue_view_schema(),
    http=@wb.HttpBind::new(Patch, "/issues/{id}"),
    mcp=@wb.McpBind::default(),
    input_samples=[
      { id: "ISS-1", title: "Fix validation pointer", audit_token: None, },
    ],
    output_samples=[
      { id: "ISS-1", title: "Fix validation pointer", revision: 2, },
    ],
    error_samples=[TitleTaken(title="Existing"), NotFound(id="ISS-999")],
  )
}

///|
pub fn list_issues_spec() -> @wb.OpSpec[Unit, IssueView, RenameIssueError] {
  @wb.OpSpec::new(
    name="issues_list",
    toolset="issues",
    summary="List visible issues for the caller's tenant",
    effect=ReadOnly,
    idempotent=true,
    input=@wb.empty_object(),
    output=issue_view_schema(),
    http=@wb.HttpBind::new(Get, "/issues"),
    mcp=@wb.McpBind::default(),
    input_samples=[()],
    output_samples=[{ id: "ISS-1", title: "Initial title", revision: 1, }],
  )
}

///|
pub fn ping_spec() -> @wb.OpSpec[Unit, PingOutput, RenameIssueError] {
  @wb.OpSpec::new(
    name="system_ping",
    toolset="system",
    summary="Check service liveness",
    effect=ReadOnly,
    idempotent=true,
    input=@wb.empty_object(),
    output=ping_output_schema(),
    http=@wb.HttpBind::new(Get, "/ping"),
    mcp=@wb.McpBind::default(),
    input_samples=[()],
    output_samples=[{ status: "ok", }],
  )
}
