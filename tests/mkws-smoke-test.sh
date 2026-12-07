#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
TMP=$(mktemp -d)

cleanup() {
	rm -rf "$TMP"
}
trap cleanup EXIT INT TERM

export HOME="$TMP/home"
export PYTHONPYCACHEPREFIX="$TMP/pycache"
mkdir -p "$HOME"

mkws() {
	python3 "$ROOT/bin/mkws" "$@"
}

meta_hub() {
	python3 "$ROOT/bin/meta-hub" "$@"
}

pass() {
	printf 'ok %s\n' "$1"
}

assert_exists() {
	test -e "$1" || {
		printf 'missing expected path: %s\n' "$1" >&2
		exit 1
	}
}

assert_not_exists() {
	test ! -e "$1" || {
		printf 'unexpected path exists: %s\n' "$1" >&2
		exit 1
	}
}

assert_git_repo() {
	git -C "$1" rev-parse --is-inside-work-tree >/dev/null 2>&1 || {
		printf 'expected git repo: %s\n' "$1" >&2
		exit 1
	}
	assert_exists "$1/.git"
}

assert_contains() {
	grep -F -- "$2" "$1" >/dev/null || {
		printf 'expected %s to contain: %s\n' "$1" "$2" >&2
		printf '%s contents:\n' "$1" >&2
		cat "$1" >&2
		exit 1
	}
}

assert_not_contains() {
	if grep -F -- "$2" "$1" >/dev/null; then
		printf 'expected %s not to contain: %s\n' "$1" "$2" >&2
		printf '%s contents:\n' "$1" >&2
		cat "$1" >&2
		exit 1
	fi
}

assert_ordered() {
	file=$1
	shift
	python3 - "$file" "$@" <<'PY'
from pathlib import Path
import sys

text = Path(sys.argv[1]).read_text()
position = -1
for expected in sys.argv[2:]:
    next_position = text.find(expected, position + 1)
    if next_position < 0:
        print(f"expected {sys.argv[1]} to contain in order: {expected}", file=sys.stderr)
        raise SystemExit(1)
    position = next_position
PY
}

assert_remote_branch_exists() {
	repo=$1
	branch=$2
	git -C "$repo" ls-remote --exit-code --heads origin "$branch" >/dev/null 2>&1 || {
		printf 'missing expected remote branch: %s\n' "$branch" >&2
		exit 1
	}
}

assert_remote_branch_not_exists() {
	repo=$1
	branch=$2
	if git -C "$repo" ls-remote --exit-code --heads origin "$branch" >/dev/null 2>&1; then
		printf 'unexpected remote branch exists: %s\n' "$branch" >&2
		exit 1
	fi
}

assert_eq() {
	if [ "$1" != "$2" ]; then
		printf 'expected [%s], got [%s]\n' "$1" "$2" >&2
		exit 1
	fi
}

expect_fail_contains() {
	out=$("$@" 2>&1) && {
		printf 'expected command to fail: %s\n' "$*" >&2
		exit 1
	}
	printf '%s\n' "$out" | grep -F "$EXPECT" >/dev/null || {
		printf 'expected failure output to contain: %s\nactual output:\n%s\n' "$EXPECT" "$out" >&2
		exit 1
	}
}

init_repo() {
	dir=$1
	mkdir -p "$dir"
	git init -q "$dir"
	git -C "$dir" config user.name "Example User"
	git -C "$dir" config user.email "user@example.com"
	git -C "$dir" checkout -q -b main
	printf 'content\n' > "$dir/README.md"
	git -C "$dir" add README.md
	git -C "$dir" commit -q -m "initial commit"
}

add_origin_remote() {
	repo=$1
	remote=$2
	git clone -q --bare "$repo" "$remote"
	git -C "$repo" remote add origin "$remote"
	git -C "$repo" push -q -u origin main
}

