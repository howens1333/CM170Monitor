#!/usr/bin/env bash
set -euo pipefail

# One-shot Apple Silicon runner: registers only for this repository, builds
# one workflow run, then removes the ephemeral runner and its temporary files.
REPO="howens1333/CM170Monitor"
BRANCH="feature/live-hid-protocol"
WORKFLOW="build-macos-self-hosted.yml"
RUNNER_DIR="$HOME/.cm170-build-runner-$$"
LOG_DIR="$HOME/Library/Logs"
RUNNER_LOG="$LOG_DIR/CM170BuildRunner.log"
RUNNER_NAME="cm170-m4-$(date +%s)"

RUNNER_CONFIGURED=0
RUNNER_PID=""
RUN_COMPLETED=0
REG_TOKEN=""

cleanup() {
  set +e
  if [[ "$RUNNER_CONFIGURED" == "1" && "$RUN_COMPLETED" != "1" && -n "$REG_TOKEN" ]]; then
    if [[ -x "$RUNNER_DIR/config.sh" ]]; then
      (cd "$RUNNER_DIR" && ./config.sh remove --unattended --token "$REG_TOKEN") >/dev/null 2>&1
    fi
  fi
  if [[ -n "$RUNNER_PID" ]] && kill -0 "$RUNNER_PID" 2>/dev/null; then
    kill "$RUNNER_PID" 2>/dev/null
  fi
  rm -rf "$RUNNER_DIR"
}
trap cleanup EXIT

if [[ "$(uname -s)" != "Darwin" || "$(uname -m)" != "arm64" ]]; then
  echo "This helper must run on the Apple Silicon Mac that will build the app." >&2
  exit 1
fi

if ! command -v gh >/dev/null 2>&1; then
  echo "GitHub CLI is required. Install it with: brew install gh" >&2
  exit 1
fi

if ! gh auth status --hostname github.com >/dev/null 2>&1; then
  echo "Sign in to GitHub CLI first with: gh auth login" >&2
  exit 1
fi

mkdir -p "$LOG_DIR" "$RUNNER_DIR"

echo "==> Getting the current official GitHub Actions runner for macOS ARM64"
RUNNER_URL="$(gh api repos/actions/runner/releases/latest --jq '.assets[] | select(.name | contains("osx-arm64") and endswith(".tar.gz")) | .browser_download_url' | head -n 1)"
if [[ -z "$RUNNER_URL" ]]; then
  echo "Could not find the macOS ARM64 GitHub Actions runner release asset." >&2
  exit 1
fi
curl --fail --location --silent --show-error "$RUNNER_URL" -o "$RUNNER_DIR/runner.tar.gz"
tar -xzf "$RUNNER_DIR/runner.tar.gz" -C "$RUNNER_DIR"
rm "$RUNNER_DIR/runner.tar.gz"

echo "==> Registering a one-job, ephemeral runner for $REPO"
REG_TOKEN="$(gh api --method POST "repos/$REPO/actions/runners/registration-token" --jq .token)"
(cd "$RUNNER_DIR" && ./config.sh \
  --unattended \
  --url "https://github.com/$REPO" \
  --token "$REG_TOKEN" \
  --name "$RUNNER_NAME" \
  --labels "cm170-build" \
  --work "_work" \
  --ephemeral)
RUNNER_CONFIGURED=1

echo "==> Starting the temporary runner"
nohup "$RUNNER_DIR/run.sh" > "$RUNNER_LOG" 2>&1 < /dev/null &
RUNNER_PID=$!

echo "==> Waiting for GitHub to see the runner online"
ONLINE=0
for _ in {1..30}; do
  STATUS="$(gh api "repos/$REPO/actions/runners?per_page=100" --jq ".runners[] | select(.name == \"$RUNNER_NAME\") | .status" 2>/dev/null || true)"
  if [[ "$STATUS" == "online" ]]; then
    ONLINE=1
    break
  fi
  sleep 2
done

if [[ "$ONLINE" != "1" ]]; then
  echo "The temporary runner did not come online. Runner log: $RUNNER_LOG" >&2
  exit 1
fi

echo "==> Dispatching the macOS build for $BRANCH"
STARTED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
gh workflow run "$WORKFLOW" --repo "$REPO" --ref "$BRANCH"

RUN_ID=""
for _ in {1..30}; do
  RUN_ID="$(gh run list --repo "$REPO" --workflow "$WORKFLOW" --branch "$BRANCH" --limit 10 --json databaseId,event,createdAt --jq ".[] | select(.event == \"workflow_dispatch\" and .createdAt >= \"$STARTED_AT\") | .databaseId" | head -n 1)"
  if [[ -n "$RUN_ID" ]]; then break; fi
  sleep 2
done

if [[ -z "$RUN_ID" ]]; then
  echo "The workflow was dispatched but its run ID could not be found." >&2
  exit 1
fi

echo "==> Watching build run $RUN_ID"
gh run watch "$RUN_ID" --repo "$REPO" --exit-status
RUN_COMPLETED=1

ZIP_PATH="$(find "$RUNNER_DIR/_work" -path "*/dist/CM170Monitor-macOS.zip" -print -quit 2>/dev/null || true)"
if [[ -z "$ZIP_PATH" || ! -f "$ZIP_PATH" ]]; then
  echo "The workflow completed but the app ZIP was not present in the runner workspace." >&2
  echo "Runner log: $RUNNER_LOG" >&2
  exit 1
fi

mkdir -p "$HOME/Downloads"
cp "$ZIP_PATH" "$HOME/Downloads/CM170Monitor-macOS.zip"
echo
echo "Build succeeded. App archive:"
echo "$HOME/Downloads/CM170Monitor-macOS.zip"
echo "The one-job GitHub runner is now being removed."
