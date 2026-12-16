#!/bin/sh
# Build a deterministic fixture repo at $1
set -e
R=$1; rm -rf "$R"; mkdir -p "$R"; cd "$R"
export GIT_AUTHOR_DATE="2024-01-01T00:00:00Z" GIT_COMMITTER_DATE="2024-01-01T00:00:00Z"
git init -q -b main .
git config user.name T; git config user.email t@t; git config commit.gpgsign false
mkdir -p dir/sub
for i in $(seq 1 40); do echo "line $i" >> a.txt; done
printf 'b1\nb2\nb3\n' > b.txt
printf 'local x = 1\nreturn x\n' > dir/c.lua
printf 'deep\n' > dir/sub/d.md
printf '\000\001\002binary' > bin.dat
printf 'unicode\n' > "ünï.txt"
printf 'rename me\nkeep content\nsame\nsame\n' > rename_me.txt
printf 'delete me\n' > del_me.txt
git add -A; git commit -qm "c1 initial"
for n in 2 3 4 5 6; do
  export GIT_AUTHOR_DATE="2024-01-0${n}T00:00:00Z" GIT_COMMITTER_DATE="2024-01-0${n}T00:00:00Z"
  echo "edit $n" >> a.txt; echo "-- $n" >> dir/c.lua
  [ $n = 4 ] && git mv dir/sub/d.md dir/sub/e.md
  [ $n = 5 ] && printf '\000\003more' >> bin.dat
  git add -A; git commit -qm "c$n edits"
done
# working tree state
sed 's/line 5/LINE FIVE/' a.txt > a.tmp && mv a.tmp a.txt
echo "b4 staged" >> b.txt; git add b.txt; echo "b5 unstaged" >> b.txt
git mv rename_me.txt renamed.txt
rm del_me.txt
printf 'new file\n' > new.txt
printf '\000\004wt' >> bin.dat
echo "uni edit" >> "ünï.txt"