test_mkws() {
	root="$TMP/mkws-root"
	mkdir -p "$root"
	init_repo "$root/repo-a"
	init_repo "$root/repo-b"
	init_repo "$root/repo-c"
	init_repo "$root/repo-base-a"
	init_repo "$root/repo-base-b"
	init_repo "$root/repo-base-c"
	init_repo "$root/repo-base-d"
	init_repo "$root/front-end/repo-nested"
	init_repo "$root/clients/repo-nested"

	mkws --help >/dev/null
	EXPECT='unknown subcommand: index' expect_fail_contains mkws index
	EXPECT='unknown subcommand: setup' expect_fail_contains mkws setup
	EXPECT='unknown subcommand: sync_tech_doc' expect_fail_contains mkws sync_tech_doc

	(
		cd "$root"
		EXPECT='`mkws master` was removed' expect_fail_contains mkws master
		EXPECT='`mkws rebase` was removed' expect_fail_contains mkws rebase
	)

	(
		cd "$root"
		mkws --name feature-a --branch feature/a --add repo-a repo-b >/dev/null
	)

	workspace="$root/local_workspaces/feature-a"
	assert_exists "$workspace/workspace.yml"
	assert_exists "$workspace/repo-a/.git"
	assert_exists "$workspace/repo-b/.git"
	assert_exists "$workspace/tech_doc"
	assert_not_exists "$workspace/tech_doc/.git"
	assert_contains "$workspace/workspace.yml" "branch_name: feature/a"
	assert_eq "feature/a" "$(git -C "$workspace/repo-a" branch --show-current)"

	printf 'keep\n' > "$workspace/repo-a/resume-local.txt"
	git -C "$root/repo-b" worktree remove "$workspace/repo-b"
	assert_not_exists "$workspace/repo-b"
	(
		cd "$workspace"
		mkws resume > "$TMP/mkws-resume.out"
	)
	assert_exists "$workspace/repo-a/resume-local.txt"
	assert_exists "$workspace/repo-b/.git"
	assert_eq "feature/a" "$(git -C "$workspace/repo-b" branch --show-current)"
	assert_contains "$TMP/mkws-resume.out" "restoring 1 missing workspace repo(s) from workspace.yml"
	rm "$workspace/repo-a/resume-local.txt"
	git -C "$root/repo-b" worktree remove "$workspace/repo-b"
	(
		cd "$root"
		mkws resume --name feature-a >/dev/null
	)
	assert_exists "$workspace/repo-b/.git"
	assert_eq "feature/a" "$(git -C "$workspace/repo-b" branch --show-current)"

	mkdir -p "$root/repo-empty"
	git init -q "$root/repo-empty"
	(
		cd "$workspace"
		EXPECT='could not detect base branch' expect_fail_contains mkws --add "$root/repo-empty"
	)
	assert_not_exists "$workspace/repo-empty"
	assert_not_contains "$workspace/workspace.yml" "name: repo-empty"

	(
		cd "$root"
		mkws --name remove-one --add \
			repo-a@feature/remove-a \
			repo-b@feature/remove-b \
			front-end/repo-nested@feature/remove-nested >/dev/null
	)
	remove_workspace="$root/local_workspaces/remove-one"
	(
		cd "$remove_workspace"
		EXPECT="'clean' requires one repository name or --all" expect_fail_contains mkws clean
		EXPECT="'remove' requires one repository name or --all" expect_fail_contains mkws remove
	)
	(
		cd "$remove_workspace/repo-a"
		EXPECT='cannot clean the current worktree' expect_fail_contains mkws clean repo-a
	)
	printf 'dirty\n' > "$remove_workspace/repo-a/dirty.txt"
	(
		cd "$remove_workspace"
		EXPECT='repo-a has uncommitted changes' expect_fail_contains mkws clean repo-a
		EXPECT='repo-a has uncommitted changes' expect_fail_contains mkws clean --all
	)
	assert_exists "$remove_workspace/repo-a/.git"
	assert_exists "$remove_workspace/repo-b/.git"
	assert_contains "$remove_workspace/workspace.yml" "name: repo-a"
	rm "$remove_workspace/repo-a/dirty.txt"
	python3 - "$ROOT/bin/mkws" "$remove_workspace" <<'PY'
import os
from pathlib import Path
import runpy
import sys

mkws = runpy.run_path(sys.argv[1])
workspace = Path(sys.argv[2])
cleanup_calls = []
real_popen = mkws["subprocess"].Popen

class Cleanup:
    pid = 123

def defer_cleanup(args, **kwargs):
    if args[0] != sys.executable:
        return real_popen(args, **kwargs)
    cleanup_calls.append((args, kwargs))
    return Cleanup()

mkws["subprocess"].Popen = defer_cleanup
os.chdir(workspace)
assert mkws["cmd_cleanup"]("repo-a", update_manifest=False) == 0
assert not (workspace / "repo-a").exists()
detached = list(workspace.glob(".mkws-cleanup-repo-a-*"))
assert len(detached) == 1
assert len(cleanup_calls) == 1
mkws["shutil"].rmtree(detached[0])
PY
	assert_not_exists "$remove_workspace/repo-a"
	assert_contains "$remove_workspace/workspace.yml" "name: repo-a"
	assert_exists "$remove_workspace/repo-b/.git"
	assert_contains "$remove_workspace/workspace.yml" "name: repo-b"
	(
		cd "$remove_workspace"
		mkws resume >/dev/null
		mkws remove repo-a >/dev/null
		mkws clean front-end/repo-nested >/dev/null
	)
	assert_not_exists "$remove_workspace/repo-a"
	assert_not_exists "$remove_workspace/front-end/repo-nested"
	assert_not_contains "$remove_workspace/workspace.yml" "name: repo-a"
	assert_contains "$remove_workspace/workspace.yml" "name: front-end/repo-nested"
	git -C "$root/repo-a" worktree list --porcelain > "$TMP/remove-worktrees.out"
	assert_not_contains "$TMP/remove-worktrees.out" "$remove_workspace/repo-a"
	(
		cd "$remove_workspace"
		mkws resume >/dev/null
		mkws remove --all >/dev/null
	)
	assert_not_exists "$remove_workspace/repo-b"
	assert_not_exists "$remove_workspace/front-end/repo-nested"
	assert_not_contains "$remove_workspace/workspace.yml" "name: repo-b"
	assert_not_contains "$remove_workspace/workspace.yml" "name: front-end/repo-nested"

	for spec in \
		"repo-base-a feature/base-a base-a.txt" \
		"repo-base-c feature/base-a base-c.txt" \
		"repo-base-d feature/base-d base-d.txt"
	do
		set -- $spec
		git -C "$root/$1" checkout -q -b "$2"
		printf 'base\n' > "$root/$1/$3"
		git -C "$root/$1" add "$3"
		git -C "$root/$1" commit -q -m "add base marker"
		git -C "$root/$1" checkout -q main
	done

	(
		cd "$root"
		mkws --name based-feature --branch feature/work \
			--add repo-base-a --base feature/base-a \
			--add repo-base-b \
			--add repo-base-c --base feature/base-a \
			--add repo-base-d --base feature/base-d >/dev/null
	)
	base_workspace="$root/local_workspaces/based-feature"
	assert_exists "$base_workspace/repo-base-a/base-a.txt"
	assert_not_exists "$base_workspace/repo-base-b/main-update.txt"
	assert_exists "$base_workspace/repo-base-c/base-c.txt"
	assert_exists "$base_workspace/repo-base-d/base-d.txt"

	printf 'updated base\n' > "$root/repo-base-a/base-a-update.txt"
	git -C "$root/repo-base-a" checkout -q feature/base-a
	git -C "$root/repo-base-a" add base-a-update.txt
	git -C "$root/repo-base-a" commit -q -m "update base a"
	printf 'updated main\n' > "$root/repo-base-b/main-update.txt"
	git -C "$root/repo-base-b" add main-update.txt
	git -C "$root/repo-base-b" commit -q -m "update main"
	(
		cd "$base_workspace"
		mkws sync > "$TMP/mkws-sync-parallel.out"
	)
	assert_contains "$TMP/mkws-sync-parallel.out" "repo(s) in parallel"
	assert_ordered "$TMP/mkws-sync-parallel.out" \
		"=== repo-base-a ===" \
		"=== repo-base-b ===" \
		"=== repo-base-c ===" \
		"=== repo-base-d ===" \
		"=== summary ==="
	assert_exists "$base_workspace/repo-base-a/base-a-update.txt"
	assert_exists "$base_workspace/repo-base-b/main-update.txt"
	assert_not_exists "$base_workspace/repo-base-c/base-a-update.txt"

	if (
		cd "$base_workspace"
		mkws checkout --base > "$TMP/mkws-checkout-base.out" 2>&1
	); then
		printf 'expected partial base checkout failure\n' >&2
		exit 1
	fi
	assert_eq "feature/work" "$(git -C "$base_workspace/repo-base-a" branch --show-current)"
	assert_eq "feature/work" "$(git -C "$base_workspace/repo-base-b" branch --show-current)"
	assert_eq "feature/base-a" "$(git -C "$base_workspace/repo-base-c" branch --show-current)"
	assert_eq "feature/base-d" "$(git -C "$base_workspace/repo-base-d" branch --show-current)"
	assert_contains "$TMP/mkws-checkout-base.out" "repo-base-a"
	assert_contains "$TMP/mkws-checkout-base.out" "repo-base-b"

	(
		cd "$base_workspace/repo-base-c"
		mkws checkout >/dev/null
	)
	for repo in repo-base-a repo-base-b repo-base-c repo-base-d; do
		assert_eq "feature/work" "$(git -C "$base_workspace/$repo" branch --show-current)"
		git -C "$root/$repo" branch feature/shared-view main
	done
	(
		cd "$base_workspace"
		mkws checkout feature/shared-view >/dev/null
	)
	for repo in repo-base-a repo-base-b repo-base-c repo-base-d; do
		assert_eq "feature/shared-view" "$(git -C "$base_workspace/$repo" branch --show-current)"
	done
	(
		cd "$base_workspace"
		mkws checkout >/dev/null
	)
	printf 'feature only\n' > "$base_workspace/repo-base-a/feature-only.txt"
	git -C "$base_workspace/repo-base-a" add feature-only.txt
	git -C "$base_workspace/repo-base-a" commit -q -m "add feature-only marker"
	printf 'feature only\n' > "$base_workspace/repo-base-b/feature-only.txt"
	git -C "$base_workspace/repo-base-b" add feature-only.txt
	git -C "$base_workspace/repo-base-b" commit -q -m "add feature-only marker"
	python3 - "$base_workspace/workspace.yml" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
branches = {
    "repo-base-a": "feature/from-configured-base",
    "repo-base-b": "feature/from-default-base",
}
repo = ""
lines = []
for line in path.read_text().splitlines():
    if line.startswith("  - name:"):
        repo = line.split(":", 1)[1].strip()
    elif line.startswith("    branch_name:") and repo in branches:
        line = f"    branch_name: {branches[repo]}"
    lines.append(line)
path.write_text("\n".join(lines) + "\n")
PY
	(
		cd "$base_workspace"
		mkws checkout > "$TMP/mkws-checkout-create.out"
	)
	assert_eq "feature/from-configured-base" "$(git -C "$base_workspace/repo-base-a" branch --show-current)"
	assert_eq "feature/from-default-base" "$(git -C "$base_workspace/repo-base-b" branch --show-current)"
	assert_not_exists "$base_workspace/repo-base-a/feature-only.txt"
	assert_not_exists "$base_workspace/repo-base-b/feature-only.txt"
	assert_contains "$TMP/mkws-checkout-create.out" "creating new branch feature/from-configured-base from feature/base-a"
	assert_contains "$TMP/mkws-checkout-create.out" "creating new branch feature/from-default-base from main"
	(
		cd "$base_workspace"
		mkws checkout feature/work >/dev/null
	)

	git -C "$root/repo-base-b" checkout -q -b feature/base-b
	printf 'updated explicit base\n' > "$root/repo-base-b/base-b-update.txt"
	git -C "$root/repo-base-b" add base-b-update.txt
	git -C "$root/repo-base-b" commit -q -m "update explicit base"
	git -C "$root/repo-base-b" checkout -q main
	(
		cd "$base_workspace"
		mkws --add ../../repo-base-b --base feature/base-b >/dev/null
		mkws sync repo-base-b >/dev/null
	)
	assert_exists "$base_workspace/repo-base-b/base-b-update.txt"

	(
		cd "$root"
		EXPECT='must immediately follow an --add group' expect_fail_contains \
			mkws --name invalid-base --base feature/base-a
	)

	(
		cd "$workspace"
		mkws --add ../../repo-c --branch feature/c >/dev/null
	)
	assert_exists "$workspace/repo-c/.git"
	assert_contains "$workspace/workspace.yml" "name: repo-c"
	assert_contains "$workspace/workspace.yml" "branch_name: feature/c"
	assert_eq "feature/c" "$(git -C "$workspace/repo-c" branch --show-current)"
	assert_eq "feature/a" "$(python3 - "$workspace/workspace.yml" <<'PY'
from pathlib import Path
for line in Path(__import__("sys").argv[1]).read_text().splitlines():
    if line.startswith("branch_name:"):
        print(line.split(":", 1)[1].strip())
        break
PY
)"

	for repo in repo-a repo-b repo-c; do
		printf 'modified\n' > "$workspace/$repo/README.md"
	done
	(
		cd "$workspace/repo-a"
		mkws run 'git checkout -- .' > "$TMP/mkws-run.out"
	)
	for repo in repo-a repo-b repo-c; do
		assert_eq "content" "$(cat "$workspace/$repo/README.md")"
		assert_eq "" "$(git -C "$workspace/$repo" status --porcelain)"
	done
	assert_contains "$TMP/mkws-run.out" "succeeded: 3"
	(
		cd "$workspace"
		mkws run 'printf generated > run-output.txt' >/dev/null
	)
	for repo in repo-a repo-b repo-c; do
		assert_eq "generated" "$(cat "$workspace/$repo/run-output.txt")"
	done
	(
		cd "$workspace"
		mkws run 'rm run-output.txt' >/dev/null
	)

	mkdir -p "$workspace/skills/shared-skill"
	cat > "$workspace/skills/shared-skill/SKILL.md" <<EOF
