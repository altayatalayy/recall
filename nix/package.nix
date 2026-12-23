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

  extension =
    loader: versions:
    let
      metadata = builtins.fromJSON (builtins.readFile ../gnome-extension/metadata.json);
    in
    pkgs.linkFarm "recall-focus" {
      "gnome-shell/extensions/${metadata.uuid}/extension.js" = pkgs.writeText "extension.js" (
        builtins.readFile loader + "\n" + builtins.readFile ../gnome-extension/focus.js
      );
      "gnome-shell/extensions/${metadata.uuid}/metadata.json" = pkgs.writeText "metadata.json" (
        builtins.toJSON (metadata // { shell-version = versions; })
      );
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
      wrapProgram "$out/bin/$program" --suffix PATH : ${pkgs.lib.makeBinPath runtimeTools}
    done

    units="$out/lib/systemd/user"
    mkdir --parents "$units"
    for unit in ${../systemd}/*; do
      substitute "$unit" "$units/$(basename "$unit")" --subst-var out
    done

    mkdir --parents "$out/share/recall/legacy"
    cp -rL ${
      extension ../gnome-extension/modern.js [
        "46"
        "50"
      ]
    }/gnome-shell "$out/share/"
    cp -rL ${
      extension ../gnome-extension/legacy.js [
        "3.36"
        "42"
      ]
    }/gnome-shell "$out/share/recall/legacy/"
  '';

  meta.mainProgram = "recall";
}
