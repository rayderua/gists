#!/usr/bin/env bash
# Publishes scripts/*.sh to the gists of the account gh is logged in to.
# The gist of a script is the one with a file <name>.sh or .<name>.sh;
# if there is none, a public gist is created.
#
# Usage: tools/sync-gists.sh [--dry-run]
# Runs on push to main: .github/workflows/gists.yml

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

dry=0
if [ "${1:-}" = "--dry-run" ]; then dry=1; fi

# "id<TAB>file" for every file of every gist
gists="$(gh api --paginate '/gists?per_page=100' \
    --jq '.[] | .id as $id | .files[].filename | [$id, .] | @tsv')"

status=0
for src in scripts/*.sh; do
    name="${src##*/}"
    found="$(awk -F'\t' -v n="$name" '$2 == n || $2 == "." n' <<< "$gists")"

    if [ -z "$found" ]; then
        echo "create:  $name"
        [ "$dry" = 1 ] && continue
        jq -n --arg f "$name" --rawfile c "$src" \
            --arg d "${name%.sh} - https://github.com/rayderua/gists" \
            '{public: true, description: $d, files: {($f): {content: $c}}}' |
            gh api -X POST /gists --input - --jq .html_url || status=1
        continue
    fi
    if [ "$(wc -l <<< "$found")" -gt 1 ]; then
        echo "error:   $name is in several gists:" $(cut -f1 <<< "$found") >&2
        status=1
        continue
    fi

    IFS=$'\t' read -r id file <<< "$found"
    if gh api "/gists/$id" | jq -j --arg f "$file" '.files[$f].content' | cmp -s - "$src"; then
        echo "ok:      $name ($id)"
        continue
    fi
    echo "update:  $name ($id)"
    [ "$dry" = 1 ] && continue
    jq -n --arg f "$file" --rawfile c "$src" '{files: {($f): {content: $c}}}' |
        gh api -X PATCH "/gists/$id" --input - --silent || status=1
done
exit "$status"