---
name: shared-skill
description: Shared fixture skill.
---

# Shared fixture skill
EOF
	(
		cd "$workspace"
		mkws skill-sync >/dev/null
	)
	for repo in repo-a repo-b; do
		assert_exists "$workspace/$repo/.agent/skills/shared-skill/SKILL.md"
		assert_exists "$workspace/$repo/.claude/skills/shared-skill/SKILL.md"
		assert_exists "$workspace/$repo/.cursor/skills/shared-skill/SKILL.md"
	done

	mkdir -p "$workspace/skills/repo-only-skill" "$workspace/repo-a/internal"
	cat > "$workspace/skills/repo-only-skill/SKILL.md" <<EOF
---
name: repo-only-skill
description: Repo-scoped fixture skill.
---

# Repo-scoped fixture skill
EOF
	(
		cd "$workspace/repo-a/internal"
		mkws skill-sync >/dev/null
	)
	assert_exists "$workspace/repo-a/.agent/skills/repo-only-skill/SKILL.md"
	assert_not_exists "$workspace/repo-b/.agent/skills/repo-only-skill/SKILL.md"

	(
		cd "$root"
		mkws --name design-only >/dev/null
	)
	empty_workspace="$root/local_workspaces/design-only"
	assert_exists "$empty_workspace/workspace.yml"
	assert_exists "$empty_workspace/tech_doc"
	assert_not_exists "$empty_workspace/tech_doc/.git"

	(
		cd "$root"
		mkws --name nested-feature --branch feature/nested \
			--add front-end/repo-nested clients/repo-nested >/dev/null
	)
	nested_workspace="$root/local_workspaces/nested-feature"
	nested_worktree="$nested_workspace/front-end/repo-nested"
	nested_worktree_same_leaf="$nested_workspace/clients/repo-nested"
	assert_exists "$nested_worktree/.git"
	assert_exists "$nested_worktree_same_leaf/.git"
	assert_contains "$nested_workspace/workspace.yml" "name: front-end/repo-nested"
	assert_contains "$nested_workspace/workspace.yml" "name: clients/repo-nested"
	assert_eq "feature/nested" "$(git -C "$nested_worktree" branch --show-current)"
	mkdir -p "$nested_workspace/skills/nested-skill" "$nested_worktree/internal"
	cat > "$nested_workspace/skills/nested-skill/SKILL.md" <<EOF
---
name: nested-skill
description: Nested fixture skill.
---

