{
  perSystem = {pkgs, ...}: {
    devShells.go = pkgs.mkShell {
      name = "go-dev";

      packages = with pkgs; [
        go
        gopls # LSP
        delve # debugger
        golangci-lint
        gotools # goimports, etc.
        gofumpt
        air # live reload
      ];

      shellHook = ''
        export GOPATH="$PWD/.go"
        export PATH="$GOPATH/bin:$PATH"
        echo "Go: $(go version)"
      '';
    };
  };
}
