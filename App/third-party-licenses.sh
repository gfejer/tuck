#!/bin/bash
# Collects the licenses of the libraries built into the app in App/Tuck/ThirdPartyLicenses.txt (shipped in the app).
# Run it after a dependency changes, once the packages are resolved (any build of the app does that).
set -euo pipefail

cd "$(dirname "$0")/.."
checkouts=App/.build/SourcePackages/checkouts
out=App/Tuck/ThirdPartyLicenses.txt
[[ -d "$checkouts" ]] || { echo "error: $checkouts not found, build the app first" >&2; exit 1; }

{
    echo "Tuck includes the following libraries, each under its own license."
    find "$checkouts" -type f -not -path '*/.git/*' \
        \( -iname 'LICENSE*' -o -iname 'NOTICE*' -o -iname 'ACKNOWLEDGMENTS*' -o -name picojson.h -o -name dlpack.h \) \
        | LC_ALL=C sort | while read -r file; do
        printf '\n\n%s\n%s\n%s\n\n' "$(printf '=%.0s' {1..80})" "${file#"$checkouts"/}" "$(printf '=%.0s' {1..80})"
        case "$file" in
            *.h) awk '{ print } /\*\// { exit }' "$file" ;;   # the license is the header's first comment
            *) cat "$file" ;;
        esac
    done
} > "$out"
echo "$(grep -c '^=\{80\}$' "$out" | awk '{ print $1 / 2 }') files → $out"