# Nested fixture skill
EOF
	(
		cd "$nested_worktree/internal"
		mkws skill-sync >/dev/null
		mkws run 'printf nested > nested-output.txt' >/dev/null
		mkws checkout >/dev/null
	)
	assert_exists "$nested_worktree/.agent/skills/nested-skill/SKILL.md"
	assert_eq "nested" "$(cat "$nested_worktree/nested-output.txt")"
	assert_eq "nested" "$(cat "$nested_worktree_same_leaf/nested-output.txt")"
	rm "$nested_worktree/nested-output.txt"
	rm "$nested_worktree_same_leaf/nested-output.txt"
	git -C "$root/front-end/repo-nested" worktree remove --force "$nested_worktree"
	(
		cd "$nested_workspace"
		mkws resume >/dev/null
	)
	assert_exists "$nested_worktree/.git"
	(
		cd "$root/front-end/repo-nested"
		mkws merge nested-feature >/dev/null
	)
	(
		cd "$nested_workspace"
		mkws clean --all >/dev/null
	)
	assert_not_exists "$nested_worktree"
	assert_not_exists "$nested_worktree_same_leaf"
	assert_not_exists "$nested_workspace/front-end"
	assert_not_exists "$nested_workspace/clients"
	assert_exists "$root/front-end/repo-nested/.git"
	assert_exists "$root/clients/repo-nested/.git"
	assert_contains "$nested_workspace/workspace.yml" "name: front-end/repo-nested"
	assert_contains "$nested_workspace/workspace.yml" "name: clients/repo-nested"

	(
		cd "$root"
		mkws --name feature-a --link design-doc https://example.com/design >/dev/null
		mkws open --name feature-a > "$TMP/mkws-open.out"
	)
	assert_contains "$TMP/mkws-open.out" "design-doc"
	assert_contains "$TMP/mkws-open.out" "https://example.com/design"

	for repo in repo-a repo-b repo-c; do
		rm -rf "$workspace/$repo/.agent" "$workspace/$repo/.claude" "$workspace/$repo/.cursor"
	done
	(
		cd "$workspace"
		mkws clean --all >/dev/null
	)
	assert_not_exists "$workspace/repo-a"
	assert_not_exists "$workspace/repo-b"
	assert_not_exists "$workspace/repo-c"
	assert_exists "$workspace/tech_doc"
	assert_not_exists "$workspace/tech_doc/.git"
	assert_contains "$workspace/workspace.yml" "branch_name: feature/a"
	assert_contains "$workspace/workspace.yml" "name: repo-a"
	assert_contains "$workspace/workspace.yml" "name: repo-b"
	assert_contains "$workspace/workspace.yml" "name: repo-c"
	assert_exists "$root/repo-a/.git"
	assert_exists "$root/repo-b/.git"

	sync_root="$TMP/mkws-sync-root"
	sync_source="$TMP/mkws-sync-source"
	sync_remote="$TMP/mkws-sync-remote.git"
	mkdir -p "$sync_root"
	init_repo "$sync_source"
	git clone -q --bare "$sync_source" "$sync_remote"
	git clone -q "$sync_remote" "$sync_root/repo-sync"
	git -C "$sync_root/repo-sync" config user.name "Example User"
	git -C "$sync_root/repo-sync" config user.email "user@example.com"

	(
		cd "$sync_root"
		mkws --name feature-sync --branch feature/sync --add repo-sync >/dev/null
	)
	sync_workspace="$sync_root/local_workspaces/feature-sync"
	if git -C "$sync_workspace/repo-sync" rev-parse --abbrev-ref '@{upstream}' >/dev/null 2>&1; then
		printf 'new workspace branch unexpectedly inherited a base upstream\n' >&2
		exit 1
	fi
	printf 'local sync\n' > "$sync_workspace/repo-sync/sync.txt"
	git -C "$sync_workspace/repo-sync" add sync.txt
	git -C "$sync_workspace/repo-sync" commit -q -m "local sync"
	(
		cd "$sync_workspace"
		mkws sync repo-sync >/dev/null
	)
	assert_remote_branch_not_exists "$sync_root/repo-sync" "feature/sync"
	(
		cd "$sync_workspace"
		mkws sync --push repo-sync >/dev/null
	)
	assert_remote_branch_exists "$sync_root/repo-sync" "feature/sync"
	assert_eq "origin/feature/sync" "$(git -C "$sync_workspace/repo-sync" rev-parse --abbrev-ref '@{upstream}')"

	branch_pull_seed="$TMP/mkws-branch-pull-seed"
	branch_pull_remote="$TMP/mkws-branch-pull-remote.git"
	branch_pull_root="$TMP/mkws-branch-pull-root"
	branch_pull_updater="$TMP/mkws-branch-pull-updater"
	init_repo "$branch_pull_seed"
	git clone -q --bare "$branch_pull_seed" "$branch_pull_remote"
	mkdir -p "$branch_pull_root"
	git clone -q "$branch_pull_remote" "$branch_pull_root/repo-branch-pull"
	git -C "$branch_pull_root/repo-branch-pull" config user.name "Example User"
	git -C "$branch_pull_root/repo-branch-pull" config user.email "user@example.com"
	git -C "$branch_pull_root/repo-branch-pull" switch -q -c feature/pull --track origin/main
	printf 'local feature\n' > "$branch_pull_root/repo-branch-pull/local-feature.txt"
	git -C "$branch_pull_root/repo-branch-pull" add local-feature.txt
	git -C "$branch_pull_root/repo-branch-pull" commit -q -m "local feature"
	(
		cd "$branch_pull_root"
		mkws push repo-branch-pull >/dev/null
	)
	assert_eq "origin/feature/pull" "$(git -C "$branch_pull_root/repo-branch-pull" rev-parse --abbrev-ref '@{upstream}')"

	# Recreate the legacy bad state to verify pull repairs existing workspaces.
	git -C "$branch_pull_root/repo-branch-pull" branch --set-upstream-to origin/main feature/pull >/dev/null
	git clone -q "$branch_pull_remote" "$branch_pull_updater"
	git -C "$branch_pull_updater" config user.name "Example User"
	git -C "$branch_pull_updater" config user.email "user@example.com"
	git -C "$branch_pull_updater" switch -q feature/pull
	printf 'remote feature update\n' > "$branch_pull_updater/remote-feature.txt"
	git -C "$branch_pull_updater" add remote-feature.txt
	git -C "$branch_pull_updater" commit -q -m "remote feature update"
	git -C "$branch_pull_updater" push -q origin feature/pull
	(
		cd "$branch_pull_root"
		mkws pull repo-branch-pull > "$TMP/mkws-branch-pull.out"
	)
	assert_exists "$branch_pull_root/repo-branch-pull/remote-feature.txt"
	assert_eq "origin/feature/pull" "$(git -C "$branch_pull_root/repo-branch-pull" rev-parse --abbrev-ref '@{upstream}')"
	assert_contains "$TMP/mkws-branch-pull.out" "git pull --ff-only origin"

	pull_seed="$TMP/mkws-pull-seed"
	pull_remote="$TMP/mkws-pull-remote.git"
	pull_updater="$TMP/mkws-pull-updater"
	pull_root="$TMP/mkws-pull-root"
	init_repo "$pull_seed"
	git clone -q --bare "$pull_seed" "$pull_remote"
	mkdir -p "$pull_root/_external"
	git clone -q "$pull_remote" "$pull_root/repo-pull"
	git clone -q "$pull_remote" "$pull_root/_external/external-pull"
	git clone -q "$pull_remote" "$pull_updater"
	git -C "$pull_updater" config user.name "Example User"
	git -C "$pull_updater" config user.email "user@example.com"
	printf 'remote update\n' > "$pull_updater/remote.txt"
	git -C "$pull_updater" add remote.txt
	git -C "$pull_updater" commit -q -m "remote update"
	git -C "$pull_updater" push -q origin main
	(
		cd "$pull_root"
		mkws pull > "$TMP/mkws-pull.out"
	)
	assert_exists "$pull_root/repo-pull/remote.txt"
	assert_exists "$pull_root/_external/external-pull/remote.txt"
	assert_contains "$TMP/mkws-pull.out" "pulling 2 repo(s) in parallel (1 regular, 1 external)"
	assert_contains "$TMP/mkws-pull.out" "_external/external-pull"
	assert_contains "$TMP/mkws-pull.out" "external: pulled 1, skipped: 0, failed: 0"
	(
		cd "$pull_root"
		mkws run 'printf generated > run-output.txt' > "$TMP/mkws-root-run.out"
	)
	assert_eq "generated" "$(cat "$pull_root/repo-pull/run-output.txt")"
	assert_eq "generated" "$(cat "$pull_root/_external/external-pull/run-output.txt")"
	assert_contains "$TMP/mkws-root-run.out" "succeeded: 2"

	pass "mkws"
}

