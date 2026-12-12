///|
fn[T] f4_assert_dictionary_classification(
  schema : Schema[T],
  expected : Bool,
) -> Unit raise {
  let node = schema.json_schema()
  let context = node.stringify()
  assert_eq(is_dynamic_map_schema(node), expected, msg=context)
  assert_eq(schema.is_dynamic_map(), expected, msg=context)
}

///|
test "F4 dictionary classification agrees for raw descriptions and typed schemas" {
  let dictionary = map(int(), min_keys=0, max_keys=4)
  f4_assert_dictionary_classification(dictionary, true)
  // The typed map constructor always emits a schema object for its values.
  let unconstrained : Schema[Map[String, Int32]] = {
    ..dictionary,
    declaration: dictionary.map_description(_ => {
      "type": "object",
      "additionalProperties": true,
    }),
  }
  f4_assert_dictionary_classification(unconstrained, true)

  let loose : Schema[String] = object(strict=false, b => {
    let name = b.req("name", string(), value => value)
    r => r.get(name)
  })
  f4_assert_dictionary_classification(loose, false)
  f4_assert_dictionary_classification(object(strict=false, _ => _ => ()), false)
  f4_assert_dictionary_classification(empty_object(), false)
  let nested : Schema[Map[String, Int32]] = object(b => {
    let labels = b.req("labels", dictionary, value => value)
    r => r.get(labels)
  })
  f4_assert_dictionary_classification(nested, false)
  let named_with_extra_values : Schema[String] = {
    ..loose,
    declaration: loose.map_description(_ => {
      "type": "object",
      "properties": { "name": { "type": "string" } },
      "additionalProperties": { "type": "integer" },
    }),
  }
  f4_assert_dictionary_classification(named_with_extra_values, false)
  f4_assert_dictionary_classification(array(dictionary), false)
  f4_assert_dictionary_classification(int(), false)
  assert_false(is_dynamic_map_schema([]))
  assert_false(is_dynamic_map_schema("object"))
}
