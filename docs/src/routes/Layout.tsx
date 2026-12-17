import { useEffect, useRef, useState } from "react";
import { Outlet, useLocation } from "react-router";
import { Breadcrumbs } from "../components/Breadcrumbs";
import { SearchBar } from "../components/SearchBar";
import { Sidebar } from "../components/Sidebar";
import { ThemeSelector } from "../components/ThemeSelector";

export function Layout() {
  const [mobileMenuOpen, setMobileMenuOpen] = useState(false);
  const location = useLocation();
  const prevPathRef = useRef(location.pathname);

  useEffect(() => {
    if (prevPathRef.current !== location.pathname) {
      prevPathRef.current = location.pathname;
      setMobileMenuOpen(false);
    }
  }, [location.pathname]);

  useEffect(() => {
    if (!mobileMenuOpen) return;
    function handleKeyDown(e: KeyboardEvent) {
      if (e.key === "Escape") {
        setMobileMenuOpen(false);
      }
    }
    window.addEventListener("keydown", handleKeyDown);
    return () => window.removeEventListener("keydown", handleKeyDown);
  }, [mobileMenuOpen]);

  return (
    <div className="flex h-screen bg-app-bg text-app-text">
      <Sidebar className="hidden md:block" />

      {mobileMenuOpen && (
        <div className="fixed inset-0 z-40 flex md:hidden">
          <div
            className="fixed inset-0 bg-black/50"
            aria-hidden="true"
            onClick={() => setMobileMenuOpen(false)}
          />
          <div className="relative z-50 flex h-full">
            <Sidebar
              id="mobile-sidebar"
              className="h-full shadow-xl"
              onNavigate={() => setMobileMenuOpen(false)}
            />
            <button
              type="button"
              onClick={() => setMobileMenuOpen(false)}
              aria-label="Close navigation menu"
              className="ml-2 mt-3 h-8 w-8 rounded border border-app-border bg-app-bg text-app-text flex items-center justify-center shadow"
            >
              ×
            </button>
          </div>
        </div>
      )}

      <div className="flex-1 overflow-y-auto min-w-0">
        <header className="sticky top-0 z-10 bg-app-bg border-b border-app-border px-4 sm:px-6 py-3">
          <div className="max-w-3xl flex items-center gap-3">
            <button
              type="button"
              onClick={() => setMobileMenuOpen((open) => !open)}
              aria-label="Open navigation menu"
              aria-expanded={mobileMenuOpen}
              aria-controls="mobile-sidebar"
              className="md:hidden inline-flex h-8 w-8 shrink-0 items-center justify-center rounded border border-app-border text-app-text hover:bg-app-bg-alt"
            >
              ☰
            </button>
            <div className="flex-1 min-w-0">
              <SearchBar />
            </div>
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