test_mkws_remote_default_base() {
	root="$TMP/mkws-default-root"
	seed="$TMP/mkws-default-seed"
	remote="$TMP/mkws-default-remote.git"
	mkdir -p "$root"
	init_repo "$seed"
	git -C "$seed" checkout -q -b develop
	printf 'develop\n' > "$seed/develop.txt"
	git -C "$seed" add develop.txt
	git -C "$seed" commit -q -m "add develop marker"
	git clone -q --bare "$seed" "$remote"
	git -C "$remote" symbolic-ref HEAD refs/heads/develop
	git clone -q "$remote" "$root/repo-default"
	assert_eq "develop" "$(git -C "$root/repo-default" branch --show-current)"
	git -C "$root/repo-default" rev-parse --verify -q origin/main >/dev/null

	(
		cd "$root"
		mkws --name default-base --branch feature/default --add repo-default >/dev/null
	)
	workspace="$root/local_workspaces/default-base"
	assert_eq "feature/default" "$(git -C "$workspace/repo-default" branch --show-current)"
	assert_exists "$workspace/repo-default/develop.txt"
	pass "mkws remote default base"
}

test_meta_hub() {
	root="$TMP/meta-hub-root"
	mkdir -p "$root/station-a" "$root/station-b"
	root=$(cd "$root" && pwd -P)
	init_repo "$root/station-a/repo-a"
	init_repo "$root/station-a/_external/example-context"
	init_repo "$root/station-b/repo-b"
	add_origin_remote "$root/station-a/repo-a" "$TMP/repo-a.git"
	add_origin_remote "$root/station-a/_external/example-context" "$TMP/example-context.git"
	add_origin_remote "$root/station-b/repo-b" "$TMP/repo-b.git"
	init_repo "$root/station-a/group-a/repo-a"
	init_repo "$root/station-a/group-b/repo-a"
	add_origin_remote "$root/station-a/group-a/repo-a" "$TMP/group-a-repo-a.git"
	add_origin_remote "$root/station-a/group-b/repo-a" "$TMP/group-b-repo-a.git"
	git -C "$root/station-a/repo-a" worktree add -q --detach "$root/station-a/group-a/linked-repo" main
	init_repo "$root/station-a/group-a/deeper/ignored-deep"
	init_repo "$root/station-a/.hidden/ignored-hidden"
	init_repo "$root/station-a/repo-a/ignored-nested"
	git config --global user.name "Example User"
	git config --global user.email "user@example.com"

	(
		cd "$root/station-a"
		mkws --name feature-a --branch feature/a --add repo-a >/dev/null
	)
	(
		cd "$root/station-b"
		mkws --name feature-b --branch feature/b --add repo-b >/dev/null
	)
	printf 'design notes\n' > "$root/station-a/local_workspaces/feature-a/tech_doc/notes.md"
	printf 'workspace test notes\n' > "$root/station-a/local_workspaces/feature-a/testing.md"
	printf 'private workspace notes\n' > "$root/station-a/local_workspaces/feature-a/.private.md"
	mkdir -p "$root/station-a/local_workspaces/feature-a/tech_doc/.drafts"
	printf 'draft\n' > "$root/station-a/local_workspaces/feature-a/tech_doc/.drafts/note.md"
	git init -q "$root/station-a/local_workspaces/feature-a/tech_doc"
	mkdir -p "$HOME/.skills-hub" "$HOME/.cmds-hub" "$HOME/.local/share/tmux/resurrect"
	printf 'plugin-base\n' > "$HOME/.skills-hub/execute_plugins"
	printf 'cmd-base\n' > "$HOME/.cmds-hub/cmd_history"
	printf 'pane\tbase-session\n' > "$HOME/.local/share/tmux/resurrect/tmux_resurrect_example.txt"
	ln -sf tmux_resurrect_example.txt "$HOME/.local/share/tmux/resurrect/last"

	meta_seed="$TMP/meta-hub-seed"
	meta_remote="$TMP/metadata.git"
	init_repo "$meta_seed"
	git clone -q --bare "$meta_seed" "$meta_remote"

	meta_hub -f "$root" -r "$meta_remote" >/dev/null
	info_yml="$HOME/.meta-hub/info.yml"
	clone="$HOME/.meta-hub/metadata"
	assert_exists "$info_yml"
	assert_not_exists "$HOME/.meta-hub/registry.yml"
	assert_exists "$clone/.git"
	assert_contains "$info_yml" "version: v3"
	assert_contains "$info_yml" "path: \"$root\""
	assert_contains "$info_yml" "clone: \"$clone\""
	assert_not_contains "$info_yml" "remote:"

	mkdir -p "$TMP/outside-station"
	EXPECT='not under a registered root' expect_fail_contains meta_hub index -p "$TMP/outside-station"

	meta_hub index -p "$root/station-a" > "$TMP/meta-index-a.out"
	assert_contains "$TMP/meta-index-a.out" "=== workstation index ==="
	assert_contains "$TMP/meta-index-a.out" "repo-a"
	assert_contains "$TMP/meta-index-a.out" "=== external index ==="
	assert_contains "$TMP/meta-index-a.out" "_external/example-context"
	assert_contains "$clone/station-a/workstation.yml" 'path: "group-a/repo-a"'
	assert_contains "$clone/station-a/workstation.yml" 'path: "group-b/repo-a"'
	assert_contains "$clone/station-a/workstation.yml" 'path: "group-a/linked-repo"'
	assert_not_contains "$clone/station-a/workstation.yml" "ignored-"
	assert_not_contains "$clone/station-a/workstation.yml" "local_workspaces/"
	assert_contains "$TMP/meta-index-a.out" "=== summary ==="
	assert_contains "$TMP/meta-index-a.out" "workstation.yml: station-a/workstation.yml"
	assert_contains "$TMP/meta-index-a.out" "workspace file: station-a/local_workspaces/feature-a/workspace.yml"
	meta_hub index -p "$root/station-b" > "$TMP/meta-index-b.out"
	init_repo "$root/station-b/repo-b2"
	add_origin_remote "$root/station-b/repo-b2" "$TMP/repo-b2.git"
	init_repo "$root/station-b/group-c/repo-c"
	add_origin_remote "$root/station-b/group-c/repo-c" "$TMP/group-c-repo-c.git"
	meta_hub index > "$TMP/meta-index-all.out"
	assert_contains "$TMP/meta-index-all.out" "repo-b: already indexed"
	assert_contains "$TMP/meta-index-all.out" "repo-b2"
	assert_contains "$TMP/meta-index-all.out" "=== summary ==="
	assert_contains "$TMP/meta-index-all.out" "workspace file: station-b/local_workspaces/feature-b/workspace.yml"
	assert_exists "$clone/registry.yml"
	assert_not_exists "$clone/workstations.yml"
	assert_not_exists "$root/workstations.yml"
	assert_not_exists "$root/station-a/workstation.yml"
	assert_not_exists "$root/station-b/workstation.yml"
	assert_contains "$clone/registry.yml" "station-a/workstation.yml"
	assert_contains "$clone/registry.yml" "station-b/workstation.yml"
	assert_exists "$clone/station-a/workstation.yml"
	assert_exists "$clone/station-b/workstation.yml"
	assert_exists "$clone/station-a/local_workspaces/feature-a/workspace.yml"
	assert_exists "$clone/station-a/local_workspaces/feature-a/tech_doc/notes.md"
	assert_exists "$clone/station-a/local_workspaces/feature-a/testing.md"
	assert_not_exists "$clone/station-a/local_workspaces/feature-a/tech_doc/.git"
	assert_not_exists "$clone/station-a/local_workspaces/feature-a/.private.md"
	assert_not_exists "$clone/station-a/local_workspaces/feature-a/tech_doc/.drafts"
	assert_exists "$root/station-a/local_workspaces/feature-a/tech_doc/.git"
	assert_exists "$clone/station-b/local_workspaces/feature-b/workspace.yml"
	assert_exists "$clone/.skills-hub/execute_plugins"
	assert_exists "$clone/.cmds-hub/cmd_history"
	assert_not_exists "$clone/.local/share/tmux/resurrect/last"
	assert_not_exists "$clone/station-a/local_workspaces/feature-a/repo-a/README.md"
	assert_contains "$clone/station-a/workstation.yml" "name: \"repo-a\""
	assert_contains "$clone/station-a/workstation.yml" "path: \"_external/example-context\""
	assert_contains "$clone/station-b/workstation.yml" "name: \"repo-b2\""
	assert_contains "$clone/station-a/workstation.yml" 'path: "repo-a"'
	assert_contains "$clone/station-a/workstation.yml" 'path: "group-a/repo-a"'
	assert_contains "$clone/station-a/workstation.yml" 'path: "group-b/repo-a"'
	assert_contains "$clone/station-b/workstation.yml" 'path: "group-c/repo-c"'
	assert_not_exists "$clone/station-a/group-a/repo-a/README.md"
	assert_contains "$clone/.skills-hub/execute_plugins" "plugin-base"
	assert_contains "$clone/.cmds-hub/cmd_history" "cmd-base"
	assert_contains "$HOME/.local/share/tmux/resurrect/last" "base-session"

	cat > "$clone/workstations.yml" <<EOF
version: v1
name: "legacy"
workstations: []
EOF
	git -C "$clone" add workstations.yml
	git -C "$clone" commit -q -m "legacy workstations"
	meta_hub index -p "$root/station-a" >/dev/null
	assert_not_exists "$clone/workstations.yml"

	mkdir -p "$root/station-c"
	init_repo "$root/station-c/repo-c"
	add_origin_remote "$root/station-c/repo-c" "$TMP/repo-c.git"
	(
		cd "$root/station-c"
		mkws --name feature-c --branch feature/c --add repo-c >/dev/null
	)
	assert_not_exists "$clone/station-c/workstation.yml"
	assert_not_contains "$clone/registry.yml" "station-c/workstation.yml"
	meta_hub index -p "$root/station-c" >/dev/null
	assert_contains "$clone/registry.yml" "station-c/workstation.yml"
	assert_exists "$clone/station-c/local_workspaces/feature-c/workspace.yml"

	for mode in project p repo r; do
		EXPECT="unknown argument: $mode" expect_fail_contains meta_hub "$mode"
	done

	EXPECT='unknown argument: sync_tech_doc' expect_fail_contains meta_hub sync_tech_doc
	assert_contains "$root/station-a/local_workspaces/feature-a/tech_doc/notes.md" "design notes"

	msg=$(git -C "$clone" log -1 --format=%s)
	case "$msg" in
		sync\ from\ *@*) ;;
		*)
			printf 'unexpected meta-hub commit message: %s\n' "$msg" >&2
			exit 1
			;;
	esac

	meta_hub push >/dev/null
	restore_home="$TMP/meta-hub-restore-home"
	restore_root="$TMP/meta-hub-restore-root"
	mkdir -p \
		"$restore_home/.skills-hub" \
		"$restore_home/.cmds-hub" \
		"$restore_root/station-a/local_workspaces/feature-a"
	printf 'plugin-local\n' > "$restore_home/.skills-hub/execute_plugins"
	printf 'cmd-local\n' > "$restore_home/.cmds-hub/cmd_history"
	cat > "$restore_root/station-a/local_workspaces/feature-a/workspace.yml" <<EOF
