import { Link, useLocation } from "react-router";
import { useModuleIndex } from "../hooks/useModuleIndex";

export function Breadcrumbs() {
  const location = useLocation();
  const { index } = useModuleIndex();
  const parts = location.pathname.split("/").filter(Boolean);

  if (parts.length === 0) return null;

  const isRoutablePath = (path: string): boolean => {
    const clean = path.replace(/^\/+/, "");
    if (
      clean === "search" ||
      clean === "apps" ||
      clean === "lib/mkFlake" ||
      clean === "lib/traefik"
    ) {
      return true;
    }
    if (!index) {
      return clean === "chips" || clean === "lib";
    }
    return index.some(
      (entry) =>
        entry.modulePath === clean ||
        entry.category === clean ||
        entry.category.startsWith(`${clean}/`),
    );
  };

  const crumbs = parts.map((part, i) => {
    const path = `/${parts.slice(0, i + 1).join("/")}`;
    return {
      label: decodeURIComponent(part),
      path,
      isLast: i === parts.length - 1,
      routable: isRoutablePath(path),
    };
  });

  return (
    <nav
      aria-label="Breadcrumb"
      className="flex flex-wrap items-center gap-1.5 text-sm text-app-text-muted mb-4"
    >
      <Link to="/" className="hover:text-app-text">
        Home
      </Link>
      {crumbs.map((crumb) => (
        <span key={crumb.path} className="flex items-center gap-1.5">
          <span aria-hidden="true">/</span>
          {crumb.isLast ? (
            <span className="text-app-text font-medium">{crumb.label}</span>
          ) : crumb.routable ? (
            <Link to={crumb.path} className="hover:text-app-text">
              {crumb.label}
            </Link>
          ) : (
            <span>{crumb.label}</span>
          )}
        </span>
      ))}
    </nav>
  );
}
