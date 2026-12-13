#!/usr/bin/env bash
# Counts platform-specific branches in shared code and fails when any count
# grows past the recorded baseline (docs/archive/native-platforms/platform-adapter-refactor.md).
#
#   bash Scripts/check-platform-branches.sh            # check
#   bash Scripts/check-platform-branches.sh --update   # record lower counts as the new baseline
#
# A platform's own folder may name itself; Core/API/Shared/Platform (the
# registry and adapters' shared glue) may name every platform, and
# Core/Decryption (the one decryption entry) names its schemes (`.qishui`, `.qmc`).
set -eu  # no pipefail: a grep that matches nothing is a count of 0
cd "$(dirname "$0")/.."

BASELINE="Scripts/platform-branch-baseline.txt"
ALLOWED='^Sources/Coda/Core/(API/Shared/Platform|Decryption)/'

folder() {
  case "$1" in
    netease) echo "Sources/Coda/Core/API/Netease/" ;;
    qq) echo "Sources/Coda/Core/API/QQMusic/" ;;
    kugou) echo "Sources/Coda/Core/API/Kugou/" ;;
    qishui) echo "Sources/Coda/Core/API/Qishui/" ;;
    bodian) echo "Sources/Coda/Core/API/Bodian/" ;;
  esac
}

# Comparisons and switch cases naming one platform, outside that platform's folder.
platform_branches() {
  local total=0 p n
  for p in netease qq kugou qishui bodian; do
    n=$(command grep -rnIE "(==|!=)[[:space:]]*\.${p}\b|case[[:space:]]+\.${p}\b|\[[^]]*\.${p}\b[^]]*\]\.contains" Sources \
          | command grep -v "^$(folder "$p")" | command grep -vE "$ALLOWED" | wc -l | tr -d ' ')
    total=$((total + n))
  done
  echo "$total"
}

count() { # pattern, path to leave out (regex on the file path)
  command grep -rnIE "$1" Sources | command grep -vE "$2" | command grep -vE "$ALLOWED" | wc -l | tr -d ' '
}

declare -a NAMES=(platformBranches neteaseAPIOutsideNetease requireNetease platformSpecificPlatformAPICalls)
current() {
  case "$1" in
    platformBranches) platform_branches ;;
    neteaseAPIOutsideNetease) count 'NeteaseAPI\.' '^Sources/Coda/Core/API/Netease/' ;;
    requireNetease) count 'requireNetease\(\)' '^$' ;;
    # PlatformCatalogStore methods named after one platform (createQQPlaylist, qqDailySongs, …).
    platformSpecificPlatformAPICalls) count 'PlatformCatalogStore\.shared\.([a-z]+(QQ|Kugou|Qishui|Bodian)|(qq|kugou|qishui|bodian))[A-Za-z]*' '^Sources/Coda/Core/API/Shared/PlatformCatalogStore\.swift' ;;
  esac
}

baseline() { [ -f "$BASELINE" ] && command grep -E "^$1=" "$BASELINE" | cut -d= -f2 || true; }

status=0
lines=()
for name in "${NAMES[@]}"; do
  now=$(current "$name")
  was=$(baseline "$name")
  was=${was:-$now}
  if [ "$now" -gt "$was" ]; then
    echo "✘ $name: $now (baseline $was) — new platform-specific branches in shared code"
    status=1
  else
    echo "✔ $name: $now (baseline $was)"
  fi
  lines+=("$name=$([ "$now" -lt "$was" ] && echo "$now" || echo "$was")")
done

if [ "${1:-}" = "--update" ]; then
  printf '%s\n' "${lines[@]}" > "$BASELINE"
  echo "Baseline written to $BASELINE"
fi
exit $status
