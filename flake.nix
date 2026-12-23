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
        openssh
        sshpass
        docker-client
      ];

      recall = import ./nix/package.nix { inherit pkgs zig runtimeTools; };

      lifecycle =
        action:
        pkgs.writeShellApplication {
          name = "recall-${action}";
          bashOptions = [ ];
          runtimeInputs = [
            pkgs.coreutils
          ]
          ++ (
            if action == "install" then
              [
                pkgs.gnused
                pkgs.jq
                pkgs.libcap
              ]
            else
              [ pkgs.diffutils ]
          );

          runtimeEnv = {
            RECALL_ACTION = action;
            RECALL_SETTINGS = ./gnome-extension/settings.js;
          }
          // pkgs.lib.optionalAttrs (action == "install") {
            RECALL_PACKAGE = recall;
          };
          text = builtins.readFile ./install.sh;
        };

      packages = {
        default = recall;
        install = lifecycle "install";
        uninstall = lifecycle "uninstall";
      };
    in
    {
      packages.${system} = packages;
      checks.${system} = packages;

      apps.${system}.test-vm = {
        type = "app";
        meta.description = "Exercise Recall in a disposable Ubuntu GNOME desktop";
        program = pkgs.lib.getExe (
          pkgs.writeShellApplication {
            name = "recall-test-vm";
            runtimeInputs = with pkgs; [
              cloud-utils
              coreutils
              curl
              findutils
              gnugrep
              qemu_kvm
            ];
            runtimeEnv = {
              inherit (packages) install uninstall;
              vm_dir = ./tests/vm;
              settings = ./gnome-extension/settings.js;
              tmux = pkgs.lib.getExe pkgs.tmux;
            };
            text = builtins.readFile ./tests/vm/run.sh;
          }
        );
      };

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
            tmux
            zig
            zls_0_17
            sqlite
            glib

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
