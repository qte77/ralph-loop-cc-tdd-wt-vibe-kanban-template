# Claude Code surface inventory

The Claude Code (CC) flags, environment variables and settings this template uses, with the file each
is set in. The weekly `cc-drift-check` workflow (`.github/workflows/cc-drift-check.yaml`) reads the
`Item` column of the table below and opens an issue when a new CC changelog entry mentions one of
them, counting only lines that signal a breaking change (a leading Changed, Removed, Deprecated,
Renamed or Breaking, or a phrase such as "no longer" or "replaced"). Keep the table one item per
row, written as a code span.

The weekly run is opt-in, so forks made from this template stay quiet: set the repository variable
`CC_DRIFT_CHECK` to `true` (Settings, Secrets and variables, Actions, Variables) to enable the
schedule. A manual `workflow_dispatch` run works without it.

How the table was built: on 2026-12-13, against `origin/main` at `69b2ad2`, by searching the whole
tree (excluding `.git`, `uv.lock`, `CHANGELOG.md`, `docs/research/` and `docs/audits/`) for `claude`
invocations and their flags in scripts, Makefiles and docs; for `CLAUDE_*`, `ANTHROPIC_*`,
`BASH_MAX_*` and other CC variables; for the top-level keys of `.claude/settings.json`; and for hook
events (`hooks`, `SessionStart`, `PreToolUse`, `PostToolUse`). Line numbers drift; re-run the search
when editing. Flags that appear only in comments or prose are marked "docs only".

| Kind | Item | Set in |
| --- | --- | --- |
| flag | `-p` | `ralph/scripts/ralph.sh:278`, `:400`, `:493`; `ralph/scripts/parallel_ralph.sh:896`, `:944`; `ralph/scripts/lib/judge.sh:118`; `ralph/scripts/lib/compound.sh:436`; `Makefile:155`, `:159`, `:162`, `:166` |
| flag | `--model` | `ralph/scripts/ralph.sh:278`, `:400`, `:493`; `ralph/scripts/parallel_ralph.sh:896`; `ralph/scripts/lib/judge.sh:118`; `ralph/scripts/lib/compound.sh:436` |
| flag | `--permission-mode` | `ralph/scripts/lib/common.sh:98` (value from `RALPH_PERMISSION_MODE`, `ralph/scripts/lib/config.sh:60`) |
| flag | `--permission-prompts` | `ralph/scripts/lib/common.sh:98`; also matched as text by `ralph/scripts/watch.sh:41` and `ralph/scripts/lib/stop_ralph_processes.sh:30` |
| flag | `--max-budget-usd` | `ralph/scripts/lib/common.sh:129` |
| flag | `--session-id` | `ralph/scripts/ralph.sh:400` |
| flag | `--resume` | `ralph/README.md:385` (docs only; `ralph/scripts/ralph.sh:228` comment) |
| flag | `--tools` | `ralph/scripts/lib/compound.sh:436` |
| flag | `--strict-mcp-config` | `ralph/scripts/lib/compound.sh:436` |
| flag | `--append-system-prompt` | `ralph/scripts/ralph.sh:295` |
| flag | `--version` | `Makefile:91` |
| env | `ANTHROPIC_API_KEY` | `.env.example:2` |
| env | `BASH_MAX_OUTPUT_LENGTH` | `.claude/settings.json:3` |
| env | `CLAUDE_AUTOCOMPACT_PCT_OVERRIDE` | `.claude/settings.json:4`; read by `.claude/scripts/statusline.sh:3`, `:106` to `:109` |
| env | `CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS` | `Makefile:179`, `:203` |
| setting | `env` | `.claude/settings.json:2` |
| setting | `enabledPlugins` | `.claude/settings.json:6` |
| setting | `extraKnownMarketplaces` | `.claude/settings.json:7` |
| setting | `attribution` | `.claude/settings.json:15` |
| setting | `permissions` | `.claude/settings.json:19` |

Hook events: none found. `.claude/settings.json` has no `hooks` key, and none of `hooks`,
`SessionStart`, `PreToolUse` or `PostToolUse` appears in `.claude/`, `ralph/scripts/` or the
Makefiles. No row is listed, so the checker has nothing to match for this kind.

Not counted: `CLAUDE_ARGS` in `ralph/scripts/ralph.sh` is a shell array of the flags above, not a CC
variable. `--output-file` is not a `claude` flag in this repo. `--output-format` appears only as a
future need in `docs/plans/2026-11-17-0001-template-backlog.md:86`.

## Open questions for the owner (from issue #129)

Neither item was changed.

1. **Stale `--dangerously-skip-permissions`?** `docs/UserStory.md:263` still shows
   `flags = ["-p", "--dangerously-skip-permissions"]`, while `ralph/README.md:641` and the CHANGELOG
   describe `--permission-mode auto --permission-prompts none`. Stale, or kept as history? The same
   flag also appears in `ralph/docs/prd.json:40` (inside a story description) and is named as the
   previous default at `ralph/README.md:649`.
2. **`CLAUDE_AUTOCOMPACT_PCT_OVERRIDE` or `CLAUDE_CODE_AUTO_COMPACT_WINDOW`?** `.claude/settings.json:4`
   sets `CLAUDE_AUTOCOMPACT_PCT_OVERRIDE` to `"50"` and sets no auto-compact window. Per issue #129,
   the ai-agents-research corpus records this variable as a percentage of the auto-compact window that
   can only lower the trigger. Is half of the default window intended, or should the template set
   `CLAUDE_CODE_AUTO_COMPACT_WINDOW` instead? (Not re-verified against CC docs when this file was
   written.)
