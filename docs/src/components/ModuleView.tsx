import { useState } from "react";
import { Link } from "react-router";
import { type ModuleOption, useModuleData } from "../hooks/useDocs";

async function copyText(text: string) {
  try {
    return await navigator.clipboard.writeText(text);
  } catch {}
  const ta = Object.assign(document.createElement("textarea"), { value: text });
  ta.style.cssText = "position:fixed;opacity:0";
  document.body.append(ta);
  ta.select();
  const ok = document.execCommand("copy");
  ta.remove();
  if (!ok) throw new Error("Copy failed");
}

export function CopyButton(p: {
  text: string;
  ariaLabel: string;
  className?: string;
}) {
  const [st, setSt] = useState<"idle" | "ok" | "err">("idle");
  const onClick = async () => {
    try {
      await copyText(p.text);
      setSt("ok");
    } catch {
      setSt("err");
    }
    window.setTimeout(() => setSt("idle"), 1500);
  };
  const cls = `icon-btn ${p.className ?? ""}`;
  return (
    <button
      type="button"
      onClick={onClick}
      className={cls}
      aria-label={p.ariaLabel}
      title={p.ariaLabel}
    >
      {st === "ok" ? "✓" : st === "err" ? "!" : "⧉"}
    </button>
  );
}

export function NotFound({ message }: { message?: string }) {
  const msg = message ?? "The requested documentation page could not be found.";
  return (
    <div className="py-8">
      <h1 className="text-2xl font-bold mb-2">404 — Page not found</h1>
      <p className="text-sm text-app-text-muted mb-4">{msg}</p>
      <Link
        to="/"
        className="text-sm font-medium text-app-accent hover:underline"
      >
        Back to home
      </Link>
    </div>
  );
}

function CodeRow(p: {
  label: string;
  val: string;
  aria?: string;
  hi?: boolean;
  bare?: boolean;
}) {
  const blk = p.val.includes("\n") || p.val.length > 72;
  const cls = `${p.hi ? "mt-4" : "mt-3"} ${p.bare ? "flex items-start gap-1.5" : "grid grid-cols-[auto_auto_1fr] items-start gap-x-2"}`;
  const lbl = `pt-0.5 text-sm ${p.hi ? "font-semibold" : "font-medium text-app-text-muted"}`;
  const aria = p.aria ?? `Copy ${p.label.toLowerCase()} value`;
  const preCls =
    "code-box max-h-56 overflow-auto whitespace-pre-wrap break-words p-2";
  const code = blk ? (
    <pre className={preCls}>
      <code>{p.val}</code>
    </pre>
  ) : (
    <code className="code-box select-text break-all px-1.5 py-1">{p.val}</code>
  );
  return (
    <div className={cls}>
      {!p.bare && <span className={lbl}>{p.label}</span>}
      <CopyButton text={p.val} ariaLabel={aria} />
      {code}
    </div>
  );
}

export function OptionCard({ option: o }: { option: ModuleOption }) {
  const href = `#${encodeURIComponent(o.name)}`;
  const badge = o.required
    ? ["Status", "Required", "text-app-error"]
    : o.readOnly
      ? ["Access", "Read only", "text-app-warning"]
      : null;
  const nameCls =
    "min-w-0 flex-1 select-text break-all pt-0.5 font-mono text-sm font-semibold";
  return (
    <div className="border border-app-border rounded-lg p-4 mb-3" id={o.name}>
      <h3 className="mb-2 flex items-start gap-1.5">
        <a
          href={href}
          className="icon-btn font-mono hover:text-app-accent"
          aria-label={`Link to ${o.name}`}
          title="Link to option"
        >
          #
        </a>
        <CopyButton text={o.name} ariaLabel={`Copy option name ${o.name}`} />
        <span className={nameCls}>{o.name}</span>
      </h3>
      {o.snippet && (
        <CodeRow
          label="Assignment"
          val={o.snippet}
          aria={`Copy Nix snippet for ${o.name}`}
          hi
          bare
        />
      )}
      <div className="mt-3 grid grid-cols-[auto_1fr] gap-x-3 gap-y-1 text-sm">
        <span className="text-app-text-muted font-medium">Type</span>
        <span className="font-mono">{o.type}</span>
        {badge && (
          <>
            <span className="text-app-text-muted font-medium">{badge[0]}</span>
            <span className={`${badge[2]} text-xs font-medium`}>
              {badge[1]}
            </span>
          </>
        )}
      </div>
      {o.description && (
        <p className="mt-2 whitespace-pre-line text-sm text-app-text-muted">
          {o.description}
        </p>
      )}
      {o.example !== undefined && (
        <CodeRow label="Example" val={o.example} hi />
      )}
      {o.default !== undefined && <CodeRow label="Default" val={o.default} />}
      {o.defaultText !== undefined && (
        <p className="mt-2 text-xs text-app-text-muted">
          <span className="font-medium">Default note:</span> {o.defaultText}
        </p>
      )}
      {o.declarations.length > 0 && (
        <p className="mt-2 text-xs text-app-text-muted">
          Declared in: <code>{o.declarations.join(", ")}</code>
        </p>
      )}
    </div>
  );
}

export function ModuleView({ modulePath }: { modulePath: string }) {
  const { data, error, loading } = useModuleData(modulePath);
  if (loading)
    return <p className="text-app-text-muted">Loading module data...</p>;
  if (error || !data)
    return <NotFound message={error ?? `Module "${modulePath}" not found.`} />;
  const src = data.sourceLabel ?? `modules/${data.modulePath}.nix`;
  return (
    <>
      <div className="mb-6">
        <h1 className="text-2xl font-bold">{data.title ?? data.modulePath}</h1>
        {data.intro && (
          <p className="text-sm text-app-text-muted mt-1">{data.intro}</p>
        )}
        <p className="text-sm text-app-text-muted mt-1">
          Source:{" "}
          <code className="bg-app-bg-alt px-1.5 py-0.5 rounded">{src}</code>
          {" | "}
          <a
            href={`/${data.modulePath}.md`}
            className="text-app-accent hover:underline"
          >
            View as markdown
          </a>
        </p>
      </div>
      <h2 className="text-lg font-semibold mb-3">
        Options ({data.options.length})
      </h2>
      {data.options.map((opt) => (
        <OptionCard key={opt.name} option={opt} />
      ))}
    </>
  );
}
