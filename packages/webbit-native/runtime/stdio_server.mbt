///|
/// Configuration for the native STDIO MCP runner.
/// Frame size and concurrent in-flight limits come from `McpConfig` via
/// `StdioSession::frame_buffer()` and `StdioSession::in_flight_registry()`.
pub struct StdioServerConfig {
  read_chunk_bytes : Int32
  observer : &RuntimeObserver?
}

///|
pub fn StdioServerConfig::new(
  read_chunk_bytes~ : Int32 = 8192,
  observer? : &RuntimeObserver,
) -> StdioServerConfig {
  let chunk = if read_chunk_bytes <= 0 { 1024 } else { read_chunk_bytes }
  { read_chunk_bytes: chunk, observer, }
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
fn parse_exact_int64_str(s : String) -> Int64? {
  let trimmed = s.trim().to_owned()
  if trimmed.length() == 0 {
    return None
  }
  let mut neg = false
  let mut start = 0
  if trimmed.has_prefix("-") {
    neg = true
    start = 1
  }
  if start >= trimmed.length() {
    return None
  }
  let mut acc = 0L
  let bytes = @utf8.encode(trimmed)
  for i = start; i < bytes.length(); i = i + 1 {
    let c = bytes[i].to_int()
    if c < '0'.to_int() || c > '9'.to_int() {
      return None
    }
    let digit = (c - '0'.to_int()).to_int64()
    if neg {
      if acc < (-9_223_372_036_854_775_808L + digit) / 10L {
        return None
      }
      acc = acc * 10L - digit
    } else {
      if acc > (9_223_372_036_854_775_807L - digit) / 10L {
        return None
      }
      acc = acc * 10L + digit
    }
  }
  Some(acc)
}

///|
fn extract_inline_request_id(parsed : Json) -> @wb.JsonRpcId? {
  guard parsed is Object(m) else { return None }
  guard m.get("method") is Some(String(_)) else { return None }
  match m.get("id") {
    Some(String(s)) => Some(Str(s))
    Some(Number(n, repr~)) =>
      match repr {
        Some(r) => parse_exact_int64_str(r).map(v => @wb.JsonRpcId::Int(v))
        None =>
          if n.trunc() == n &&
            n >= -9007199254740991.0 &&
            n <= 9007199254740991.0 {
            Some(Int(n.to_int64()))
          } else {
            None
          }
      }
    _ => None
  }
}

///|
fn[Env] verify_stdio_startup(
  session : @wb.StdioSession[Env],
) -> Unit raise RuntimeError {
  let issues = session.server.app.verify_mcp(strict=true)
  for issue in session.server.verify() {
    issues.push(issue)
  }
  if issues.length() > 0 {
    raise RuntimeError::StartupVerifyFailed(issues)
  }
}

///|
fn enqueue_stderr(stderr_queue : @async.Queue[Bytes]?, msg : String) -> Unit {
  if stderr_queue is Some(q) {
    ignore(q.try_put(@utf8.encode("[webbit-stdio] \{msg}\n"))) catch {
      _ => ()
    }
  }
}

///|
priv struct OutgoingFrame {
  bytes : Bytes
  on_complete : (() -> Unit)?
}

///|
/// Serve an MCP `StdioSession` over arbitrary async `reader`/`writer` streams
/// (e.g. `@stdio.stdin`/`@stdio.stdout` or OS `@pipe.pipe()` pairs in tests):
/// - Runs mandatory `App::verify_mcp(strict=true)` and `McpServer::verify()` before
///   reading stdin (failing closed with `StartupVerifyFailed`).
/// - Reads bounded chunks via `read_some(max_len=...)` into `StdioFrameBuffer`.
/// - Dispatches `notifications/cancelled` immediately on the reader loop via
///   `InFlightRegistry::cancel` without blocking behind slow workers or a
///   stdout write. A full reply queue has a bounded drain interval.
/// - Enforces `max_stdio_in_flight` and duplicate-ID rejection via
///   `InFlightRegistry::try_admit` (including inline `initialize` requests).
/// - Owns a dedicated session writer task so per-request cancellation can NEVER
///   tear a partially written frame under pipe backpressure, while holding each
///   request's ID ticket until its frame is completely written (`on_complete`)
///   and failing the session cleanly on broken stdout pipes.
/// - Routes all diagnostics exclusively to `stderr` and drains in-flight workers
///   cleanly on input EOF.
pub async fn[Env] serve_stdio_io(
  session : @wb.StdioSession[Env],
  env : Env,
  reader : &@aio.Reader,
  writer : &@aio.Writer,
  stderr? : &@aio.Writer,
  config~ : StdioServerConfig = StdioServerConfig::new(),
) -> Unit {
  verify_stdio_startup(session)
  let framer = session.frame_buffer()
  let registry = session.in_flight_registry()
  let queue_cap = session.server.config.max_stdio_in_flight * 2 + 8
  let write_queue : @async.Queue[OutgoingFrame?] = @async.Queue(
    kind=Blocking(queue_cap),
  )
  // Best-effort bounded stderr queue so an undrained stderr pipe can NEVER
  // stall the stdin reader loop or delay fatal session shutdown.
  let stderr_queue : @async.Queue[Bytes]? = match stderr {
    Some(_) => Some(@async.Queue(kind=DiscardLatest(32)))
    None => None
  }

  let enqueue_worker_frame : async (Bytes, (() -> Unit)?) -> Unit = (
    frame,
    on_complete,
  ) => write_queue.put(Some({ bytes: frame, on_complete, }))

  // A single read can produce more overload replies than the entire queue.
  // Let the writer drain, but never wait indefinitely behind a stalled pipe.
  let enqueue_inline_frame : async (Bytes, (() -> Unit)?) -> Unit = (
    frame,
    on_complete,
  ) => {
    let item = Some(OutgoingFrame::{ bytes: frame, on_complete, })
    if !write_queue.try_put(item) {
      let put_ok = @async.with_timeout_opt(100, () => write_queue.put(item))
      if put_ok is None {
        emit_runtime_event(config.observer, StdioBackpressure(queue_cap~))
        raise RuntimeError::StdioOutputBackpressure(queue_cap~)
      }
    }
  }

  let emit_frame_error : async (@wb.StdioFrameError) -> Unit = err => {
    match err {
      FrameTooLarge(max_bytes~) => {
        emit_runtime_event(
          config.observer,
          StdioFrameRejected(reason="frame_too_large"),
        )
        enqueue_stderr(
          stderr_queue,
          "rejected oversized STDIO frame (> \{max_bytes} B)",
        )
        enqueue_inline_frame(
          encode_stdio_error_frame(
            None,
            -32600,
            "Invalid Request: STDIO frame exceeds max_frame_bytes (\{max_bytes})",
          ),
          None,
        )
      }
      InvalidUtf8 => {
        emit_runtime_event(
          config.observer,
          StdioFrameRejected(reason="invalid_utf8"),
        )
        enqueue_stderr(stderr_queue, "rejected invalid UTF-8 STDIO frame")
        enqueue_inline_frame(
          encode_stdio_error_frame(
            None,
            -32700,
            "Parse error: invalid UTF-8 in STDIO frame",
          ),
          None,
        )
      }
    }
  }

  @async.with_task_group(session_group => {
    if (stderr, stderr_queue) is (Some(err_writer), Some(err_q)) {
      session_group.spawn_bg(no_wait=true, allow_failure=true, () => {
        for ;; {
          let bytes = err_q.get()
          err_writer.write(bytes) catch {
            _ => break
          }
        }
      })
    }

    // Dedicated session-owned writer task: immune to per-request cancellation,
    // releases tickets only after physical write completion, and cancels the
    // whole session if the stdout pipe breaks.
    session_group.spawn_bg(() => {
      for ;; {
        match write_queue.get() {
          None => break
          Some(item) => {
            writer.write(item.bytes)
            if item.on_complete is Some(cb) {
              cb()
            }
          }
        }
      }
    })

    // Inner worker group drains all admitted requests on clean EOF BEFORE
    // signalling the session writer task to exit.
    @async.with_task_group(worker_group => {
      let dispatch_line : async (String) -> Unit = line => {
        match @wb.peek_stdio_line(line) {
          CancelNotification(target_id) => {
            emit_runtime_event(config.observer, StdioRequestCancelled)
            let _ = registry.cancel(target_id)
          }
          CancellableRequest(req_id, parsed_json) =>
            match registry.try_admit(req_id) {
              Admitted(ticket) => {
                let cancelled : Ref[Bool] = { val: false, }
                let committed : Ref[Bool] = { val: false, }
                let handed_off : Ref[Bool] = { val: false, }
                let task = worker_group.spawn(() => {
                  defer (if !handed_off.val { registry.complete(ticket) })
                  // A cancellation in the same input chunk can precede this
                  // worker's first turn. Synchronous handlers may never yield.
                  if cancelled.val || @async.is_being_cancelled() {
                    return
                  }
                  let step_opt = @async.handle_cancellation(() => {
                    session.handle_json(env, parsed_json)
                  }) catch {
                    _ => {
                      enqueue_stderr(
                        stderr_queue, "internal error handling STDIO request",
                      )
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
                        // Once committed to the session writer, per-request cancel
                        // must not tear the write and the ticket stays held until
                        // writer_task completes physical delivery.
                        committed.val = true
                        handed_off.val = true
                        enqueue_worker_frame(
                          frame,
                          Some(() => registry.complete(ticket)),
                        )
                      }
                    Some(NoOutput) => ()
                    Some(Cancel(cid)) => {
                      let _ = registry.cancel(cid)
                    }
                  }
                })
                registry.attach_cancel(ticket, () => {
                  cancelled.val = true
                  if !committed.val {
                    task.cancel()
                  }
                })
              }
              other => {
                if other is AtCapacity(limit~) {
                  emit_runtime_event(config.observer, StdioRequestBusy(limit~))
                }
                if session.rejection_frame(req_id, other) is Some(frame) {
                  enqueue_inline_frame(frame, None)
                }
              }
            }
          Other(Some(parsed_json)) =>
            // Keep inline requests (such as `initialize`) ordered sequentially while
            // still enforcing in-flight ID uniqueness.
            match extract_inline_request_id(parsed_json) {
              Some(req_id) =>
                match registry.try_admit(req_id) {
                  Admitted(ticket) => {
                    let mut handed_off = false
                    defer (if !handed_off { registry.complete(ticket) })
                    match session.handle_json(env, parsed_json) {
                      Write(frame) => {
                        enqueue_inline_frame(
                          frame,
                          Some(() => registry.complete(ticket)),
                        )
                        handed_off = true
                      }
                      NoOutput => ()
                      Cancel(cid) => {
                        let _ = registry.cancel(cid)
                      }
                    }
                  }
                  other =>
                    if session.rejection_frame(req_id, other) is Some(frame) {
                      enqueue_inline_frame(frame, None)
                    }
                }
              None =>
                match session.handle_json(env, parsed_json) {
                  Write(frame) => enqueue_inline_frame(frame, None)
                  NoOutput => ()
                  Cancel(cid) => {
                    let _ = registry.cancel(cid)
                  }
                }
            }
          Other(None) =>
            match session.handle_line(env, line) {
              Write(frame) => enqueue_inline_frame(frame, None)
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

    write_queue.put(None)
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
