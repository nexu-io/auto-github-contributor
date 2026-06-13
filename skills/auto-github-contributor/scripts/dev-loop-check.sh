#!/usr/bin/env bash
# Phase-aware dev-loop checker. Invoked from the repo workdir.
# Phases:
#   --phase red    → expect the newest test(s) to FAIL (proves coverage gap)
#   --phase green  → install + lint + typecheck + test (must all pass)
#   --phase final  → clean install + lint + typecheck + full tests + build
#
# Usage:
#   dev-loop-check.sh --phase green [--workdir <dir>] [--print-plan]

set -euo pipefail
source "$(dirname "$0")/config.sh"

PHASE=""
WORKDIR="$(pwd)"
PRINT_PLAN=0

while (($#)); do
  case "$1" in
    --phase) PHASE="$2"; shift 2 ;;
    --workdir) WORKDIR="$2"; shift 2 ;;
    --print-plan) PRINT_PLAN=1; shift ;;
    *) agc::die "unknown flag: $1" ;;
  esac
done

[[ -n "$PHASE" ]] || agc::die "--phase required (red|green|final)"
[[ -d "$WORKDIR/.git" ]] || agc::die "not a git workdir: $WORKDIR"

cd "$WORKDIR"

run() {
  local label="$1"; shift
  agc::log "▶ ${label}: $*"
  if "$@"; then
    agc::log "✓ ${label}"
    return 0
  else
    local rc=$?
    agc::err "✗ ${label} (exit ${rc})"
    return $rc
  fi
}

DEFAULT_AGC_INSTALL_CMD="pnpm install --frozen-lockfile"
DEFAULT_AGC_LINT_CMD="pnpm lint"
DEFAULT_AGC_TYPECHECK_CMD="pnpm typecheck"
DEFAULT_AGC_TEST_CMD="pnpm test"
DEFAULT_AGC_BUILD_CMD="pnpm build"

detect_ecosystem() {
  if [[ -f package.json ]]; then
    echo "javascript"
  elif [[ -f Cargo.toml ]]; then
    echo "rust"
  elif [[ -f go.mod ]]; then
    echo "go"
  elif [[ -f pyproject.toml || -f requirements.txt || -f setup.py || -f setup.cfg ]]; then
    echo "python"
  else
    echo "generic"
  fi
}

is_override() {
  local value="$1" default="$2"
  [[ "$value" != "$default" ]]
}

toml_has_section() {
  local section="$1"
  local file="$2"
  [[ -f "$file" ]] && grep -Eq "^[[:space:]]*\\[$section\\][[:space:]]*$" "$file"
}

python_runner() {
  if [[ -f uv.lock ]]; then
    echo "uv run"
  elif [[ -f poetry.lock ]]; then
    echo "poetry run"
  else
    echo "python3 -m"
  fi
}

detect_install_cmd() {
  local ecosystem="$1"
  if is_override "$AGC_INSTALL_CMD" "$DEFAULT_AGC_INSTALL_CMD"; then
    echo "$AGC_INSTALL_CMD"
    return
  fi

  case "$ecosystem" in
    javascript)
      if [[ -f pnpm-lock.yaml ]]; then echo "pnpm install --frozen-lockfile";
      elif [[ -f yarn.lock ]]; then echo "yarn install --frozen-lockfile";
      elif [[ -f package-lock.json ]]; then echo "npm ci";
      elif [[ -f bun.lockb ]]; then echo "bun install --frozen-lockfile";
      else echo "$AGC_INSTALL_CMD";
      fi
      ;;
    python)
      if [[ -f uv.lock ]]; then echo "uv sync";
      elif [[ -f poetry.lock ]]; then echo "poetry install --no-interaction";
      elif [[ -f requirements.txt ]]; then echo "python3 -m pip install -r requirements.txt";
      elif [[ -f pyproject.toml || -f setup.py || -f setup.cfg ]]; then echo "python3 -m pip install -e .";
      else echo ":";
      fi
      ;;
    go) echo "go mod download" ;;
    rust) echo "cargo fetch" ;;
    *) echo "$AGC_INSTALL_CMD" ;;
  esac
}

detect_runner() {
  if [[ -f pnpm-lock.yaml ]]; then echo "pnpm run";
  elif [[ -f yarn.lock ]]; then echo "yarn";
  elif [[ -f bun.lockb ]]; then echo "bun run";
  else echo "npm run";
  fi
}

detect_script() {
  # Check if package.json defines a given script; echo cmd if present, else fallback.
  local name="$1" fallback="$2"
  if [[ -f package.json ]] && jq -e --arg n "$name" '.scripts[$n] // empty' package.json >/dev/null 2>&1; then
    printf '%s %s' "$(detect_runner)" "$name"
  else
    echo "$fallback"
  fi
}

detect_lint_cmd() {
  local ecosystem="$1"
  if is_override "$AGC_LINT_CMD" "$DEFAULT_AGC_LINT_CMD"; then
    echo "$AGC_LINT_CMD"
    return
  fi

  case "$ecosystem" in
    javascript) detect_script lint "$AGC_LINT_CMD" ;;
    python)
      if toml_has_section "tool\\.ruff" pyproject.toml || [[ -f ruff.toml || -f .ruff.toml ]]; then
        printf '%s ruff check .' "$(python_runner)"
      else
        echo ":"
      fi
      ;;
    go) echo "go vet ./..." ;;
    rust) echo "cargo fmt --all -- --check" ;;
    *) echo "$AGC_LINT_CMD" ;;
  esac
}