version: v2
name: feature-a
branch_name: stale-local-branch
links:
  - name: local-link
    link: https://example.com/local
repos:
  - name: repo-local
    branch_name: feature/local
EOF
	HOME="$restore_home" meta_hub -f "$restore_root" -r "$meta_remote" >/dev/null
	mkdir -p "$restore_root/station-a/local_workspaces/feature-a/tech_doc"
	printf 'stale\n' > "$restore_root/station-a/local_workspaces/feature-a/tech_doc/stale.md"
	printf 'stale local copy\n' > "$restore_root/station-a/local_workspaces/feature-a/testing.md"
	git init -q "$restore_root/station-a/local_workspaces/feature-a/tech_doc"
	printf 'local only\n' > "$restore_root/station-a/local_workspaces/feature-a/local-only.md"
	printf 'keep private\n' > "$restore_root/station-a/local_workspaces/feature-a/.private.md"
	mkdir -p "$restore_root/station-a/local_workspaces/feature-a/tech_doc/.drafts"
	printf 'keep draft\n' > "$restore_root/station-a/local_workspaces/feature-a/tech_doc/.drafts/note.md"
	init_repo "$restore_root/station-a/local_workspaces/feature-a/repo-local"
	HOME="$restore_home" meta_hub pull > "$TMP/meta-pull-restore.out"
	assert_exists "$restore_root/station-a/repo-a/.git"
	assert_exists "$restore_root/station-a/_external/example-context/.git"
	assert_exists "$restore_root/station-b/repo-b/.git"
	assert_exists "$restore_root/station-a/group-a/repo-a/.git"
	assert_exists "$restore_root/station-a/group-b/repo-a/.git"
	assert_exists "$restore_root/station-a/group-a/linked-repo/.git"
	assert_exists "$restore_root/station-b/group-c/repo-c/.git"
	assert_eq "$TMP/group-a-repo-a.git" "$(git -C "$restore_root/station-a/group-a/repo-a" remote get-url origin)"
	assert_eq "$TMP/group-b-repo-a.git" "$(git -C "$restore_root/station-a/group-b/repo-a" remote get-url origin)"
	assert_not_exists "$restore_root/station-a/workstation.yml"
	assert_not_exists "$restore_root/station-b/workstation.yml"
	assert_exists "$restore_root/station-a/local_workspaces/feature-a"
	assert_exists "$restore_root/station-a/local_workspaces/feature-a/workspace.yml"
	assert_exists "$restore_root/station-b/local_workspaces/feature-b/workspace.yml"
	assert_contains "$restore_root/station-a/local_workspaces/feature-a/workspace.yml" "branch_name: feature/a"
	assert_contains "$restore_root/station-a/local_workspaces/feature-a/workspace.yml" "name: repo-a"
	assert_not_contains "$restore_root/station-a/local_workspaces/feature-a/workspace.yml" "name: repo-local"
	assert_not_contains "$restore_root/station-a/local_workspaces/feature-a/workspace.yml" "name: local-link"
	assert_contains "$TMP/meta-pull-restore.out" "=== workspace files ==="
	assert_contains "$TMP/meta-pull-restore.out" "[1/"
	assert_contains "$TMP/meta-pull-restore.out" "cloning:"
	assert_contains "$TMP/meta-pull-restore.out" "_external/example-context"
	assert_contains "$TMP/meta-pull-restore.out" "=== home histories ==="
	assert_exists "$restore_root/station-a/local_workspaces/feature-a/tech_doc/.git"
	assert_exists "$restore_root/station-a/local_workspaces/feature-a/tech_doc/notes.md"
	assert_contains "$restore_root/station-a/local_workspaces/feature-a/testing.md" "workspace test notes"
	assert_not_contains "$restore_root/station-a/local_workspaces/feature-a/testing.md" "stale local copy"
	assert_contains "$restore_root/station-a/local_workspaces/feature-a/tech_doc/stale.md" "stale"
	assert_contains "$restore_root/station-a/local_workspaces/feature-a/local-only.md" "local only"
	assert_exists "$restore_root/station-a/local_workspaces/feature-a/.private.md"
	assert_exists "$restore_root/station-a/local_workspaces/feature-a/tech_doc/.drafts/note.md"
	assert_exists "$restore_root/station-a/local_workspaces/feature-a/repo-local/.git"
	assert_exists "$restore_root/station-a/local_workspaces/feature-a/repo-local/README.md"
	assert_contains "$restore_home/.skills-hub/execute_plugins" "plugin-base"
	assert_contains "$restore_home/.skills-hub/execute_plugins" "plugin-local"
	assert_contains "$restore_home/.cmds-hub/cmd_history" "cmd-base"
	assert_contains "$restore_home/.cmds-hub/cmd_history" "cmd-local"

	HOME="$restore_home" meta_hub sync >"$TMP/meta-hub-sync-alias.out"
	assert_contains "$TMP/meta-hub-sync-alias.out" "deprecated; use"

	other="$TMP/meta-hub-other"
	git clone -q "$meta_remote" "$other"
	git -C "$other" config user.name "Example User"
	git -C "$other" config user.email "user@example.com"
	cat >> "$other/registry.yml" <<EOF
  - name: "station-remote"
    root: "station-remote"
    manifest: "station-remote/workstation.yml"
