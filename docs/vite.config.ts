import tailwindcss from "@tailwindcss/vite";
import react from "@vitejs/plugin-react";
import { defineConfig, type Plugin } from "vite";

const attach: Plugin["configureServer"] = (s) =>
  s.middlewares.use((req, _, next) => {
    req.url = req.url?.replace(/^(\/(?!data\/)[^?]+\.md)(\?.*)?$/, "/data$1$2");
    next();
  });

const mdPlugin: Plugin = {
  name: "markdown-rewrite",
  configureServer: attach,
  configurePreviewServer: attach as Plugin["configurePreviewServer"],
};

export default defineConfig({
  plugins: [mdPlugin, react(), tailwindcss()],
  build: { outDir: "dist" },
});
