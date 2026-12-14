///|
test "parse_cli_args supports --http, --stdio, ephemeral --addr, origins, scopes, and progressive mode" {
  match parse_cli_args([]) {
    Ok(opts) => {
      assert_eq(opts.mode, Http)
      assert_eq(opts.addr, "127.0.0.1:8080")
      assert_eq(opts.allowed_origins, [
        "http://127.0.0.1:8080", "http://localhost:8080",
      ])
      assert_eq(opts.explicit_origins, false)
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
      assert_eq(opts.explicit_origins, true)
      assert_eq(resolve_http_origins(opts, "127.0.0.1:54321"), [
        "https://ui.local",
      ])
      assert_eq(opts.progressive_threshold, Some(5))
      assert_eq(opts.web_asset, Some("/tmp/web.js"))
    }
    Err(e) => abort(e)
  }
  match parse_cli_args(["--http", "--addr", "127.0.0.1:0"]) {
    Ok(opts) => {
      assert_eq(opts.explicit_origins, false)
      assert_eq(opts.allowed_origins, [])
      assert_eq(resolve_http_origins(opts, "127.0.0.1:54321"), [
        "http://127.0.0.1:54321", "http://localhost:54321",
      ])
      assert_eq(format_listen_url("127.0.0.1:54321"), "http://127.0.0.1:54321")
    }
    Err(e) => abort(e)
  }
  match parse_cli_args(["--http", "--addr", "127.0.0.1:80"]) {
    Ok(opts) => {
      assert_eq(opts.allowed_origins, ["http://127.0.0.1", "http://localhost"])
      assert_eq(resolve_http_origins(opts, "127.0.0.1:80"), [
        "http://127.0.0.1", "http://localhost",
      ])
      assert_eq(format_listen_url("127.0.0.1:80"), "http://127.0.0.1")
    }
    Err(e) => abort(e)
  }
  match parse_cli_args(["--http", "--addr", "[0:0:0:0:0:0:0:1]:0"]) {
    Ok(opts) => {
      assert_eq(opts.explicit_origins, false)
      assert_eq(resolve_http_origins(opts, "[::1]:56436"), [
        "http://[::1]:56436", "http://localhost:56436",
      ])
      assert_eq(format_listen_url("[::1]:56436"), "http://[::1]:56436")
      assert_eq(format_listen_url("[::1]:80"), "http://[::1]")
    }
    Err(e) => abort(e)
  }
  assert_eq(derive_default_http_origins("[0:0:0:0:0:0:0:1]:80"), [
    "http://[::1]", "http://localhost",
  ])
  assert_eq(derive_default_http_origins("[0:0:0:0:0:0:0:0]:8080"), [
    "http://[::1]:8080", "http://127.0.0.1:8080", "http://localhost:8080",
  ])
  assert_eq(derive_default_http_origins("[::ffff:127.0.0.1]:8080"), [
    "http://[::ffff:7f00:1]:8080",
  ])
  assert_eq(
    derive_default_http_origins(
      "[2001:0DB8:0000:0001:0002:0003:0004:0005]:8080",
    ),
    ["http://[2001:db8:0:1:2:3:4:5]:8080"],
  )
  assert_eq(derive_default_http_origins("[::1%lo0]:8080"), [
    "http://[::1]:8080", "http://localhost:8080",
  ])
  assert_eq(derive_http_origins_for_port("0.0.0.0:80", 80), [
    "http://127.0.0.1", "http://localhost",
  ])
  assert_eq(derive_http_origins_for_port("example.local:80", 80), [
    "http://example.local",
  ])
  assert_eq(derive_http_origins_for_port("[::1]:8080", 8080), [
    "http://[::1]:8080", "http://localhost:8080",
  ])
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
