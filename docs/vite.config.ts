import tailwindcss from "@tailwindcss/vite";
import react from "@vitejs/plugin-react";
import { defineConfig, type Plugin, type ViteDevServer } from "vite";

function attach({ middlewares }: Pick<ViteDevServer, "middlewares">) {
  middlewares.use((req, _, next) => {
    req.url = req.url?.replace(/^(\/(?!data\/)[^?]+\.md)(\?.*)?$/, "/data$1$2");
    next();
  });
}

const mdPlugin: Plugin = {
  name: "markdown-rewrite",
  configureServer: attach,
  configurePreviewServer: attach,
};

export default defineConfig({
  plugins: [mdPlugin, react(), tailwindcss()],
  build: { outDir: "dist" },
});
