// Emit a `Contract IR` document on stdout and nothing else, so
// `tools/webbit-tsgen` can be driven straight from a live MoonBit app instead
// of a checked-in snapshot that can silently go stale.

///|
/// A surface renders its IR as the caller that can see all of it. Discovery is
/// filtered by `Access`, so exporting anonymously would silently drop every
/// authenticated write.
fn render(surface : String) -> Json? {
  match surface {
    "issues" =>
      Some(
        @wb.render_contract_ir(
          @srv.build_issues_app(),
          @wb.DiscoveryConfig::new(
            title="Issues API",
            version="1.0.0",
            description="Reference agent-first issue tracker",
          ),
          principal=@wb.Principal::from_stdio_launcher(
            subject="contract-ir-exporter",
            tenant="acme",
            scopes=["issues:read", "issues:write"],
          ),
          deps=@wb.RuntimeDeps::new(
            idempotency=@wb.MemoryIdempotencyStore::new(now_ms=() => 0L)
              as &@wb.IdempotencyStore,
          ),
        ),
      )
    "taskdesk" =>
      Some(
        @wb.render_contract_ir(
          @taskdesk.build_taskdesk_app(),
          @taskdesk.taskdesk_discovery_config(),
          principal=@taskdesk.taskdesk_principal(),
          deps=@wb.RuntimeDeps::new(
            idempotency=@wb.MemoryIdempotencyStore::new(now_ms=() => 0L)
              as &@wb.IdempotencyStore,
          ),
        ),
      )
    _ => None
  }
}

///|
fn main {
  let args = @env.args()
  let surface = if args.length() > 1 { args[1] } else { "" }
  match render(surface) {
    Some(ir) => println(ir.stringify(indent=2))
    None => {
      println("usage: contract_ir <issues|taskdesk>")
      @env.exit(2)
    }
  }
}
