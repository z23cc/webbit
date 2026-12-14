///|
/// One writer per process. From begin to complete or abort the entire
/// operation runs synchronously, without yielding or making external calls.
struct Ledger {
  path : String
  mut pending : Transaction?
}

///|
struct Transaction {
  db : @sqlite.Database
  lease : @wb.ReplayLease
  digest : String
}

///|
fn scope_args(scope : @wb.ReplayScope) -> Array[@sqlite.SqlValue] {
  [
    Text(@utf8.encode(scope.tenant)),
    Text(@utf8.encode(scope.subject)),
    Text(@utf8.encode(scope.op_name)),
    Blob(@utf8.encode(scope.key)),
  ]
}

///|
impl @wb.IdempotencyStore for Ledger with fn begin(self, scope, digest, ttl) {
  guard ttl == 0 && self.pending is None else { raise @api.Unavailable }
  let db = connect(self.path)
  // Keep the writer lock only for a new claim. Closing an uncommitted
  // connection rolls back the transaction, including on a failed lookup.
  defer (if self.pending is None { db.close() })
  guard db.begin_immediate() else { raise @api.Unavailable }
  let lookup =
    #|SELECT hex(randomblob(16)), digest, outcome FROM (SELECT 1)
    #|LEFT JOIN receipts ON tenant=? AND subject=? AND op=? AND key=?
  let stmt = prepare(db, lookup, scope_args(scope))
  defer stmt.finalize()
  guard stmt.step() else { raise @api.Unavailable }
  if stmt.column(1) is Null {
    let token = @utf8.decode(stmt.column_text(0))
    let lease = @wb.ReplayLease::new(scope~, token~)
    self.pending = Some({ db, lease, digest, })
    return Claimed(lease)
  }
  guard @utf8.decode(stmt.column_text(1)) == digest else {
    return DigestMismatch
  }
  let outcome : @wb.ReplayOutcome = match
    @json.parse(@utf8.decode(stmt.column_text(2))) {
    { "ok": value, .. } => Succeeded(value)
    { "violation": true, .. } => OutputContractViolation
    _ => raise @api.Unavailable
  }
  Replay(@wb.StoredReplay::new(digest_sha256=digest, outcome~))
}

///|
fn Transaction::record(
  self : Transaction,
  outcome : @wb.ReplayOutcome,
) -> Unit raise @api.StockError {
  let result : Json = match outcome {
    Succeeded(value) => { "ok": value }
    OutputContractViolation => { "violation": true }
  }
  let args = scope_args(self.lease.scope)
  args.push(Text(@utf8.encode(self.digest)))
  args.push(Text(@utf8.encode(result.stringify())))
  let stmt = prepare(
    self.db,
    "INSERT INTO receipts(tenant,subject,op,key,digest,outcome) VALUES(?,?,?,?,?,?)",
    args,
  )
  defer stmt.finalize()
  guard stmt.execute() && self.db.changes() == 1 else { raise Unavailable }
}

///|
impl @wb.IdempotencyStore for Ledger with fn complete(self, lease, stored) {
  guard self.pending is Some(tx) &&
    tx.lease == lease &&
    tx.digest == stored.digest_sha256 else {
    raise @api.Unavailable
  }
  self.pending = None
  defer tx.db.close()
  guard !tx.db.get_autocommit() else { raise @api.Unavailable }
  tx.record(stored.outcome)
  guard tx.db.commit() else { raise @api.Unavailable }
}

///|
impl @wb.IdempotencyStore for Ledger with fn abort(self, lease) {
  guard self.pending is Some(tx) && tx.lease == lease else {
    raise @api.Unavailable
  }
  self.pending = None
  defer tx.db.close()
  guard tx.db.rollback() else { raise @api.Unavailable }
}

///|
impl @wb.IdempotencyStore for Ledger with fn abandon(self, lease) {
  // All side effects of this local ledger live inside the uncommitted SQLite
  // transaction. Rolling back and closing guarantees no local write committed
  // and prevents leaving the writer lock held after cancellation.
  if self.pending is Some(tx) && tx.lease == lease {
    self.pending = None
    defer tx.db.close()
    ignore(tx.db.rollback())
  }
}
