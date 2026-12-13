///|
async fn m29_stdio_read(output : @pipe.PipeRead) -> Json {
  guard output.read_until("\n") is Some(line) else {
    fail("unexpected EOF on STDIO stdout")
  }
  @json.parse(line)
}

///|
async fn m29_with_stdio(
  limit : Int32,
  client : async (RtEnv, @pipe.PipeWrite, @pipe.PipeRead) -> Unit,
) -> Unit {
  let (_, mcp) = build_runtime_test_stack(max_stdio_in_flight=limit)
  let env = RtEnv::new()
  let session = @wb.StdioSession::new(
    mcp,
    identity=@wb.Identity::new(subject="stdio-agent", tenant="test", scopes=[]),
  )
  let (input, send) = @pipe.pipe()
  let (recv, output) = @pipe.pipe()
  defer {
    input.close()
    send.close()
    recv.close()
    output.close()
  }
  @async.with_timeout(5_000, () => {
    @async.with_task_group(group => {
      group.spawn_bg(() => {
        defer output.close()
        serve_stdio_io(session, env, input, output)
      })
      send.write(
        "{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{},\"clientInfo\":{\"name\":\"pipe-client\",\"version\":\"1.0\"}}}\n",
      )
      let init = m29_stdio_read(recv)
      assert_true(
        init
        is { "id": 0, "result": { "protocolVersion": "2025-06-18", .. }, .. },
      )
      send.write(
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n",
      )
      client(env, send, recv)
    })
  })
}

///|
fn m29_stdio_mutation(id : Int32) -> String {
  "{\"jsonrpc\":\"2.0\",\"id\":\{id},\"method\":\"tools/call\",\"params\":{\"name\":\"rt_write\",\"arguments\":{}}}\n"
}

///|
async test "M29 STDIO cancels a queued mutation before entry and releases its ID" {
  m29_with_stdio(@wb.McpConfig::new().max_stdio_in_flight, (env, send, recv) => {
    send.write(
      m29_stdio_mutation(8) +
      "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":8}}\n",
    )
    // A ping provides a round trip before reusing the cancelled request ID.
    send.write("{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"ping\"}\n")
    let pong = m29_stdio_read(recv)
    assert_eq(pong, { "jsonrpc": "2.0", "id": 9, "result": {} })

    send.write("{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"ping\"}\n")
    send.close()
    let reused = m29_stdio_read(recv)
    assert_eq(reused, { "jsonrpc": "2.0", "id": 8, "result": {} })
    assert_eq(recv.read_until("\n"), None)
    assert_eq(env.mut_calls, 0)
  })
}

///|
async test "M29 STDIO delivers every burst reply to a healthy reader" {
  m29_with_stdio(2, (env, send, recv) => {
    let burst = StringBuilder()
    for id in 1..<=16 {
      burst.write_string(m29_stdio_mutation(id))
    }
    @async.with_task_group(group => {
      group.spawn_bg(() => {
        send.write(burst.to_string())
        send.close()
      })
      let seen = Array::make(16, false)
      let mut successes = 0
      while recv.read_until("\n") is Some(line) {
        let response = @json.parse(line)
        guard response is Object(fields) else {
          fail("expected a JSON-RPC response, got \{line}")
        }
        assert_eq(fields.get("jsonrpc"), Some(Json::string("2.0")))
        guard fields.get("id") is Some(Number(raw_id, ..)) else {
          fail("expected a numeric request ID, got \{line}")
        }
        let id = raw_id.to_int()
        assert_true(id >= 1 && id <= 16 && raw_id == id.to_double())
        assert_false(seen[id - 1])
        seen[id - 1] = true
        match (fields.get("result"), fields.get("error")) {
          (Some({ "isError": false, .. }), None) => successes += 1
          (None, Some({ "code": -32001, .. })) => ()
          _ => fail("expected tool success or overload, got \{line}")
        }
      }
      assert_eq(seen, Array::make(16, true))
      assert_true(successes > 0)
      assert_eq(env.mut_calls, successes)
    })
  })
}
