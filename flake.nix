{
  description = "Repultion desktop app and development shell";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

  outputs = { self, nixpkgs, ... }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      inherit (pkgs) lib flutter350;
      baseVersion = (builtins.fromTOML (builtins.readFile ./rust/Cargo.toml)).package.version;
      rawGitRev =
        if self ? rev then
          self.rev
        else if self ? dirtyRev then
          self.dirtyRev
        else
          "";
      gitRev = lib.removeSuffix "-dirty" rawGitRev;
      rawShortRev =
        if self ? shortRev then
          self.shortRev
        else if self ? dirtyShortRev then
          self.dirtyShortRev
        else
          null;
      shortRev = if rawShortRev != null then lib.removeSuffix "-dirty" rawShortRev else null;
      commitTimestamp = if self ? lastModified then self.lastModified else 0;
      appVersion = if shortRev != null then "${baseVersion}+${shortRev}" else baseVersion;
      libraries = with pkgs; [ gtk3 libx11 libxi ];
      # Dart's native build hooks keep PATH and NIX_* but strip PKG_CONFIG_PATH.
      hookPkgConfig = pkgs.writeShellScriptBin "pkg-config" ''
        export PKG_CONFIG_PATH="''${PKG_CONFIG_PATH:-$NIX_AGY_PKG_CONFIG_PATH}"
        exec ${pkgs.pkg-config}/bin/pkg-config "$@"
      '';
      setupNativeHooks = ''
        export NIX_AGY_PKG_CONFIG_PATH="$PKG_CONFIG_PATH"
        export PATH="${hookPkgConfig}/bin:$PATH"
      '';
      core = pkgs.rustPlatform.buildRustPackage {
        pname = "agy-core";
        version = baseVersion;
        src = ./rust;
        cargoLock.lockFile = ./rust/Cargo.lock;
        # Tests run in CI; skip them during user builds to avoid flaky deadlines.
        doCheck = false;
        nativeCheckInputs = [ pkgs.python3 ];
        postInstall = ''
          test -s "$out/lib/libagy_core.so"
        '';
      };
    in {
      packages.${system} = {
        inherit core;
        default = flutter350.buildFlutterApplication {
          pname = "repultion";
          version = appVersion;
          src = ./.;
          pubspecLock = lib.importJSON ./nix/pubspec.lock.json;
          flutterBuildFlags =
            [ "--dart-define=APP_VERSION=${appVersion}" ]
            ++ lib.optionals (gitRev != "") [ "--dart-define=APP_GIT_REV=${gitRev}" ]
            ++ lib.optionals (commitTimestamp > 0) [
              "--dart-define=APP_COMMIT_TIMESTAMP=${toString commitTimestamp}"
            ];
          buildInputs = libraries;
          nativeBuildInputs = [ pkgs.clang ];
          runtimeDependencies = [
            pkgs.libglvnd
            pkgs.libpulseaudio
            pkgs.alsa-lib
          ];
          preBuild = setupNativeHooks + ''
            mkdir -p rust/target/release
            cp ${core}/lib/libagy_core.so rust/target/release/
          '';
          postInstall = ''
            test -x "$out/bin/repultion"
            test -s "$out/app/repultion/lib/libagy_core.so"
          '';
          extraWrapProgramArgs = [
            "--suffix" "PATH" ":" (lib.makeBinPath [
              pkgs.git
              pkgs.xdg-utils
              pkgs.wl-clipboard
              pkgs.xclip
              pkgs.gnutar
              pkgs.bzip2
            ])
          ];
          meta.mainProgram = "repultion";
        };
      };

      devShells.${system}.default = pkgs.mkShell {
        packages = with pkgs; [
          flutter350 clang cmake ninja pkg-config
          cargo rustc clippy rustfmt git
          yq-go jq
        ];
        buildInputs = libraries;
        shellHook = setupNativeHooks;
        LD_LIBRARY_PATH = lib.makeLibraryPath [ pkgs.libglvnd ];
      };
    };
}
