import { BrowserRouter, Route, Routes } from "react-router";
import { ModuleView } from "./components/ModuleView";
import { Home } from "./routes/Home";
import { Layout } from "./routes/Layout";
import { LibMkFlakePage } from "./routes/LibMkFlakePage";
import { ModuleCategory } from "./routes/ModuleCategory";
import { ModulePage } from "./routes/ModulePage";
import { NotFound } from "./routes/NotFound";
import { SearchResults } from "./routes/SearchResults";

export function App() {
  return (
    <BrowserRouter>
      <Routes>
        <Route element={<Layout />}>
          <Route index element={<Home />} />
          <Route path="search" element={<SearchResults />} />
          <Route path="lib/mkFlake" element={<LibMkFlakePage />} />
          <Route
            path="lib/traefik"
            element={
              <ModuleView
                modulePath="lib/traefik"
                title="lib.traefik"
                description="Traefik routing helper functions exported on chips.lib.traefik."
                sourceLabel="lib/traefik.nix"
              />
            }
          />
          <Route
            path="apps"
            element={
              <ModuleView
                modulePath="apps"
                title="apps"
                description="Runnable flake apps provided by nix-chips via nix run."
                sourceLabel="apps/*.nix"
              />
            }
          />

          {/* Category pages: chips/config, chips/programs, chips/services */}
          <Route path=":group/:subcategory" element={<ModuleCategory />} />

          {/* Module pages: chips/config/shell, chips/services/mysql, etc. */}
          <Route path=":group/:subcategory/:module" element={<ModulePage />} />

          {/* Top-level categories: chips, lib, shared, nixos, home-manager */}
          <Route path=":group" element={<ModuleCategory />} />

          <Route path="*" element={<NotFound />} />
        </Route>
      </Routes>
    </BrowserRouter>
  );
}
