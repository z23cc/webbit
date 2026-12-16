///|
test "the five task ops pass strict verification on every target" {
  assert_eq(build_taskdesk_app().verify(strict=true), [])
}

///|
test "the contract IR carries every op, its write contract and its full root schema" {
  let ir = @wb.render_contract_ir(
    build_taskdesk_app(),
    taskdesk_discovery_config(),
    principal=taskdesk_principal(),
  )
  guard ir is Object(doc) else { fail("contract IR must be a JSON object") }
  assert_eq(doc.get("ir_version"), Some(Json::number(1.0)))
  guard doc.get("operations") is Some(Array(ops)) else {
    fail("contract IR must carry an operations array")
  }
  let names : Array[String] = []
  for op in ops {
    guard op is Object(m) else { fail("each operation must be an object") }
    guard m.get("name") is Some(String(name)) else { fail("missing op name") }
    names.push(name)
  }
  // Deterministic, name-sorted, and complete.
  assert_eq(names, [
    "tasks_create", "tasks_delete", "tasks_get", "tasks_list", "tasks_update",
  ])

  guard ops[0] is Object(create) else { fail("tasks_create must be an object") }
  assert_eq(create.get("effect"), Some(Json::string("mutating")))
  assert_eq(create.get("replay"), Some(Json::string("required")))
  assert_eq(create.get("idempotent"), Some(Json::boolean(false)))
  assert_eq(
    create.get("reconcile_ops"),
    Some(Json::array([Json::string("tasks_list")])),
  )
  assert_eq(create.get("revision_pointer"), Some(Json::null()))
  // The root input schema stays whole: `writeOnly`, bounds and defaults survive.
  assert_true(
    create.get("input_schema")
    is Some(
      {
        "properties": {
          "audit_note": { "writeOnly": true, .. },
          "priority": { "minimum": 1, "maximum": 5, "default": 3, .. },
          ..
        },
        "required": [..],
        ..
      },
    ),
  )

  guard ops[4] is Object(update) else { fail("tasks_update must be an object") }
  assert_eq(
    update.get("revision_pointer"),
    Some(Json::string("/expected_revision")),
  )
  assert_eq(
    update.get("reconcile_ops"),
    Some(Json::array([Json::string("tasks_get"), Json::string("tasks_list")])),
  )
}

///|
test "the fault catalog merges declared codes with the kernel codes a write can raise" {
  let ir = @wb.render_contract_ir(
    build_taskdesk_app(),
    taskdesk_discovery_config(),
    principal=taskdesk_principal(),
  )
  guard ir is Object(doc) && doc.get("operations") is Some(Array(ops)) else {
    fail("contract IR must carry an operations array")
  }
  guard ops[0] is Object(create) &&
    create.get("fault_catalog") is Some(Array(faults)) else {
    fail("tasks_create must carry a fault catalog")
  }
  let declared : Array[String] = []
  let standard : Array[String] = []
  for entry in faults {
    guard entry is Object(f) &&
      f.get("code") is Some(String(code)) &&
      f.get("source") is Some(String(source)) else {
      fail("every fault entry needs a code and a source")
    }
    if source == "declared" {
      declared.push(code)
    } else {
      standard.push(code)
    }
  }
  assert_eq(declared, ["task.validation", "task.storage_unavailable"])
  for
    required in [
      "input.invalid", "auth.unauthorized", "auth.forbidden", "idempotency.key_required",
      "idempotency.digest_mismatch", "idempotency.in_flight", "idempotency.outcome_unknown",
      "idempotency.settle_failed", "internal.output_contract",
    ] {
    assert_true(standard.contains(required))
  }
  // A keyed write that cannot be read back must stay unresolved on the wire.
  for entry in faults {
    guard entry is Object(f) else { fail("fault entry must be an object") }
    if f.get("code") == Some(Json::string("idempotency.outcome_unknown")) {
      assert_eq(f.get("write_outcome"), Some(Json::string("unknown")))
      assert_eq(f.get("retryable"), Some(Json::boolean(false)))
      assert_eq(f.get("http_status"), Some(Json::number(409.0)))
      assert_eq(
        f.get("suggested_ops"),
        Some(Json::array([Json::string("tasks_list")])),
      )
    }
  }
}

///|
test "a read operation advertises no replay contract and no keyed write faults" {
  let ir = @wb.render_contract_ir(
    build_taskdesk_app(),
    taskdesk_discovery_config(),
    principal=taskdesk_principal(),
  )
  guard ir is Object(doc) && doc.get("operations") is Some(Array(ops)) else {
    fail("contract IR must carry an operations array")
  }
  guard ops[3] is Object(list) else { fail("tasks_list must be an object") }
  assert_eq(list.get("name"), Some(Json::string("tasks_list")))
  assert_eq(list.get("effect"), Some(Json::string("read_only")))
  assert_eq(list.get("replay_contract"), Some(Json::null()))
  guard list.get("fault_catalog") is Some(Array(faults)) else {
    fail("tasks_list must carry a fault catalog")
  }
  for entry in faults {
    guard entry is Object(f) && f.get("code") is Some(String(code)) else {
      fail("every fault entry needs a code")
    }
    assert_false(code.has_prefix("idempotency."))
  }
}

///|
test "access filtering never widens: an anonymous caller sees nothing" {
  let ir = @wb.render_contract_ir(
    build_taskdesk_app(),
    taskdesk_discovery_config(),
  )
  guard ir is Object(doc) else { fail("contract IR must be a JSON object") }
  assert_eq(doc.get("operations"), Some(Json::array([])))
}
