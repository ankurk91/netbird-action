#!/usr/bin/env bash
# Install the NetBird client and wait for its daemon to answer.
set -euo pipefail

VERSION="${INPUT_VERSION:-latest}"
DOWNLOAD_DIR="${RUNNER_TEMP:-/tmp}/netbird-download"
RELEASES_URL='https://github.com/netbirdio/netbird/releases'

# A local service start, not a network wait, so it is fixed rather than tied to
# the 'timeout' input.
DAEMON_TIMEOUT=30

# `netbird status --check` landed in 0.67.0. Every wait here and in connect.sh
# uses it rather than parsing the status report.
MIN_VERSION='0.67.0'

# Read by the post step to work out what is the action's to undo. GITHUB_STATE is
# unset when the tests run a script alone, so a note that goes nowhere is fine.
save_state() {
  if [ -n "${GITHUB_STATE:-}" ]; then
    printf '%s=%s\n' "$1" "$2" >> "$GITHUB_STATE"
  fi
}

if [ "${RUNNER_OS:-Linux}" != 'Linux' ]; then
  echo "::error::this action supports Linux runners only, this one is ${RUNNER_OS}"
  exit 1
fi

# Must come before anything below changes the runner: the cleanup restores what
# was here, not what it finds. The install below records NB_INSTALLED separately.
if command -v netbird > /dev/null && sudo netbird status --check live > /dev/null 2>&1; then
  daemon_was_running=1
fi

# Releases are tagged 'v0.78.1'. The input reads better as '0.78.1', so take
# either form.
if [ "$VERSION" != 'latest' ]; then
  case "$VERSION" in
    v*) ;;
    *) VERSION="v${VERSION}" ;;
  esac

  if ! printf '%s' "$VERSION" | grep -qE '^v[0-9]+\.[0-9]+\.[0-9]+$'; then
    echo "::error::input 'version' must be 'latest' or a release such as '0.78.1', got '${INPUT_VERSION}'"
    exit 1
  fi
fi

echo "=== Installing the NetBird client (${VERSION}) ==="
if command -v netbird > /dev/null; then
  echo "already installed ($(netbird version)), skipping"
  save_state NB_INSTALLED false

  # A runner that brings its own client keeps it - say so, or a pinned 'version'
  # looks like it was honoured.
  if [ "$VERSION" != 'latest' ] && [ "v$(netbird version)" != "$VERSION" ]; then
    echo "::warning::this runner already has netbird $(netbird version), so ${VERSION} was not installed"
  fi
else
  if [ "$VERSION" = 'latest' ]; then
    VERSION="$(curl --fail --no-progress-meter --head --connect-timeout 10 --max-time 30 --retry 2 \
      --output /dev/null --write-out '%{redirect_url}' "$RELEASES_URL/latest")"
    VERSION="${VERSION##*/}"

    # An empty or unexpected redirect would otherwise surface as a download 404.
    if ! printf '%s' "$VERSION" | grep -qE '^v[0-9]+\.[0-9]+\.[0-9]+$'; then
      echo "::error::could not work out the newest NetBird release, got '${VERSION}'"
      exit 1
    fi
    echo "the newest release is ${VERSION}"
  fi

  case "$(uname -m)" in
    x86_64) arch=amd64 ;;
    aarch64) arch=arm64 ;;
    *)
      echo "::error::this action supports amd64 and arm64 runners only, this one is $(uname -m)"
      exit 1
      ;;
  esac

  archive="netbird_${VERSION#v}_linux_${arch}.tar.gz"
  checksums="netbird_${VERSION#v}_checksums.txt"
  mkdir -p "$DOWNLOAD_DIR"

  for file in "$archive" "$checksums"; do
    if ! stats="$(curl --fail --no-progress-meter --location --connect-timeout 10 --max-time 120 --retry 2 \
      --write-out '%{size_download} bytes in %{time_total}s' \
      --output "$DOWNLOAD_DIR/$file" "$RELEASES_URL/download/$VERSION/$file")"; then
      echo "::error::could not download ${file}. If the version is pinned, check that the release exists."
      exit 1
    fi
    echo "downloaded ${file}: ${stats}"
  done

  if ! (cd "$DOWNLOAD_DIR" && awk -v name="$archive" '$2 == name' "$checksums" | sha256sum --check --strict); then
    echo "::error::${archive} does not match the checksum published with ${VERSION}"
    exit 1
  fi

  sudo tar -xzf "$DOWNLOAD_DIR/$archive" -C /usr/bin --no-same-owner netbird
  # Started here, not by the wait below: its first check against a stopped
  # daemon blocks for the CLI's 10s dial timeout.
  if ! sudo netbird service install || ! sudo netbird service start; then
    echo '::error::could not install or start the NetBird service'
    exit 1
  fi

  # Only this branch installed anything, so only this one lets the cleanup take
  # the whole install back out.
  save_state NB_INSTALLED true
fi

installed="$(netbird version)"
echo "$installed"

# Without --check every wait below burns its full timeout, then blames the daemon
# instead of the version. Only release numbers are judged - a self-built client
# reports something else and is left alone.
if printf '%s' "$installed" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$' &&
  [ "$(printf '%s\n%s\n' "$MIN_VERSION" "$installed" | sort -V | head -n1)" != "$MIN_VERSION" ]; then
  echo "::error::this action needs netbird ${MIN_VERSION} or newer, but the runner has ${installed}"
  exit 1
fi

# The service starts before its socket exists, so a connect that follows straight
# on can arrive with nothing listening.
echo '=== Waiting for the NetBird daemon ==='
for i in $(seq "$DAEMON_TIMEOUT"); do
  # 'live' only asks whether the daemon answers. Nothing stronger can pass yet -
  # the peer does not log in until connect.sh runs.
  if sudo netbird status --check live > /dev/null 2>&1; then
    daemon_ready=1
    break
  fi

  # A preinstalled client can have its service stopped.
  if [ "$i" -eq 1 ]; then
    # Recorded only if the start worked, or the cleanup warns about stopping a
    # service that never came up.
    if sudo netbird service start > /dev/null 2>&1 && [ -z "${daemon_was_running:-}" ]; then
      save_state NB_SERVICE_STARTED true
    fi
  fi

  sleep 1
done

if [ -z "${daemon_ready:-}" ]; then
  echo "::error::the NetBird daemon did not come up within ${DAEMON_TIMEOUT}s"
  sudo netbird service status || true
  exit 1
fi

echo 'the daemon is up'