detect_typecheck_cmd() {
  local ecosystem="$1"
  if is_override "$AGC_TYPECHECK_CMD" "$DEFAULT_AGC_TYPECHECK_CMD"; then
    echo "$AGC_TYPECHECK_CMD"
    return
  fi

  case "$ecosystem" in
    javascript) detect_script typecheck "$AGC_TYPECHECK_CMD" ;;
    python)
      if [[ -f pyrightconfig.json ]] || toml_has_section "tool\\.pyright" pyproject.toml; then
        printf '%s pyright' "$(python_runner)"
      elif [[ -f mypy.ini || -f .mypy.ini ]] || toml_has_section "tool\\.mypy" pyproject.toml; then
        printf '%s mypy .' "$(python_runner)"
      else
        echo ":"
      fi
      ;;
    go) echo "go test ./..." ;;
    rust) echo "cargo check --all-targets --all-features" ;;
    *) echo "$AGC_TYPECHECK_CMD" ;;
  esac
}

detect_test_cmd() {
  local ecosystem="$1"
  if is_override "$AGC_TEST_CMD" "$DEFAULT_AGC_TEST_CMD"; then
    echo "$AGC_TEST_CMD"
    return
  fi

  case "$ecosystem" in
    javascript) detect_script test "$AGC_TEST_CMD" ;;
    python)
      if [[ -f tox.ini ]]; then echo "tox";
      elif [[ -d tests || -d test ]] || toml_has_section "tool\\.pytest\\.ini_options" pyproject.toml; then
        printf '%s pytest' "$(python_runner)"
      else
        echo "python3 -m unittest discover"
      fi
      ;;
    go) echo "go test ./..." ;;
    rust) echo "cargo test --all-targets --all-features" ;;
    *) echo "$AGC_TEST_CMD" ;;
  esac
}

detect_build_cmd() {
  local ecosystem="$1"
  if is_override "$AGC_BUILD_CMD" "$DEFAULT_AGC_BUILD_CMD"; then
    echo "$AGC_BUILD_CMD"
    return
  fi

  case "$ecosystem" in
    javascript) detect_script build "$AGC_BUILD_CMD" ;;
    python) echo ":" ;;
    go) echo "go build ./..." ;;
    rust) echo "cargo build --all-targets --all-features" ;;
    *) echo "$AGC_BUILD_CMD" ;;
  esac
}

ECOSYSTEM="$(detect_ecosystem)"
INSTALL_CMD="$(detect_install_cmd "$ECOSYSTEM")"
LINT_CMD="$(detect_lint_cmd "$ECOSYSTEM")"
TYPECHECK_CMD="$(detect_typecheck_cmd "$ECOSYSTEM")"
TEST_CMD="$(detect_test_cmd "$ECOSYSTEM")"
BUILD_CMD="$(detect_build_cmd "$ECOSYSTEM")"

if [[ "$PRINT_PLAN" -eq 1 ]]; then
  printf 'PHASE=%s\n' "$PHASE"
  printf 'WORKDIR=%s\n' "$WORKDIR"
  printf 'ECOSYSTEM=%s\n' "$ECOSYSTEM"
  printf 'INSTALL_CMD=%s\n' "$INSTALL_CMD"
  printf 'LINT_CMD=%s\n' "$LINT_CMD"
  printf 'TYPECHECK_CMD=%s\n' "$TYPECHECK_CMD"
  printf 'TEST_CMD=%s\n' "$TEST_CMD"
  printf 'BUILD_CMD=%s\n' "$BUILD_CMD"
  exit 0
fi

case "$PHASE" in
  red)
    # Red: run only the test suite. Expect non-zero (failing new test) — we
    # invert the exit code so a "correctly failing" red phase reports success.
    agc::log "red phase: expecting test failure"
    if eval "$TEST_CMD"; then
      agc::err "tests passed in red phase — you have not written a failing test yet"
      exit 1
    else
      agc::log "tests failed as expected (red phase OK)"
      exit 0
    fi
    ;;

  green)
    run "install" bash -lc "$INSTALL_CMD"
    run "lint" bash -lc "$LINT_CMD"
    run "typecheck" bash -lc "$TYPECHECK_CMD"
    run "test" bash -lc "$TEST_CMD"
    ;;

  final)
    run "install (clean)" bash -lc "$INSTALL_CMD"
    run "lint" bash -lc "$LINT_CMD"
    run "typecheck" bash -lc "$TYPECHECK_CMD"
    run "test" bash -lc "$TEST_CMD"
    run "build" bash -lc "$BUILD_CMD"
    # TODO(auto-gh): repo-specific `verify` / e2e hook. Wire a shell command here
    # once the target repo ships a stable e2e target (e.g. `pnpm test:e2e`).
    agc::log "final verification complete"
    ;;

  *)
    agc::die "invalid phase: $PHASE (expected red|green|final)"
    ;;
esac
