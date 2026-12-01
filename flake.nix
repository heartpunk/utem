{
  description = "UTEM reborn: AYXG first Futamura projector contract";

  inputs = {
    ifrl.url = "github:heartpunk/ifrl/57aec6a76653d65a8ed8c3ef67a7551950e2fc01";
    ayxg = {
      url = "github:heartpunk/ayxg/ccecc56afb2ab1a50325af8f1c20b80b5758d1dd";
      inputs.ifrl.follows = "ifrl";
    };
    nixpkgs.follows = "ifrl/nixpkgs";
  };

  outputs = { nixpkgs, ayxg, ... }: {
    devShells = nixpkgs.lib.genAttrs [ "aarch64-darwin" "x86_64-linux" ]
      (system: let pkgs = nixpkgs.legacyPackages.${system}; in {
        default = pkgs.mkShell {
          # Reuse AYXG's matching Lean toolchain and build tools.
          inputsFrom = [ ayxg.devShells.${system}.ci ];
        };
      });
  };
}
