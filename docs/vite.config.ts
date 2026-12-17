import type { IncomingMessage, ServerResponse } from "node:http";
import tailwindcss from "@tailwindcss/vite";
import react from "@vitejs/plugin-react";
import { defineConfig, type Plugin } from "vite";

function rewriteMarkdownUrl(url?: string): string | undefined {
  if (!url) return url;
  const qIdx = url.indexOf("?");
  const pathname = qIdx === -1 ? url : url.slice(0, qIdx);
  const query = qIdx === -1 ? "" : url.slice(qIdx);
  if (pathname.endsWith(".md") && !pathname.startsWith("/data/")) {
    return `/data${pathname}${query}`;
  }
  return url;
}

function attachMarkdownMiddleware(middlewares: {
  use: (
    fn: (req: IncomingMessage, res: ServerResponse, next: () => void) => void,
  ) => void;
}) {
  middlewares.use((req, _res, next) => {
    const rewritten = rewriteMarkdownUrl(req.url);
    if (rewritten) {
      req.url = rewritten;
    }
    next();
  });
}

// Rewrite /*.md requests to /data/*.md so Vite serves them from public/data/
function markdownRewrite(): Plugin {
  return {
    name: "markdown-rewrite",
    configureServer(server) {
      attachMarkdownMiddleware(server.middlewares);
    },
    configurePreviewServer(server) {
      attachMarkdownMiddleware(server.middlewares);
    },
  };
}

export default defineConfig({
  plugins: [markdownRewrite(), react(), tailwindcss()],
  build: {
    outDir: "dist",
  },
});
