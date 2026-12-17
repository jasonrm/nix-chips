import { BrowserRouter, Route, Routes } from "react-router";
import { Layout } from "./components/Chrome";
import { NotFound } from "./components/ModuleView";
import { Home, ModuleCategory, SearchResults } from "./routes/Pages";

export function App() {
  return (
    <BrowserRouter>
      <Routes>
        <Route element={<Layout />}>
          <Route index element={<Home />} />
          <Route path="search" element={<SearchResults />} />
          <Route
            path=":group/:subcategory/:module"
            element={<ModuleCategory />}
          />
          <Route path=":group/:subcategory" element={<ModuleCategory />} />
          <Route path=":group" element={<ModuleCategory />} />
          <Route path="*" element={<NotFound />} />
        </Route>
      </Routes>
    </BrowserRouter>
  );
}
