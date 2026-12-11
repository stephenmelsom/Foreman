---
name: foreman
description: How to work with Foreman, the local feature tracker, through the foreman MCP tools (list_projects, list_features, get_feature, create_feature, update_feature, add_note, add_project, get_project, update_project). Use it whenever a session was started on a Foreman feature ($FOREMAN_FEATURE_ID is set, or a "Foreman feature #N" briefing is in context), when the user mentions Foreman, a feature id, the backlog, or asks to file, track, list or update features, and when you find out-of-scope work worth recording while working in a repo Foreman tracks.
---

# Foreman

Foreman is a Mac app that tracks feature work across git repos in a local SQLite database. The app and every
Claude Code session share that database. You read and change it with the `foreman` MCP tools.

## Was this session started on a feature?

When the user clicks **Execute** in Foreman, it opens a terminal running Claude Code with:

- `FOREMAN_FEATURE_ID`: the feature to work on. Every tool's `id` defaults to it, so you rarely pass one.
- `FOREMAN_SESSION_ID`: this session's id. Your notes are signed `claude:<first 8 characters>`.
- `FOREMAN_DB`: the database path.

A SessionStart briefing ("# Foreman feature #N: …") summarises the feature. Start with `get_feature` for the full
spec (`body`), the acceptance criteria and the notes. Earlier sessions or the user may have answered questions there.

Sessions without `FOREMAN_FEATURE_ID` are ordinary sessions. They can still use every tool, passing `id`
explicitly, and can file features for the repo they're in (see below).

## Status lifecycle

`idea` → `ready` → `in_progress` → `review` → `done`, with `dropped` for work that won't happen.

| status | meaning | who moves it there |
|---|---|---|
| `idea` | rough, not yet specified enough to start | anyone filing it |
| `ready` | specified; can be executed | the user, or you when filing a well-specified feature |
| `in_progress` | a session is working on it | Foreman on Execute; or you, when you start |
| `review` | the work is finished and waiting for review: for a `pr` project, **the PR is open** | you, at the end |
| `done` | merged / accepted | Foreman when it sees the PR merge, or the user |
| `dropped` | abandoned | the user |

Don't set `done` yourself unless the user asks: an open PR is `review`.

## Definition of done

Every project has a definition of done (`done_contract` in `get_feature`, also in the briefing). `update_feature`
**enforces** it whenever a feature moves into `review` or `done`:

- `pr` project (the default): `pr_url` must be recorded. Open the PR first (`gh pr create`).
- `commit` project: `branch` must be recorded.
- `manual` project: no check.

Also meet the checklist and the feature's acceptance criteria: tests pass, the work is committed on its own
branch and pushed, and so on.

The usual finish for a `pr` project is **one** call, after the PR is open:

```
update_feature(branch: "feat-12-faster-startup", pr_url: "https://github.com/o/r/pull/34", status: "review",
               note: "PR open; all tests pass")
```

If the call fails with "This project's definition of done is an open pull request…", the PR isn't recorded yet.
Open it and send `pr_url` in the same call as the status. Don't work around the check.

If you're resumed because the PR got changes requested, fix them, push, and log a `progress` note. Set the
status back to `review` if it was moved off it. Foreman watches PRs in review: a `foreman` note such as
"CI checks failing: CI / test" or "a reviewer requested changes" names what went wrong (`gh pr checks` and
`gh pr view --comments` show the details), and `get_feature` reports `pr_checks` and `pr_review_decision`.

## Workflow steps

A project can list skills or slash commands its sessions must run, by stage: before starting, before review, and
after review feedback. They are in the briefing, in your first prompt and in `get_feature` (`workflow_steps`). Run
each at its stage, then log it with `add_note`, `kind: "progress"`, with a body that starts `Step done: ` followed by
the step exactly as listed, e.g. `Step done: /code-review high`. Log only what you ran. A project may refuse `review`
until every before-review step is logged. If you can't run a step, ask with a question note.

## Logging progress

Use `add_note` with `kind: "progress"` at real milestones, not every step. For example: the plan is settled, the
core change works, tests pass, the PR is open. Keep notes short and concrete (what changed, what's left). They are
how the user follows several sessions at once, and how a later session picks up where this one stopped.

A status change already writes a note: put the "why" in `update_feature`'s `note` instead of a separate `add_note`.

## Asking questions

When something blocks you and only the user can decide (an ambiguous requirement, a product choice, missing
access), add a note with `kind: "question"`. Foreman notifies the user and lists the feature under "Needs You".
Then carry on with whatever doesn't depend on the answer, or end your turn and say so in the terminal. Don't guess
on decisions that are expensive to undo.

Don't poll for the reply. When the user answers in Foreman, it is typed into your session as a new prompt starting
"Answer to your question on Foreman feature #N". It is also saved as a `user` note whose `reply_to` is your
question's note, which is where you find it with `get_feature` if it couldn't be typed (Ghostty-tab sessions, or a
session that had ended). Put everything needed to answer in the question itself, and ask one thing per note.

## Filing new work instead of widening scope

When you notice work that is outside the current feature (a bug elsewhere, a refactor worth doing, a follow-up),
**don't fold it in**. File it with `create_feature`:

- `title`: short and imperative ("Cache parsed G-code between runs").
- `body`: enough context to start cold: what, why, where in the code, and how you found it.
- `acceptance`: optional criteria.
- `status`: `idea` (default) if it still needs thought, `ready` if it is specified well enough to execute.
- `project`: defaults to the repo you're in, worktrees included.
- `blocked_by`: ids of features that must be done (merged) first. When the follow-up builds on your current work,
  pass `[$FOREMAN_FEATURE_ID]`: a bulk Execute then holds it in the queue until your PR is merged, so its session
  starts from code that has your change.

Mention the new feature's id in a note on the current feature if it is related.

## Dependencies

A feature can be **blocked by** other features, in any project. A blocker clears only when it is `done`; one in
`review` hasn't merged yet. `get_feature` lists `blocked_by` and `blocks`, and `list_features` rows show
`blocked_by` for blockers not yet done. `list_features` with `unblocked: true` lists only the features that can start.
Change them with `update_feature`'s `add_blocked_by` / `remove_blocked_by`. A loop is refused.

Ordinary sessions (no `FOREMAN_FEATURE_ID`) can file features too: when the user says "add that to the backlog",
"file a feature" or "track this in Foreman", call `create_feature` for the current repo. If the repo isn't tracked,
`create_feature` says so; offer to set the repo up with the `setup` skill (`/foreman:setup`), or track it with `add_project` (it records the main checkout, even from a
worktree).

## Tool summary

| tool | use it to |
|---|---|
| `list_projects` | see the tracked repos and their feature counts |
| `list_features` | list features (defaults to the current repo; `status` and `unblocked` filter) |
| `get_feature` | read a feature's spec, notes, runs and definition of done |
| `create_feature` | file new work (`idea` or `ready`), optionally `blocked_by` other features |
| `update_feature` | change status, fields, `branch`, `pr_url`, blockers; `note` explains the change |
| `add_note` | log `progress`, ask a `question`, or leave a `note` |
| `add_project` | start tracking a repo |
| `get_project` / `update_project` | a project's settings: definition of done, worktrees, parallel cap. To set a repo up properly, use the `setup` skill (`/foreman:setup`) |

Statuses on the wire: `idea`, `ready`, `in_progress`, `review`, `done`, `dropped`.
