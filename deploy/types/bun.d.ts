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
  stdout: { write(s: string | Uint8Array): boolean };
  stderr: { write(s: string | Uint8Array): boolean };
  on(ev: string, fn: (...a: unknown[]) => void): void;
};
declare const Buffer: {
  from(s: string, e?: string): { toString(e?: string): string };
};
declare namespace Bun {
  type O = { cwd?: string; env?: object; stdout?: string; stderr?: string };
  type P = {
    stdout: ReadableStream;
    stderr: ReadableStream;
    exited: Promise<number>;
  };
  function spawn(cmd: string[], o?: O): P;
  function spawnSync(
    cmd: string[],
    o?: O,
  ): { exitCode: number; stdout: { toString(): string } };
}
declare module "bun:test" {
  type Fn = () => void | Promise<void>;
  export function test(name: string, fn: Fn): void;
  export namespace test {
    export function skipIf(c: boolean): (name: string, fn: Fn) => void;
  }
  export interface M<T> {
    toBe(e: T): void;
    toEqual(e: unknown): void;
    toContain(e: unknown): void;
    toThrow(e?: RegExp | string): void;
    toBeUndefined(): void;
    toBeNull(): void;
    not: M<T>;
    rejects: M<unknown>;
  }
  export function expect<T>(v: T): M<T>;
}
declare module "node:fs" {
  export function existsSync(p: string): boolean;
  export function readFileSync(p: string, e: "utf8"): string;
  export function writeFileSync(p: string, d: string, o?: object): void;
  export function mkdirSync(p: string, o?: object): void;
  export function chmodSync(p: string, m: number): void;
  export function rmSync(p: string, o?: object): void;
  export function renameSync(a: string, b: string): void;
  export function statSync(p: string): { mode: number };
}
declare module "node:os" {
  export function tmpdir(): string;
  export function homedir(): string;
}
declare module "node:path" {
  export function join(...p: string[]): string;
  export function resolve(...p: string[]): string;
  export function basename(p: string): string;
  export function dirname(p: string): string;
}
declare module "node:crypto" {
  type H = { update(d: string): { digest(e: "hex"): string } };
  export function createHash(a: string): H;
  export function randomBytes(n: number): { toString(e: "hex"): string };
}
