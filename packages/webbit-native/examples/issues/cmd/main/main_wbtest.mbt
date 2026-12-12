///|
test "parse_cli_args supports --http, --stdio, ephemeral --addr, origins, scopes, and progressive mode" {
  match parse_cli_args([]) {
    Ok(opts) => {
      assert_eq(opts.mode, Http)
      assert_eq(opts.addr, "127.0.0.1:8080")
      assert_eq(opts.allowed_origins, [
        "http://127.0.0.1:8080", "http://localhost:8080",
      ])
      assert_eq(opts.progressive_threshold, None)
      assert_eq(opts.web_asset, None)
    }
    Err(e) => abort(e)
  }
  match
    parse_cli_args([
      "--http", "--addr", "127.0.0.1:0", "--allowed-origin", "https://ui.local",
      "--progressive-threshold", "5", "--web-asset", "/tmp/web.js",
    ]) {
    Ok(opts) => {
      assert_eq(opts.mode, Http)
      assert_eq(opts.addr, "127.0.0.1:0")
      assert_eq(opts.allowed_origins, ["https://ui.local"])
      assert_eq(opts.progressive_threshold, Some(5))
      assert_eq(opts.web_asset, Some("/tmp/web.js"))
    }
    Err(e) => abort(e)
  }
  match
    parse_cli_args([
      "--stdio", "--subject", "agent-cli", "--tenant", "acme", "--scopes", "issues:read, issues:write",
    ]) {
    Ok(opts) => {
      assert_eq(opts.mode, Stdio)
      assert_eq(opts.subject, "agent-cli")
      assert_eq(opts.tenant, "acme")
      assert_eq(opts.scopes, ["issues:read", "issues:write"])
    }
    Err(e) => abort(e)
  }
  assert_true(parse_cli_args(["--unknown"]) is Err(_))
  assert_true(parse_cli_args(["--progressive-threshold", "-1"]) is Err(_))
}
