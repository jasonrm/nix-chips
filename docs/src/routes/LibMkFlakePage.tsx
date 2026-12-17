import { ModuleView } from "../components/ModuleView";

export function LibMkFlakePage() {
  return (
    <ModuleView
      modulePath="lib/mkFlake"
      title="lib.mkFlake"
      description="The main entry point for nix-chips. Configure your project's flake outputs by passing typed options to lib.mkFlake."
      sourceLabel="lib/flakeOptions.nix"
      sortRequiredFirst
    />
  );
}
