#!/bin/bash
# GitKit のパーサの固定例を作る（設計書 5.2、計画 2 の T31）。
#
# 一時ディレクトリに場面ごとのリポジトリを作り、実際の git の出力を書き出す。テストは書き出したものだけを読み、
# 実行時に git を呼ばない。ユーザーとシステムの git の設定は読まず、作者と日時を固定する。
#
#   scripts/make-git-fixtures.sh
#
# 書き出すもの（Packages/MiketaKit/Tests/GitKitTests/Fixtures/）:
#   status-changes.bin        いろいろな変更（名前変更、コピー、モード、種類、サブモジュール、特殊な名前、無視）
#   status-conflicts.bin      競合の 7 通り
#   status-initial.bin        最初のコミットの前
#   status-detached.bin       detached HEAD
#   status-ahead-behind.bin   上流より 2 つ進み、1 つ遅れている
#   status-upstream-gone.bin  上流のブランチが消えた
#   ls-files.bin              ls-files -z（status-changes と同じリポジトリ）
#   ls-files-stage.bin        ls-files -s -z（同上）
#   ls-files-stage-conflicts.bin  ls-files -s -z（status-conflicts と同じリポジトリ）
#   refs.bin                  for-each-ref（status-ahead-behind と同じリポジトリ）
#   ref-format.txt            for-each-ref に渡した --format（GitParser.refFormat と同じであることをテストが確かめる）
#   diff-tree.bin             diff-tree -r -z -M（raw 形式）
#   git-version.txt           書き出した git の版
set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
out="$repo/Packages/MiketaKit/Tests/GitKitTests/Fixtures"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# ユーザーとシステムの git の設定を読まない。作者と日時を固定する（設計書 4.4、10.1）
export GIT_CONFIG_GLOBAL=/dev/null
export GIT_CONFIG_NOSYSTEM=1
export HOME="$work/home"
export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8
export GIT_AUTHOR_NAME=Miketa GIT_AUTHOR_EMAIL=miketa@example.com
export GIT_COMMITTER_NAME=Miketa GIT_COMMITTER_EMAIL=miketa@example.com
export GIT_AUTHOR_DATE="2026-01-01T00:00:00Z" GIT_COMMITTER_DATE="2026-01-01T00:00:00Z"
mkdir -p "$HOME"

g() {
    git -c init.defaultBranch=main -c core.quotepath=false -c protocol.file.allow=always \
        -c advice.detachedHead=false -c merge.conflictStyle=merge "$@"
}
status_() {
    g "$@" status --porcelain=v2 -z --branch --untracked-files=all
}
# 名前変更を見つけられるよう、何行かある内容
lines() {
    for i in 1 2 3 4 5 6 7 8 9 10; do echo "$1 line $i"; done
}
# GitParser.refFormat と同じ
ref_format='%(refname)%00%(objectname)%00%(*objectname)%00%(HEAD)%00%(symref)%00%(upstream)%00%(upstream:track,nobracket)'

rm -rf "$out"
mkdir -p "$out"
git --version > "$out/git-version.txt"
printf '%s' "$ref_format" > "$out/ref-format.txt"

# --- サブモジュールにするリポジトリ ---
g init -q "$work/sub"
lines sub > "$work/sub/file.txt"
g -C "$work/sub" add file.txt
g -C "$work/sub" commit -q -m "sub"

# --- いろいろな変更 ---
r="$work/changes"
g init -q "$r"
cd "$r"
echo "*.log" > .gitignore
for name in modified staged both deleted staged-deleted space\ name; do
    lines "$name" > "$name.txt"
done
lines renamed > renamed-old.txt
lines copy > copy-source.txt
lines mode > mode.sh
lines type > typechange.txt
g add .
g submodule add -q "$work/sub" sub
g commit -q -m "base"

echo change >> modified.txt
echo change >> staged.txt && g add staged.txt
echo change >> both.txt && g add both.txt && echo again >> both.txt
rm deleted.txt
g rm -q staged-deleted.txt
g mv renamed-old.txt renamed-new.txt
cp copy-source.txt copy-dest.txt && echo change >> copy-source.txt && g add copy-source.txt copy-dest.txt
chmod +x mode.sh
rm typechange.txt && ln -s modified.txt typechange.txt
echo change >> "space name.txt"
lines added > added.txt && g add added.txt
lines new > new-then-modified.txt && g add new-then-modified.txt && echo again >> new-then-modified.txt
lines tab > $'tab\there.txt' && g add $'tab\there.txt'
lines newline > $'new\nline.txt'
lines untracked > untracked.txt
mkdir -p dir && lines inner > dir/inner.txt
echo log > debug.log
# APFS は UTF-8 でないファイル名を作れないので、インデックスにだけ置く（作業ツリーでは消えた扱いになる）
blob=$(echo bad | g hash-object -w --stdin)
g update-index --add --cacheinfo "100644,$blob,bad-"$'\xff'".txt"
# サブモジュール: 新しいコミット、追跡しているファイルの変更、追跡していないファイル
echo more >> sub/file.txt && g -C sub commit -q -am "sub 2"
echo dirty >> sub/file.txt
echo untracked > sub/untracked.txt

