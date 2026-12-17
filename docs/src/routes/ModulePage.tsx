import { useParams } from "react-router";
import { ModuleView } from "../components/ModuleView";

export function ModulePage() {
  const params = useParams();

  const modulePath = [params.group, params.subcategory, params.module]
    .filter(Boolean)
    .join("/");

  return <ModuleView modulePath={modulePath} />;
}
