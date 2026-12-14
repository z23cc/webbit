///|
#derive(Debug, Eq, ToJson, FromJson)
pub(all) enum IssueStatus {
  Open
  Closed
}

///|
pub fn issue_status_schema() -> @wb.Schema[IssueStatus] {
  @wb.enum_str(
    [("open", Open), ("closed", Closed)],
    desc="Issue lifecycle status",
  )
}

///|
#derive(Debug, Eq)
pub(all) struct PingOutput {
  status : String
}

///|
pub fn ping_output_schema() -> @wb.Schema[PingOutput] {
  @wb.object(desc="Service liveness response", b => {
    let status = b.req("status", @wb.string(min_len=1), s => s.status)
    r => { status: r.get(status), }
  })
}

///|
#derive(Debug, Eq)
pub(all) struct IssueView {
  id : String
  title : String
  status : IssueStatus
  tags : Array[String]
  revision : Int32
}

///|
pub fn issue_view_schema() -> @wb.Schema[IssueView] {
  @wb.object(desc="Issue record", b => {
    let id = b.req("id", @wb.string(min_len=1), s => s.id)
    let title = b.req("title", @wb.string(min_len=1), s => s.title)
    let status = b.req("status", issue_status_schema(), s => s.status)
    let tags = b.req("tags", @wb.array(@wb.string(min_len=1)), s => s.tags)
    let revision = b.req("revision", @wb.int(min=1), s => s.revision)
    r => {
      id: r.get(id),
      title: r.get(title),
      status: r.get(status),
      tags: r.get(tags),
      revision: r.get(revision),
    }
  })
}

///|
#derive(Debug, Eq)
pub(all) struct ListIssuesInput {
  status : IssueStatus?
  tags : Array[String]
  limit : Int32
}

///|
pub fn list_issues_input_schema() -> @wb.Schema[ListIssuesInput] {
  @wb.object(desc="Filter issues", b => {
    let status = b.opt(
      "status",
      issue_status_schema(),
      s => s.status,
      desc="Optional issue status filter",
    )
    let tags = b.req_default(
      "tags",
      @wb.array(@wb.string(min_len=1)),
      [],
      s => s.tags,
      desc="Filter by one or more tags",
    )
    let limit = b.req_default(
      "limit",
      @wb.int(min=1, max=100),
      20,
      s => s.limit,
      desc="Maximum number of issues to return",
    )
    r => { status: r.get(status), tags: r.get(tags), limit: r.get(limit), }
  })
}

///|
#derive(Debug, Eq)
pub(all) struct ListIssuesOutput {
  items : Array[IssueView]
}

///|
pub fn list_issues_output_schema() -> @wb.Schema[ListIssuesOutput] {
  @wb.object(desc="Matching issues", b => {
    let items = b.req("items", @wb.array(issue_view_schema()), s => s.items)
    r => { items: r.get(items), }
  })
}

///|
#derive(Debug, Eq)
pub(all) struct CreateIssueInput {
  title : String
  tags : Array[String]
  audit_token : String?
}

///|
pub fn create_issue_input_schema() -> @wb.Schema[CreateIssueInput] {
  @wb.object(desc="Create a new issue", b => {
    let title = b.req(
      "title",
      @wb.string(min_len=3, max_len=120, trim=true),
      s => s.title,
      desc="Human-readable issue title (3-120 characters)",
    )
    let tags = b.req_default(
      "tags",
      @wb.array(@wb.string(min_len=1)),
      [],
      s => s.tags,
      desc="Optional classification tags",
    )
    let audit_token = b.opt(
      "audit_token",
      @wb.string(min_len=4),
      s => s.audit_token,
      desc="Optional secret audit token (never echoed)",
      secret=true,
    )
    r => {
      title: r.get(title),
      tags: r.get(tags),
      audit_token: r.get(audit_token),
    }
  })
}

///|
#derive(Debug, Eq)
pub(all) struct RenameIssueInput {
  id : String
  title : String
  expected_revision : Int32?
}

///|
pub fn rename_issue_input_schema() -> @wb.Schema[RenameIssueInput] {
  rename_input_schema(conditional=true)
}

