import { Link, useLocation } from "react-router";
import { useModuleIndex } from "../hooks/useModuleIndex";

interface SidebarProps {
  id?: string;
  className?: string;
  onNavigate?: () => void;
}

export function Sidebar({ id, className = "", onNavigate }: SidebarProps) {
  const { index, categories, error, loading } = useModuleIndex();
  const location = useLocation();

  if (loading) {
    return (
      <nav
        id={id}
        aria-label="Module navigation"
        className={`w-64 shrink-0 border-r border-app-border bg-app-bg-alt p-4 overflow-y-auto ${className}`}
      >
        <p className="text-sm text-app-text-muted">Loading...</p>
      </nav>
    );
  }

  const grouped = new Map<string, { name: string; path: string }[]>();
  for (const cat of categories) {
    grouped.set(cat, []);
  }
  if (index) {
    for (const entry of index) {
      grouped.get(entry.category)?.push({
        name: entry.name,
        path: `/${entry.modulePath}`,
      });
    }
  }

  return (
    <nav
      id={id}
      aria-label="Module navigation"
      className={`w-64 shrink-0 border-r border-app-border bg-app-bg-alt overflow-y-auto ${className}`}
    >
      <div className="p-4">
        <Link
          to="/"
          onClick={onNavigate}
          className="block text-lg font-bold text-app-text mb-4 hover:text-app-accent"
        >
          nix-chips
        </Link>

        {error && (
          <p className="text-xs text-app-error mb-3">
            Failed to load modules: {error}
          </p>
        )}

        {[...grouped.entries()].map(([category, modules]) => (
          <div key={category} className="mb-4">
            <Link
              to={`/${category}`}
              onClick={onNavigate}
              className="block text-xs font-semibold uppercase tracking-wider text-app-text-muted mb-1 hover:text-app-text"
            >
              {category}
            </Link>
            <ul className="space-y-0.5">
              {modules.map((mod) => (
                <li key={mod.path}>
                  <Link
                    to={mod.path}
                    onClick={onNavigate}
                    className={`block px-2 py-1 text-sm rounded transition-colors ${
                      location.pathname === mod.path
                        ? "bg-app-accent-bg text-app-accent-text font-medium"
                        : "text-app-text hover:bg-app-bg hover:text-app-accent"
                    }`}
                  >
                    {mod.name}
                  </Link>
                </li>
              ))}
            </ul>
          </div>
        ))}
      </div>
    </nav>
  );
}
