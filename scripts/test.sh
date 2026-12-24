#!/usr/bin/env bash
# scripts/test.sh — run the Go test suite, vet, and vulnerability checks.
#
# All CI logic lives here so the GitHub Actions workflow stays a thin caller.
# Runs directly with the host Go toolchain when present; otherwise runs inside
# a golang container (pulled first, so GOTOOLCHAIN=local never meets a stale
# image older than the go directive) so no host Go install is required.
#
# freshness applies `go get -u`, bumps the go directive to the toolchain's
# patch release within the same minor, tidies, builds, and tests, then reports
# what still needs a human: direct-module drift, a newer Go minor (GO_IMAGE,
# Containerfile.api and docs move together), and semconv import paths, which
# `go get -u` never rewrites. The report also goes to $GITHUB_STEP_SUMMARY.
#
# Usage:
#   scripts/test.sh [unit|vet|vuln|build|freshness|all]   (default: all)

set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$SCRIPT_DIR/lib.sh"

GO_IMAGE="${GO_IMAGE:-docker.io/library/golang:1.27-trixie}"
GO_IMAGE_PULLED=0

# run_go "<go shell snippet>" — execute a snippet with a Go toolchain, on host
# if available else in a container mounting the repo.
run_go() {
  local snippet="$1"
  if command -v go >/dev/null 2>&1; then
    ( cd "$REPO_ROOT" && GOFLAGS=-mod=mod bash -c "$snippet" )
  else
    detect_runtime
    local zflag=""
    # SELinux relabel on Fedora/RHEL when using podman.
    if [ "$CR" = "podman" ]; then zflag=":Z"; fi
    if [ "$GO_IMAGE_PULLED" -eq 0 ]; then
      "$CR" pull "$GO_IMAGE" >/dev/null || warn "could not pull $GO_IMAGE; using local copy"
      GO_IMAGE_PULLED=1
    fi
    "$CR" run --rm \
      -v "$REPO_ROOT":/src${zflag} \
      -w /src \
      -e GOFLAGS=-mod=mod \
      -e GOTOOLCHAIN=local \
      "$GO_IMAGE" \
      bash -c "$snippet"
  fi
}

cmd_unit() {
  log "running unit tests…"
  run_go "go mod tidy && go test ./... -count=1"
  ok "unit tests passed"
}

cmd_vet() {
  log "checking gofmt, go fix modernizers, and running go vet…"
  run_go "test -z \"\$(gofmt -l .)\" || { gofmt -l . >&2; echo 'gofmt needed on the files above' >&2; exit 1; }; go mod tidy && { go fix -diff ./... || { echo 'go fix has pending modernizations; run: go fix ./...' >&2; exit 1; }; } && go vet ./..."
  ok "gofmt + go fix + go vet clean"
}

cmd_build() {
  log "verifying the API builds…"
  run_go "go mod tidy && go build ./..."
  ok "build ok"
}

cmd_vuln() {
  log "running govulncheck (reachability-aware)…"
  run_go "go install golang.org/x/vuln/cmd/govulncheck@latest && \$(go env GOPATH)/bin/govulncheck ./..."
  ok "govulncheck clean"
}

# shellcheck disable=SC2016
GO_VERSIONS='gov="$(go list -m -f "{{.GoVersion}}")" && tc="$(go env GOVERSION)" && tc="${tc%% *}" && tc="${tc#go}"'

# shellcheck disable=SC2016
cmd_freshness() {
  local before after report
  log "checking for direct-module and Go toolchain drift…"
  before="$(run_go 'go mod tidy && go list -m -u -f "{{if and (not .Main) (not .Indirect) .Update}}{{.Path}} {{.Version}} -> {{.Update.Version}}{{end}}" all | sed "/^$/d"; '"$GO_VERSIONS"'; if [ "$gov" != "$tc" ]; then if [ "${gov%.*}" = "${tc%.*}" ]; then echo "go directive $gov -> $tc"; else echo "Go $tc is a newer minor than go $gov: move GO_IMAGE, Containerfile.api, docs/CONFIGURATION.md and go.mod together"; fi; fi')"

  log "checking dependency freshness (update + go patch + tidy + test)…"
  run_go 'go get -u ./... && '"$GO_VERSIONS"' && if [ "${gov%.*}" = "${tc%.*}" ] && [ "$(printf "%s\n" "$gov" "$tc" | sort -V | tail -n 1)" = "$tc" ]; then go get "go@$tc"; fi && go mod tidy && go build ./... && go test ./... -count=1'

  after="$(run_go 'go mod download go.opentelemetry.io/otel && d="$(go list -m -f "{{.Dir}}" go.opentelemetry.io/otel)" && latest="$(ls -1 "$d/semconv" | grep -E "^v[0-9]+\.[0-9]+\.[0-9]+$" | sort -V | tail -n 1)" && for v in $(grep -rhoE "go\.opentelemetry\.io/otel/semconv/v[0-9]+\.[0-9]+\.[0-9]+" --include="*.go" . | sed "s#.*/##" | sort -u); do [ "$v" = "$latest" ] || echo "semconv import $v -> $latest (edit the import path)"; done')"

  report="$(printf '%s\n%s\n' "$before" "$after" | sed '/^$/d')"
  if [ -n "$report" ]; then
    warn "drift found (go.mod was updated in place where possible; review and commit):"
    printf '%s\n' "$report" | sed 's/^/  /' >&2
  else
    ok "no drift: go.mod, go directive and semconv are current"
  fi
  warn "not tracked by Dependabot or this check: CURL_IMAGE in scripts/ci-container-test.sh"
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    {
      printf '## Dependency drift\n\n'
      if [ -n "$report" ]; then printf '%s\n' "$report" | sed 's/^/- /'; else printf 'None.\n'; fi
      printf '\nCheck manually: `CURL_IMAGE` in `scripts/ci-container-test.sh`.\n'
    } >>"$GITHUB_STEP_SUMMARY"
  fi
  ok "dependencies update cleanly and tests still pass"
}

main() {
  local target="${1:-all}"
  case "$target" in
    unit)      cmd_unit ;;
    vet)       cmd_vet ;;
    build)     cmd_build ;;
    vuln)      cmd_vuln ;;
    freshness) cmd_freshness ;;
    all)       cmd_build; cmd_vet; cmd_unit ;;
    *)         die "unknown target '$target' (use: unit|vet|vuln|build|freshness|all)" ;;
  esac
}

main "$@"
