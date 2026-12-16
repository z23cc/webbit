// Shape of the `Contract IR` document emitted by `@wb.render_contract_ir`.
// Parsed defensively: a field this generator relies on is proved present before
// it is read, so a malformed document fails with a located message instead of
// producing a plausible-looking but wrong client.

export type JsonValue =
  | null
  | boolean
  | number
  | string
  | readonly JsonValue[]
  | { readonly [key: string]: JsonValue };

export type JsonObject = { readonly [key: string]: JsonValue };

/** Every JSON Schema keyword `webbit/schema` can emit. */
export const KNOWN_SCHEMA_KEYWORDS: ReadonlySet<string> = new Set([
  "type",
  "description",
  "title",
  "enum",
  "anyOf",
  "properties",
  "required",
  "additionalProperties",
  "items",
  "minItems",
  "maxItems",
  "minProperties",
  "maxProperties",
  "minimum",
  "maximum",
  "minLength",
  "maxLength",
  "default",
  "writeOnly",
]);

export class IrError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "IrError";
  }
}

export interface HttpBindIr {
  readonly verb: string;
  readonly path: string;
  readonly successStatus: number;
  readonly pathParams: readonly string[];
}

export interface McpBindIr {
  readonly toolName: string;
  readonly title: string | null;
}

export interface WebMcpBindIr {
  readonly toolName: string;
  readonly title: string | null;
  readonly autoSubmit: boolean;
}

export interface FaultIr {
  readonly code: string;
  readonly category: string;
  readonly httpStatus: number;
  readonly retryable: boolean;
  readonly writeOutcome: "known" | "unknown";
  readonly source: "declared" | "standard";
  readonly suggestedOps: readonly string[];
}

export interface OperationIr {
  readonly name: string;
  readonly toolset: string;
  readonly summary: string;
  readonly effect: string;
  readonly idempotent: boolean;
  readonly replay: string;
  readonly reconcileOps: readonly string[];
  readonly revisionPointer: string | null;
  readonly access: { readonly kind: string; readonly scopes: readonly string[] };
  readonly http: HttpBindIr | null;
  readonly mcp: McpBindIr | null;
  readonly webmcp: WebMcpBindIr | null;
  readonly inputSchema: JsonObject;
  readonly outputSchema: JsonValue;
  readonly faultCatalog: readonly FaultIr[];
}

export interface ContractIr {
  readonly irVersion: number;
  readonly service: {
    readonly title: string;
    readonly version: string;
    readonly description: string;
    readonly serverUrl: string | null;
  };
  readonly operations: readonly OperationIr[];
}

/** The only IR envelope version this generator understands. */
export const SUPPORTED_IR_VERSION = 1;

