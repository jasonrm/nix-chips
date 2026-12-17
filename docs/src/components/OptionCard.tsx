import type { ModuleOption } from "../lib/types";
import { CopyButton } from "./CopyButton";

const SENTINEL_VALUES = new Set([
  "«complex»",
  "«function»",
  "«error»",
  "«derivation»",
  "‹name›",
  "<value>",
]);

export function OptionCard({ option }: { option: ModuleOption }) {
  const anchorHref = `#${encodeURIComponent(option.name)}`;
  const snippet = buildOptionSnippet(option);

  return (
    <div
      className="border border-app-border rounded-lg p-4 mb-3"
      id={option.name}
    >
      <h3 className="mb-2 flex items-start gap-1.5">
        <a
          href={anchorHref}
          className="inline-flex h-6 w-6 shrink-0 items-center justify-center rounded border border-app-border font-mono text-xs font-medium text-app-text-muted hover:border-app-border hover:bg-app-bg-alt hover:text-app-accent"
          aria-label={`Link to ${option.name}`}
          title="Link to option"
        >
          #
        </a>
        <CopyButton
          text={option.name}
          ariaLabel={`Copy option name ${option.name}`}
          title="Copy option name"
        />
        <span className="min-w-0 flex-1 select-text break-all pt-0.5 font-mono text-sm font-semibold text-app-text">
          {option.name}
        </span>
      </h3>

      {snippet && (
        <CopyableCode
          label="Assignment"
          value={snippet}
          copyAriaLabel={`Copy Nix snippet for ${option.name}`}
          emphasized
          hideLabel
        />
      )}

      <div className="mt-3 grid grid-cols-[auto_1fr] gap-x-3 gap-y-1 text-sm">
        <span className="text-app-text-muted font-medium">Type</span>
        <span className="font-mono text-app-text">{option.type}</span>

        {option.required && (
          <>
            <span className="text-app-text-muted font-medium">Status</span>
            <span className="text-app-error text-xs font-medium">Required</span>
          </>
        )}

        {option.readOnly && !option.required && (
          <>
            <span className="text-app-text-muted font-medium">Access</span>
            <span className="text-app-warning text-xs font-medium">
              Read only
            </span>
          </>
        )}
      </div>

      {option.description && (
        <p className="mt-2 whitespace-pre-line text-sm text-app-text-muted">
          {option.description}
        </p>
      )}

      {option.example !== undefined && (
        <CopyableCode label="Example" value={option.example} emphasized />
      )}

      {option.default !== undefined && (
        <CopyableCode label="Default" value={option.default} />
      )}

      {option.defaultText !== undefined && (
        <p className="mt-2 text-xs text-app-text-muted">
          <span className="font-medium">Default note:</span>{" "}
          {option.defaultText}
        </p>
      )}

      {option.declarations.length > 0 && (
        <div className="mt-2 text-xs text-app-text-muted">
          Declared in:{" "}
          {option.declarations.map((d, i) => (
            <span key={d}>
              {i > 0 && ", "}
              <code>{d}</code>
            </span>
          ))}
        </div>
      )}
    </div>
  );
}

function isSentinel(value: string): boolean {
  const trimmed = value.trim();
  return (
    SENTINEL_VALUES.has(trimmed) ||
    (trimmed.startsWith("«") && trimmed.endsWith("»"))
  );
}

function fallbackNixValueForType(typeStr: string): string {
  const t = typeStr.toLowerCase();
  if (t.startsWith("null or ")) return "null";
  if (t.includes("boolean")) return "true";
  if (t.includes("port") || t.includes("integer") || t.includes("number")) {
    return "0";
  }
  if (t.startsWith("list of ")) return "[]";
  if (t.startsWith("attribute set") || t.includes("submodule")) return "{}";
  if (t === "package") return "pkgs.hello";
  if (t.includes("one of ")) {
    const match = typeStr.match(/one of ("[^"]+")/);
    if (match?.[1]) return match[1];
  }
  if (t.includes("path")) return "./.";
  return '""';
}

function formatSnippetRhs(
  raw: string | undefined,
  option: ModuleOption,
): string | undefined {
  if (raw === undefined) return undefined;
  const trimmed = raw.trim();
  if (trimmed === "" || isSentinel(trimmed)) return undefined;
  if (option.defaultText && trimmed === option.defaultText.trim()) {
    if (option.type === "package" && /^pkgs\.[A-Za-z0-9_.-]+$/.test(trimmed)) {
      return trimmed;
    }
    return undefined;
  }
  if (
    trimmed === "true" ||
    trimmed === "false" ||
    trimmed === "null" ||
    /^-?\d+(\.\d+)?$/.test(trimmed) ||
    (trimmed.startsWith("[") && trimmed.endsWith("]")) ||
    (trimmed.startsWith("{") && trimmed.endsWith("}")) ||
    (trimmed.startsWith('"') && trimmed.endsWith('"'))
  ) {
    return trimmed;
  }
  if (option.type === "package" && /^pkgs\.[A-Za-z0-9_.-]+$/.test(trimmed)) {
    return trimmed;
  }
  return `"${trimmed
    .replace(/\\/g, "\\\\")
    .replace(/"/g, '\\"')
    .replace(/\$\{/g, "\\${")
    .replace(/\n/g, "\\n")}"`;
}

function buildOptionSnippet(option: ModuleOption): string | undefined {
  if (option.snippet) return option.snippet;
  if (option.readOnly) return undefined;

  const rhs =
    formatSnippetRhs(option.example, option) ??
    formatSnippetRhs(option.default, option) ??
    fallbackNixValueForType(option.type);

  return `${option.name} = ${rhs};`;
}

function CopyableCode({
  label,
  value,
  copyAriaLabel,
  emphasized = false,
  hideLabel = false,
}: {
  label: string;
  value: string;
  copyAriaLabel?: string;
  emphasized?: boolean;
  hideLabel?: boolean;
}) {
  const shouldUseBlock = value.includes("\n") || value.length > 72;
  const ariaLabel = copyAriaLabel ?? `Copy ${label.toLowerCase()} value`;

  return (
    <div className={emphasized ? "mt-4" : "mt-3"}>
      <div
        className={
          hideLabel
            ? "flex items-start gap-1.5"
            : "grid grid-cols-[auto_auto_1fr] items-start gap-x-2"
        }
      >
        {!hideLabel && (
          <span
            className={
              emphasized
                ? "pt-0.5 text-sm font-semibold text-app-text"
                : "pt-0.5 text-sm font-medium text-app-text-muted"
            }
          >
            {label}
          </span>
        )}
        <CopyButton
          text={value}
          ariaLabel={ariaLabel}
          title={ariaLabel}
          className="shrink-0"
        />
        {shouldUseBlock ? (
          <pre className="min-w-0 max-h-56 flex-1 overflow-auto whitespace-pre-wrap break-words rounded bg-app-bg-alt p-2 text-xs text-app-text">
            <code>{value}</code>
          </pre>
        ) : (
          <code className="min-w-0 flex-1 select-text break-all rounded bg-app-bg-alt px-1.5 py-1 text-xs text-app-text">
            {value}
          </code>
        )}
      </div>
    </div>
  );
}
