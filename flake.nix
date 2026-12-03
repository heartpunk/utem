{
  description = "UTEM reborn: AYXG first Futamura projector contract";

  inputs = {
    ifrl.url = "github:heartpunk/ifrl/main";
    ayxg = {
      url = "github:heartpunk/ayxg/main";
      inputs.ifrl.follows = "ifrl";
    };
    nixpkgs.follows = "ifrl/nixpkgs";
  };

  outputs = { nixpkgs, ayxg, ... }: {
    devShells = nixpkgs.lib.genAttrs [ "aarch64-darwin" "x86_64-linux" ]
      (system: let pkgs = nixpkgs.legacyPackages.${system}; in {
        lean-ci-result = pkgs.mkShellNoCC { packages = [ pkgs.python312 ]; };
        default = pkgs.mkShell {
          # Reuse AYXG's matching Lean toolchain and build tools.
          inputsFrom = [ ayxg.devShells.${system}.ci ];
          packages = pkgs.lib.optionals pkgs.stdenv.hostPlatform.isLinux [ pkgs.bubblewrap ];
        };
      });
  };
}
