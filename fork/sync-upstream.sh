#!/usr/bin/env bash
# Merge pbakaus/impeccable main into 0xCydral/impeccable main, push it, and deploy it (fork/deploy.sh).
# Runs in its own clone so a dirty working checkout never blocks or loses work. Same pattern as the rea fork.
set -euo pipefail
export PATH="$HOME/.cargo/bin:$HOME/.bun/bin:$HOME/.local/share/fnm/aliases/default/bin:$HOME/.local/bin:$PATH"

dir="${IMPECCABLE_SYNC_DIR:-$HOME/.local/share/impeccable-sync}"
log() { printf '%s %s\n' "$(date -Is)" "$*"; }

give_up() {
  local up
  up="$(git rev-parse upstream/main)"
  git merge --abort 2>/dev/null || true
  git reset -q --hard origin/main
  log "CONFLICT merging upstream ${up:0:9}: $1; resolve by hand"
  # The timer runs hourly: alert once per upstream commit, not on every run.
  if [ "$(cat .git/notified-upstream 2>/dev/null)" != "$up" ] && command -v notify-send >/dev/null; then
    printf '%s\n' "$up" > .git/notified-upstream
    notify_stuck "${up:0:9}" "$1"
  fi
  exit 1
}

# depager comes first: a merge that breaks what depager adds to impeccable is never pushed or deployed.
# Installs depager's blocks into a copy of the merged skill and checks each block landed, still sits
# before "## Modes" (its anchor; without it the blocks fall to the end of the file), and links only to
# reference files that exist.
depager_gate() {
  local tmp skill why="" m ref
  command -v depager >/dev/null || give_up "depager is not installed, so the merge cannot be checked against it."
  bun run build >/dev/null
  tmp="$(mktemp -d)"
  cp -r dist/universal/.claude/skills/impeccable "$tmp/impeccable"
  depager skill install --target "$tmp" --force >/dev/null
  skill="$tmp/impeccable/SKILL.md"
  for m in svg fit sketch unslop premium picker; do
    grep -q "<!-- depager:$m END -->" "$skill" || why+=" the $m block did not install;"
  done
  sed -n '/<!-- depager:picker END -->/,$p' "$skill" | grep -q '^## Modes' \
    || why+=" the '## Modes' anchor is gone, so depager's blocks fall to the end of SKILL.md;"
  for ref in $(sed -n '/<!-- depager:svg BEGIN -->/,/<!-- depager:picker END -->/p' "$skill" \
      | grep -o 'reference/[a-z0-9-]*\.md' | sort -u); do
    [ -f "$tmp/impeccable/$ref" ] || why+=" $ref is gone but depager's blocks link to it;"
  done
  rm -rf "$tmp"
  [ -z "$why" ] || give_up "The merge breaks depager:$why"
}

# A persistent alert with buttons. notify-send -A waits for the click, and this oneshot unit's cgroup
# is killed when it exits, so the waiting process runs in its own transient unit.
notify_stuck() {
  systemd-run --user --quiet --collect -- bash -c '
    case "$(notify-send -a "impeccable sync" -i vcs-conflicting -u critical \
        -A log="Show log" -A retry="Retry with Claude" \
        "Upstream merge stuck at $1" "$2<br><a href=\"file://$3/.agent.log\">Agent log</a>")" in
      log) konsole --hold -e journalctl --user -u impeccable-sync -n 80 --no-pager ;;
      retry) rm -f "$3/.agent-failed-upstream" "$3/.git/notified-upstream"
             systemctl --user start --no-block impeccable-sync ;;
    esac' _ "$1" "$2" "$dir" || true
}