///|
fn rename_input_schema(conditional~ : Bool) -> @wb.Schema[RenameIssueInput] {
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
      desc="New unique issue title",
    )
    let expected = if conditional {
      Some(
        b.opt(
          "expected_revision",
          @wb.int(min=1),
          s => s.expected_revision,
          desc="Reject with 409 unless the issue is still at this revision",
        ),
      )
    } else {
      None
    }
    r => {
      id: r.get(id),
      title: r.get(title),
      expected_revision: match expected {
        Some(field) => r.get(field)
        None => None
      },
    }
  })
}

///|
#derive(Debug, Eq, ToJson, FromJson)
pub(all) enum ExportState {
  Running
  Completed
  Cancelled
}

///|
pub fn export_state_schema() -> @wb.Schema[ExportState] {
  @wb.enum_str(
    [("running", Running), ("completed", Completed), ("cancelled", Cancelled)],
    desc="Export job state",
  )
}

///|
#derive(Debug, Eq)
pub(all) struct ExportIdInput {
  export_id : String
}

///|
pub fn export_id_input_schema() -> @wb.Schema[ExportIdInput] {
  @wb.object(desc="Export job handle", b => {
    let export_id = b.req("export_id", @wb.string(min_len=1), s => s.export_id)
    r => { export_id: r.get(export_id), }
  })
}

///|
#derive(Debug, Eq)
pub(all) struct ExportJobView {
  export_id : String
  state : ExportState
  progress_pct : Int32
}

///|
pub fn export_job_view_schema() -> @wb.Schema[ExportJobView] {
  @wb.object(desc="Export job status", b => {
    let export_id = b.req("export_id", @wb.string(min_len=1), s => s.export_id)
    let state = b.req("state", export_state_schema(), s => s.state)
    let progress_pct = b.req("progress_pct", @wb.int(min=0, max=100), s => {
      s.progress_pct
    })
    r => {
      export_id: r.get(export_id),
      state: r.get(state),
      progress_pct: r.get(progress_pct),
    }
  })
}

///|
#derive(Debug, Eq)
pub(all) suberror IssueError {
  TitleTaken(title~ : String)
  NotFound(id~ : String)
  RevisionConflict(id~ : String, expected~ : Int32, actual~ : Int32)
  ExportNotFound(export_id~ : String)
}

///|
pub impl @wb.IntoFault for IssueError with fn fault(self) {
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
        hint="List issues via issues_list to find a valid id.",
        suggested_ops=["issues_list"],
      )
    RevisionConflict(id~, expected~, actual~) =>
      @wb.Fault::conflict(
        code="revision_conflict",
        message="issue '\{id}' changed to revision \{actual} after revision \{expected}",
        pointer="/expected_revision",
        hint="Reload the issue, review the newer title, then submit again.",
        suggested_ops=["issues_list"],
      )
    ExportNotFound(export_id~) =>
      @wb.Fault::not_found(
        code="export_not_found",
        message="export '\{export_id}' was not found",
        pointer="/export_id",
        hint="Submit a new export via issues_export_submit.",
        suggested_ops=["issues_export_submit"],
      )
  }
}

