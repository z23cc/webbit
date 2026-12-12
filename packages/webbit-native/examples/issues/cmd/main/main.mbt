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
fn format_http_origin(host : String, port : Int32) -> String {
  if port == 80 {
    "http://\{host}"
  } else {
    "http://\{host}:\{port}"
  }
}

///|
fn parse_hex_u16(raw : String) -> Int32? {
  if raw.length() == 0 || raw.length() > 4 {
    return None
  }
  let mut acc = 0
  for c in raw {
    let v = if c >= '0' && c <= '9' {
      c.to_int() - '0'.to_int()
    } else if c >= 'a' && c <= 'f' {
      10 + (c.to_int() - 'a'.to_int())
    } else if c >= 'A' && c <= 'F' {
      10 + (c.to_int() - 'A'.to_int())
    } else {
      return None
    }
    acc = (acc << 4) | v
  }
  Some(acc)
}

///|
fn parse_ipv4_quad_to_groups(raw : String) -> (Int32, Int32)? {
  let parts : Array[String] = []
  for part in raw.split(".") {
    parts.push(part.to_owned())
  }
  if parts.length() != 4 {
    return None
  }
  let octs : Array[Int32] = []
  for p in parts {
    match parse_non_negative_int32(p) {
      Some(n) if n >= 0 && n <= 255 => octs.push(n)
      _ => return None
    }
  }
  Some(((octs[0] << 8) | octs[1], (octs[2] << 8) | octs[3]))
}

///|
/// Serialize a bracketed IPv6 literal per WHATWG URL / RFC 5952 (lowercase hex,
/// no zone suffix, longest run of >=2 zero hextets compressed to `::`).
fn canonicalize_ipv6_host(bracketed : String) -> String {
  let chars = bracketed.to_array()
  if chars.length() < 2 || chars[0] != '[' || chars[chars.length() - 1] != ']' {
    return bracketed
  }
  let inner_buf = StringBuilder()
  for i = 1; i < chars.length() - 1; i = i + 1 {
    if chars[i] == '%' {
      break
    }
    inner_buf.write_char(chars[i])
  }
  let inner = inner_buf.to_string()
  let halves : Array[String] = []
  for h in inner.split("::") {
    halves.push(h.to_owned())
  }
  if halves.length() > 2 {
    return bracketed
  }
  let left_tokens : Array[String] = []
  if halves[0].length() > 0 {
    for t in halves[0].split(":") {
      left_tokens.push(t.to_owned())
    }
  }
  let right_tokens : Array[String] = []
  if halves.length() == 2 && halves[1].length() > 0 {
    for t in halves[1].split(":") {
      right_tokens.push(t.to_owned())
    }
  }
  let left_groups : Array[Int32] = []
  let right_groups : Array[Int32] = []
  if halves.length() == 1 {
    for i = 0; i < left_tokens.length(); i = i + 1 {
      let tok = left_tokens[i]
      if i == left_tokens.length() - 1 && tok.contains(".") {
        match parse_ipv4_quad_to_groups(tok) {
          Some((hi, lo)) => {
            left_groups.push(hi)
            left_groups.push(lo)
          }
          None => return bracketed
        }
      } else {
        match parse_hex_u16(tok) {
          Some(v) => left_groups.push(v)
          None => return bracketed
        }
      }
    }
    if left_groups.length() != 8 {
      return bracketed
    }
  } else {
    for tok in left_tokens {
      match parse_hex_u16(tok) {
        Some(v) => left_groups.push(v)
        None => return bracketed
      }
    }
    for i = 0; i < right_tokens.length(); i = i + 1 {
      let tok = right_tokens[i]
      if i == right_tokens.length() - 1 && tok.contains(".") {
        match parse_ipv4_quad_to_groups(tok) {
          Some((hi, lo)) => {
            right_groups.push(hi)
            right_groups.push(lo)
          }
          None => return bracketed
        }
      } else {
        match parse_hex_u16(tok) {
          Some(v) => right_groups.push(v)
          None => return bracketed
        }
      }
    }
    if left_groups.length() + right_groups.length() >= 8 {
      return bracketed
    }
  }
  let groups : Array[Int32] = []
  for g in left_groups {
    groups.push(g)
  }
  if halves.length() == 2 {
    let zeros = 8 - left_groups.length() - right_groups.length()
    for _i = 0; _i < zeros; _i = _i + 1 {
      groups.push(0)
    }
    for g in right_groups {
      groups.push(g)
    }
  }
  // Find first longest zero run of length >= 2 (RFC 5952 / WHATWG URL §3.5).
  let mut best_start = -1
  let mut best_len = 0
  let mut i = 0
  while i < 8 {
    if groups[i] == 0 {
      let start = i
      while i < 8 && groups[i] == 0 {
        i += 1
      }
      let run_len = i - start
      if run_len >= 2 && run_len > best_len {
        best_start = start
        best_len = run_len
      }
    } else {
      i += 1
    }
  }
  let out = StringBuilder()
  out.write_char('[')
  let mut idx = 0
  while idx < 8 {
    if idx == best_start {
      out.write_string("::")
      idx += best_len
      continue
    }
    if idx > 0 && idx != best_start + best_len {
      out.write_char(':')
    }
    out.write_string(groups[idx].to_string(radix=16))
    idx += 1
  }
  out.write_char(']')
  out.to_string()
}

