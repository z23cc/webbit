///|
/// Configuration for the native STDIO MCP runner.
/// Frame size and concurrent in-flight limits come from `McpConfig` via
/// `StdioSession::frame_buffer()` and `StdioSession::in_flight_registry()`.
pub struct StdioServerConfig {
  read_chunk_bytes : Int32
}

///|
pub fn StdioServerConfig::new(
  read_chunk_bytes~ : Int32 = 8192,
) -> StdioServerConfig {
  let chunk = if read_chunk_bytes <= 0 { 1024 } else { read_chunk_bytes }
  { read_chunk_bytes: chunk, }
}

///|
fn encode_stdio_error_frame(
  id : @wb.JsonRpcId?,
  code : Int32,
  message : String,
) -> Bytes {
  let err_obj = Json::object(
    Map([
      ("code", Json::number(code.to_double())),
      ("message", Json::string(message)),
    ]),
  )
  let root : Map[String, Json] = Map([
    ("jsonrpc", Json::string("2.0")),
    ("error", err_obj),
  ])
  if id is Some(req_id) {
    root["id"] = req_id.to_json()
  }
  @wb.encode_stdio_frame(Json::object(root))
}

///|
async fn log_stderr(stderr : &@aio.Writer?, msg : String) -> Unit {
  if stderr is Some(w) {
    w.write(@utf8.encode("[webbit-stdio] \{msg}\n")) catch {
      _ => ()
    }
  }
}

///|
/// Serve an MCP `StdioSession` over arbitrary async `reader`/`writer` streams
/// (e.g. `@stdio.stdin`/`@stdio.stdout` or OS `@pipe.pipe()` pairs in tests):
/// - Reads bounded chunks via `read_some(max_len=...)` into `StdioFrameBuffer`.
/// - Dispatches `notifications/cancelled` immediately on the reader loop via
///   `InFlightRegistry::cancel` without blocking behind slow workers.
/// - Enforces `max_stdio_in_flight` and duplicate-ID rejection via
///   `InFlightRegistry::try_admit` before spawning worker tasks.
/// - Serializes every JSON-RPC response frame onto `writer` under a mutex so
///   concurrent workers never interleave bytes and non-JSON-RPC diagnostics go
///   exclusively to `stderr`.
/// - On clean input EOF, drains all already-admitted in-flight workers before returning.
pub async fn[Env] serve_stdio_io(
  session : @wb.StdioSession[Env],
  env : Env,
  reader : &@aio.Reader,
  writer : &@aio.Writer,
  stderr? : &@aio.Writer,
  config~ : StdioServerConfig = StdioServerConfig::new(),
) -> Unit {
  let framer = session.frame_buffer()
  let registry = session.in_flight_registry()
  let write_mu = @async.Mutex()

  let write_frame : async (Bytes) -> Unit = async fn(frame : Bytes) {
    write_mu.acquire()
    defer write_mu.release()
    writer.write(frame)
  }

  let emit_frame_error : async (@wb.StdioFrameError) -> Unit = async fn(
    err : @wb.StdioFrameError,
  ) {
    match err {
      FrameTooLarge(max_bytes~) => {
        log_stderr(stderr, "rejected oversized STDIO frame (> \{max_bytes} B)")
        write_frame(
          encode_stdio_error_frame(
            None,
            -32600,
            "Invalid Request: STDIO frame exceeds max_frame_bytes (\{max_bytes})",
          ),
        )
      }
      InvalidUtf8 => {
        log_stderr(stderr, "rejected invalid UTF-8 STDIO frame")
        write_frame(
          encode_stdio_error_frame(
            None,
            -32700,
            "Parse error: invalid UTF-8 in STDIO frame",
          ),
        )
      }
    }
  }

  @async.with_task_group(group => {
    let dispatch_line : async (String) -> Unit = async fn(line : String) {
      match @wb.peek_stdio_line(line) {
        CancelNotification(target_id) => {
          let _ = registry.cancel(target_id)
        }
        CancellableRequest(req_id, parsed_json) =>
          match registry.try_admit(req_id) {
            Admitted(ticket) => {
              let cancelled : Ref[Bool] = { val: false, }
              let task = group.spawn(() => {
                defer registry.complete(ticket)
                let step_opt = @async.handle_cancellation(() => {
                  session.handle_json(env, parsed_json)
                }) catch {
                  _ => {
                    log_stderr(stderr, "internal error handling STDIO request")
                    Some(
                      @wb.StdioStep::Write(
                        encode_stdio_error_frame(
                          Some(req_id),
                          -32603,
                          "Internal error",
                        ),
                      ),
                    )
                  }
                }
                match step_opt {
                  None => ()
                  Some(Write(frame)) =>
                    if !cancelled.val && !@async.is_being_cancelled() {
                      write_frame(frame)
                    }
                  Some(NoOutput) => ()
                  Some(Cancel(cid)) => {
                    let _ = registry.cancel(cid)
                  }
                }
              })
              registry.attach_cancel(ticket, () => {
                cancelled.val = true
                task.cancel()
              })
            }
            other =>
              if session.rejection_frame(req_id, other) is Some(frame) {
                write_frame(frame)
              }
          }
        Other(Some(parsed_json)) =>
          // Sequential inline handling keeps `initialize` protocol version updates
          // ordered before subsequent requests and avoids occupying worker slots.
          match session.handle_json(env, parsed_json) {
            Write(frame) => write_frame(frame)
            NoOutput => ()
            Cancel(cid) => {
              let _ = registry.cancel(cid)
            }
          }
        Other(None) =>
          match session.handle_line(env, line) {
            Write(frame) => write_frame(frame)
            NoOutput => ()
            Cancel(cid) => {
              let _ = registry.cancel(cid)
            }
          }
      }
    }

    for ;; {
      match reader.read_some(max_len=config.read_chunk_bytes) {
        None => break
        Some(chunk) =>
          for item in framer.push(chunk) {
            match item {
              Ok(line) => dispatch_line(line)
              Err(frame_err) => emit_frame_error(frame_err)
            }
          }
      }
    }

    match framer.finish() {
      Ok(Some(line)) => dispatch_line(line)
      Ok(None) => ()
      Err(frame_err) => emit_frame_error(frame_err)
    }
  })
}

///|
/// Serve an MCP `StdioSession` over process `@stdio.stdin` / `@stdio.stdout`
/// (with diagnostics routed strictly to `@stdio.stderr`).
pub async fn[Env] serve_stdio(
  session : @wb.StdioSession[Env],
  env : Env,
  config~ : StdioServerConfig = StdioServerConfig::new(),
) -> Unit {
  serve_stdio_io(
    session,
    env,
    @stdio.stdin as &@aio.Reader,
    @stdio.stdout as &@aio.Writer,
    stderr=@stdio.stderr as &@aio.Writer,
    config~,
  )
}
