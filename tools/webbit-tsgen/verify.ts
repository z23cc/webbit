#!/usr/bin/env bun
// End-to-end check for the Contract IR -> TypeScript pipeline.
//
//   bun run tools/webbit-tsgen/verify.ts
//
// Every IR here is rendered live by `@wb.render_contract_ir` through
// `examples/issues/cmd/contract_ir`, so a drift between the MoonBit kernel and
// this generator fails the run instead of going unnoticed behind a checked-in
// snapshot.
//
// The negative cases are the point of this file. A negative that "passes"
// because the generated module is broken, or because a union came out empty,
// proves nothing, so each one ships with a positive twin that differs by a
// single token and must compile cleanly. Each negative asserts the exit code,
// the error count, and the TypeScript error code at the exact marked line.

import { generate } from "./generate.ts";
import { parseContractIr, type ContractIr, type JsonValue } from "./ir.ts";

const REPO_ROOT = new URL("../..", import.meta.url).pathname.replace(/\/$/, "");
const decoder = new TextDecoder();

let failures = 0;

function pass(what: string): void {
  process.stdout.write(`  ok   ${what}\n`);
}

function fail(what: string, detail: string): void {
  failures += 1;
  process.stdout.write(`  FAIL ${what}\n       ${detail.replaceAll("\n", "\n       ")}\n`);
}

function check(what: string, condition: boolean, detail: string): void {
  if (condition) pass(what);
  else fail(what, detail);
}

function checkEqual<T>(what: string, actual: T, expected: T): void {
  check(
    what,
    actual === expected,
    `expected ${JSON.stringify(expected)}, got ${JSON.stringify(actual)}`,
  );
}

function run(
  command: readonly string[],
  cwd: string,
): { exitCode: number; stdout: string; stderr: string } {
  const result = Bun.spawnSync(command, { cwd, stdin: "ignore" });
  return {
    exitCode: result.exitCode,
    stdout: decoder.decode(result.stdout),
    stderr: decoder.decode(result.stderr),
  };
}

/** Render one surface's Contract IR straight out of the MoonBit app. */
function renderIr(surface: string): ContractIr {
  const result = run(
    [
      "moon",
      "run",
      "--target",
      "native",
      "examples/issues/cmd/contract_ir",
      "--",
      surface,
    ],
    REPO_ROOT,
  );
  if (result.exitCode !== 0) {
    throw new Error(
      `rendering the ${surface} contract IR failed (exit ${result.exitCode}):\n${result.stderr}`,
    );
  }
  return parseContractIr(JSON.parse(result.stdout));
}

const PROJECT_TSCONFIG = `${JSON.stringify(
  {
    compilerOptions: {
      strict: true,
      exactOptionalPropertyTypes: true,
      noEmit: true,
      target: "ES2022",
      lib: ["ES2022"],
      module: "Preserve",
      moduleResolution: "bundler",
      allowImportingTsExtensions: true,
      skipLibCheck: true,
      types: [],
    },
    include: ["*.ts"],
  },
  null,
  2,
)}\n`;

interface TsError {
  readonly file: string;
  readonly line: number;
  readonly code: string;
}

/** Parse `bun check --no-pretty` output: `path(line,col): error TS1234: text`. */
function parseErrors(stdout: string): readonly TsError[] {
  const errors: TsError[] = [];
  for (const raw of stdout.split("\n")) {
    const match = /^(.+?)\((\d+),(\d+)\): error (TS\d+):/.exec(raw.trim());
    if (match !== null) {
      errors.push({ file: match[1]!, line: Number(match[2]), code: match[4]! });
    }
  }
  return errors;
}

/** 1-based line number of the single line containing `needle`. */
function lineOf(source: string, needle: string): number {
  const lines = source.split("\n");
    const hits = lines
    .map((line, index) => (line.includes(needle) ? index + 1 : 0))
    .filter((index) => index !== 0);
  if (hits.length !== 1) {
    throw new Error(
      `expected exactly one line containing ${JSON.stringify(needle)}, found ${hits.length}`,
    );
  }
  return hits[0]!;
}

