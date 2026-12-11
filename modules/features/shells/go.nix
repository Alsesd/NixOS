{
  perSystem = {pkgs, ...}: {
    # Go + web frontend dev shell. Covers EasyMourningReport end to end:
    # build (scripts/build.sh), tests, frontend (npm) and the browser e2e test (scripts/e2e_test.py).
    #   nix develop github:Alsesd/NixOS#go
    devShells.go = pkgs.mkShell {
      name = "go-dev";

      packages = with pkgs; [
        # Go
        go
        gopls # LSP
        delve # debugger
        golangci-lint
        gotools # goimports, etc.
        gofumpt
        air # live reload

        # Frontend (Vite/React): node + npm
        nodejs_22

        # Build scripts (cloudflared download + checksum)
        curl
        git

        # Browser e2e test: `uv run scripts/e2e_test.py` (pip Playwright, Nix-provided node + chromium)
        uv
        python3
        chromium
      ];

      # Never let go.mod's `toolchain` line download a Go binary; use the one from nixpkgs.
      GOTOOLCHAIN = "local";

      # pip Playwright ships a generic-Linux node that cannot run on NixOS; point it at Nix's node and chromium.
      PLAYWRIGHT_NODEJS_PATH = "${pkgs.nodejs_22}/bin/node";
      PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD = "1";
      CHROMIUM_PATH = "${pkgs.chromium}/bin/chromium";

      # uv: use Nix's python, and let pip wheels with C++ extensions (greenlet) find libstdc++.
      UV_PYTHON = "${pkgs.python3}/bin/python3";
      UV_PYTHON_DOWNLOADS = "never";
      LD_LIBRARY_PATH = pkgs.lib.makeLibraryPath [pkgs.stdenv.cc.cc.lib];

      shellHook = ''
        # Binaries from `go install` (GOPATH stays at Go's default ~/go, outside project trees)
        export PATH="$(go env GOPATH)/bin:$PATH"
        echo "Go: $(go version | cut -d' ' -f3)  Node: $(node --version)"
      '';
    };
  };
}
