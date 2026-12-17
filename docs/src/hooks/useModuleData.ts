import { useEffect, useState } from "react";
import type { ModuleData } from "../lib/types";

const cache = new Map<string, ModuleData>();

export function useModuleData(modulePath: string | undefined) {
  const [data, setData] = useState<ModuleData | null>(() =>
    modulePath ? (cache.get(modulePath) ?? null) : null,
  );
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    if (!modulePath) return;

    const cached = cache.get(modulePath);
    if (cached) {
      setData(cached);
      setError(null);
      return;
    }

    setData(null);
    setError(null);

    const controller = new AbortController();
    const url = `/data/${modulePath}.json`;

    fetch(url, { signal: controller.signal })
      .then(async (res) => {
        if (!res.ok) {
          throw new Error(`Module not found: ${modulePath}`);
        }
        const contentType = res.headers.get("content-type") ?? "";
        if (!contentType.includes("application/json")) {
          throw new Error(
            `Expected JSON response for ${url}, got ${contentType || "unknown"}`,
          );
        }
        return (await res.json()) as ModuleData;
      })
      .then((mod) => {
        if (!controller.signal.aborted) {
          cache.set(modulePath, mod);
          setData(mod);
        }
      })
      .catch((err: unknown) => {
        if (controller.signal.aborted) return;
        if (err instanceof DOMException && err.name === "AbortError") return;
        setError(err instanceof Error ? err.message : String(err));
      });

    return () => {
      controller.abort();
    };
  }, [modulePath]);

  return { data, error, loading: !data && !error && Boolean(modulePath) };
}
