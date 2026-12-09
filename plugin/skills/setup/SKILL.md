---
name: setup
description: Set up (or re-tune) the current git repo as a Foreman project, so the Claude sessions Foreman's Execute button starts here follow this repo's own rules. It reads the repo's CLAUDE.md, CI and PR conventions, then writes a project-specific definition of done, worktree setting and parallel cap with the foreman MCP tools. Use it when the user runs /foreman:setup, or asks to set up, onboard, add or configure this repo in Foreman, or says Foreman sessions here don't follow the repo's workflow.
---

# Set up this repo in Foreman

Every session Foreman starts on a feature gets two things from the project: a short prompt, and the project's
**definition of done** (`done_kind` + `done_checklist`), which `get_feature` returns and the session must meet
before it may set the status to `review`. Generic defaults miss each repo's real rules (its CI script, PR
template, base branch, worktree layout). This skill writes those rules into the project.

Do the steps in order. Nothing is written until the user confirms in step 4.

## 1. Find or add the project

- `get_project` (no arguments: it uses the current repo's main checkout, even from inside a worktree).
- If it isn't tracked, `add_project` (no arguments), then `get_project`.
- Run this from the repo itself. Starting Claude Code here already accepted Claude Code's trust dialog for this
  folder, which Foreman's `--worktree` sessions need. If the session's directory is a worktree, tell the user to also
  run `claude` once in the main checkout if Foreman reports the repo as untrusted.

## 2. Learn how work gets finished here

Read what exists; don't guess:

- `CLAUDE.md` at the root and any nested ones (and `AGENTS.md`, `CONTRIBUTING.md`, `.github/pull_request_template.md`).
  Look for:
  - the test and CI commands;
  - required PR contents (e.g. a pasted CI line);
  - the base branch;
  - worktree conventions;
  - commit message or attribution rules;
  - "never merge yourself" rules.
- Scripts the docs point to (`scripts/`, `Makefile`, `package.json` scripts, `justfile`), and CI config
  (`.github/workflows/`), noting when CI is manual-only and local CI is the real gate.
- The remote: `git remote -v` and `gh repo view --json nameWithOwner,defaultBranchRef` (if `gh` works).
  - A GitHub remote plus a PR workflow means `done_kind: pr`.
  - No remote, or a commit-only workflow, means `commit`.
- How heavy a build is (an Xcode app, a Rust workspace, many test suites). This decides how many sessions can
  build at once without starving each other.

## 3. Draft the settings

**`done_kind`**: `pr` (the default when the repo is on GitHub), `commit` or `manual`.

**`done_checklist`**: a short markdown checklist in the repo's own terms. Every item must be checkable by the
session itself. Include, where they apply:
  - **Start from the right base.** Foreman's `--worktree` branches from whatever commit the main checkout has
    checked out, which may be behind. If the repo wants work based on the latest remote branch, add:
    "First `git fetch origin` and rebase this branch onto `origin/<default>`; rebase again before pushing."
  - **Its exact test/CI command**, e.g. "`scripts/ci-local.sh` passes" or "`npm test` and `npm run lint` pass".
  - **Its PR requirements**, e.g. "the PR description includes the final `LOCAL CI PASSED at <sha>` line", the
    template's sections, or "don't merge the PR".
  - **The Foreman finish line**, always last. For `pr`: "One `update_feature` call with `branch`, `pr_url` and
    `status: review`." For `commit`: the same with `branch` only.

  Don't copy the whole CLAUDE.md: sessions already read it. The checklist is the finish line, not the manual.

**`use_worktree`**: usually `true`. Keep it on even when CLAUDE.md describes its own worktree commands. Foreman's
`--worktree` creates `.claude/worktrees/feat-<id>-<slug>` and records it, so Resume reopens the session in the right
place. Turn it off only if the repo can't work from a worktree (say so in your proposal).

**`max_parallel`**: about 4 for light repos, 2–3 for heavy native builds, 1 when sessions share a scarce resource
(a device, a port, a single test database).

**`model` / `effort`**: leave unset unless the user asks. Then the app's global default applies, or else claude's
own. `model` is an alias (`opus`, `sonnet`, `haiku`, `fable`) or a full model id. `effort` is one of `low`, `medium`,
`high`, `xhigh`, `max`. Features can override both.

**`extra_claude_args`**: leave empty unless the user asks (e.g. `--add-dir …`). Use `model`/`effort` for those
flags, not this.

## 4. Confirm, then write

Show the user the current settings next to your proposal, with the checklist in full, and say in one line per
item where it came from (e.g. "CLAUDE.md § Finishing work"). Ask before writing; use AskUserQuestion if it's
available.

Once they agree (with any edits), make one `update_project` call with only the fields that change.

## 5. Report

Summarise what changed. Then explain:
- Features are filed in the Foreman app, or from any Claude session here ("file a Foreman feature for …").
- Execute starts a session in its own worktree.
- Bulk Execute runs up to `max_parallel` at once.
- A `pr` project's features move to *done* when the PR merges.

If you noticed rules that belong in the repo's CLAUDE.md rather than in Foreman (e.g. an undocumented CI command),
point them out. Don't edit CLAUDE.md unless asked.

Re-running this skill later re-reads the repo and proposes updates the same way.
