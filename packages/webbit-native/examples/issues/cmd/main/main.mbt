///|
#derive(Debug, Eq)
enum RunMode {
  Http
  Stdio
  Help
}

///|
#derive(Debug, Eq)
struct CliOptions {
  mode : RunMode
  addr : String
  allowed_origins : Array[String]
  explicit_origins : Bool
  progressive_threshold : Int32?
  web_asset : String?
  subject : String
  tenant : String
  scopes : Array[String]
}

///|
extern "C" fn exit_process(code : Int32) -> Unit = "exit"

///|
fn parse_non_negative_int32(raw : String) -> Int32? {
  let s = raw.trim().to_owned()
  if s.length() == 0 {
    return None
  }
  let mut acc = 0L
  for c in s {
    let n = c.to_int()
    if n < '0'.to_int() || n > '9'.to_int() {
      return None
    }
    acc = acc * 10L + (n - '0'.to_int()).to_int64()
    if acc > 2_147_483_647L {
      return None
    }
  }
  Some(acc.to_int())
}

///|
fn parse_scopes_csv(raw : String) -> Array[String] {
  let out : Array[String] = []
  for part in raw.split(",") {
    let trimmed = part.to_owned().trim().to_owned()
    if trimmed != "" {
      out.push(trimmed)
    }
  }
  out
}

///|
fn derive_default_http_origins(addr : String) -> Array[String] {
  let chars = addr.to_array()
  let mut last_colon : Int32? = None
  for i = 0; i < chars.length(); i = i + 1 {
    if chars[i] == ':' {
      last_colon = Some(i)
    }
  }
  if last_colon is Some(idx) {
    let hb = StringBuilder()
    for i = 0; i < idx; i = i + 1 {
      hb.write_char(chars[i])
    }
    let pb = StringBuilder()
    for i = idx + 1; i < chars.length(); i = i + 1 {
      pb.write_char(chars[i])
    }
    let host = hb.to_string().trim().to_owned()
    let port_str = pb.to_string().trim().to_owned()
    if parse_non_negative_int32(port_str) is Some(port) && port > 0 {
      if host == "127.0.0.1" || host == "localhost" {
        return ["http://127.0.0.1:\{port}", "http://localhost:\{port}"]
      }
      if host != "" {
        return ["http://\{host}:\{port}"]
      }
    }
  }
  ["https://app.example.com"]
}

///|
fn parse_cli_args(args : Array[String]) -> Result[CliOptions, String] {
  let mut mode : RunMode = Http
  let mut addr = "127.0.0.1:8080"
  let allowed_origins : Array[String] = []
  let mut progressive_threshold : Int32? = None
  let mut web_asset : String? = None
  let mut subject = "local-agent"
  let mut tenant = "acme"
  let mut scopes : Array[String] = ["issues:read", "issues:write"]

  let mut i = 0
  while i < args.length() {
    let arg = args[i]
    match arg {
      "--http" => {
        mode = Http
        i += 1
      }
      "--stdio" => {
        mode = Stdio
        i += 1
      }
      "--help" | "-h" => {
        mode = Help
        i += 1
      }
      "--addr" => {
        if i + 1 >= args.length() {
          return Err("--addr requires a host:port value")
        }
        addr = args[i + 1]
        i += 2
      }
      "--allowed-origin" => {
        if i + 1 >= args.length() {
          return Err("--allowed-origin requires an origin URL")
        }
        allowed_origins.push(args[i + 1])
        i += 2
      }
      "--progressive-threshold" => {
        if i + 1 >= args.length() {
          return Err("--progressive-threshold requires a non-negative integer")
        }
        match parse_non_negative_int32(args[i + 1]) {
          Some(n) => progressive_threshold = Some(n)
          None =>
            return Err("invalid --progressive-threshold value '\{args[i + 1]}'")
        }
        i += 2
      }
      "--web-asset" => {
        if i + 1 >= args.length() {
          return Err("--web-asset requires a path to the compiled web.js file")
        }
        web_asset = Some(args[i + 1])
        i += 2
      }
      "--subject" => {
        if i + 1 >= args.length() {
          return Err("--subject requires a value")
        }
        subject = args[i + 1]
        i += 2
      }
      "--tenant" => {
        if i + 1 >= args.length() {
          return Err("--tenant requires a value")
        }
        tenant = args[i + 1]
        i += 2
      }
      "--scopes" => {
        if i + 1 >= args.length() {
          return Err("--scopes requires a comma-separated list")
        }
        scopes = parse_scopes_csv(args[i + 1])
        i += 2
      }
      other => return Err("unknown argument '\{other}'")
    }
  }

  let explicit_origins = allowed_origins.length() > 0
  let effective_origins = if explicit_origins {
    allowed_origins
  } else {
    derive_default_http_origins(addr)
  }
  Ok({
    mode,
    addr,
    allowed_origins: effective_origins,
    explicit_origins,
    progressive_threshold,
    web_asset,
    subject,
    tenant,
    scopes,
  })
}

