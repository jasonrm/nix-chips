interface ImportMeta {
  readonly main: boolean;
}

interface RequestInit {
  tls?: {
    ca?: string;
    cert?: string;
    key?: string;
    rejectUnauthorized?: boolean;
  };
}

declare const process: {
  argv: string[];
  env: Record<string, string | undefined>;
  platform: string;
  arch: string;
  pid: number;
  cwd(): string;
  exit(code?: number): never;
  stdout: {
    write(chunk: string | Uint8Array): boolean;
  };
  stderr: {
    write(chunk: string | Uint8Array): boolean;
  };
  on(event: string, listener: (...args: unknown[]) => void): void;
  off(event: string, listener: (...args: unknown[]) => void): void;
  removeListener(event: string, listener: (...args: unknown[]) => void): void;
};

declare const Buffer: {
  from(
    input: string | Uint8Array | ArrayBuffer,
    encoding?: string,
  ): Uint8Array & {
    toString(encoding?: string): string;
  };
  concat(list: Uint8Array[]): Uint8Array;
};

declare namespace Bun {
  interface Subprocess {
    stdout: ReadableStream<Uint8Array>;
    stderr: ReadableStream<Uint8Array>;
    exited: Promise<number>;
    kill(signal?: number): void;
  }

  interface SyncSubprocess {
    exitCode: number;
    stdout: Uint8Array & { toString(encoding?: string): string };
    stderr: Uint8Array & { toString(encoding?: string): string };
  }

  function spawn(
    cmd: string[],
    options?: {
      cwd?: string;
      env?: Record<string, string | undefined>;
      stdout?: "pipe" | "inherit" | "ignore";
      stderr?: "pipe" | "inherit" | "ignore";
    },
  ): Subprocess;

  function spawnSync(
    cmd: string[],
    options?: {
      cwd?: string;
      env?: Record<string, string | undefined>;
      stdout?: "pipe" | "inherit" | "ignore";
      stderr?: "pipe" | "inherit" | "ignore";
    },
  ): SyncSubprocess;
}

declare module "bun:test" {
  export function describe(name: string, fn: () => void | Promise<void>): void;
  export function test(name: string, fn: () => void | Promise<void>): void;
  export namespace test {
    export function skipIf(
      condition: boolean,
    ): (name: string, fn: () => void | Promise<void>) => void;
  }
  export function it(name: string, fn: () => void | Promise<void>): void;
  export function beforeEach(fn: () => void | Promise<void>): void;
  export function afterEach(fn: () => void | Promise<void>): void;
  export function beforeAll(fn: () => void | Promise<void>): void;
  export function afterAll(fn: () => void | Promise<void>): void;

  export interface ExpectMatchers<T> {
    toBe(expected: T): void;
    toEqual(expected: unknown): void;
    toContain(expected: unknown): void;
    toMatch(expected: RegExp | string): void;
    toHaveLength(expected: number): void;
    toBeUndefined(): void;
    toBeNull(): void;
    toBeDefined(): void;
    toBeTruthy(): void;
    toBeFalsy(): void;
    toBeGreaterThan(expected: number): void;
    toBeLessThan(expected: number): void;
    toThrow(expected?: RegExp | string): void;
    not: ExpectMatchers<T>;
    resolves: ExpectMatchers<Awaited<T>>;
    rejects: ExpectMatchers<unknown>;
  }

  export function expect<T>(value: T): ExpectMatchers<T>;
}

declare module "node:fs" {
  export function existsSync(path: string): boolean;
  export function readFileSync(path: string, encoding: "utf8"): string;
  export function writeFileSync(
    path: string,
    data: string | Uint8Array,
    options?: { mode?: number; encoding?: string },
  ): void;
  export function mkdirSync(
    path: string,
    options?: { recursive?: boolean; mode?: number },
  ): string | undefined;
  export function mkdtempSync(prefix: string): string;
  export function chmodSync(path: string, mode: number): void;
  export function rmSync(
    path: string,
    options?: { recursive?: boolean; force?: boolean },
  ): void;
  export function renameSync(oldPath: string, newPath: string): void;
  export function statSync(path: string): { mode: number; size: number };
}

declare module "node:os" {
  export function tmpdir(): string;
  export function homedir(): string;
}

declare module "node:path" {
  export function join(...paths: string[]): string;
  export function resolve(...paths: string[]): string;
  export function basename(path: string): string;
  export function dirname(path: string): string;
}

declare module "node:crypto" {
  export function createHash(algorithm: string): {
    update(data: string | Uint8Array): {
      digest(encoding: "hex"): string;
    };
  };
  export function randomBytes(size: number): Uint8Array & {
    toString(encoding: "hex"): string;
  };
}