async function writeProject(
  root: string,
  files: Readonly<Record<string, string>>,
): Promise<void> {
  await Bun.write(`${root}/tsconfig.json`, PROJECT_TSCONFIG);
  for (const [name, contents] of Object.entries(files)) {
    await Bun.write(`${root}/${name}`, contents);
  }
}

function typeCheck(root: string): { exitCode: number; errors: readonly TsError[] } {
  const result = run(["bun", "check", "--no-script", "--no-pretty", "-p", "."], root);
  return { exitCode: result.exitCode, errors: parseErrors(result.stdout) };
}

/**
 * Blank out comments and string literals so scanning the generated source for a
 * banned keyword cannot trip over an operation summary such as "List any task".
 */
function stripCommentsAndStrings(source: string): string {
  return source
    .replaceAll(/\/\*[\s\S]*?\*\//g, " ")
    .replaceAll(/\/\/[^\n]*/g, " ")
    .replaceAll(/"(?:[^"\\\n]|\\.)*"/g, '""')
    .replaceAll(/`(?:[^`\\]|\\.)*`/g, "``");
}

/** Deep-clone an IR document so a tamper cannot leak into another case. */
function cloneIr(value: JsonValue): JsonValue {
  return JSON.parse(JSON.stringify(value)) as JsonValue;
}

// ---------------------------------------------------------------------------

const tmpResult = run(["mktemp", "-d", "-t", "webbit-tsgen-verify"], REPO_ROOT);
if (tmpResult.exitCode !== 0) {
  process.stderr.write(`verify: could not create a temporary directory\n${tmpResult.stderr}`);
  process.exit(1);
}
const TMP = tmpResult.stdout.trim();

try {
  process.stdout.write("webbit-tsgen: the generator type-checks itself\n");
  {
    const result = run(
      ["bun", "check", "--no-script", "--no-pretty", "-p", "."],
      `${REPO_ROOT}/tools/webbit-tsgen`,
    );
    check(
      "tools/webbit-tsgen has no type errors",
      result.exitCode === 0 && parseErrors(result.stdout).length === 0,
      `exit ${result.exitCode}\n${result.stdout}${result.stderr}`,
    );
  }

  process.stdout.write("\nwebbit-tsgen: the live Contract IR renders and generates\n");
  const taskdeskIr = renderIr("taskdesk");
  const issuesIr = renderIr("issues");
  const taskdeskTs = generate(taskdeskIr, { source: "moon run ... -- taskdesk" });
  const issuesTs = generate(issuesIr, { source: "moon run ... -- issues" });

  checkEqual(
    "the taskdesk surface declares all five operations",
    taskdeskIr.operations.length,
    5,
  );
  checkEqual(
    "the taskdesk operations are in code-point name order",
    taskdeskIr.operations.map((op) => op.name).join(","),
    "tasks_create,tasks_delete,tasks_get,tasks_list,tasks_update",
  );
  check(
    "the issues surface renders every authenticated operation",
    issuesIr.operations.length === 7,
    `expected 7 operations, got ${issuesIr.operations.length}`,
  );
  for (const [surface, source] of [
    ["taskdesk", taskdeskTs],
    ["issues", issuesTs],
  ] as const) {
    check(
      `the generated ${surface} module contains no \`any\``,
      !/(^|[^A-Za-z0-9_$])any([^A-Za-z0-9_$]|$)/m.test(stripCommentsAndStrings(source)),
      "the generator must never widen a type it does not understand",
    );
  }
  check(
    "a write-only field never reaches ReadablePointer",
    /readonly readablePointer: "\/title" \| "\/status" \| "\/priority" \| "\/needs_review";/.test(
      taskdeskTs,
    ) && /readonly writeOnlyPointer: "\/audit_note";/.test(taskdeskTs),
    "tasks_create must split /audit_note out of its readable pointers",
  );
  check(
    "a declared revision_pointer survives into the generated module",
    /readonly revisionPointer: "\/expected_revision";/.test(taskdeskTs) &&
      /readonly revisionPointer: "\/expected_revision";/.test(issuesTs),
    "both surfaces declare an optimistic-lock revision pointer",
  );

  // -------------------------------------------------------------------------
  // Positive: the generated modules and a hand-written client compile cleanly.
  // Every negative below is one token away from a line in this client.
  // -------------------------------------------------------------------------
  const CLIENT = `import {
  operations,
  type Input,
  type ReadablePointer,
  type ReconcileOp,
  type RevisionPointer,
  type SecretInput,
  type WriteOnlyPointer,
} from "./taskdesk.ts";

// (1) A readable pointer and a write-only pointer, each on its own side.
const readable: ReadablePointer<"tasks_create"> = "/title";
const secret: WriteOnlyPointer<"tasks_create"> = "/audit_note";
const note: SecretInput<"tasks_create"> = { pointer: "/audit_note", value: "why" };

// (2) A full input literal. Renaming a backend field or changing its type must
// break exactly this object, with no edit on the client side.
const update: Input<"tasks_update"> = {
  id: "tsk_7a1c3f20",
  expected_revision: 2,
  title: "Ship the Q1 launch checklist",
  status: "blocked",
  priority: 4,
  needs_review: false,
  audit_note: "blocked on legal review",
};

// (3) A recovery step this operation actually declares.
declare function reconcile<N extends keyof typeof operations>(
  op: N,
  via: ReconcileOp<N>,
): void;
reconcile("tasks_create", "tasks_list");

// The descriptor keeps its narrow literal tuple, not a widened string[].
const createOps: readonly ["tasks_list"] = operations["tasks_create"].reconcileOps;
const updatePin: RevisionPointer<"tasks_update"> =
  operations["tasks_update"].revisionPointer;

export { readable, secret, note, update, createOps, updatePin };
`;

  process.stdout.write("\nwebbit-tsgen: positive - the generated client type-checks\n");
  const positiveRoot = `${TMP}/positive`;
  await writeProject(positiveRoot, {
    "taskdesk.ts": taskdeskTs,
    "issues.ts": issuesTs,
    "client.ts": CLIENT,
  });
  {
    const { exitCode, errors } = typeCheck(positiveRoot);
    check(
      "both generated modules and the client compile under strict + exactOptionalPropertyTypes",
      exitCode === 0 && errors.length === 0,
      `exit ${exitCode}, errors: ${JSON.stringify(errors)}`,
    );
  }

  // -------------------------------------------------------------------------
  // Negative 1: a write-only pointer must not be assignable to ReadablePointer.
  // -------------------------------------------------------------------------
  process.stdout.write(
    "\nwebbit-tsgen: negative 1 - a write-only pointer is not readable\n",
  );
  const BAD_READABLE = `import type { ReadablePointer } from "./taskdesk.ts";

// Same declaration as the client's positive twin, one token different.
const leaked: ReadablePointer<"tasks_create"> = "/audit_note";

export { leaked };
`;
  const readableRoot = `${TMP}/negative-readable`;
  await writeProject(readableRoot, {
    "taskdesk.ts": taskdeskTs,
    "bad.ts": BAD_READABLE,
  });
  {
    const { exitCode, errors } = typeCheck(readableRoot);
    const expected = lineOf(BAD_READABLE, `"/audit_note"`);
    check(
      "assigning /audit_note to ReadablePointer is one TS2322 at the marked line",
      exitCode === 1 &&
        errors.length === 1 &&
        errors[0]!.code === "TS2322" &&
        errors[0]!.line === expected &&
        errors[0]!.file.endsWith("bad.ts"),
      `exit ${exitCode}, expected one TS2322 on bad.ts:${expected}, got ${JSON.stringify(errors)}`,
    );
  }

  // -------------------------------------------------------------------------
  // Negative 2: backend drift. The IR is tampered with, never the client, so
  // this is the real "the service changed under us" scenario.
  // -------------------------------------------------------------------------
  process.stdout.write("\nwebbit-tsgen: negative 2 - backend field drift\n");
  const rendered = run(
    [
      "moon",
      "run",
      "--target",
      "native",
      "examples/issues/cmd/contract_ir",
      "--",
      "taskdesk",
    ],
    REPO_ROOT,
  );
  if (rendered.exitCode !== 0) {
    throw new Error(`re-rendering the taskdesk IR failed:\n${rendered.stderr}`);
  }
  const baseDoc = JSON.parse(rendered.stdout) as Record<string, JsonValue>;

  function tamper(
    mutate: (update: Record<string, Record<string, JsonValue>>) => void,
  ): string {
    const doc = cloneIr(baseDoc as JsonValue) as {
      operations: Array<Record<string, JsonValue>>;
    };
    const update = doc.operations.find((op) => op["name"] === "tasks_update");
    if (update === undefined) throw new Error("tasks_update vanished from the IR");
    const schema = update["input_schema"] as Record<string, JsonValue>;
    mutate(schema["properties"] as Record<string, Record<string, JsonValue>>);
    return generate(parseContractIr(doc), { source: "tampered taskdesk IR" });
  }

  {
    const drifted = tamper((properties) => {
      // The backend now returns `priority` as a string.
      properties["priority"] = { type: "string", description: "drifted" };
    });
    const driftRoot = `${TMP}/negative-drift-type`;
    await writeProject(driftRoot, { "taskdesk.ts": drifted, "client.ts": CLIENT });
    const { exitCode, errors } = typeCheck(driftRoot);
    const expected = lineOf(CLIENT, "priority: 4,");
    check(
      "retyping priority breaks exactly the client line that sets it",
      exitCode === 1 &&
        errors.length === 1 &&
        errors[0]!.code === "TS2322" &&
        errors[0]!.line === expected &&
        errors[0]!.file.endsWith("client.ts"),
      `exit ${exitCode}, expected one TS2322 on client.ts:${expected}, got ${JSON.stringify(errors)}`,
    );
  }

  {
    const drifted = tamper((properties) => {
      // The backend renamed `title` to `headline`.
      const title = properties["title"]!;
      delete properties["title"];
      properties["headline"] = title;
    });
    const renameRoot = `${TMP}/negative-drift-rename`;
    await writeProject(renameRoot, { "taskdesk.ts": drifted, "client.ts": CLIENT });
    const { exitCode, errors } = typeCheck(renameRoot);
    check(
      "renaming a backend field breaks the unchanged client",
      exitCode === 1 &&
        errors.length >= 1 &&
        errors.every((error) => error.file.endsWith("client.ts")) &&
        errors.some((error) => error.code === "TS2353" || error.code === "TS2561"),
      `exit ${exitCode}, errors: ${JSON.stringify(errors)}`,
    );
  }

  // -------------------------------------------------------------------------
  // Negative 2c: a nullable secret. `@wb.nullable(secret)` emits
  // `anyOf: [{.., writeOnly: true}, null]` with no marker on the wrapper, so
  // judging the location by the wrapper alone would make a redacted value
  // readable. The positive twin proves the pointer is still usable as a secret.
  // -------------------------------------------------------------------------
  process.stdout.write("\nwebbit-tsgen: negative 2c - a nullable secret stays secret\n");
  {
    const doc = cloneIr(baseDoc as JsonValue) as {
      operations: Array<Record<string, JsonValue>>;
    };
    const create = doc.operations.find((op) => op["name"] === "tasks_create");
    if (create === undefined) throw new Error("tasks_create vanished from the IR");
    const schema = create["input_schema"] as Record<string, JsonValue>;
    const properties = schema["properties"] as Record<string, JsonValue>;
    properties["audit_note"] = {
      anyOf: [properties["audit_note"]!, { type: "null" }],
    };
    const wrapped = generate(parseContractIr(doc), { source: "nullable-secret IR" });
    check(
      "a nullable secret is absent from readablePointer",
      /readonly readablePointer: "\/title" \| "\/status" \| "\/priority" \| "\/needs_review";/.test(
        wrapped,
      ) && /readonly writeOnlyPointer: "\/audit_note";/.test(wrapped),
      "the nullable wrapper must not readmit /audit_note as readable",
    );

    const NULLABLE_SECRET = `import type { ReadablePointer, WriteOnlyPointer } from "./taskdesk.ts";

// Positive twin: the same pointer is still a usable write-only pointer.
const secret: WriteOnlyPointer<"tasks_create"> = "/audit_note";
// Negative: one token different.
const leaked: ReadablePointer<"tasks_create"> = "/audit_note";

export { secret, leaked };
`;
    const root = `${TMP}/negative-nullable-secret`;
    await writeProject(root, {
      "taskdesk.ts": wrapped,
      "bad.ts": NULLABLE_SECRET,
    });
    const { exitCode, errors } = typeCheck(root);
    const expected = lineOf(
      NULLABLE_SECRET,
      `const leaked: ReadablePointer<"tasks_create">`,
    );
    check(
      "a nullable secret assigned to ReadablePointer is one TS2322 at the marked line",
      exitCode === 1 &&
        errors.length === 1 &&
        errors[0]!.code === "TS2322" &&
        errors[0]!.line === expected &&
        errors[0]!.file.endsWith("bad.ts"),
      `exit ${exitCode}, expected one TS2322 on bad.ts:${expected}, got ${JSON.stringify(errors)}`,
    );
  }

  // -------------------------------------------------------------------------
  // Negative 3: a reconcile op that exists, but not for this operation. A
  // nonexistent name would fail against any loose `OpName`, so it would not
  // prove the tuple is narrow.
  // -------------------------------------------------------------------------
  process.stdout.write(
    "\nwebbit-tsgen: negative 3 - a reconcile op this operation never declared\n",
  );
  const BAD_RECONCILE = `import { operations, type ReconcileOp } from "./taskdesk.ts";

declare function reconcile<N extends keyof typeof operations>(
  op: N,
  via: ReconcileOp<N>,
): void;

// tasks_get is a real operation, but tasks_create declares only tasks_list.
reconcile("tasks_create", "tasks_get");
`;
  const reconcileRoot = `${TMP}/negative-reconcile`;
  await writeProject(reconcileRoot, {
    "taskdesk.ts": taskdeskTs,
    "bad.ts": BAD_RECONCILE,
  });
  {
    const { exitCode, errors } = typeCheck(reconcileRoot);
    const expected = lineOf(BAD_RECONCILE, `reconcile("tasks_create", "tasks_get");`);
    check(
      "passing tasks_get to tasks_create's reconcile step is one error at the marked line",
      exitCode === 1 &&
        errors.length === 1 &&
        errors[0]!.code === "TS2345" &&
        errors[0]!.line === expected &&
        errors[0]!.file.endsWith("bad.ts"),
      `exit ${exitCode}, expected one TS2345 on bad.ts:${expected}, got ${JSON.stringify(errors)}`,
    );
  }

  // -------------------------------------------------------------------------
  // The generator refuses to widen a schema it does not understand.
  // -------------------------------------------------------------------------
  process.stdout.write("\nwebbit-tsgen: unknown schema keywords fail the run\n");
  {
    const doc = cloneIr(baseDoc as JsonValue) as {
      operations: Array<Record<string, JsonValue>>;
    };
    const schema = doc.operations[0]!["input_schema"] as Record<string, JsonValue>;
    schema["$ref"] = "#/components/schemas/Whatever";
    let message = "";
    try {
      generate(parseContractIr(doc));
    } catch (error) {
      message = (error as Error).message;
    }
    check(
      "an unsupported JSON Schema keyword is reported, not silently widened",
      message.includes("$ref"),
      `expected a message naming $ref, got ${JSON.stringify(message)}`,
    );
  }
} finally {
  run(["rm", "-rf", TMP], REPO_ROOT);
}

process.stdout.write(
  failures === 0
    ? "\nwebbit-tsgen: all checks passed\n"
    : `\nwebbit-tsgen: ${failures} check(s) failed\n`,
);
process.exit(failures === 0 ? 0 : 1);
