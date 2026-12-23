#!/bin/bash
# Makes build/AI-Reviewer.zip, the file that goes with a release on GitHub and that scripts/get.sh installs.
set -euo pipefail

repo_root=$(cd "$(dirname "$0")/.." && pwd)
app="$repo_root/build/AI Reviewer.app"
archive="$repo_root/build/AI-Reviewer.zip"

AI_REVIEWER_BUILD_CONFIGURATION=release AI_REVIEWER_UNIVERSAL=1 "$repo_root/scripts/build.sh"
archs=$(/usr/bin/lipo -archs "$app/Contents/MacOS/ai-reviewer-watcher")
[[ "$archs" == *arm64* && "$archs" == *x86_64* ]] || { echo "Not for every Mac: $archs" >&2; exit 1; }

rm -f -- "$archive"
/usr/bin/ditto -c -k --keepParent --norsrc --noextattr "$app" "$archive"
echo "Made $archive"
