{pkgs}: let
  ev = pkgs.lib.evalModules {
    specialArgs = {
      inherit pkgs;
      system = pkgs.stdenv.hostPlatform.system;
    };
    modules = [
      (pkgs.path + "/lib/modules/generic/assertions.nix")
      ../modules/chips/config/dir.nix
      ../modules/chips/config/shell.nix
      ../modules/chips/programs/taskfile.nix
      {
        programs.taskfile.enable = true;
        programs.taskfile.config.tasks = {
          prepare.cmd = "echo prepare";
          example = {
            desc = "Example";
            aliases = ["alias"];
            deps = ["prepare"];
            cmds = ["echo body"];
          };
          wrapped = {
            banner = "Banner";
            preCmds = ["echo pre"];
            cmd = "echo main";
            postCmds = ["echo post"];
          };
          cached = {
            status = ["true"];
            cmds = ["exit 99"];
          };
        };
      }
    ];
  };
in
  pkgs.runCommand "taskfile-test" {nativeBuildInputs = [pkgs.go-task];} ''
    ${ev.config.devShell.hooks.taskfile.script}
    task --list | grep -q example
    task alias | grep -q body
    task wrapped | grep -q post
    task cached
    touch "$out"
  ''
