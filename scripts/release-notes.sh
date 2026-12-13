#!/bin/bash
# Release notes for VERSION from conventional commits since the last v* tag (git-cliff, cliff.toml).
#   With .github/highlights/VERSION.md: "### Highlights" + that file, then the changelog collapsed in <details>.
#   Without: just "### Changelog".
# usage: scripts/release-notes.sh VERSION OUT.md [SECTION.md]
#   SECTION.md: also write this version's CHANGELOG.md section (with its heading) there. Run before tagging.
#        scripts/release-notes.sh --prepend SECTION.md
#   Inserts a saved section at the top of CHANGELOG.md.
# GIT_CLIFF=/path/to/git-cliff if it isn't on PATH.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

if [ "${1:-}" = "--prepend" ]; then
  python3 - "$ROOT/CHANGELOG.md" "${2:?section file}" <<'PY'
import sys
path, section = sys.argv[1], open(sys.argv[2], encoding="utf-8").read().strip() + "\n"
try:
    text = open(path, encoding="utf-8").read()
except FileNotFoundError:
    text = "# Changelog\n"
i = text.find("\n## ")                # insert above the newest release
text = text.rstrip() + "\n\n" + section if i == -1 else text[:i + 1] + section + "\n" + text[i + 1:]
open(path, "w", encoding="utf-8").write(text)
PY
  exit 0
fi

VERSION="${1:?version}"; OUT="${2:?output file}"
CLIFF="${GIT_CLIFF:-git-cliff}"

section="$(cd "$ROOT" && "$CLIFF" --config cliff.toml --unreleased --tag "v$VERSION" --strip all)"
# The body without its "## [version]" heading; leading blank lines dropped.
changes="$(printf '%s\n' "$section" | sed '/^## \[/d' | sed '/./,$!d')"
if [ -z "$(printf '%s' "$changes" | tr -d '[:space:]')" ]; then
  changes="- Maintenance and small fixes."
  section="$(printf '%s\n\n%s' "$(printf '%s\n' "$section" | grep '^## \[' || echo "## $VERSION")" "$changes")"
fi

HIGHLIGHTS="$ROOT/.github/highlights/$VERSION.md"
{
  if [ -s "$HIGHLIGHTS" ]; then
    echo "### Highlights"; echo
    cat "$HIGHLIGHTS"; echo
    echo "### Changelog"; echo
    echo "<details>"
    echo "<summary>All changes in $VERSION</summary>"; echo
    printf '%s\n' "$changes"; echo
    echo "</details>"
  else
    echo "### Changelog"; echo
    printf '%s\n' "$changes"
  fi
} > "$OUT"

[ -n "${3:-}" ] && printf '%s\n' "$section" > "$3"
exit 0
