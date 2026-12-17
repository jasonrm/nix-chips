import { useCallback, useEffect, useRef, useState } from "react";
import { useNavigate } from "react-router";

function isEditableElement(target: EventTarget | null): boolean {
  if (!(target instanceof HTMLElement)) return false;
  const tag = target.tagName;
  return (
    tag === "INPUT" ||
    tag === "TEXTAREA" ||
    tag === "SELECT" ||
    target.isContentEditable
  );
}

export function SearchBar() {
  const [value, setValue] = useState("");
  const inputRef = useRef<HTMLInputElement>(null);
  const navigate = useNavigate();

  useEffect(() => {
    function handleKeyDown(e: KeyboardEvent) {
      if (
        e.key === "/" &&
        !e.metaKey &&
        !e.ctrlKey &&
        !e.altKey &&
        !isEditableElement(e.target)
      ) {
        e.preventDefault();
        inputRef.current?.focus();
        inputRef.current?.select();
      }
    }

    window.addEventListener("keydown", handleKeyDown);
    return () => window.removeEventListener("keydown", handleKeyDown);
  }, []);

  const handleSubmit = useCallback(
    (e: React.FormEvent) => {
      e.preventDefault();
      if (value.trim()) {
        navigate(`/search?q=${encodeURIComponent(value.trim())}`);
      }
    },
    [value, navigate],
  );

  return (
    <search>
      <form onSubmit={handleSubmit} className="relative">
        <input
          ref={inputRef}
          type="search"
          value={value}
          onChange={(e) => setValue(e.target.value)}
          onKeyDown={(e) => {
            if (e.key === "Escape") {
              inputRef.current?.blur();
            }
          }}
          placeholder="Search options..."
          aria-label="Search options"
          className="w-full pl-3 pr-8 py-1.5 text-sm border border-app-border rounded-md bg-app-bg text-app-text focus:outline-none focus:ring-2 focus:ring-app-accent focus:border-app-accent placeholder:text-app-text-muted"
        />
        <kbd className="absolute right-2 top-1/2 -translate-y-1/2 text-xs text-app-text-muted pointer-events-none">
          /
        </kbd>
      </form>
    </search>
  );
}
