{
  description = "Video Encode for macOS";
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";

  outputs = {nixpkgs, ...}: let
    inherit (nixpkgs.lib) genAttrs;
  in {
    packages = genAttrs ["aarch64-darwin" "x86_64-darwin"] (system: let
      pkgs = nixpkgs.legacyPackages.${system};
    in {
      default = pkgs.callPackage ./video-encode.nix {};
    });
  };
}
