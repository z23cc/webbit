///|
struct DemoAuth {}

///|
fn writer(subject : String, tenant : String) -> @wb.Identity {
  @wb.Identity::new(subject~, tenant~, scopes=["stock:read", "stock:write"])
}

///|
impl @wb.Authenticator for DemoAuth with fn authenticate(_, input) {
  match input.headers_all("authorization") {
    [] => Anonymous
    ["Bearer alice"] => Authenticated(writer("alice", "north"), via=Bearer)
    ["Bearer bob"] => Authenticated(writer("bob", "north"), via=Bearer)
    ["Bearer south"] => Authenticated(writer("alice", "south"), via=Bearer)
    ["Bearer reader"] =>
      Authenticated(
        @wb.Identity::new(subject="reader", tenant="north", scopes=[
          "stock:read",
        ]),
        via=Bearer,
      )
    _ => Invalid(Unauthenticated("unknown demo identity"))
  }
}

///|
fn application(ledger : Ledger) -> @wb.App[Unit] {
  let app : @wb.App[Unit] = @wb.App::new()
  app.add(
    @wb.bind(@api.get_spec(), @wb.Policy::require_scopes(["stock:read"]), (
      p,
      item,
    ) => ledger.get(p.tenant, item.id)),
  )
  app.add(
    @wb.bind(@api.take_spec(), @wb.Policy::require_scopes(["stock:write"]), (
      p,
      input,
    ) => ledger.take(p, input)),
  )
  app
}

///|
async fn main {
  let args = @env.args()
  guard args.length() == 3 &&
    (args[1] == "--http" || args[1] == "--stdio") &&
    args[2] != "" &&
    args[2] != ":memory:" else {
    fail("Usage: ledger (--http | --stdio) DATABASE_FILE")
  }
  let ledger = Ledger::open(args[2])
  let app = application(ledger)
  let deps = @wb.RuntimeDeps::new(
    idempotency=ledger as &@wb.IdempotencyStore,
    replay_ttl_ms=0,
  )
  let mcp = @wb.McpServer::new(
    app,
    config=@wb.McpConfig::new(
      server_info=@wb.ServerInfo::new(name="stock-ledger", version="0.1.0"),
      deps~,
    ),
  )
  if args[1] == "--stdio" {
    let session = @wb.StdioSession::new(mcp, identity=writer("alice", "north"))
    @rt.serve_stdio(session, ())
    return
  }
  let router = @wb.Router::new(
    app,
    authenticator=DemoAuth::{ } as &@wb.Authenticator,
    config=@wb.RouterConfig::new(deps~, mcp_mount=mcp.http_mount()),
  )
  assert_eq(router.verify(strict=true), [])
  let server = @rt.NativeHttpServer::bind(router, (), addr="127.0.0.1:0")
  defer server.close()
  @stdio.stderr.write(@utf8.encode("http://127.0.0.1:\{server.port()}\n"))
  server.serve()
}
