{pkgs, ...}: {
  type = "app";
  program = "${pkgs.chips-deploy}/bin/deploy";
}
