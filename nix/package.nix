{
  pkgs,
  zig,
  runtimeTools,
}:
let
  src = pkgs.lib.fileset.toSource {
    root = ../.;
    fileset = pkgs.lib.fileset.unions [
      ../build.zig
      ../build.zig.zon
      ../src
    ];
  };

  deps =
    pkgs.runCommand "recall-deps"
      {
        nativeBuildInputs = [
          zig
          pkgs.gitMinimal
        ];
        outputHashMode = "recursive";
        outputHash = "sha256-MPY7G5NdzvkeZict5edS81a7Zy7FpAyrFgZCjdN1afw=";
      }
      ''
        cp ${src}/build.zig* .
        export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-cache"
        zig build --fetch
        mv zig-pkg "$out"
      '';
in
pkgs.stdenv.mkDerivation {
  pname = "recall";
  version = "0.1.0";
  inherit src;

  nativeBuildInputs = [
    zig.hook
    pkgs.tmux
    pkgs.makeWrapper
  ];

  # The installed hotkey needs file capabilities on the ELF executable.
  postPatch = ''
    substituteInPlace src/hotkey/focus.zig \
      --replace-fail '"gdbus"' '"${pkgs.lib.getExe' pkgs.glib "gdbus"}"'
  '';

  postConfigure = ''
    ln --symbolic ${deps} zig-pkg
  '';

  doCheck = true;
  preCheck = ''
    export LC_ALL=C.UTF-8
  '';

  postInstall = ''
    for program in recall recall-daemon; do
      wrapProgram "$out/bin/$program" \
        --suffix PATH : ${pkgs.lib.makeBinPath runtimeTools} \
        --run 'tmux_dir="$HOME/.local/lib/recall"
          if [[ -L "$tmux_dir/tmux" ]]; then
            if [[ ! -x "$tmux_dir/tmux" ]]; then
              echo "error: Recall cannot run $tmux_dir/tmux. Install tmux and reinstall Recall." >&2
              exit 1
            fi
            export PATH="$tmux_dir:$PATH"
          fi'
    done

    units="$out/lib/systemd/user"
    mkdir --parents "$units"
    for unit in ${../systemd}/*; do
      substitute "$unit" "$units/$(basename "$unit")" --subst-var out
    done

    mkdir --parents "$out/share/gnome-shell"
    cp --recursive ${../gnome-extension} "$out/share/gnome-shell/extensions"
  '';

  meta.mainProgram = "recall";
}
