{
  description = "Workspace terminal and development tool dependencies";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  outputs = { self, nixpkgs }:
    let
      systems = [
        "aarch64-darwin"
        "aarch64-linux"
        "x86_64-linux"
      ];

      forAllSystems = f:
        nixpkgs.lib.genAttrs systems (system:
          f (import nixpkgs {
            inherit system;
            config.allowUnfree = true;
          }));
      treeSitterGrammars = pkgs: [
        {
          lang = "go";
          grammar = pkgs.tree-sitter-grammars.tree-sitter-go;
        }
        {
          lang = "json";
          grammar = pkgs.tree-sitter-grammars.tree-sitter-json;
        }
        {
          lang = "bash";
          grammar = pkgs.tree-sitter-grammars.tree-sitter-bash;
        }
        {
          lang = "yaml";
          grammar = pkgs.tree-sitter-grammars.tree-sitter-yaml;
        }
      ];
      nvimTreesitterParsers = pkgs:
        pkgs.runCommand "workspace-nvim-treesitter-parsers" { } ''
          mkdir -p "$out/parser" "$out/queries"
          ${builtins.concatStringsSep "\n" (map (parser: ''
            ln -s ${parser.grammar}/parser "$out/parser/${parser.lang}.so"
            ln -s ${parser.grammar}/queries "$out/queries/${parser.lang}"
          '') (treeSitterGrammars pkgs))}
        '';
      packageList = pkgs:
        let
          treesitterParsersPackage = nvimTreesitterParsers pkgs;
          systemPackages = with pkgs; [
            btop
            newsboat
            tmux
            yazi
          ];
          codingPackages = with pkgs; [
            cargo
            gcc
            go_1_26
            gopls
            mise
            nerd-fonts.fira-code
            neovim
            (python3.withPackages (pythonPackages: [
              pythonPackages.pyyaml
            ]))
            rustc
            rust-analyzer
            tree-sitter
            typescript
            typescript-language-server
          ] ++ [
            treesitterParsersPackage
          ];
          terminalPackages = with pkgs; [
            bashInteractive
            alacritty
            bat
            csvlens
            fd
            fontconfig
            fzf
            git
            git-lfs
            gnumake
            jq
            mosh
            mutagen
            ripgrep
            unzip
            xz
            zoxide
            zsh
          ];
          linuxPackages = with pkgs; [
            curl
            kitty
          ];
          darwinPackages = with pkgs; [
            neovide
          ];
          allPackages =
            systemPackages
            ++ codingPackages
            ++ terminalPackages
            ++ pkgs.lib.optionals pkgs.stdenv.hostPlatform.isLinux linuxPackages
            ++ pkgs.lib.optionals pkgs.stdenv.hostPlatform.isDarwin darwinPackages;
        in
        allPackages;
    in
    {
      packages = forAllSystems (pkgs: {
        nvim-treesitter-parsers = nvimTreesitterParsers pkgs;
        workspace-deps = pkgs.buildEnv {
          name = "workspace-deps";
          paths = packageList pkgs;
        };
        default = pkgs.buildEnv {
          name = "workspace-deps";
          paths = packageList pkgs;
        };
      });

      devShells = forAllSystems (pkgs: {
        default = pkgs.mkShell {
          packages = packageList pkgs;
        };
      });
    };
}
