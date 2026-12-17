{pkgs, ...}: let
  template = pkgs.writeText "template.nix" ''
    {
      config,
      pkgs,
      lib,
      ...
    }: {
      imports = [
        ../default.nix
      ];

      config = {
        dir.project = "$PWD";

        # Collected SSH public keys (usable for secrets.collections.<name>.recipients):
        # [
    $PUBLIC_SSH_KEY
        # ]
      };
    }
  '';

  init-dev-shell = pkgs.writeShellScript "init-dev-shell" ''
    set -o errexit -o nounset -o pipefail

    if [ $# -ne 1 ]; then
      FILENAME=$(basename "$0")
      echo "Usage: $FILENAME <github-username>" >&2
      exit 1
    fi
    GITHUB_USERNAME=$1
    if [[ ! "$GITHUB_USERNAME" =~ ^[A-Za-z0-9-]+$ ]]; then
      echo "Invalid GitHub username '$GITHUB_USERNAME': expected ^[A-Za-z0-9-]+$" >&2
      exit 1
    fi

    tmp_keys=$(${pkgs.coreutils}/bin/mktemp)
    trap '${pkgs.coreutils}/bin/rm -f "$tmp_keys"' EXIT

    for key_file in "$HOME/.ssh/id_rsa.pub" "$HOME/.ssh/id_ed25519.pub"; do
      if [ -f "$key_file" ]; then
        ${pkgs.coreutils}/bin/cut -d" " -f1-2 "$key_file" \
          | ${pkgs.gnused}/bin/sed 's/^/    #   "/;s/$/"/' \
          >> "$tmp_keys" || true
      fi
    done

    {
      ${pkgs.curl}/bin/curl -fsSL "https://github.com/$GITHUB_USERNAME.keys" 2>/dev/null \
        | ${pkgs.gnugrep}/bin/grep -E '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256) ' \
        | ${pkgs.coreutils}/bin/cut -d" " -f1-2 \
        | ${pkgs.gnused}/bin/sed 's/^/    #   "/;s/$/"/' \
        >> "$tmp_keys"
    } || true

    PUBLIC_SSH_KEY=$(${pkgs.coreutils}/bin/sort -u "$tmp_keys")
    export PUBLIC_SSH_KEY

    target_dir="$PWD/nix/devShells/$GITHUB_USERNAME"
    target_file="$target_dir/default.nix"
    ${pkgs.coreutils}/bin/mkdir -p "$target_dir"
    ${pkgs.gettext}/bin/envsubst '$PUBLIC_SSH_KEY $PWD' < ${template} > "$target_file"

    if [ -d "$PWD/.jj" ] || ${pkgs.jujutsu}/bin/jj root >/dev/null 2>&1; then
      if [ -d "$PWD/.git" ]; then
        ${pkgs.git}/bin/git add "$target_file"
        if [ -f "$PWD/.envrc" ]; then
          ${pkgs.git}/bin/git add -f "$PWD/.envrc"
        fi
      else
        ${pkgs.jujutsu}/bin/jj status >/dev/null 2>&1 || true
      fi
    elif [ -d "$PWD/.git" ] || ${pkgs.git}/bin/git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
      ${pkgs.git}/bin/git add "$target_file"
      if [ -f "$PWD/.envrc" ]; then
        ${pkgs.git}/bin/git add -f "$PWD/.envrc"
      fi
    fi
  '';
in {
  type = "app";
  program = "${init-dev-shell}";
}
