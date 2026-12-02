#!/bin/bash
# tree-sitter の文法を Packages/MiketaGrammars に取り込む（設計書 1.1、仕様 10.6）。
#
# 使い方: scripts/update-grammars.sh [id ...]
#   id を省くと、scripts/grammars.lock のすべての文法を取り込む。
#
# 固定ファイルの revision のコミットを取得し、次を置き換える。
#   Sources/<target>/src/        parser.c、scanner.c（あれば）、tree_sitter/*.h
#   Sources/<target>/include/    tree_sitter_<id> を宣言するヘッダ（このスクリプトが作る）
#   Sources/<target>/LICENSE     取り込み元のライセンス
#   Sources/MiketaGrammars/Queries/<id>/   固定ファイルの queries に挙げたクエリ
# 同じ固定ファイルで実行し直すと、同じ内容になる（差分が出ない）。
# 文法を足したら、Packages/MiketaGrammars/Package.swift のターゲットと、
# scripts/update-third-party-notices.sh による第三者のライセンス表記も更新する。
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
lock_file="$repo_root/scripts/grammars.lock"
package_dir="$repo_root/Packages/MiketaGrammars"
queries_root="$package_dir/Sources/MiketaGrammars/Queries"

# tree-sitter 0.25 が読める文法の ABI（TREE_SITTER_MIN_COMPATIBLE_LANGUAGE_VERSION〜TREE_SITTER_LANGUAGE_VERSION）
min_abi=13
max_abi=15

work_dir="$(mktemp -d)"
trap 'rm -rf "$work_dir"' EXIT

fail() {
    echo "error: $*" >&2
    exit 1
}

# 固定ファイルの行（コメントと空行を除く）
lock_entries() {
    grep -v '^[[:space:]]*#' "$lock_file" | grep -v '^[[:space:]]*$'
}

import_grammar() {
    local id="$1" target="$2" repository="$3" ref="$4" revision="$5" license="$6" path="$7" queries="$8"
    [[ "$revision" =~ ^[0-9a-f]{40}$ ]] || fail "$id: revision must be a 40-digit commit hash"

    echo "==> $id ($ref, $revision)"
    local checkout="$work_dir/$id"
    git init --quiet "$checkout"
    git -C "$checkout" fetch --quiet --depth 1 "$repository" "$revision"
    git -C "$checkout" -c advice.detachedHead=false checkout --quiet FETCH_HEAD
    [[ "$(git -C "$checkout" rev-parse HEAD)" == "$revision" ]] || fail "$id: fetched commit does not match revision"

    local grammar_dir="$checkout/$path"
    local source_dir="$grammar_dir/src"
    [[ -f "$source_dir/parser.c" ]] || fail "$id: src/parser.c not found (use a ref with generated files)"

    local abi
    abi="$(sed -n 's/^#define LANGUAGE_VERSION \([0-9][0-9]*\)$/\1/p' "$source_dir/parser.c")"
    [[ -n "$abi" ]] || fail "$id: LANGUAGE_VERSION not found in parser.c"
    (( abi >= min_abi && abi <= max_abi )) || fail "$id: ABI $abi is outside $min_abi...$max_abi"

    local license_file=""
    for candidate in LICENSE LICENSE.md LICENSE.txt COPYING; do
        if [[ -f "$checkout/$candidate" ]]; then
            license_file="$checkout/$candidate"
            break
        fi
    done
    [[ -n "$license_file" ]] || fail "$id: license file not found"

    local destination="$package_dir/Sources/$target"
    rm -rf "$destination"
    mkdir -p "$destination/src/tree_sitter" "$destination/include"
    cp "$source_dir/parser.c" "$destination/src/"
    if [[ -f "$source_dir/scanner.c" ]]; then
        cp "$source_dir/scanner.c" "$destination/src/"
    fi
    cp "$source_dir"/tree_sitter/*.h "$destination/src/tree_sitter/"
    cp "$license_file" "$destination/LICENSE"

    local guard
    guard="TREE_SITTER_$(echo "$id" | tr '[:lower:]' '[:upper:]')_H_"
    cat > "$destination/include/$target.h" <<EOF
// scripts/update-grammars.sh が作る。直接編集しない。
#ifndef $guard
#define $guard

typedef struct TSLanguage TSLanguage;

const TSLanguage *tree_sitter_$id(void);

#endif // $guard
EOF

    rm -rf "${queries_root:?}/$id"
    mkdir -p "$queries_root/$id"
    local query
    for query in ${queries//,/ }; do
        [[ -f "$grammar_dir/queries/$query" ]] || fail "$id: queries/$query not found"
        cp "$grammar_dir/queries/$query" "$queries_root/$id/"
    done

    echo "    ABI $abi, license $license, $(du -h "$destination/src/parser.c" | cut -f1) parser.c"
}

requested=("$@")
found=()
while read -r id target repository ref revision license path queries extra; do
    [[ -z "${extra:-}" ]] || fail "$id: too many columns in grammars.lock"
    [[ -n "${queries:-}" ]] || fail "$id: too few columns in grammars.lock"
    if (( ${#requested[@]} > 0 )); then
        match=0
        for r in "${requested[@]}"; do [[ "$r" == "$id" ]] && match=1; done
        (( match )) || continue
    fi
    import_grammar "$id" "$target" "$repository" "$ref" "$revision" "$license" "$path" "$queries"
    found+=("$id")
done < <(lock_entries)

if (( ${#requested[@]} > 0 )) && (( ${#found[@]} != ${#requested[@]} )); then
    fail "unknown grammar id in: ${requested[*]}"
fi
