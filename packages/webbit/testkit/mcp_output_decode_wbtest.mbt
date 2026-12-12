///|
#derive(Debug, Eq)
struct F6DecodedRecord {
  label : String?
}

///|
fn[O] f6_decode_fixture(
  schema : @schema.Schema[O],
  structured : Json,
  text : Json,
) -> McpCallOutcome[O] {
  let rpc : Json = {
    "jsonrpc": "2.0",
    "id": "decode-f6",
    "result": {
      "isError": false,
      "structuredContent": structured,
      "content": [{ "type": "text", "text": Json::string(text.stringify()) }],
    },
  }
  decode_mcp_rpc_response(rpc.stringify(), Str("decode-f6"), schema)
}

///|
test "MCP typed decoder rejects an unwrapped nullable record even when its text matches" {
  let output = @schema.nullable(
    @schema.object(b => {
      let label = b.req("label", @schema.nullable(@schema.string()), (
        x : F6DecodedRecord,
      ) => x.label)
      r => { label: r.get(label), }
    }),
  )
  let record : Json = { "label": null }
  assert_true(f6_decode_fixture(output, record, record) is DecodeError(_))
  assert_true(
    f6_decode_fixture(output, { "value": record, "extra": true }, record)
    is DecodeError(_),
  )
  assert_true(
    f6_decode_fixture(output, { "value": record }, record)
    is ToolOk(Some({ label: None, })),
  )
  assert_true(
    f6_decode_fixture(output, { "value": null }, null) is ToolOk(None),
  )
}

///|
test "MCP typed decoder requires a value wrapper and verifies text independently" {
  let output = @schema.int()
  assert_true(f6_decode_fixture(output, 7, 7) is DecodeError(_))
  assert_true(f6_decode_fixture(output, { "value": 7 }, 8) is DecodeError(_))
  assert_true(
    f6_decode_fixture(output, { "value": 7 }, { "value": 7 }) is DecodeError(_),
  )
  assert_true(f6_decode_fixture(output, { "value": 7 }, 7) is ToolOk(7))
}