EOF
	git -C "$other" add registry.yml
	git -C "$other" commit -q -m "remote metadata"
	git -C "$other" push -q origin main

	cat >> "$clone/registry.yml" <<EOF
  - name: "station-local"
    root: "station-local"
    manifest: "station-local/workstation.yml"
EOF
	git -C "$clone" add registry.yml
	git -C "$clone" commit -q -m "local metadata"

	meta_hub index > "$TMP/meta-hub-registry-conflict.out"
	assert_contains "$TMP/meta-hub-registry-conflict.out" "resolved metadata conflict: registry.yml"
	assert_contains "$clone/registry.yml" "station-local/workstation.yml"
	assert_contains "$clone/registry.yml" "station-remote/workstation.yml"
	assert_not_contains "$clone/registry.yml" "<<<<<<<"

	meta_hub push >/dev/null
	git -C "$other" pull -q --ff-only
	printf 'plugin-remote\n' >> "$other/.skills-hub/execute_plugins"
	printf 'cmd-remote\n' >> "$other/.cmds-hub/cmd_history"
	git -C "$other" add .skills-hub/execute_plugins .cmds-hub/cmd_history
	git -C "$other" commit -q -m "remote extra metadata"
	git -C "$other" push -q origin main

	printf 'plugin-local\n' >> "$clone/.skills-hub/execute_plugins"
	printf 'cmd-local\n' >> "$clone/.cmds-hub/cmd_history"
	git -C "$clone" add .skills-hub/execute_plugins .cmds-hub/cmd_history
	git -C "$clone" commit -q -m "local extra metadata"

	meta_hub pull >/dev/null
	assert_contains "$clone/.skills-hub/execute_plugins" "plugin-local"
	assert_contains "$clone/.skills-hub/execute_plugins" "plugin-remote"
	assert_contains "$clone/.cmds-hub/cmd_history" "cmd-local"
	assert_contains "$clone/.cmds-hub/cmd_history" "cmd-remote"
	assert_not_contains "$clone/.skills-hub/execute_plugins" "<<<<<<<"
	assert_not_contains "$clone/.cmds-hub/cmd_history" "<<<<<<<"

	empty_root="$TMP/meta-hub-empty-root"
	mkdir -p "$empty_root/station-b"
	empty_root=$(cd "$empty_root" && pwd -P)
	init_repo "$empty_root/station-b/repo-b"
	empty_remote="$TMP/empty-metadata.git"
	git init -q --bare "$empty_remote"

	meta_hub -f "$empty_root" -r "$empty_remote" >/dev/null
	meta_hub index -p "$empty_root/station-b" >/dev/null
	git -C "$HOME/.meta-hub/empty-metadata" config push.default matching
	meta_hub push >/dev/null
	if ! git -C "$empty_remote" show-ref --verify --quiet refs/heads/main &&
		! git -C "$empty_remote" show-ref --verify --quiet refs/heads/master; then
		printf 'expected meta-hub push to create main or master in empty remote\n' >&2
		exit 1
	fi

	rm -rf "$HOME/.meta-hub" "$HOME/.meta-sync"
	old_root="$TMP/meta-hub-old-root"
	mkdir -p "$old_root/station-old"
	old_root=$(cd "$old_root" && pwd -P)
	init_repo "$old_root/station-old/repo-old"
	cat > "$old_root/station-old/workstation.yml" <<EOF
