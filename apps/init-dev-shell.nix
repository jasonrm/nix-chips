{pkgs, ...}: let
  template = pkgs.writeText "template.nix" ''
    {...}: {
      imports = [../default.nix];
      config = {
        dir.project = "$PWD";
        # Collected SSH public keys (for secrets.collections.<name>.recipients):
    $PUBLIC_SSH_KEY
      };
    }
  '';

  init-dev-shell = pkgs.writeShellScript "init-dev-shell" ''
    set -euo pipefail
    [ $# -eq 1 ] && [[ "$1" =~ ^[A-Za-z0-9-]+$ ]] || { echo "Usage: $(basename "$0") <github-username>" >&2; exit 1; }
    tmp=$(${pkgs.coreutils}/bin/mktemp); trap '${pkgs.coreutils}/bin/rm -f "$tmp"' EXIT
    {
      for f in "$HOME/.ssh/id_rsa.pub" "$HOME/.ssh/id_ed25519.pub"; do [ -f "$f" ] && cat "$f"; done
      ${pkgs.curl}/bin/curl -fsSL "https://github.com/$1.keys" 2>/dev/null | ${pkgs.gnugrep}/bin/grep -E '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256) ' || true
    } | ${pkgs.coreutils}/bin/cut -d" " -f1-2 | ${pkgs.coreutils}/bin/sort -u | ${pkgs.gnused}/bin/sed 's/^/    # "/;s/$/"/' > "$tmp" || true
    export PUBLIC_SSH_KEY=$(cat "$tmp")
    target="$PWD/nix/devShells/$1/default.nix"
    ${pkgs.coreutils}/bin/mkdir -p "$(dirname "$target")"
    ${pkgs.gettext}/bin/envsubst '$PUBLIC_SSH_KEY $PWD' < ${template} > "$target"
    if [ -d "$PWD/.git" ] || { ! [ -d "$PWD/.jj" ] && ${pkgs.git}/bin/git rev-parse --is-inside-work-tree >/dev/null 2>&1; }; then
      ${pkgs.git}/bin/git add "$target"
      if [ -f "$PWD/.envrc" ]; then ${pkgs.git}/bin/git add -f "$PWD/.envrc"; fi
    elif [ -d "$PWD/.jj" ] || ${pkgs.jujutsu}/bin/jj root >/dev/null 2>&1; then
      ${pkgs.jujutsu}/bin/jj status >/dev/null 2>&1 || true
    fi
  '';
in {
  type = "app";
  program = "${init-dev-shell}";
}
