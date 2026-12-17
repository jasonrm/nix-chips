import { useEffect, useState } from "react";
import type { IndexEntry } from "../lib/types";

let cachedIndex: IndexEntry[] | null = null;
let inflightIndexPromise: Promise<IndexEntry[]> | null = null;
let inflightController: AbortController | null = null;
let activeSubscribers = 0;

function fetchModuleIndex(): Promise<IndexEntry[]> {
  if (cachedIndex) {
    return Promise.resolve(cachedIndex);
  }
  if (inflightIndexPromise) {
    return inflightIndexPromise;
  }

  const controller = new AbortController();
  inflightController = controller;

  const url = "/data/_index.json";
  inflightIndexPromise = fetch(url, { signal: controller.signal })
    .then(async (res) => {
      if (!res.ok) {
        throw new Error(`Failed to load index: ${res.status}`);
      }
      const contentType = res.headers.get("content-type") ?? "";
      if (!contentType.includes("application/json")) {
        throw new Error(
          `Expected JSON response for ${url}, got ${contentType || "unknown"}`,
        );
      }
      return (await res.json()) as IndexEntry[];
    })
    .then((data) => {
      cachedIndex = data;
      return data;
    })
    .finally(() => {
      if (inflightController === controller) {
        inflightController = null;
        inflightIndexPromise = null;
      }
    });

  return inflightIndexPromise;
}

export function useModuleIndex() {
  const [index, setIndex] = useState<IndexEntry[] | null>(cachedIndex);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    if (cachedIndex) {
      setIndex(cachedIndex);
      return;
    }

    let cancelled = false;
    activeSubscribers += 1;

    fetchModuleIndex()
      .then((data) => {
        if (!cancelled) {
          setIndex(data);
        }
      })
      .catch((err: unknown) => {
        if (cancelled) return;
        if (err instanceof DOMException && err.name === "AbortError") return;
        setError(err instanceof Error ? err.message : String(err));
      });

    return () => {
      cancelled = true;
      activeSubscribers = Math.max(0, activeSubscribers - 1);
      if (activeSubscribers === 0 && inflightController) {
        inflightController.abort();
      }
    };
  }, []);

  const categories = index
    ? [...new Set(index.map((e) => e.category))].sort()
    : [];

  return { index, categories, error, loading: !index && !error };
}