version: v1
name: "station-old"
repos:
EOF
	old_remote="$TMP/old-metadata.git"
	old_clone="$HOME/.meta-hub/old-metadata"
	mkdir -p "$HOME/.meta-hub"
	git init -q --bare "$old_remote"
	git clone -q "$old_remote" "$old_clone"
	git -C "$old_clone" config user.name "Example User"
	git -C "$old_clone" config user.email "user@example.com"
	cat > "$HOME/.meta-hub/registry.yml" <<EOF
version: v2
remotes:
  - remote: "$old_remote"
    clone: "$old_clone"
    roots:
      - path: "$old_root"
EOF
	meta_hub pull >/dev/null
	assert_exists "$HOME/.meta-hub/info.yml"
	assert_not_exists "$HOME/.meta-hub/registry.yml"
	assert_contains "$HOME/.meta-hub/info.yml" "clone: \"$old_clone\""
	assert_not_contains "$HOME/.meta-hub/info.yml" "remote:"

	rm -rf "$HOME/.meta-hub" "$HOME/.meta-sync"
	legacy_root="$TMP/meta-hub-legacy-root"
	mkdir -p "$legacy_root/station-c"
	legacy_root=$(cd "$legacy_root" && pwd -P)
	init_repo "$legacy_root/station-c/repo-c"
	cat > "$legacy_root/station-c/workstation.yml" <<EOF
version: v1
name: "station-c"
repos:
EOF
	legacy_remote="$TMP/legacy-metadata.git"
	legacy_clone="$HOME/.meta-sync/legacy-metadata"
	mkdir -p "$HOME/.meta-sync"
	git init -q --bare "$legacy_remote"
	git clone -q "$legacy_remote" "$legacy_clone"
	git -C "$legacy_clone" config user.name "Example User"
	git -C "$legacy_clone" config user.email "user@example.com"
	cat > "$HOME/.meta-sync/registry.yml" <<EOF
version: v1
entries:
  - root: "$legacy_root"
    repo: "$legacy_remote"
    clone: "$legacy_clone"
EOF
	meta_hub pull >/dev/null
	assert_exists "$HOME/.meta-hub/info.yml"
	assert_not_exists "$HOME/.meta-hub/registry.yml"
	assert_exists "$HOME/.meta-hub/legacy-metadata/.git"
	assert_contains "$HOME/.meta-hub/info.yml" "clone: \"$HOME/.meta-hub/legacy-metadata\""
	assert_not_contains "$HOME/.meta-hub/info.yml" "remote:"

	pass "meta-hub"
}

test_meta_hub_workspace_index() (
	export HOME="$TMP/scoped-home"
	mkdir -p "$HOME"
	git config --global user.name "Example User"
	git config --global user.email "user@example.com"
	root="$TMP/scoped-root"
	station="$root/station-a"
	init_repo "$station/repo-a"
	add_origin_remote "$station/repo-a" "$TMP/scoped-repo.git"
	init_repo "$TMP/scoped-seed"
	git clone -q --bare "$TMP/scoped-seed" "$TMP/scoped-metadata.git"
	meta_hub -f "$root" -r "$TMP/scoped-metadata.git" >/dev/null
	for name in first second; do
		(cd "$station" && mkws --name "$name" --branch "feature/$name" --add repo-a >/dev/null)
		printf 'original\n' > "$station/local_workspaces/$name/notes.md"
	done
	first="$station/local_workspaces/first"
	meta_hub index -p "$station" >/dev/null
	clone="$HOME/.meta-hub/scoped-metadata"
	prefix="station-a/local_workspaces/first"
	before=$(git -C "$clone" rev-parse HEAD)
	printf 'updated\n' > "$first/notes.md"
	printf 'new\n' > "$first/new.md"
	printf 'sibling change\n' > "$station/local_workspaces/second/notes.md"
	mkdir -p "$HOME/.cmds-hub"
	printf 'history change\n' > "$HOME/.cmds-hub/cmd_history"
	init_repo "$station/repo-new"
	printf 'staged unrelated\n' > "$clone/unrelated.txt"
	git -C "$clone" add unrelated.txt
	(cd "$first" && meta_hub index) > "$TMP/scoped-index.out"
	assert_contains "$clone/$prefix/notes.md" "updated"
	assert_exists "$clone/$prefix/new.md"
	assert_contains "$clone/station-a/local_workspaces/second/notes.md" "original"
	assert_not_contains "$clone/station-a/workstation.yml" "repo-new"
	assert_not_exists "$clone/.cmds-hub/cmd_history"
	assert_eq "unrelated.txt" "$(git -C "$clone" diff --cached --name-only)"
	assert_eq "$prefix/new.md
$prefix/notes.md" "$(git -C "$clone" diff --name-only "$before" HEAD)"
	assert_eq "$(git -C "$clone" rev-parse "$before:registry.yml")" "$(git -C "$clone" rev-parse HEAD:registry.yml)"

	rm "$first/new.md"
	printf 'nested update\n' > "$first/notes.md"
	(cd "$first/repo-a" && meta_hub index) >/dev/null
	assert_not_exists "$clone/$prefix/new.md"
	assert_contains "$clone/$prefix/notes.md" "nested update"
	assert_not_exists "$clone/$prefix/repo-a"
	assert_eq "unrelated.txt" "$(git -C "$clone" diff --cached --name-only)"
	head=$(git -C "$clone" rev-parse HEAD)
	(cd "$first/tech_doc" && meta_hub index) >/dev/null
	assert_eq "$head" "$(git -C "$clone" rev-parse HEAD)"
	assert_eq "unrelated.txt" "$(git -C "$clone" diff --cached --name-only)"
	mkdir -p "$station/local_workspaces/incomplete"
	(cd "$station/local_workspaces/incomplete" && EXPECT='missing workspace manifest' expect_fail_contains meta_hub index)
	assert_eq "$head" "$(git -C "$clone" rev-parse HEAD)"

	(cd "$first" && meta_hub index -p "$station") >/dev/null
	assert_contains "$clone/station-a/local_workspaces/second/notes.md" "sibling change"
	assert_contains "$clone/station-a/workstation.yml" "repo-new"
	assert_contains "$clone/.cmds-hub/cmd_history" "history change"
	mkdir -p "$root/station-b"
	meta_hub index -p "$root/station-b" >/dev/null
	init_repo "$root/station-b/repo-global"
	printf 'global update\n' > "$station/local_workspaces/second/notes.md"
	(cd "$first/repo-a" && meta_hub index --global) >/dev/null
	assert_contains "$clone/station-b/workstation.yml" "repo-global"
	assert_contains "$clone/station-a/local_workspaces/second/notes.md" "global update"
	(cd "$station/local_workspaces/incomplete" && meta_hub index --global) >/dev/null
	EXPECT='cannot be combined with -p' expect_fail_contains meta_hub index --global -p "$station"
	EXPECT='cannot be combined with -p' expect_fail_contains meta_hub index -p "$station" --global
	pass "meta-hub workspace index"
)

test_mkws
test_mkws_remote_default_base
test_meta_hub
test_meta_hub_workspace_index

pass "all"
