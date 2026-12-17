import { Link, useParams, useSearchParams } from "react-router";
import { CopyButton, ModuleView, NotFound } from "../components/ModuleView";
import { useModuleIndex, useSearch } from "../hooks/useDocs";

export function Home() {
  const { index, categories, error, loading } = useModuleIndex();
  if (error)
    return (
      <p className="text-app-error">Error loading module index: {error}</p>
    );
  if (loading)
    return <p className="text-app-text-muted">Loading module index...</p>;
  return (
    <>
      <h1 className="text-3xl font-bold mb-2">nix-chips</h1>
      <p className="text-app-text-muted mb-6">
        A Nix flake library with reusable modules for development environments,
        services, and system configurations.
      </p>
      <div className="space-y-6">
        {categories.map((cat) => (
          <section key={cat}>
            <h2 className="text-lg font-semibold mb-2">
              <Link to={`/${cat}`} className="hover:text-app-accent">
                {cat}
              </Link>
            </h2>
            <div className="grid grid-cols-1 sm:grid-cols-2 gap-2">
              {index
                ?.filter((e) => e.category === cat)
                .map((m) => (
                  <Link
                    key={m.modulePath}
                    to={`/${m.modulePath}`}
                    className="card block p-3"
                  >
                    <span className="font-medium">{m.name}</span>
                    <span className="text-xs text-app-text-muted ml-2">
                      {m.optionCount} options
                    </span>
                  </Link>
                ))}
            </div>
          </section>
        ))}
      </div>
    </>
  );
}

export function ModuleCategory() {
  const { group, subcategory, module } = useParams();
  const path = [group, subcategory, module].filter(Boolean).join("/");
  const { index, error, loading } = useModuleIndex();
  if (module) return <ModuleView modulePath={path} />;
  if (loading) return <p className="text-app-text-muted">Loading...</p>;
  if (error) return <p className="text-app-error">Error: {error}</p>;
  if (index?.some((e) => e.modulePath === path))
    return <ModuleView modulePath={path} />;
  const mods =
    index?.filter(
      (e) => e.category === path || e.category.startsWith(`${path}/`),
    ) ?? [];
  if (!mods.length)
    return <NotFound message={`No modules found in "${path}".`} />;
  return (
    <>
      <h1 className="text-2xl font-bold mb-4">{path}</h1>
      <div className="space-y-2">
        {mods.map((m) => {
          const preview = m.options
            .slice(0, 3)
            .map((o) => o.name)
            .join(", ");
          const label = m.category === path ? m.name : m.modulePath;
          return (
            <Link
              key={m.modulePath}
              to={`/${m.modulePath}`}
              className="card block p-4"
            >
              <div className="flex items-center justify-between gap-2">
                <span className="font-medium">{label}</span>
                <span className="text-xs text-app-text-muted shrink-0">
                  {m.optionCount} options
                </span>
              </div>
              {preview && (
                <p className="text-sm text-app-text-muted mt-1 truncate">
                  {preview}
                  {m.options.length > 3 && "..."}
                </p>
              )}
            </Link>
          );
        })}
      </div>
    </>
  );
}

export function SearchResults() {
  const [params] = useSearchParams();
  const query = params.get("q") || "";
  const { results, ready, error } = useSearch(query);
  if (!query)
    return <p className="text-app-text-muted">Enter a search query.</p>;
  if (error)
    return (
      <p className="text-app-error">Error loading search index: {error}</p>
    );
  if (!ready)
    return <p className="text-app-text-muted">Loading search index...</p>;
  return (
    <>
      <h1 className="text-2xl font-bold mb-1">Search Results</h1>
      <p className="text-sm text-app-text-muted mb-4">
        {results.length} results for "{query}"
      </p>
      {!results.length ? (
        <p className="text-app-text-muted">No results found.</p>
      ) : (
        <div className="space-y-2">
          {results.map(({ item: it }) => {
            const to = `/${it.modulePath}#${encodeURIComponent(it.optionName)}`;
            return (
              <div
                key={`${it.modulePath}:${it.optionName}`}
                className="card flex items-start gap-2"
              >
                <Link to={to} className="min-w-0 flex-1 p-3 pr-0">
                  <div className="select-text break-all font-mono text-sm font-medium">
                    {it.optionName}
                  </div>
                  <div className="mt-1 flex items-center gap-2 text-xs text-app-text-muted">
                    <span>{it.modulePath}</span>
                    <span>|</span>
                    <span className="font-mono">{it.type}</span>
                  </div>
                  {it.description && (
                    <p className="mt-1 truncate text-sm text-app-text-muted">
                      {it.description}
                    </p>
                  )}
                </Link>
                <CopyButton
                  text={it.optionName}
                  ariaLabel={`Copy option name ${it.optionName}`}
                  className="mt-3 mr-3"
                />
              </div>
            );
          })}
        </div>
      )}
    </>
  );
}
