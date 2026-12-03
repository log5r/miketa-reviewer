#!/bin/bash
# 第三者のライセンス表記 MiketaReviewer/ThirdPartyNotices.txt を作る（設計書 1.1、仕様 NFR-18）。
#
# 使い方: scripts/update-third-party-notices.sh
#
# 載せるもの:
#   - Packages/MiketaKit/Package.resolved のすべての依存。ライセンスの全文は、SwiftPM が取得した実物
#     （Packages/MiketaKit/.build/checkouts/<identity>/）から取る
#   - scripts/grammars.lock のすべての文法とクエリの取り込み元。全文は、文法は
#     Packages/MiketaGrammars/Sources/<target>/LICENSE、クエリの取り込み元（target が -）は
#     Packages/MiketaGrammars/QuerySources/<id>/LICENSE から取る。同じリポジトリの同じ ref は 1 つにまとめる
# 各項目は、区切りの行の次の行に「名前 版」を書く。アプリのユニットテスト（ThirdPartyNoticesTests）が
# この形を読んで、依存と文法がすべて同じ版で載っていることを確かめる。
# 依存か文法を足したり版を変えたりしたら、実行し直して結果をコミットする。
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
package_dir="$repo_root/Packages/MiketaKit"
resolved="$package_dir/Package.resolved"
xcode_resolved="$repo_root/MiketaReviewer.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
lock_file="$repo_root/scripts/grammars.lock"
grammars_dir="$repo_root/Packages/MiketaGrammars/Sources"
query_sources_dir="$repo_root/Packages/MiketaGrammars/QuerySources"
output="$repo_root/MiketaReviewer/ThirdPartyNotices.txt"
separator="================================================================================"

fail() {
    echo "error: $*" >&2
    exit 1
}

pins() {
    jq -r '.pins[] | [.identity, .location, (.state.version // .state.revision)] | @tsv' "$1" | sort
}

# 2 つの Package.resolved が同じ依存を同じ版で固定していること（設計書 1.4）
[[ "$(pins "$resolved")" == "$(pins "$xcode_resolved")" ]] \
    || fail "Package.resolved files differ; resolve both (swift package resolve, xcodebuild -resolvePackageDependencies)"

swift package --package-path "$package_dir" resolve >/dev/null

license_file_in() {
    local dir="$1" candidate
    for candidate in LICENSE LICENSE.txt LICENSE.md COPYING; do
        if [[ -f "$dir/$candidate" ]]; then
            echo "$dir/$candidate"
            return
        fi
    done
    fail "license file not found in $dir"
}

section() {
    local name="$1" version="$2" location="$3" license_file="$4"
    printf '%s\n%s %s\n%s\n%s\n\n' "$separator" "$name" "$version" "$location" "$separator"
    # 行末の空白を除き、末尾の改行を 1 つにそろえる
    sed -e 's/[[:space:]]*$//' "$license_file" | sed -e :a -e '/^\n*$/{$d;N;ba' -e '}'
    printf '\n'
}

temporary="$(mktemp)"
trap 'rm -f "$temporary"' EXIT
{
    while IFS=$'\t' read -r identity location version; do
        section "$identity" "$version" "$location" "$(license_file_in "$package_dir/.build/checkouts/$identity")"
    done < <(jq -r '.pins[] | [.identity, .location, (.state.version // .state.revision)] | @tsv' "$resolved")

    # 同じリポジトリの同じ ref から取り込んだ文法（tree-sitter-typescript の typescript と tsx）は 1 つにまとめる
    emitted=" "
    while read -r id target repository ref revision license path queries; do
        name="$(basename "$repository" .git)"
        [[ "$emitted" != *" $name@$ref "* ]] || continue
        emitted+="$name@$ref "
        if [[ "$target" == "-" ]]; then
            # クエリの取り込み元（nvim-treesitter）
            section "$name" "$ref" "$repository" "$query_sources_dir/$id/LICENSE"
        else
            section "$name" "$ref" "$repository" "$grammars_dir/$target/LICENSE"
        fi
    done < <(grep -v '^[[:space:]]*#' "$lock_file" | grep -v '^[[:space:]]*$')
} > "$temporary"
mv "$temporary" "$output"
chmod 644 "$output"
trap - EXIT
echo "wrote $output"
