///|
/// Pure target-neutral domain contract (compiles on native, js, and wasm-gc
/// with zero `moonbitlang/async` or server-IO imports).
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
pub(all) suberror RenameIssueError {
  TitleTaken(title~ : String)
  NotFound(id~ : String)
}

///|
pub impl @wcontract.IntoFault for RenameIssueError with fn fault(self) {
  match self {
    TitleTaken(title~) =>
      @wcontract.Fault::conflict(
        code="title_taken",
        message="title '\{title}' is already used by another issue",
        pointer="/title",
        retryable=true,
        hint="Choose another title or inspect existing titles via issues_list.",
        suggested_ops=["issues_list"],
      )
    NotFound(id~) =>
      @wcontract.Fault::not_found(
        code="issue_not_found",
        message="issue '\{id}' was not found",
        pointer="/id",
        hint="Verify the issue id via issues_list.",
        suggested_ops=["issues_list"],
      )
  }
}

///|
pub fn rename_issue_input_schema() -> @schema.Schema[RenameIssueInput] {
  @schema.object(desc="Rename an existing issue", b => {
    let id = b.req(
      "id",
      @schema.string(min_len=1, trim=true),
      s => s.id,
      desc="Target issue identifier",
    )
    let title = b.req(
      "title",
      @schema.string(min_len=3, max_len=120, trim=true),
      s => s.title,
      desc="Replacement issue title",
    )
    let audit_token = b.opt(
      "audit_token",
      @schema.string(min_len=4),
      s => s.audit_token,
      desc="Optional sensitive audit token (redacted in traces)",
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
pub fn issue_view_schema() -> @schema.Schema[IssueView] {
  @schema.object(desc="Issue snapshot", b => {
    let id = b.req("id", @schema.string(min_len=1), s => s.id)
    let title = b.req("title", @schema.string(min_len=1), s => s.title)
    let revision = b.req("revision", @schema.int(min=1), s => s.revision)
    r => { id: r.get(id), title: r.get(title), revision: r.get(revision), }
  })
}

///|
pub fn rename_issue_spec() -> @wcontract.OpSpec[
  RenameIssueInput,
  IssueView,
  RenameIssueError,
] {
  @wcontract.OpSpec::new(
    name="issues_rename",
    toolset="issues",
    summary="Rename an existing issue owned by the caller's tenant",
    effect=Mutating,
    idempotent=false,
    input=rename_issue_input_schema(),
    output=issue_view_schema(),
    http={ verb: Patch, path: "/issues/{id}", },
    mcp={ tool_name: "issues_rename", },
    input_samples=[
      { id: "ISS-1", title: "Fix validation pointer", audit_token: None, },
    ],
    output_samples=[
      { id: "ISS-1", title: "Fix validation pointer", revision: 2, },
    ],
    error_samples=[TitleTaken(title="Existing"), NotFound(id="ISS-999")],
  )
}
