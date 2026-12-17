import { useModuleData } from "../hooks/useModuleData";
import { NotFound } from "../routes/NotFound";
import { OptionCard } from "./OptionCard";

interface ModuleViewProps {
  modulePath: string;
  title?: string;
  description?: string;
  sourceLabel?: string;
  sortRequiredFirst?: boolean;
}

export function ModuleView({
  modulePath,
  title,
  description,
  sourceLabel,
  sortRequiredFirst = false,
}: ModuleViewProps) {
  const { data, error, loading } = useModuleData(modulePath);

  if (loading) {
    return <p className="text-app-text-muted">Loading module data...</p>;
  }

  if (error) {
    return <NotFound message={error} />;
  }

  if (!data) {
    return <NotFound message={`Module "${modulePath}" not found.`} />;
  }

  const options = sortRequiredFirst
    ? [...data.options].sort((a, b) => {
        const aReq = Boolean(a.required);
        const bReq = Boolean(b.required);
        if (aReq !== bReq) return aReq ? -1 : 1;
        return a.name.localeCompare(b.name);
      })
    : data.options;

  const resolvedSource = sourceLabel ?? `modules/${data.modulePath}.nix`;

  return (
    <div>
      <div className="mb-6">
        <h1 className="text-2xl font-bold text-app-text">
          {title ?? data.modulePath}
        </h1>
        {description && (
          <p className="text-sm text-app-text-muted mt-1">{description}</p>
        )}
        <p className="text-sm text-app-text-muted mt-1">
          Source:{" "}
          <code className="bg-app-bg-alt px-1.5 py-0.5 rounded">
            {resolvedSource}
          </code>
          {" | "}
          <a
            href={`/${data.modulePath}.md`}
            className="text-app-accent hover:underline"
          >
            View as markdown
          </a>
        </p>
      </div>

      <h2 className="text-lg font-semibold text-app-text mb-3">
        Options ({options.length})
      </h2>

      <div>
        {options.map((opt) => (
          <OptionCard key={opt.name} option={opt} />
        ))}
      </div>
    </div>
  );
}
