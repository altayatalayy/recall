{
  description = "Recall tmux session manager";
  inputs.nixpkgs.url = "https://channels.nixos.org/nixos-26.11/nixexprs.tar.xz";

  outputs =
    { nixpkgs, ... }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      zig = pkgs.zig_0_17;
      runtimeTools = with pkgs; [
        tmux
        openssh
        glib
      ];

      src = pkgs.lib.fileset.toSource {
        root = ./.;
        fileset = pkgs.lib.fileset.unions [
          ./build.zig
          ./build.zig.zon
          ./src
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

      recall = pkgs.stdenv.mkDerivation {
        pname = "recall";
        version = "0.1.0";
        inherit src;

        nativeBuildInputs = [
          zig.hook
          pkgs.tmux
          pkgs.makeWrapper
        ];
        doCheck = true;
        preCheck = ''
          export LC_ALL=C.UTF-8
        '';

        postConfigure = ''
          ln -s ${deps} zig-pkg
        '';

        postInstall = ''
          for program in "$out"/bin/*; do
            wrapProgram "$program" --suffix PATH : ${pkgs.lib.makeBinPath runtimeTools}
          done
        '';

        meta.mainProgram = "recall";
      };
    in
    {
      packages.${system}.default = recall;
      checks.${system}.recall = recall;

      devShells.${system}.default = pkgs.mkShell {
        shellHook = ''
          export LANG="''${LANG:-C.UTF-8}"
          unset ZIG_LOCAL_CACHE_DIR
          export ZIG_GLOBAL_CACHE_DIR="$HOME/.cache/recall/zig/${zig.version}"
        '';

        packages =
          with pkgs;
          runtimeTools
          ++ [
            zig
            zls_0_17
            sqlite
            docker-client
            docker-buildx
            bash-language-server
            shellcheck
            shfmt
            nixd
            nixfmt
            deadnix
          ];
      };
    };
}
