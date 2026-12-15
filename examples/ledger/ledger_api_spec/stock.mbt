///|
#derive(Debug, Eq)
pub(all) struct Item {
  id : String
}

///|
#derive(Debug, Eq)
pub(all) struct Take {
  id : String
  qty : Int32
}

///|
#derive(Debug, Eq)
pub(all) struct Balance {
  remaining : Int32
}

///|
#derive(Debug, Eq)
pub(all) suberror StockError {
  NotFound
  Insufficient
  Unavailable
}

///|
pub impl @wb.IntoFault for StockError with fn fault(self) {
  match self {
    NotFound =>
      @wb.Fault::not_found(
        code="stock.not_found",
        message="Unknown item",
        hint="Check the item ID.",
      )
    Insufficient =>
      @wb.Fault::conflict(
        code="stock.insufficient",
        message="Not enough stock",
        pointer="/qty",
        hint="Check the balance and reduce the quantity.",
        suggested_ops=["stock_get"],
      )
    Unavailable =>
      @wb.Fault::transient(
        code="stock.unavailable",
        message="Could not access inventory",
        hint="Retry with the same arguments and original key.",
      )
  }
}

///|
fn balance() -> @wb.Schema[Balance] {
  @wb.record(remaining => Balance::{ remaining, }, b => {
    b.req("remaining", @wb.int(min=0), v => v.remaining)
  })
}

///|
pub fn get_spec() -> @wb.OpSpec[Item, Balance, StockError] {
  @wb.OpSpec::new(
    name="stock_get",
    summary="Read current inventory for an item",
    effect=ReadOnly,
    idempotent=true,
    input=@wb.record(id => Item::{ id, }, b => {
      b.req("id", @wb.string(min_len=1), v => v.id)
    }),
    output=balance(),
    http=@wb.HttpBind::new(Get, "/items/{id}"),
    mcp=@wb.McpBind::default(),
    input_samples=[{ id: "bolts", }],
    output_samples=[{ remaining: 5, }],
    error_samples=[NotFound, Unavailable],
  )
}

///|
pub fn take_spec() -> @wb.OpSpec[Take, Balance, StockError] {
  @wb.OpSpec::new(
    name="stock_take",
    summary="Deduct units and return the balance at that write",
    effect=Mutating,
    idempotent=false,
    replay=Required,
    input=@wb.record(id => qty => Take::{ id, qty, }, b => {
      b
      .req("id", @wb.string(min_len=1), v => v.id)
      .req("qty", @wb.int(min=1), v => v.qty)
    }),
    output=balance(),
    http=@wb.HttpBind::new(Post, "/items/{id}/take"),
    mcp=@wb.McpBind::default(),
    input_samples=[{ id: "bolts", qty: 2, }],
    output_samples=[{ remaining: 3, }],
    error_samples=[NotFound, Insufficient, Unavailable],
    reconcile_ops=["stock_get"],
  )
}
