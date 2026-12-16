// Minimal ambient declarations for the Bun runtime members this tool uses.
//
// `webbit-tsgen` installs no npm packages, so `@types/bun` and `@types/node`
// are unavailable. Declaring the handful of members used here keeps the tool
// type-checked under `strict` without a dependency, and keeps the surface
// visible: anything not listed is not used.

declare namespace BunRuntime {
  interface FileHandle {
    text(): Promise<string>;
  }

  interface SpawnSyncResult {
    readonly exitCode: number;
    readonly stdout: Uint8Array;
    readonly stderr: Uint8Array;
  }

  interface SpawnSyncOptions {
    readonly cwd?: string;
    readonly stdin?: "ignore";
  }
}

declare const Bun: {
  readonly argv: readonly string[];
  readonly stdin: BunRuntime.FileHandle;
  file(path: string): BunRuntime.FileHandle;
  write(path: string, contents: string): Promise<number>;
  spawnSync(
    command: readonly string[],
    options?: BunRuntime.SpawnSyncOptions,
  ): BunRuntime.SpawnSyncResult;
};

declare const process: {
  readonly stdout: { write(text: string): unknown };
  readonly stderr: { write(text: string): unknown };
  exit(code: number): never;
};

declare class TextDecoder {
  constructor(label?: string);
  decode(input?: Uint8Array): string;
}
