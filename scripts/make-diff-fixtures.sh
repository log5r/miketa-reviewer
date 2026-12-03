#!/bin/bash
# 差分エンジンを git と突き合わせる固定例を作る（設計書 8.2、計画 2 の T26）。
#
# このリポジトリ自身の履歴から、変更されたテキストファイルの組（旧と新の blob）を取り、
# git の結果を書き出す。テストは書き出したものだけを読み、実行時に git を呼ばない。
#
#   scripts/make-diff-fixtures.sh [リビジョン]
#
# リビジョンを省くと、固定のリビジョン（下の DEFAULT_REVISION）から辿る。同じリビジョンで
# 実行し直すと同じものができる。
#
# 書き出すもの（Packages/MiketaKit/Tests/DiffCoreTests/Fixtures/GitComparison/）:
#   blobs/<oid>  blob の内容
#   cases.tsv    1 行に 1 組。タブ区切りで、旧の oid、新の oid、パス、
#                --minimal（Myers）の追加行数、削除行数、histogram の -U0 のハンク
#                （「旧の開始,旧の行数,新の開始,新の行数」を ; でつないだもの。値は git の @@ の行のまま）
set -euo pipefail

DEFAULT_REVISION=be675f716d07d96cf9bcd61a959d527d7d565d20
MAX_COMMITS=300
MAX_CASES=400
MAX_BYTES=16384

repo=$(cd "$(dirname "$0")/.." && pwd)
revision=${1:-$DEFAULT_REVISION}
out="$repo/Packages/MiketaKit/Tests/DiffCoreTests/Fixtures/GitComparison"

# ユーザーとシステムの git の設定を読まない（計画 2 の 2 章）
export GIT_CONFIG_GLOBAL=/dev/null
export GIT_CONFIG_NOSYSTEM=1
export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8
git_=(git -C "$repo" -c core.quotepath=false)
diff_=(diff --no-ext-diff --no-textconv --no-color)

rm -rf "$out"
mkdir -p "$out/blobs"
cases="$out/cases.tsv"
: > "$cases"

count=0
seen=$(mktemp)
trap 'rm -f "$seen"' EXIT

while read -r commit; do
    # 親が 1 つのコミットだけを見る。名前変更は検出しない（変更だけを取る）
    while IFS=$'\t' read -r meta path; do
        read -r _ _ old new status <<< "$meta"
        [[ $status == M ]] || continue
        # 固定例と取り込んだ文法は対象にしない
        [[ $path == Packages/MiketaKit/Tests/DiffCoreTests/Fixtures/* ]] && continue
        [[ $path == Packages/MiketaGrammars/* ]] && continue
        grep -qx "$old $new" "$seen" && continue
        echo "$old $new" >> "$seen"

        old_size=$("${git_[@]}" cat-file -s "$old")
        new_size=$("${git_[@]}" cat-file -s "$new")
        (( old_size <= MAX_BYTES && new_size <= MAX_BYTES )) || continue

        numstat=$("${git_[@]}" "${diff_[@]}" --minimal --diff-algorithm=myers --numstat "$old" "$new")
        read -r added deleted _ <<< "$numstat"
        # バイナリ（numstat が -）は対象にしない
        [[ $added =~ ^[0-9]+$ && $deleted =~ ^[0-9]+$ ]] || continue

        # CR だけの改行を含む内容は、git と行の区切りが違うので対象にしない（設計書 8.2）
        if "${git_[@]}" cat-file blob "$old" | perl -0777 -ne 'exit(/\r(?!\n)/ ? 0 : 1)' ||
           "${git_[@]}" cat-file blob "$new" | perl -0777 -ne 'exit(/\r(?!\n)/ ? 0 : 1)'; then
            continue
        fi

        hunks=$("${git_[@]}" "${diff_[@]}" --histogram -U0 "$old" "$new" |
            sed -n 's/^@@ -\([0-9,]*\) +\([0-9,]*\) @@.*/\1 \2/p' |
            while read -r o n; do
                [[ $o == *,* ]] || o="$o,1"
                [[ $n == *,* ]] || n="$n,1"
                printf '%s,%s;' "$o" "$n"
            done)
        hunks=${hunks%;}

        for oid in "$old" "$new"; do
            [[ -e $out/blobs/$oid ]] || "${git_[@]}" cat-file blob "$oid" > "$out/blobs/$oid"
        done
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$old" "$new" "$path" "$added" "$deleted" "$hunks" >> "$cases"

        count=$((count + 1))
        (( count < MAX_CASES )) || break 2
    done < <("${git_[@]}" diff-tree -r --no-renames --no-commit-id "$commit^" "$commit" |
        sed 's/^://')
done < <("${git_[@]}" rev-list --no-merges --max-parents=1 --min-parents=1 -n "$MAX_COMMITS" "$revision")

echo "cases: $count"
du -sh "$out"
