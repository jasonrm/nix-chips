import { useEffect, useRef, useState } from "react";
import { Link, Outlet, useLocation, useNavigate } from "react-router";
import { useModuleIndex } from "../hooks/useDocs";

type Theme = "system" | "light" | "dark";
const THEMES: [Theme, string, string][] = [
  ["system", "System", "◐"],
  ["light", "Light", "○"],
  ["dark", "Dark", "●"],
];

function ThemeSelector() {
  const [theme, setTheme] = useState<Theme>(
    () => (localStorage.getItem("theme") as Theme | null) || "system",
  );
  useEffect(() => {
    const mq = window.matchMedia("(prefers-color-scheme: dark)");
    const apply = () =>
      document.documentElement.classList.toggle(
        "dark",
        theme === "dark" || (theme === "system" && mq.matches),
      );
    apply();
    mq.addEventListener("change", apply);
    return () => mq.removeEventListener("change", apply);
  }, [theme]);
  const pick = (v: Theme) => () => {
    localStorage.setItem("theme", v);
    setTheme(v);
  };
  const cls = (on: boolean) =>
    `px-2 py-1 ${on ? "bg-app-accent text-app-accent-fg" : "text-app-text-muted hover:bg-app-bg-alt"}`;
  return (
    <fieldset className="flex overflow-hidden rounded border border-app-border text-xs shrink-0 m-0 p-0">
      <legend className="sr-only">Theme selector</legend>
      {THEMES.map(([v, label, icon]) => (
        <button
          key={v}
          type="button"
          onClick={pick(v)}
          className={cls(theme === v)}
          title={`${label} theme`}
          aria-label={`Switch to ${label} theme`}
          aria-pressed={theme === v}
        >
          {icon}
        </button>
      ))}
    </fieldset>
  );
}

function SearchBar() {
  const [q, setQ] = useState("");
  const ref = useRef<HTMLInputElement>(null);
  const nav = useNavigate();
  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      const el = e.target;
      const edit =
        el instanceof HTMLElement &&
        (/^(INPUT|TEXTAREA|SELECT)$/.test(el.tagName) || el.isContentEditable);
      if (e.key === "/" && !e.metaKey && !e.ctrlKey && !e.altKey && !edit) {
        e.preventDefault();
        ref.current?.focus();
        ref.current?.select();
      }
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, []);
  const submit = (e: React.FormEvent) => {
    e.preventDefault();
    if (q.trim()) nav(`/search?q=${encodeURIComponent(q.trim())}`);
  };
  const cls =
    "w-full pl-3 pr-8 py-1.5 text-sm border border-app-border rounded-md bg-app-bg focus:outline-none focus:ring-2 focus:ring-app-accent placeholder:text-app-text-muted";
  return (
    <search className="flex-1 min-w-0">
      <form onSubmit={submit} className="relative">
        <input
          ref={ref}
          type="search"
          value={q}
          onChange={(e) => setQ(e.target.value)}
          onKeyDown={(e) => e.key === "Escape" && ref.current?.blur()}
          placeholder="Search options..."
          aria-label="Search options"
          className={cls}
        />
        <kbd className="absolute right-2 top-1/2 -translate-y-1/2 text-xs text-app-text-muted pointer-events-none">
          /
        </kbd>
      </form>
    </search>
  );
}

function Breadcrumbs() {
  const { pathname } = useLocation();
  const { index } = useModuleIndex();
  const parts = pathname.split("/").filter(Boolean);
  if (!parts.length) return null;
  const routable = (p: string) =>
    p === "search" ||
    (index
      ? index.some(
          (e) =>
            e.modulePath === p ||
            e.category === p ||
            e.category.startsWith(`${p}/`),
        )
      : p === "chips" || p === "lib");
  const navCls =
    "flex flex-wrap items-center gap-1.5 text-sm text-app-text-muted mb-4";
  return (
    <nav aria-label="Breadcrumb" className={navCls}>
      <Link to="/" className="hover:text-app-text">
        Home
      </Link>
      {parts.map((part, i) => {
        const clean = parts.slice(0, i + 1).join("/");
        const lbl = decodeURIComponent(part);
        const last = i === parts.length - 1;
        const node = last ? (
          <span className="text-app-text font-medium">{lbl}</span>
        ) : routable(clean) ? (
          <Link to={`/${clean}`} className="hover:text-app-text">
            {lbl}
          </Link>
        ) : (
          <span>{lbl}</span>
        );
        return (
          <span key={clean} className="flex items-center gap-1.5">
            <span aria-hidden="true">/</span>
            {node}
          </span>
        );
      })}
    </nav>
  );
}