# Hand a failed merge to a headless Claude Code run, then check its work here instead of trusting its
# report. One attempt per upstream commit, so a merge it cannot land costs one run.
agent_fix() {
  local up prompt
  up="$(git rev-parse upstream/main)"
  [ -x "$HOME/.local/bin/claude-hub" ] || give_up "claude-hub is not installed, so nobody tried the merge."
  [ "$(cat .agent-failed-upstream 2>/dev/null)" != "$up" ] || give_up "Claude already tried this commit and could not merge it."
  log "$1 Handing it to claude."
  prompt="You are in $dir, a clone of the fork 0xCydral/impeccable, in the middle of merging pbakaus/impeccable upstream/main into main.
$1
Finish the merge:
1. Resolve every conflict keeping both sides: upstream's changes and the fork's own additions (fork/, the decision page's Save, Re-roll palette and Notes in crates/context/src/serve_question.rs and question_page.rs, and their lines in skill/reference/new-work.md and docs/CLI-CONTRACT.md). Never drop a fork feature to make a conflict go away. depager comes first: take upstream's new features and fixes, but where upstream removes, renames or rewrites something depager builds on (the '## Modes' heading in SKILL.md, reference/craft-floor.md and the other reference files depager's blocks link to, serve-question's --start, --wait and --update and its payload and answer shapes), keep the fork's version. After you commit, the sync runs a depager check and refuses the push if any of that broke.
2. Edit skill/, never the generated harness mirrors; regenerate them with bun run build:release.
3. Stage the result and commit. Keep the message 'chore(sync): merge upstream main' for the merge, and use a separate commit for any follow-up fix.
Do not push, do not touch files outside $dir, and do not add AI attribution to commits.
Tool limits: Bash allows only plain git and bun commands, one per call, run from $dir, with no cd, &&, ;, pipes or redirects (e.g. 'bun run build:release', 'git add -A'). Anything else is denied, so make every file change with the Edit or Write tools, never sed or a script."
  # The agent reads untrusted upstream diffs, so it gets the CLIProxy hub (claude-hub reads the hub key) and
  # nothing else: no keys, tokens or SSH agent from this environment, and no tool beyond reading, editing, git
  # and bun. The hub, not a single account's login, so an expired login no longer stops the merge.
  timeout 45m env -i HOME="$HOME" USER="$USER" PATH="$PATH" LANG="${LANG:-C.UTF-8}" TERM=dumb \
    "$HOME/.local/bin/claude-hub" -p "$prompt" --model sonnet --permission-mode dontAsk \
    --allowedTools "Read Edit Write Glob Grep Bash(git *) Bash(bun *) Bash(rtk git *)" \
    < /dev/null >> .agent.log 2>&1 || true # --allowedTools is variadic: the prompt must come first
  if [ -z "$(git ls-files -u)" ] && ! git rev-parse -q --verify MERGE_HEAD >/dev/null \
    && git merge-base --is-ancestor "$up" HEAD \
    && [ -z "$(git status --porcelain --untracked-files=no)" ] \
    && ! git diff origin/main HEAD | grep -Eq '^\+(<<<<<<<|>>>>>>>)( |$)'; then
    depager_gate
    git push -q origin main
    log "claude merged upstream ${up:0:9}; pushed $(git rev-parse --short HEAD)"
  else
    printf '%s\n' "$up" > .agent-failed-upstream
    give_up "Claude tried and could not finish the merge."
  fi
}

if [ ! -d "$dir/.git" ]; then
  git clone -q https://github.com/0xCydral/impeccable.git "$dir"
  git -C "$dir" remote add upstream https://github.com/pbakaus/impeccable.git
  git -C "$dir" remote set-url --push upstream DISABLED
fi

cd "$dir"
git fetch -q origin main
git fetch -q upstream main
git checkout -q -B main origin/main

if git merge-base --is-ancestor upstream/main HEAD; then
  log "up to date at $(git rev-parse --short HEAD)"
elif git merge -q --no-edit -m "chore(sync): merge upstream main" upstream/main; then
  # A clean merge still needs the mirrors regenerated when upstream or the fork touched skill/.
  bun run build:release >/dev/null
  if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
    git add -u && git commit -q -m "chore(sync): regenerate the harness mirrors"
  fi
  depager_gate
  git push -q origin main
  log "merged upstream $(git rev-parse --short upstream/main) into main"
else
  agent_fix "The merge stopped on conflicts in: $(git diff --name-only --diff-filter=U | tr '\n' ' ')"
fi

# Deploy whenever main moved since the last deploy, whether upstream or our own merge moved it.
head="$(git rev-parse HEAD)"
if [ "$(cat .deployed-head 2>/dev/null)" != "$head" ]; then
  "$dir/fork/deploy.sh"
  printf '%s\n' "$head" > .deployed-head
fi