///|
fn canonicalize_host(host : String) -> String {
  let trimmed = host.trim().to_owned()
  if trimmed.has_prefix("[") && trimmed.has_suffix("]") {
    canonicalize_ipv6_host(trimmed)
  } else {
    trimmed.to_lower()
  }
}

///|
fn split_addr_host_port(addr : String) -> (String, Int32?) {
  let chars = addr.to_array()
  let mut last_colon : Int32? = None
  for i = 0; i < chars.length(); i = i + 1 {
    if chars[i] == ':' {
      last_colon = Some(i)
    }
  }
  match last_colon {
    Some(idx) => {
      let hb = StringBuilder()
      for i = 0; i < idx; i = i + 1 {
        hb.write_char(chars[i])
      }
      let pb = StringBuilder()
      for i = idx + 1; i < chars.length(); i = i + 1 {
        pb.write_char(chars[i])
      }
      let host = canonicalize_host(hb.to_string())
      let port_str = pb.to_string().trim().to_owned()
      (host, parse_non_negative_int32(port_str))
    }
    None => (canonicalize_host(addr), None)
  }
}

///|
fn normalize_addr_string(addr : String) -> String {
  let parsed = @socket.Addr::parse(addr) catch { _ => return addr }
  parsed.to_string()
}

///|
fn derive_http_origins_for_port(addr : String, port : Int32) -> Array[String] {
  if port <= 0 {
    return []
  }
  let (host, _) = split_addr_host_port(normalize_addr_string(addr))
  if host == "127.0.0.1" ||
    host == "localhost" ||
    host == "0.0.0.0" ||
    host == "" {
    return [
      format_http_origin("127.0.0.1", port),
      format_http_origin("localhost", port),
    ]
  }
  if host == "[::1]" {
    return [
      format_http_origin("[::1]", port),
      format_http_origin("localhost", port),
    ]
  }
  if host == "[::]" {
    return [
      format_http_origin("[::1]", port),
      format_http_origin("127.0.0.1", port),
      format_http_origin("localhost", port),
    ]
  }
  [format_http_origin(host, port)]
}

///|
fn derive_default_http_origins(addr : String) -> Array[String] {
  let normalized = normalize_addr_string(addr)
  match split_addr_host_port(normalized) {
    (_, Some(port)) if port > 0 =>
      derive_http_origins_for_port(normalized, port)
    _ => []
  }
}

///|
fn resolve_http_origins(
  opts : CliOptions,
  bound_addr_str : String,
) -> Array[String] {
  if opts.explicit_origins {
    opts.allowed_origins
  } else {
    derive_default_http_origins(bound_addr_str)
  }
}

///|
fn format_listen_url(bound_addr_str : String) -> String {
  let normalized = normalize_addr_string(bound_addr_str)
  let (host, port_opt) = split_addr_host_port(normalized)
  let port = port_opt.unwrap_or(80)
  let display_host = if host == "" || host == "0.0.0.0" {
    "127.0.0.1"
  } else if host == "[::]" {
    "[::1]"
  } else {
    host
  }
  format_http_origin(display_host, port)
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
      let server = @rt.NativeHttpServer::bind_with(addr=opts.addr, bound_addr => {
        let origins = resolve_http_origins(opts, bound_addr.to_string())
        let (router, _mcp) = @srv.build_issues_stack(
          exposure~,
          allowed_origins=origins,
          mount_workbench=true,
          web_asset_js?,
        )
        (router, svc)
      })
      // Emit readiness banner to stderr so scripts can parse the bound URL cleanly.
      let listen_url = format_listen_url(server.addr().to_string())
      write_stderr("webbit-issues listening on \{listen_url}\n")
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
