import Fuse from "fuse.js";
import { useEffect, useMemo, useState } from "react";

export type ModuleOption = {
  name: string;
  type: string;
  default?: string;
  defaultText?: string;
  description: string;
  example?: string;
  snippet?: string;
  required?: boolean;
  readOnly: boolean;
  declarations: string[];
};
type Base = { modulePath: string; category: string; name: string };
type ModuleData = Base & {
  title?: string;
  sourceLabel?: string;
  intro?: string;
  options: ModuleOption[];
};
type IndexEntry = Base & {
  optionCount: number;
  options: { name: string; type: string; description: string }[];
};

const modCache = new Map<string, ModuleData>();
let idxCache: IndexEntry[] | null = null;
let idxReq: Promise<IndexEntry[]> | null = null;
let idxCtrl: AbortController | null = null;
let idxSubs = 0;

const isAbort = (e: unknown) =>
  e instanceof DOMException && e.name === "AbortError";
const toErr = (e: unknown) => (e instanceof Error ? e.message : String(e));

async function fetchJson<T>(url: string, signal: AbortSignal, msg?: string) {
  const res = await fetch(url, { signal });
  if (!res.ok) throw new Error(msg ?? `Request failed (${res.status})`);
  const ct = res.headers.get("content-type") ?? "";
  if (!ct.includes("application/json"))
    throw new Error(`Expected JSON for ${url}, got ${ct || "unknown"}`);
  return (await res.json()) as T;
}

function loadIndex() {
  if (idxCache) return Promise.resolve(idxCache);
  if (idxReq) return idxReq;
  const ctrl = new AbortController();
  idxCtrl = ctrl;
  idxReq = fetchJson<IndexEntry[]>("/data/_index.json", ctrl.signal)
    .then((d) => {
      idxCache = d;
      return d;
    })
    .finally(() => {
      if (idxCtrl === ctrl) {
        idxCtrl = null;
        idxReq = null;
      }
    });
  return idxReq;
}

export function useModuleIndex() {
  const [[index, error], set] = useState<[IndexEntry[] | null, string | null]>([
    idxCache,
    null,
  ]);
  useEffect(() => {
    if (idxCache) return set([idxCache, null]);
    let dead = false;
    idxSubs += 1;
    loadIndex()
      .then((d) => !dead && set([d, null]))
      .catch((e: unknown) => !dead && !isAbort(e) && set([null, toErr(e)]));
    return () => {
      dead = true;
      idxSubs = Math.max(0, idxSubs - 1);
      if (idxSubs === 0) idxCtrl?.abort();
    };
  }, []);
  const categories = useMemo(
    () => (index ? [...new Set(index.map((e) => e.category))].sort() : []),
    [index],
  );
  return { index, categories, error, loading: !index && !error };
}

export function useModuleData(path: string | undefined) {
  const [[data, error], set] = useState<[ModuleData | null, string | null]>(
    () => [path ? (modCache.get(path) ?? null) : null, null],
  );
  useEffect(() => {
    if (!path) return;
    const hit = modCache.get(path);
    if (hit) return set([hit, null]);
    set([null, null]);
    const ctrl = new AbortController();
    const url = `/data/${path}.json`;
    fetchJson<ModuleData>(url, ctrl.signal, `Module not found: ${path}`)
      .then((mod) => {
        if (ctrl.signal.aborted) return;
        modCache.set(path, mod);
        set([mod, null]);
      })
      .catch(
        (e: unknown) =>
          !ctrl.signal.aborted && !isAbort(e) && set([null, toErr(e)]),
      );
    return () => ctrl.abort();
  }, [path]);
  return { data, error, loading: !data && !error && Boolean(path) };
}

const KEYS = [
  { name: "optionName", weight: 2 },
  { name: "moduleName", weight: 1.5 },
  { name: "description", weight: 1 },
  { name: "type", weight: 0.5 },
];

export function useSearch(query: string) {
  const { index, loading, error } = useModuleIndex();
  const fuse = useMemo(() => {
    const items = (index ?? []).flatMap((e) =>
      e.options.map((o) => ({
        ...o,
        modulePath: e.modulePath,
        moduleName: e.name,
        optionName: o.name,
      })),
    );
    return new Fuse(items, {
      keys: KEYS,
      threshold: 0.4,
      ignoreLocation: true,
      includeScore: true,
    });
  }, [index]);
  const results = useMemo(
    () => (query.length >= 2 ? fuse.search(query, { limit: 50 }) : []),
    [fuse, query],
  );
  return { results, ready: !loading && Boolean(index), error };
}