/** `Array.isArray` cannot narrow a `readonly` array out of a union on its own. */
export function isJsonObject(
  value: JsonValue | undefined,
): value is JsonObject {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

function isObject(value: JsonValue | undefined, where: string): JsonObject {
  if (!isJsonObject(value)) {
    throw new IrError(`${where}: expected a JSON object`);
  }
  return value;
}

function str(parent: JsonObject, key: string, where: string): string {
  const value = parent[key];
  if (typeof value !== "string") {
    throw new IrError(`${where}.${key}: expected a string`);
  }
  return value;
}

function nullableStr(
  parent: JsonObject,
  key: string,
  where: string,
): string | null {
  const value = parent[key];
  if (value === null || value === undefined) return null;
  if (typeof value !== "string") {
    throw new IrError(`${where}.${key}: expected a string or null`);
  }
  return value;
}

function num(parent: JsonObject, key: string, where: string): number {
  const value = parent[key];
  if (typeof value !== "number") {
    throw new IrError(`${where}.${key}: expected a number`);
  }
  return value;
}

function bool(parent: JsonObject, key: string, where: string): boolean {
  const value = parent[key];
  if (typeof value !== "boolean") {
    throw new IrError(`${where}.${key}: expected a boolean`);
  }
  return value;
}

function strArray(
  parent: JsonObject,
  key: string,
  where: string,
): readonly string[] {
  const value = parent[key];
  if (!Array.isArray(value)) {
    throw new IrError(`${where}.${key}: expected an array`);
  }
  return value.map((item, index) => {
    if (typeof item !== "string") {
      throw new IrError(`${where}.${key}[${index}]: expected a string`);
    }
    return item;
  });
}

function parseHttp(value: JsonValue, where: string): HttpBindIr | null {
  if (value === null || value === undefined) return null;
  const bind = isObject(value, where);
  return {
    verb: str(bind, "verb", where),
    path: str(bind, "path", where),
    successStatus: num(bind, "success_status", where),
    pathParams: strArray(bind, "path_params", where),
  };
}

function parseMcp(value: JsonValue, where: string): McpBindIr | null {
  if (value === null || value === undefined) return null;
  const bind = isObject(value, where);
  return {
    toolName: str(bind, "tool_name", where),
    title: nullableStr(bind, "title", where),
  };
}

function parseWebMcp(value: JsonValue, where: string): WebMcpBindIr | null {
  if (value === null || value === undefined) return null;
  const bind = isObject(value, where);
  return {
    toolName: str(bind, "tool_name", where),
    title: nullableStr(bind, "title", where),
    autoSubmit: bool(bind, "auto_submit", where),
  };
}

function parseFault(value: JsonValue, where: string): FaultIr {
  const fault = isObject(value, where);
  const writeOutcome = str(fault, "write_outcome", where);
  if (writeOutcome !== "known" && writeOutcome !== "unknown") {
    throw new IrError(`${where}.write_outcome: expected "known" or "unknown"`);
  }
  const source = str(fault, "source", where);
  if (source !== "declared" && source !== "standard") {
    throw new IrError(`${where}.source: expected "declared" or "standard"`);
  }
  return {
    code: str(fault, "code", where),
    category: str(fault, "category", where),
    httpStatus: num(fault, "http_status", where),
    retryable: bool(fault, "retryable", where),
    writeOutcome,
    source,
    suggestedOps: strArray(fault, "suggested_ops", where),
  };
}

function parseOperation(value: JsonValue, where: string): OperationIr {
  const op = isObject(value, where);
  const name = str(op, "name", where);
  const at = `${where} (${name})`;
  const faults = op["fault_catalog"];
  if (!Array.isArray(faults)) {
    throw new IrError(`${at}.fault_catalog: expected an array`);
  }
  return {
    name,
    toolset: str(op, "toolset", at),
    summary: str(op, "summary", at),
    effect: str(op, "effect", at),
    idempotent: bool(op, "idempotent", at),
    replay: str(op, "replay", at),
    reconcileOps: strArray(op, "reconcile_ops", at),
    revisionPointer: nullableStr(op, "revision_pointer", at),
    access: (() => {
      const access = isObject(op["access"], `${at}.access`);
      return {
        kind: str(access, "kind", `${at}.access`),
        scopes: strArray(access, "scopes", `${at}.access`),
      };
    })(),
    http: parseHttp(op["http"] ?? null, `${at}.http`),
    mcp: parseMcp(op["mcp"] ?? null, `${at}.mcp`),
    webmcp: parseWebMcp(op["webmcp"] ?? null, `${at}.webmcp`),
    inputSchema: isObject(op["input_schema"], `${at}.input_schema`),
    outputSchema: op["output_schema"] ?? null,
    faultCatalog: faults.map((fault, index) =>
      parseFault(fault, `${at}.fault_catalog[${index}]`),
    ),
  };
}

export function parseContractIr(raw: unknown): ContractIr {
  const doc = isObject(raw as JsonValue, "contract IR");
  const irVersion = num(doc, "ir_version", "contract IR");
  if (irVersion !== SUPPORTED_IR_VERSION) {
    throw new IrError(
      `contract IR: ir_version ${irVersion} is not supported ` +
        `(this generator reads version ${SUPPORTED_IR_VERSION})`,
    );
  }
  const service = isObject(doc["service"], "contract IR.service");
  const operations = doc["operations"];
  if (!Array.isArray(operations)) {
    throw new IrError("contract IR.operations: expected an array");
  }
  return {
    irVersion,
    service: {
      title: str(service, "title", "contract IR.service"),
      version: str(service, "version", "contract IR.service"),
      description: str(service, "description", "contract IR.service"),
      serverUrl: nullableStr(service, "server_url", "contract IR.service"),
    },
    operations: operations.map((op, index) =>
      parseOperation(op, `contract IR.operations[${index}]`),
    ),
  };
}
