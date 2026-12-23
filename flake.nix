{
  description = "Vehicoule Blood development probes";
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

  outputs = { nixpkgs, ... }:
    let
      system = "aarch64-darwin";
      pkgs = import nixpkgs { inherit system; };
      llvm = pkgs.llvmPackages_21;
      version = "0.0.19";
      archive = pkgs.fetchurl {
        url = "https://github.com/anomalyco/blood/releases/download/v${version}/blood-${version}-macos-arm64.tar.gz";
        hash = "sha256-fLtV2uWdciTi0fscaiBKTTYBBcJY96ig5GNjfO2SISg=";
      };
      blood = pkgs.runCommand "blood-${version}" { } ''
        mkdir -p "$out/bin"
        tar -xzf ${archive} -C "$out/bin"
        test -x "$out/bin/blood"
        test -s "$out/bin/std-store/sysroot.k2"
      '';
    in {
      devShells.${system}.default = pkgs.mkShell {
        packages = [ blood llvm.clang llvm.lld pkgs.nodejs pkgs.ffmpeg ];
        # Keep cross-target overrides local to the Wasm probe. Android uses its NDK.
        WASM_CC = "${llvm.clang-unwrapped}/bin/clang";
        WASM_LD = "${llvm.lld}/bin/wasm-ld";
      };
    };
}