///|
fn usage_text() -> String {
  let buf = StringBuilder()
  buf.write_string(
    "webbit-issues — Reference agent-first HTTP + SSR/WebMCP + MCP server\n\n",
  )
  buf.write_string("Usage:\n")
  buf.write_string(
    "  webbit-issues --http [--addr 127.0.0.1:8080] [--allowed-origin URL] [--progressive-threshold N] [--web-asset PATH]\n",
  )
  buf.write_string(
    "  webbit-issues --stdio [--subject ID] [--tenant ID] [--scopes a,b] [--progressive-threshold N]\n\n",
  )
  buf.write_string(
    "HTTP mode serves the SSR/WebMCP workbench (GET /, POST /ui/demo-login, POST /ui/issues/*, optional GET /assets/web.js), REST (/ping, /issues, /exports, SSE), /llms.txt, /openapi.json, and Streamable HTTP POST /mcp.\n",
  )
  buf.write_string(
    "STDIO mode serves MCP JSON-RPC 2.0 on stdin/stdout with diagnostics written strictly to stderr.\n",
  )
  buf.to_string()
}

///|
async fn write_stderr(msg : String) -> Unit {
  @stdio.stderr.write(@utf8.encode(msg)) catch {
    _ => ()
  }
}

///|
async fn main {
  let raw_args = @env.args()
  let cli_args : Array[String] = []
  for i = 1; i < raw_args.length(); i = i + 1 {
    cli_args.push(raw_args[i])
  }
  let opts = match parse_cli_args(cli_args) {
    Ok(o) => o
    Err(msg) => {
      write_stderr("error: \{msg}\n\n\{usage_text()}")
      exit_process(2)
      return
    }
  }
  if opts.mode == Help {
    write_stderr(usage_text())
    return
  }

  let exposure : @wb.ExposureMode = match opts.progressive_threshold {
    Some(n) => Progressive(threshold=n)
    None => Direct
  }
  let svc = @srv.IssueService::new()

  match opts.mode {
    Http => {
      let web_asset_js : Bytes? = match opts.web_asset {
        Some(path) => {
          let data = @fs.read_file(path) catch {
            err => {
              write_stderr(
                "error: failed to read --web-asset '\{path}': \{err}\n",
              )
              exit_process(1)
              return
            }
          }
          Some(data.binary())
        }
        None => None
      }
      let (router, _mcp) = @srv.build_issues_stack(
        exposure~,
        allowed_origins=opts.allowed_origins,
        mount_workbench=true,
        web_asset_js?,
      )
      let server = @rt.NativeHttpServer::bind(router, svc, addr=opts.addr)
      // Emit readiness banner to stderr so scripts can parse the bound port cleanly.
      write_stderr(
        "webbit-issues listening on http://127.0.0.1:\{server.port()}\n",
      )
      server.serve()
    }
    Stdio => {
      let (_router, mcp) = @srv.build_issues_stack(
        exposure~,
        allowed_origins=opts.allowed_origins,
        mount_workbench=false,
      )
      let identity = @wb.Identity::new(
        subject=opts.subject,
        tenant=opts.tenant,
        scopes=opts.scopes,
      )
      let session = @wb.StdioSession::new(mcp, identity~)
      @rt.serve_stdio(session, svc)
    }
    Help => ()
  }
}
