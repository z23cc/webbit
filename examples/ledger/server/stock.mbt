///|
fn connect(path : String) -> @sqlite.Database raise @api.StockError {
  guard @sqlite.Database::open(path) is Some(db) else { raise Unavailable }
  guard db.busy_timeout(1000) else {
    db.close()
    raise Unavailable
  }
  db
}

///|
fn Ledger::open(path : String) -> Ledger raise @api.StockError {
  let db = connect(path)
  defer db.close()
  let schema =
    #|BEGIN IMMEDIATE;
    #|CREATE TABLE IF NOT EXISTS stock(
    #|  tenant TEXT NOT NULL, item TEXT NOT NULL,
    #|  remaining INTEGER NOT NULL CHECK(remaining >= 0),
    #|  PRIMARY KEY(tenant, item)
    #|);
    #|INSERT OR IGNORE INTO stock VALUES ('north','bolts',5), ('south','bolts',5);
    #|CREATE TABLE IF NOT EXISTS receipts(
    #|  tenant TEXT NOT NULL, subject TEXT NOT NULL, op TEXT NOT NULL,
    #|  key BLOB NOT NULL, digest TEXT NOT NULL, outcome TEXT NOT NULL,
    #|  PRIMARY KEY(tenant, subject, op, key)
    #|);
    #|COMMIT;
  guard db.exec(schema) else { raise Unavailable }
  { path, pending: None, }
}

///|
fn prepare(
  db : @sqlite.Database,
  sql : String,
  args : Array[@sqlite.SqlValue],
) -> @sqlite.Statement raise @api.StockError {
  guard db.prepare(sql) is Some(stmt) else { raise Unavailable }
  guard stmt.bind_all(args) else {
    stmt.finalize()
    raise Unavailable
  }
  stmt
}

///|
fn read_balance(
  db : @sqlite.Database,
  tenant : String,
  id : String,
) -> @api.Balance raise @api.StockError {
  // The driver binds Text as a C string. Bind user values with their byte length.
  let stmt = prepare(
    db,
    "SELECT (SELECT remaining FROM stock WHERE tenant=? AND item=CAST(? AS TEXT))",
    [Text(@utf8.encode(tenant)), Blob(@utf8.encode(id))],
  )
  defer stmt.finalize()
  guard stmt.step() else { raise Unavailable }
  if stmt.column(0) is Null {
    raise NotFound
  }
  { remaining: stmt.column_int(0), }
}

///|
fn Ledger::get(
  self : Ledger,
  tenant : String,
  id : String,
) -> @api.Balance raise @api.StockError {
  let db = connect(self.path)
  defer db.close()
  read_balance(db, tenant, id)
}

///|
fn Ledger::take(
  self : Ledger,
  p : @wb.Principal,
  input : @api.Take,
) -> @api.Balance raise @api.StockError {
  guard self.pending is Some(tx) &&
    tx.lease.is_active() &&
    tx.lease.scope.tenant == p.tenant &&
    tx.lease.scope.subject == p.subject &&
    !tx.db.get_autocommit() else {
    raise Unavailable
  }
  let current = read_balance(tx.db, p.tenant, input.id)
  guard current.remaining >= input.qty else { raise Insufficient }
  let stmt = prepare(
    tx.db,
    "UPDATE stock SET remaining=remaining-? WHERE tenant=? AND item=CAST(? AS TEXT)",
    [Int(input.qty), Text(@utf8.encode(p.tenant)), Blob(@utf8.encode(input.id))],
  )
  defer stmt.finalize()
  guard stmt.execute() && tx.db.changes() == 1 else { raise Unavailable }
  { remaining: current.remaining - input.qty, }
}