g -c status.renames=copies status --porcelain=v2 -z --branch --untracked-files=all --ignored > "$out/status-changes.bin"
g ls-files -z > "$out/ls-files.bin"
g ls-files -s -z > "$out/ls-files-stage.bin"

# --- 競合の 7 通り ---
r="$work/conflicts"
g init -q "$r"
cd "$r"
lines both-modified > both-modified.txt
lines deleted-by-us > deleted-by-us.txt
lines deleted-by-them > deleted-by-them.txt
lines renamed-twice > renamed-twice.txt
g add . && g commit -q -m "base"
g checkout -q -b theirs
echo theirs >> both-modified.txt
lines theirs-added > both-added.txt
echo theirs >> deleted-by-us.txt
g rm -q deleted-by-them.txt
g mv renamed-twice.txt added-by-them.txt
g add . && g commit -q -m "theirs"
g checkout -q main
echo ours >> both-modified.txt
lines ours-added > both-added.txt
g rm -q deleted-by-us.txt
echo ours >> deleted-by-them.txt
g mv renamed-twice.txt added-by-us.txt
g add . && g commit -q -m "ours"
if g merge -q theirs > /dev/null 2>&1; then
    echo "マージが競合しなかった" >&2
    exit 1
fi
status_ > "$out/status-conflicts.bin"
g ls-files -s -z > "$out/ls-files-stage-conflicts.bin"
for xy in "u DD" "u AU" "u UD" "u UA" "u DU" "u AA" "u UU"; do
    if ! tr '\0' '\n' < "$out/status-conflicts.bin" | grep -q "^$xy "; then
        echo "競合 $xy が出なかった" >&2
        exit 1
    fi
done

# --- 最初のコミットの前 ---
r="$work/initial"
g init -q "$r"
lines first > "$r/first.txt"
g -C "$r" add first.txt
status_ -C "$r" > "$out/status-initial.bin"

# --- detached HEAD ---
r="$work/detached"
g init -q "$r"
lines one > "$r/one.txt"
g -C "$r" add one.txt && g -C "$r" commit -q -m "one"
g -C "$r" checkout -q --detach
status_ -C "$r" > "$out/status-detached.bin"

# --- 上流との差と、消えた上流 ---
remote="$work/remote.git"
g init -q --bare "$remote"
r="$work/seed"
g clone -q "$remote" "$r" 2> /dev/null
lines seed > "$r/seed.txt"
g -C "$r" add seed.txt && g -C "$r" commit -q -m "seed"
g -C "$r" push -q origin main
g -C "$r" push -q origin main:feature
r="$work/clone"
g clone -q "$remote" "$r"
cd "$r"
g checkout -q -b feature --track origin/feature
g checkout -q main
lines ahead1 > ahead1.txt && g add ahead1.txt && g commit -q -m "ahead 1"
lines ahead2 > ahead2.txt && g add ahead2.txt && g commit -q -m "ahead 2"
g tag v1.0
g tag -a v2.0 -m "release 2.0"
lines behind > "$work/seed/behind.txt"
g -C "$work/seed" add behind.txt && g -C "$work/seed" commit -q -m "behind"
g -C "$work/seed" push -q origin main
g -C "$work/seed" push -q origin --delete feature
g fetch -q --prune origin
status_ > "$out/status-ahead-behind.bin"
g for-each-ref --format="$ref_format" > "$out/refs.bin"
g checkout -q feature
status_ > "$out/status-upstream-gone.bin"

# --- ツリー同士の変更 ---
r="$work/tree"
g init -q "$r"
cd "$r"
lines modify > modify.txt
lines delete > delete.txt
lines rename > rename-me.txt
lines mode > mode.sh
lines type > type.txt
ln -s modify.txt link
g add .
g submodule add -q "$work/sub" sub
g commit -q -m "A"
before=$(g rev-parse HEAD)
echo change >> modify.txt
g rm -q delete.txt
g mv rename-me.txt renamed.txt
lines add > add.txt
chmod +x mode.sh
rm type.txt && ln -s modify.txt type.txt
rm link && ln -s add.txt link
echo more >> sub/file.txt && g -C sub commit -q -am "sub 2"
g add -A
blob=$(echo bad | g hash-object -w --stdin)
g update-index --add --cacheinfo "100644,$blob,bad-"$'\xff'".txt"
g commit -q -m "B"
after=$(g rev-parse HEAD)
g diff-tree -r -z -M "$before" "$after" > "$out/diff-tree.bin"

echo "書き出した: $out"
ls -l "$out"
