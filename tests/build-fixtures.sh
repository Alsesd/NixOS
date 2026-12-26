#!/usr/bin/env bash
# Build three synthetic Linux executables from the exact Git objects. Do not upload them.
set -euo pipefail
repo="$(realpath "$1")"
out="$(realpath -m "$2")"
mkdir -p "$out"
base=810200e31a13da01e94c99622e9ca0a57ac1eb74
fallback=77d06c92ca79bccd0738e54b9ff4ae43d5fdfec1
candidate=181ce2db4c13cead209d9f4de52797b505c437a6
markers=(frontend/index.html frontend/src/platform/dev/dev.ts internal/assets/static/manifest.webmanifest internal/config/dev.go)
for name in legacy fallback candidate; do
  case "$name" in
    legacy) ref=$base ;;
    fallback) ref=$fallback ;;
    candidate) ref=$candidate ;;
  esac
  test "$(git -C "$repo" rev-parse "$ref^{commit}")" = "$ref"
  tree="$(mktemp -d)"
  git -C "$repo" archive "$ref" | tar -xC "$tree"
  if [ "$name" != legacy ]; then
    git -C "$repo" archive "$base" "${markers[@]}" | tar -xC "$tree"
  fi
  (
    cd "$tree"
    bash .github/scripts/production-markers.sh
    if [ "$name" = candidate ]; then
      export GOFLAGS=-buildvcs=false
      (cd frontend && npm ci --no-audit && npm run lint && npm test -- --maxWorkers=2 && npm run build)
      go vet ./cmd/... ./internal/...
      go test -count=1 ./cmd/... ./internal/...
      SKIP_FRONTEND=1 LEGKYI_VERSION="rc-$ref" LEGKYI_COMMIT="$ref" bash scripts/build.sh
      cp dist/legkyi "$out/$name"
      # Smoke copies the executable into its own synthetic directory.
      go run ./cmd/smoke -exe "$out/$name"
    else
      # Backend fixtures only. No live traffic, tunnel, release tag or application data.
      CGO_ENABLED=0 go build -buildvcs=false -trimpath -o "$out/$name" ./cmd/server
    fi
    echo "$ref" >"$out/$name.sha"
  )
done
(cd "$out" && sha256sum legacy fallback candidate *.sha > SHA256SUMS && cat SHA256SUMS)
