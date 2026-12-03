#!/bin/bash
# tree-sitter の文法を Packages/MiketaGrammars に取り込む（設計書 1.1、仕様 10.6）。
#
# 使い方: scripts/update-grammars.sh [id ...]
#   id を省くと、scripts/grammars.lock のすべての文法を取り込む。
#
# 固定ファイルの revision のコミットを取得し、次を置き換える。
#   Sources/<target>/src/        parser.c、scanner.c（あれば）、tree_sitter/*.h、parser.c と scanner.c が取り込む
#                                ファイル（tag.h、schema.core.c など）
#                                Sources/<target>/ はリポジトリの根に対応する。path が . でない文法は
#                                Sources/<target>/<path>/src/ に置き、文法のディレクトリの外から取り込むファイル
#                                （tree-sitter-typescript の common/scanner.h）も同じ相対パスに置く
#   Sources/<target>/include/    tree_sitter_<id> を宣言するヘッダ（このスクリプトが作る）
#   Sources/<target>/LICENSE     取り込み元のライセンス
#   Sources/MiketaGrammars/Queries/<id>/   固定ファイルの queries に挙げたクエリ
# queries の <source>:<file> は、取り込み元の行（target が -）のリポジトリの <path>/<id>/<file> を、
# scripts/convert-nvim-query.swift で直して置く。取り込み元のライセンスは QuerySources/<source>/LICENSE に置く。
# 同じ固定ファイルで実行し直すと、同じ内容になる（差分が出ない）。
# 文法を足したら、Packages/MiketaGrammars/Package.swift のターゲットと、
# scripts/update-third-party-notices.sh による第三者のライセンス表記も更新する。
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
lock_file="$repo_root/scripts/grammars.lock"
package_dir="$repo_root/Packages/MiketaGrammars"
queries_root="$package_dir/Sources/MiketaGrammars/Queries"
query_sources_root="$package_dir/QuerySources"
converter="$repo_root/scripts/convert-nvim-query.swift"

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

# revision のコミットを work_dir/<name> に取得する（取得済みなら何もしない）
checkout() {
    local name="$1" repository="$2" revision="$3"
    local directory="$work_dir/$name"
    [[ -d "$directory" ]] && return
    [[ "$revision" =~ ^[0-9a-f]{40}$ ]] || fail "$name: revision must be a 40-digit commit hash"
    git init --quiet "$directory"
    git -C "$directory" fetch --quiet --depth 1 "$repository" "$revision"
    git -C "$directory" -c advice.detachedHead=false checkout --quiet FETCH_HEAD
    [[ "$(git -C "$directory" rev-parse HEAD)" == "$revision" ]] || fail "$name: fetched commit does not match revision"
}

license_file_in() {
    local directory="$1" candidate
    for candidate in LICENSE LICENSE.md LICENSE.txt COPYING; do
        if [[ -f "$directory/$candidate" ]]; then
            echo "$directory/$candidate"
            return
        fi
    done
    fail "license file not found in $directory"
}

# クエリの取り込み元（target が - の行）を取得し、ライセンスを置く。クエリのディレクトリを返す
query_source() {
    local name="$1" line
    line="$(lock_entries | awk -v name="$name" '$1 == name && $2 == "-"')"
    [[ -n "$line" ]] || fail "unknown query source: $name"
    local id target repository ref revision license path queries
    read -r id target repository ref revision license path queries <<< "$line"
    if [[ ! -d "$work_dir/$name" ]]; then
        echo "==> $name ($ref, $revision)" >&2
        checkout "$name" "$repository" "$revision"
        rm -rf "${query_sources_root:?}/$name"
        mkdir -p "$query_sources_root/$name"
        cp "$(license_file_in "$work_dir/$name")" "$query_sources_root/$name/LICENSE"
    fi
    [[ -d "$work_dir/$name/$path" ]] || fail "$name: $path not found"
    echo "$work_dir/$name/$path"
}

