#!/usr/bin/env bash
set -euo pipefail
export GIT_NO_REPLACE_OBJECTS=1

if [[ $# -lt 1 || $# -gt 2 ]]; then
    printf 'Usage: bash tools/protean-inventory.sh PROTEAN_REPOSITORY [REVISION]\n' >&2
    exit 64
fi

kosmos=$(cd "$(dirname "$0")/.." && pwd)
inventory="$kosmos/docs/protean-inventory.tsv"
reference="$kosmos/docs/host-api.md"
repository=$1
revision=$(git -C "$repository" rev-parse --verify --end-of-options "${2:-HEAD}^{commit}")

scratch=$(mktemp -d "${TMPDIR:-/tmp}/protean-inventory.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT

mkdir "$scratch/tree"
git -C "$repository" archive --format=tar "$revision" | tar -x -C "$scratch/tree"
(cd "$scratch/tree" && find . -name "*.zig" ! -name build.zig ! -name "build_*.zig" -type f) |
    LC_ALL=C sort > "$scratch/files"

extract='
function strip(line) {
    if (line ~ /^[ \t]*\\\\/) return ""
    gsub(/@import\("kosmos"\)/, "kosmos", line)
    gsub(/"([^"\\]|\\.)*"/, "\"\"", line)
    gsub(/'"'"'([^'"'"'\\]|\\.)*'"'"'/, "0", line)
    sub(/\/\/.*/, "", line)
    return line
}
function depthOf(line, opened, closed) {
    opened = gsub(/\{/, "{", line)
    closed = gsub(/\}/, "}", line)
    return opened - closed
}
function emit(path) { printf "%s\t%s:%d\n", path, FILENAME, FNR }
function alias(line, depth, name, target) {
    if (match(line, /const [A-Za-z_][A-Za-z0-9_]* = kosmos(\.[A-Za-z_][A-Za-z0-9_]*)+;/)) {
        name = substr(line, RSTART + 6)
        target = name
        sub(/ = .*/, "", name)
        sub(/^[^=]*= /, "", target)
        sub(/;$/, "", target)
    } else if (match(line, /(const|var) [A-Za-z_][A-Za-z0-9_]* = [A-Za-z_][A-Za-z0-9_.]*\.content\.value;/)) {
        name = substr(line, RSTART)
        sub(/^(const|var) /, "", name)
        sub(/ = .*/, "", name)
        target = "kosmos.RuntimeArtifact.content.value"
    } else return
    aliases[name] = target
    scope[name] = depth
}
function scan(line, rest, found, name, path) {
    rest = line
    while (match(rest, /(^|[^A-Za-z0-9_.])kosmos(\.[A-Za-z_][A-Za-z0-9_]*)+/)) {
        found = substr(rest, RSTART, RLENGTH)
        sub(/^[^k]*/, "", found)
        emit(found)
        rest = substr(rest, RSTART + RLENGTH)
    }
    rest = line
    while (match(rest, /\.content\.value(\.[A-Za-z_][A-Za-z0-9_]*)*/)) {
        emit("kosmos.RuntimeArtifact" substr(rest, RSTART, RLENGTH))
        rest = substr(rest, RSTART + RLENGTH)
    }
    for (name in aliases) {
        rest = line
        while (match(rest, "(^|[^A-Za-z0-9_.])" name "(\\.[A-Za-z_][A-Za-z0-9_]*)+")) {
            found = substr(rest, RSTART, RLENGTH)
            sub("^[^A-Za-z_]*" name, "", found)
            if (found !~ /^\.content\.value/) emit(aliases[name] found)
            rest = substr(rest, RSTART + RLENGTH)
        }
    }
}
FNR == 1 { pass += 1; depth = 0 }
{
    line = strip($0)
    if (pass == 1) {
        if (depth == 0) alias(line, 0)
    } else {
        if (depth > 0) alias(line, depth)
        scan(line)
    }
    depth += depthOf(line)
    for (name in aliases) if (scope[name] > 0 && depth < scope[name]) delete aliases[name]
}
'

: > "$scratch/references"
while IFS= read -r file; do
    (cd "$scratch/tree" && awk "$extract" "$file" "$file") >> "$scratch/references"
done < "$scratch/files"
tab=$(printf "\t")
sed "s|${tab}\./|${tab}|" "$scratch/references" | LC_ALL=C sort -u > "$scratch/sites"
cut -f1 "$scratch/sites" | LC_ALL=C sort -u > "$scratch/symbols"

awk -F'\t' '!/^#/ && NF { print $1 }' "$inventory" | LC_ALL=C sort > "$scratch/mapped"
duplicates=$(LC_ALL=C uniq -d "$scratch/mapped")
sed -n 's/^| `\(kosmos\.[^`]*\)`.*/\1/p' "$reference" | LC_ALL=C sort -u > "$scratch/public"

status=0
if [[ -n "$duplicates" ]]; then
    printf 'mapped more than once:\n%s\n' "$duplicates" >&2
    status=1
fi
awk -F'\t' '!/^#/ && NF && ($2 !~ /^[abcd]$/ || NF != 4) { print FNR ": " $0 }' \
    "$inventory" > "$scratch/malformed"
if [[ -s "$scratch/malformed" ]]; then
    printf 'malformed inventory rows (symbol, class a-d, target, note):\n' >&2
    cat "$scratch/malformed" >&2
    status=1
fi
awk -F'\t' '!/^#/ && $2 ~ /^[abc]$/ {
    count = split($3, targets, / *, */)
    for (index_ = 1; index_ <= count; index_ += 1) print targets[index_] "\t" $1
}' "$inventory" | LC_ALL=C sort > "$scratch/targets"
LC_ALL=C join -t $'\t' -v 1 "$scratch/targets" "$scratch/public" > "$scratch/missing"
if [[ -s "$scratch/missing" ]]; then
    printf 'mapping targets absent from docs/host-api.md (target, symbol):\n' >&2
    cat "$scratch/missing" >&2
    status=1
fi
LC_ALL=C comm -23 "$scratch/symbols" "$scratch/mapped" |
    LC_ALL=C comm -23 - "$scratch/public" > "$scratch/unmapped"
if [[ -s "$scratch/unmapped" ]]; then
    printf 'unmapped Kosmos references in %s:\n' "$revision" >&2
    LC_ALL=C join -t $'\t' "$scratch/unmapped" "$scratch/sites" >&2
    status=1
fi

files=$(wc -l < "$scratch/files" | tr -d ' ')
sites=$(wc -l < "$scratch/sites" | tr -d ' ')
symbols=$(wc -l < "$scratch/symbols" | tr -d ' ')
public=$(LC_ALL=C comm -12 "$scratch/symbols" "$scratch/public" | wc -l | tr -d ' ')
printf 'revision %s: %s files, %s sites, %s symbols (%s already public)\n' \
    "$revision" "$files" "$sites" "$symbols" "$public"
awk -F'\t' '!/^#/ && NF { count[$2] += 1 }
    END { printf "inventory: a %d, b %d, c %d, d %d\n", count["a"], count["b"], count["c"], count["d"] }' "$inventory"
stale=$(LC_ALL=C comm -13 "$scratch/symbols" "$scratch/mapped" | wc -l | tr -d ' ')
printf 'inventory rows not referenced at this revision: %s\n' "$stale"
exit "$status"
