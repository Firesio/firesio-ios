#!/bin/sh
# Copies the phone API's JSON samples of `@firesio/app` (`src/server/api/fixtures`) into
# Tests/Fixtures/server-api and writes Tests/Fixtures/fixtures.lock: where they came from (the
# package version, and the platform commit when copied from a checkout) and the SHA-256 of every
# file. The contract tests refuse a copied file that no longer matches its hash.
#
#   scripts/sync-fixtures.sh <platform checkout>              e.g. ../platform
#   scripts/sync-fixtures.sh <installed @firesio/app folder>  e.g. node_modules/@firesio/app
#
# Run it again whenever @firesio/app changes the API, and commit the copy and the lock together.
set -eu

if [ "$#" -ne 1 ]; then
    echo "usage: $0 <platform checkout | @firesio/app package folder>" >&2
    exit 64
fi

root=$(cd "$(dirname "$0")/.." && pwd)
source_dir=$(cd "$1" && pwd)
dest="$root/Tests/Fixtures/server-api"
lock="$root/Tests/Fixtures/fixtures.lock"

if [ -f "$source_dir/packages/app/package.json" ]; then
    package_json="$source_dir/packages/app/package.json"
    fixtures="$source_dir/packages/app/src/server/api/fixtures"
    commit=$(git -C "$source_dir" rev-parse HEAD)
    if [ -n "$(git -C "$source_dir" status --porcelain -- "$fixtures")" ]; then
        commit="$commit-dirty"
    fi
    origin="platform checkout"
elif [ -f "$source_dir/package.json" ] && [ -d "$source_dir/src/server/api/fixtures" ]; then
    package_json="$source_dir/package.json"
    fixtures="$source_dir/src/server/api/fixtures"
    commit=""
    origin="installed package"
else
    echo "$source_dir is neither a platform checkout nor an installed @firesio/app" >&2
    exit 66
fi

name=$(plutil -extract name raw -o - "$package_json" 2>/dev/null || true)
version=$(plutil -extract version raw -o - "$package_json" 2>/dev/null || true)
if [ "$name" != "@firesio/app" ] || [ -z "$version" ]; then
    echo "$package_json is not @firesio/app (name '$name', version '$version')" >&2
    exit 65
fi

rm -rf "$dest"
mkdir -p "$dest"
cp -R "$fixtures"/. "$dest"/

files=$(cd "$dest" && find . -type f ! -name .DS_Store | sed 's|^\./||' | LC_ALL=C sort)
count=$(printf '%s\n' "$files" | grep -c .)

{
    printf '{\n'
    printf '  "package": "%s",\n' "$name"
    printf '  "version": "%s",\n' "$version"
    printf '  "source": "%s",\n' "$origin"
    if [ -n "$commit" ]; then
        printf '  "commit": "%s",\n' "$commit"
    fi
    printf '  "files": {\n'
    index=0
    printf '%s\n' "$files" | while IFS= read -r file; do
        index=$((index + 1))
        hash=$(shasum -a 256 "$dest/$file" | cut -d ' ' -f 1)
        separator=","
        if [ "$index" -eq "$count" ]; then separator=""; fi
        printf '    "%s": "%s"%s\n' "$file" "$hash" "$separator"
    done
    printf '  }\n'
    printf '}\n'
} > "$lock"

echo "Copied $count files of $name $version ($origin${commit:+ $commit}) into Tests/Fixtures/server-api"