import_grammar() {
    local id="$1" target="$2" repository="$3" ref="$4" revision="$5" license="$6" path="$7" queries="$8"

    echo "==> $id ($ref, $revision)"
    checkout "$id" "$repository" "$revision"
    local repository_dir="$work_dir/$id"
    local grammar_dir="$repository_dir/$path"
    local source_dir="$grammar_dir/src"
    [[ -f "$source_dir/parser.c" ]] || fail "$id: src/parser.c not found (use a ref with generated files)"

    local abi
    abi="$(sed -n 's/^#define LANGUAGE_VERSION \([0-9][0-9]*\)$/\1/p' "$source_dir/parser.c")"
    [[ -n "$abi" ]] || fail "$id: LANGUAGE_VERSION not found in parser.c"
    (( abi >= min_abi && abi <= max_abi )) || fail "$id: ABI $abi is outside $min_abi...$max_abi"

    # C ターゲットの根をリポジトリの根に対応させる（文法のディレクトリが直下でなければ、その配置を保つ）
    local destination="$package_dir/Sources/$target"
    local destination_src="$destination/src"
    [[ "$path" == "." ]] || destination_src="$destination/$path/src"
    rm -rf "$destination"
    mkdir -p "$destination_src/tree_sitter" "$destination/include"
    cp "$source_dir"/tree_sitter/*.h "$destination_src/tree_sitter/"
    # parser.c、scanner.c と、それらが取り込むファイル（tag.h、schema.core.c、../../common/scanner.h など）。
    # 取り込むファイルはプリプロセッサに尋ね、リポジトリの中の同じ相対パスに置く
    # （src を探索パスに加える。Package.swift の headerSearchPath と同じ）
    local repository_real file dependencies dependency dependency_real relative
    repository_real="$(realpath "$repository_dir")"
    for file in parser.c scanner.c; do
        [[ -f "$source_dir/$file" ]] || continue
        dependencies="$(cd "$source_dir" && xcrun clang -MM -MT dependencies -I . "$file")" \
            || fail "$id: cannot list the files that $file includes"
        while read -r dependency; do
            [[ -n "$dependency" ]] || continue
            # 絶対パスは SDK のファイル（SDKSettings.json など）
            [[ "$dependency" != /* ]] || continue
            dependency_real="$(realpath "$source_dir/$dependency")"
            relative="${dependency_real#"$repository_real"/}"
            [[ "$relative" != "$dependency_real" ]] || fail "$id: $dependency is outside the repository"
            mkdir -p "$destination/$(dirname "$relative")"
            cp "$dependency_real" "$destination/$relative"
        done < <(echo "$dependencies" | sed -e 's/^dependencies://' -e 's/\\$//' | tr -s ' ' '\n')
    done
    cp "$(license_file_in "$repository_dir")" "$destination/LICENSE"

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
    local query source_name source_dir_path file
    for query in ${queries//,/ }; do
        if [[ "$query" == *:* ]]; then
            source_name="${query%%:*}"
            file="${query#*:}"
            source_dir_path="$(query_source "$source_name")"
            [[ -f "$source_dir_path/$id/$file" ]] || fail "$id: $source_name:$id/$file not found"
            local source_revision
            source_revision="$(git -C "$work_dir/$source_name" rev-parse HEAD)"
            swift "$converter" "$source_dir_path" "$id" "$file" "$source_name $source_revision" \
                > "$queries_root/$id/$file"
        else
            [[ -f "$grammar_dir/queries/$query" ]] || fail "$id: queries/$query not found"
            cp "$grammar_dir/queries/$query" "$queries_root/$id/"
        fi
    done

    echo "    ABI $abi, license $license, $(du -h "$destination_src/parser.c" | cut -f1) parser.c"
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
    if [[ "$target" == "-" ]]; then
        # クエリの取り込み元。文法の行が使うときに取得する
        query_source "$id" > /dev/null
    else
        import_grammar "$id" "$target" "$repository" "$ref" "$revision" "$license" "$path" "$queries"
    fi
    found+=("$id")
done < <(lock_entries)

if (( ${#requested[@]} > 0 )) && (( ${#found[@]} != ${#requested[@]} )); then
    fail "unknown grammar id in: ${requested[*]}"
fi
