import { Link, useParams } from "react-router";
import { ModuleView } from "../components/ModuleView";
import { useModuleIndex } from "../hooks/useModuleIndex";
import { NotFound } from "./NotFound";

export function ModuleCategory() {
  const params = useParams();
  const path = [params.group, params.subcategory].filter(Boolean).join("/");
  const { index, error, loading } = useModuleIndex();

  if (loading) {
    return <p className="text-app-text-muted">Loading...</p>;
  }

  if (error) {
    return <p className="text-app-error">Error: {error}</p>;
  }

  const isModule = index?.some((e) => e.modulePath === path) ?? false;
  if (isModule) {
    return <ModuleView modulePath={path} />;
  }

  const modules =
    index?.filter(
      (e) => e.category === path || e.category.startsWith(`${path}/`),
    ) ?? [];

  if (modules.length === 0) {
    return <NotFound message={`No modules found in "${path}".`} />;
  }

  return (
    <div>
      <h1 className="text-2xl font-bold text-app-text mb-4">{path}</h1>
      <div className="space-y-2">
        {modules.map((mod) => (
          <Link
            key={mod.modulePath}
            to={`/${mod.modulePath}`}
            className="block border border-app-border rounded-lg p-4 hover:border-app-accent hover:bg-app-accent-bg transition-colors"
          >
            <div className="flex items-center justify-between gap-2">
              <span className="font-medium text-app-text">
                {mod.category === path ? mod.name : mod.modulePath}
              </span>
              <span className="text-xs text-app-text-muted shrink-0">
                {mod.optionCount} options
              </span>
            </div>
            {mod.options.length > 0 && (
              <p className="text-sm text-app-text-muted mt-1 truncate">
                {mod.options
                  .slice(0, 3)
                  .map((o) => o.name)
                  .join(", ")}
                {mod.options.length > 3 && "..."}
              </p>
            )}
          </Link>
        ))}
      </div>
    </div>
  );
}