function Sidebar(p: { id?: string; cls?: string; onNav?: () => void }) {
  const { index, categories, error, loading } = useModuleIndex();
  const { pathname } = useLocation();
  const navCls = `w-64 shrink-0 border-r border-app-border bg-app-bg-alt p-4 overflow-y-auto ${p.cls ?? ""}`;
  const catCls =
    "block text-xs font-semibold uppercase tracking-wider text-app-text-muted mb-1 hover:text-app-text";
  const linkCls = (on: boolean) =>
    `block px-2 py-1 text-sm rounded ${on ? "bg-app-accent-bg text-app-accent-text font-medium" : "hover:bg-app-bg hover:text-app-accent"}`;
  if (loading)
    return (
      <nav id={p.id} aria-label="Module navigation" className={navCls}>
        <p className="text-sm text-app-text-muted">Loading...</p>
      </nav>
    );
  return (
    <nav id={p.id} aria-label="Module navigation" className={navCls}>
      <Link
        to="/"
        onClick={p.onNav}
        className="block text-lg font-bold mb-4 hover:text-app-accent"
      >
        nix-chips
      </Link>
      {error && (
        <p className="text-xs text-app-error mb-3">
          Failed to load modules: {error}
        </p>
      )}
      {categories.map((cat) => (
        <div key={cat} className="mb-4">
          <Link to={`/${cat}`} onClick={p.onNav} className={catCls}>
            {cat}
          </Link>
          <ul className="space-y-0.5">
            {index
              ?.filter((e) => e.category === cat)
              .map((m) => {
                const to = `/${m.modulePath}`;
                return (
                  <li key={to}>
                    <Link
                      to={to}
                      onClick={p.onNav}
                      className={linkCls(pathname === to)}
                    >
                      {m.name}
                    </Link>
                  </li>
                );
              })}
          </ul>
        </div>
      ))}
    </nav>
  );
}

export function Layout() {
  const [open, setOpen] = useState(false);
  const { pathname } = useLocation();
  const close = () => setOpen(false);
  useEffect(() => {
    void pathname;
    setOpen(false);
  }, [pathname]);
  useEffect(() => {
    if (!open) return;
    const onKey = (e: KeyboardEvent) => e.key === "Escape" && setOpen(false);
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [open]);
  const hdrCls =
    "sticky top-0 z-10 bg-app-bg border-b border-app-border px-4 sm:px-6 py-3";
  return (
    <div className="flex h-screen bg-app-bg text-app-text">
      <Sidebar cls="hidden md:block" />
      {open && (
        <div className="fixed inset-0 z-40 flex md:hidden">
          <div
            className="fixed inset-0 bg-black/50"
            aria-hidden="true"
            onClick={close}
          />
          <div className="relative z-50 flex h-full">
            <Sidebar id="mobile-sidebar" cls="h-full shadow-xl" onNav={close} />
            <button
              type="button"
              onClick={close}
              aria-label="Close navigation menu"
              className="nav-btn ml-2 mt-3 shadow"
            >
              ×
            </button>
          </div>
        </div>
      )}
      <div className="flex-1 overflow-y-auto min-w-0">
        <header className={hdrCls}>
          <div className="max-w-3xl flex items-center gap-3">
            <button
              type="button"
              onClick={() => setOpen((v) => !v)}
              aria-label="Open navigation menu"
              aria-expanded={open}
              aria-controls="mobile-sidebar"
              className="nav-btn md:hidden"
            >
              ☰
            </button>
            <SearchBar />
            <ThemeSelector />
          </div>
        </header>
        <main className="px-4 sm:px-6 py-6 max-w-3xl">
          <Breadcrumbs />
          <Outlet />
        </main>
      </div>
    </div>
  );
}
