#!/bin/bash
# Installs the latest release of AI Reviewer, or updates to it:
#   curl -fsSL https://raw.githubusercontent.com/PeterTimCousins/ai-reviewer/main/scripts/get.sh | bash
# Nothing here needs an administrator. Settings and reviews are left as they are.
set -euo pipefail

# In a function, so that a download that is cut short runs nothing.
main() {
  local url="${AI_REVIEWER_ARCHIVE_URL:-https://github.com/PeterTimCousins/ai-reviewer/releases/latest/download/AI-Reviewer.zip}"
  local app="$HOME/Applications/AI Reviewer.app"
  local program="$app/Contents/MacOS/ai-reviewer-watcher"
  local launcher="$HOME/.local/bin/ai-reviewer"

  [[ "$(uname -s)" == Darwin ]] || { echo "AI Reviewer requires macOS." >&2; exit 1; }
  [[ "$(sw_vers -productVersion | cut -d. -f1)" -ge 14 ]] || { echo "AI Reviewer requires macOS 14 or newer." >&2; exit 1; }
  xcode-select -p >/dev/null 2>&1 || { echo "Git is missing. Run xcode-select --install, then run this again." >&2; exit 1; }

  mkdir -p "$HOME/Applications" "$HOME/.local/bin"
  # Beside the app, so that putting it in place is one step.
  work=$(mktemp -d "$HOME/Applications/.ai-reviewer.XXXXXX")
  trap 'rm -rf -- "$work"' EXIT

  echo "Downloading AI Reviewer"
  curl -fL --progress-bar "$url" -o "$work/app.zip"
  /usr/bin/ditto -x -k "$work/app.zip" "$work/new"
  /usr/bin/codesign --verify --deep --strict "$work/new/AI Reviewer.app"

  if pgrep -qU "$(id -u)" -f "^$program\$"; then
    echo "Closing the running app. A review that is cut short starts again by itself."
    "$program" app quit >/dev/null 2>&1 || true
    for _ in $(seq 50); do
      pgrep -qU "$(id -u)" -f "^$program\$" || break
      sleep 0.2
    done
    if pgrep -qU "$(id -u)" -f "^$program\$"; then
      echo "AI Reviewer is still open. Quit it, then run this again." >&2
      exit 1
    fi
  fi

  if [[ -e "$app" ]]; then
    mv "$app" "$work/previous.app"
  fi
  if ! mv "$work/new/AI Reviewer.app" "$app"; then
    [[ ! -e "$work/previous.app" ]] || mv "$work/previous.app" "$app"
    exit 1
  fi
  echo "Installed $app"

  # The same command that scripts/install.sh puts there.
  if [[ ! -e "$launcher" ]] || grep -q ai-reviewer-watcher "$launcher" 2>/dev/null; then
    cat > "$work/launcher" <<'LAUNCHER'
#!/bin/sh
# Installed by AI Reviewer. Run with no arguments it prints the usage.
if [ "$#" -eq 0 ]; then
  set -- --help
fi
exec "$HOME/Applications/AI Reviewer.app/Contents/MacOS/ai-reviewer-watcher" "$@"
LAUNCHER
    chmod 755 "$work/launcher"
    mv -f "$work/launcher" "$launcher"
    echo "Installed command $launcher"
  else
    echo "Left $launcher alone: it was not put there by AI Reviewer." >&2
  fi

  [[ -n "${AI_REVIEWER_DO_NOT_OPEN:-}" ]] || open "$app"
}

main "$@"
