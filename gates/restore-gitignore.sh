#!/bin/bash
# restore-gitignore.sh — undo the one side effect of `bd init --stealth` that leaves a tracked .gitignore dirty.
#
# `bd init --stealth` moves the ignore rules it used to add to .gitignore ("# Beads / Dolt files (added by bd init)") into
# .git/info/exclude and, doing so, deletes that block from a TRACKED .gitignore. The files stay ignored in this clone, but the
# checkout is left with an uncommitted change that nobody asked for, and the loop's landing reports it as a dirty workspace.
#
# It restores .gitignore only when all of this holds, so it can never hide a real change:
#   - the caller saw .gitignore clean before the bootstrap (GITIGNORE_WAS_CLEAN=1);
#   - the change is made only of deleted lines (nothing was added or rewritten);
#   - every deleted RULE (not blank lines or comments) is now a line of .git/info/exclude, i.e. it still applies here.
# Anything else is left alone, with a line saying why. Always exits 0.
git rev-parse --git-dir >/dev/null 2>&1 || exit 0
[ -f .gitignore ] || exit 0
git ls-files --error-unmatch .gitignore >/dev/null 2>&1 || exit 0
git diff --quiet -- .gitignore && exit 0
say() { echo "restore-gitignore: $1: left alone"; exit 0; }
[ "${GITIGNORE_WAS_CLEAN:-0}" = 1 ] || say ".gitignore was not clean before the bootstrap"
changes=$(git diff -U0 -- .gitignore)
grep '^+' <<<"$changes" | grep -qv '^+++ ' && say "the change adds or rewrites lines"
exclude=$(git rev-parse --git-path info/exclude 2>/dev/null)
[ -f "$exclude" ] || say "there is no .git/info/exclude"
rules=$(grep '^-' <<<"$changes" | grep -v '^--- ' | sed 's/^-//' | grep -vE '^[[:space:]]*(#|$)')
[ -n "$rules" ] || say "no ignore rule was deleted"
missing=""
while IFS= read -r r; do
    grep -qxF -- "$r" "$exclude" || missing="$missing [$r]"
done <<<"$rules"
[ -z "$missing" ] || say "deleted rule(s) not in .git/info/exclude:$missing"
git checkout -- .gitignore && echo "↩️  restored .gitignore (bd init --stealth moved its rules to .git/info/exclude)"
exit 0