///|
pub fn ping_spec() -> @wb.OpSpec[Unit, PingOutput, IssueError] {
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

///|
pub fn list_issues_spec() -> @wb.OpSpec[
  ListIssuesInput,
  ListIssuesOutput,
  IssueError,
] {
  @wb.OpSpec::new(
    name="issues_list",
    toolset="issues",
    summary="List issues filtered by optional status and tags",
    effect=ReadOnly,
    idempotent=true,
    input=list_issues_input_schema(),
    output=list_issues_output_schema(),
    http=@wb.HttpBind::new(Get, "/issues"),
    mcp=@wb.McpBind::default(),
    webmcp=@wb.WebMcpBind::named(
      "issues_list",
      title="Search issues",
      auto_submit=true,
    ),
    input_samples=[{ status: Some(Open), tags: ["mcp"], limit: 10, }],
    output_samples=[
      {
        items: [
          {
            id: "ISS-1",
            title: "Initial issue",
            status: Open,
            tags: ["mcp"],
            revision: 1,
          },
        ],
      },
    ],
  )
}

///|
pub fn create_issue_spec() -> @wb.OpSpec[
  CreateIssueInput,
  IssueView,
  IssueError,
] {
  @wb.OpSpec::new(
    name="issues_create",
    toolset="issues",
    summary="Create a new issue in the caller's tenant",
    effect=Mutating,
    idempotent=false,
    input=create_issue_input_schema(),
    output=issue_view_schema(),
    http=@wb.HttpBind::new(Post, "/issues", success_status=201),
    mcp=@wb.McpBind::default(),
    input_samples=[
      { title: "Add HTTP router", tags: ["http"], audit_token: None, },
    ],
    output_samples=[
      {
        id: "ISS-2",
        title: "Add HTTP router",
        status: Open,
        tags: ["http"],
        revision: 1,
      },
    ],
    error_samples=[TitleTaken(title="Duplicate")],
  )
}

///|
pub fn rename_issue_spec() -> @wb.OpSpec[
  RenameIssueInput,
  IssueView,
  IssueError,
] {
  rename_op(rename_issue_input_schema(), sample_revision=Some(1))
}

///|
/// Render-only projection of `issues_rename` without `expected_revision`.
/// A form's revision travels in its action (SSR) or path params (WebMCP),
/// so neither people nor agents can edit or drop it.
pub fn rename_issue_form_spec() -> @wb.OpSpec[
  RenameIssueInput,
  IssueView,
  IssueError,
] {
  rename_op(rename_input_schema(conditional=false), sample_revision=None)
}

///|
fn rename_op(
  input : @wb.Schema[RenameIssueInput],
  sample_revision~ : Int32?,
) -> @wb.OpSpec[RenameIssueInput, IssueView, IssueError] {
  @wb.OpSpec::new(
    name="issues_rename",
    toolset="issues",
    summary="Rename an existing issue",
    effect=Mutating,
    idempotent=false,
    input~,
    output=issue_view_schema(),
    http=@wb.HttpBind::new(Patch, "/issues/{id}"),
    mcp=@wb.McpBind::default(),
    webmcp=@wb.WebMcpBind::named("issues_rename", title="Rename issue"),
    input_samples=[
      {
        id: "ISS-1",
        title: "Updated issue title",
        expected_revision: sample_revision,
      },
    ],
    output_samples=[
      {
        id: "ISS-1",
        title: "Updated issue title",
        status: Open,
        tags: ["mcp"],
        revision: 2,
      },
    ],
    error_samples=[
      TitleTaken(title="Taken"),
      NotFound(id="ISS-999"),
      RevisionConflict(id="ISS-1", expected=1, actual=2),
    ],
  )
}

///|
pub fn export_submit_spec() -> @wb.OpSpec[Unit, ExportJobView, IssueError] {
  @wb.OpSpec::new(
    name="issues_export_submit",
    toolset="exports",
    summary="Start an asynchronous issue export job",
    effect=Mutating,
    idempotent=false,
    input=@wb.empty_object(),
    output=export_job_view_schema(),
    http=@wb.HttpBind::new(Post, "/exports", success_status=202),
    mcp=@wb.McpBind::default(),
    input_samples=[()],
    output_samples=[{ export_id: "EXP-1", state: Running, progress_pct: 0, }],
  )
}

///|
pub fn export_status_spec() -> @wb.OpSpec[
  ExportIdInput,
  ExportJobView,
  IssueError,
] {
  @wb.OpSpec::new(
    name="issues_export_status",
    toolset="exports",
    summary="Inspect an export job's progress and terminal state",
    effect=ReadOnly,
    idempotent=true,
    input=export_id_input_schema(),
    output=export_job_view_schema(),
    http=@wb.HttpBind::new(Get, "/exports/{export_id}"),
    mcp=@wb.McpBind::default(),
    input_samples=[{ export_id: "EXP-1", }],
    output_samples=[
      { export_id: "EXP-1", state: Completed, progress_pct: 100, },
    ],
    error_samples=[ExportNotFound(export_id="EXP-404")],
  )
}

///|
pub fn export_cancel_spec() -> @wb.OpSpec[
  ExportIdInput,
  ExportJobView,
  IssueError,
] {
  @wb.OpSpec::new(
    name="issues_export_cancel",
    toolset="exports",
    summary="Cancel a running export job explicitly",
    effect=Mutating,
    idempotent=true,
    input=export_id_input_schema(),
    output=export_job_view_schema(),
    http=@wb.HttpBind::new(Post, "/exports/{export_id}/cancel"),
    mcp=@wb.McpBind::default(),
    input_samples=[{ export_id: "EXP-1", }],
    output_samples=[{ export_id: "EXP-1", state: Cancelled, progress_pct: 50, }],
    error_samples=[ExportNotFound(export_id="EXP-404")],
  )
}
