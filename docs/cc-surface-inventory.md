# Claude Code surface inventory

The Claude Code (CC) flags, environment variables and settings this template uses, with the file each
is set in. The weekly `cc-drift-check` workflow (`.github/workflows/cc-drift-check.yaml`) reads the
`Item` column of the table below and opens an issue when a new CC changelog entry mentions one of
them, counting only lines that signal a breaking change (a leading Changed, Removed, Deprecated,
Renamed or Breaking, or a phrase such as "no longer" or "replaced"). Keep the table one item per
row, written as a code span. The `claude -p`, `env block` and `permissions.deny` rows are deliberately
specific: against baseline 2.1.300 the bare `-p`, `env` and `permissions` produced 35 of the
47 matching lines (26 versions), mostly about other features; the specific rows leave 26 lines (17
versions). A multi-word setting row is
matched as a phrase, so `env block` also catches "settings `env` block".

The weekly run is opt-in, so forks made from this template stay quiet: set the repository variable
`CC_DRIFT_CHECK` to `true` (Settings, Secrets and variables, Actions, Variables) to enable the
schedule. A manual `workflow_dispatch` run works without it.

How the table was built: on 2026-12-13, against `origin/main` at `69b2ad2`, by searching the whole
tree (excluding `.git`, `uv.lock`, `CHANGELOG.md`, `docs/research/` and `docs/audits/`) for `claude`
invocations and their flags in scripts, Makefiles and docs; for `CLAUDE_*`, `ANTHROPIC_*`,
`BASH_MAX_*` and other CC variables; for the top-level keys of `.claude/settings.json`; and for hook
events (`hooks`, `SessionStart`, `PreToolUse`, `PostToolUse`). Line numbers drift; re-run the search
when editing. Flags that appear only in comments or prose are marked "docs only". The CI mode rows
were added, and the shifted line numbers refreshed, on 2026-12-15.

| Kind | Item | Set in |
| --- | --- | --- |
| flag | `claude -p` | `ralph/scripts/ralph.sh:284`, `:410`, `:508`; `ralph/scripts/parallel_ralph.sh:899`, `:947`; `ralph/scripts/lib/judge.sh:118`; `ralph/scripts/lib/compound.sh:436`; `Makefile:160`, `:165`, `:169`, `:174` |
| flag | `--model` | `ralph/scripts/ralph.sh:284`, `:410`, `:508`; `ralph/scripts/parallel_ralph.sh:899`; `ralph/scripts/lib/judge.sh:118`; `ralph/scripts/lib/compound.sh:436` |
| flag | `--permission-mode` | `ralph/scripts/lib/common.sh:104` (value from `RALPH_PERMISSION_MODE`, `ralph/scripts/lib/config.sh:61`; always `dontAsk` in CI mode) |
| flag | `--permission-prompts` | `ralph/scripts/lib/common.sh:104`; also matched as text by `ralph/scripts/watch.sh:41` and `ralph/scripts/lib/stop_ralph_processes.sh:30` |
| flag | `--max-budget-usd` | `ralph/scripts/lib/common.sh:247` |
| flag | `--session-id` | `ralph/scripts/ralph.sh:410` |
| flag | `--resume` | `ralph/README.md:392` (docs only; `ralph/scripts/ralph.sh:229` comment) |
| flag | `--tools` | `ralph/scripts/lib/compound.sh:436`; `ralph/scripts/lib/common.sh:132` (CI mode) |
| flag | `--strict-mcp-config` | `ralph/scripts/lib/compound.sh:436` |
| flag | `--append-system-prompt` | `ralph/scripts/ralph.sh:301` |
| flag | `--bare` | `ralph/scripts/lib/common.sh:131` (CI mode) |
| flag | `--restricted` | `ralph/scripts/lib/common.sh:131` (CI mode) |
| flag | `--allowedTools` | `ralph/scripts/lib/common.sh:133` (CI mode) |
| flag | `--disallowedTools` | `ralph/scripts/lib/common.sh:134` (CI mode) |
| flag | `--max-turns` | `ralph/scripts/lib/common.sh:135` (CI mode) |
| flag | `--output-format` | `ralph/scripts/lib/common.sh:136` (CI mode) |
| flag | `--version` | `Makefile:95` |
| env | `ANTHROPIC_API_KEY` | `.env.example:2`; removed for validation by `ralph/scripts/ralph.sh:432`, `:516`; in CI mode passed only to the `claude` calls (`ralph/scripts/lib/common.sh:206`, `ralph/scripts/lib/run_cost.sh:42`) |
| env | `BASH_MAX_OUTPUT_LENGTH` | `.claude/settings.json:3` |
| env | `CLAUDE_CODE_AUTO_COMPACT_WINDOW` | `.claude/settings.json:4`; read by `.claude/scripts/statusline.sh:117` to `:124` |
| env | `CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS` | `Makefile:187`, `:211` |
| env | `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB` | `ralph/scripts/lib/common.sh:194` (CI mode) |
| setting | `env block` | `.claude/settings.json:2` |
| setting | `enabledPlugins` | `.claude/settings.json:6` |
| setting | `extraKnownMarketplaces` | `.claude/settings.json:7` |
| setting | `attribution` | `.claude/settings.json:15` |
| setting | `permissions.deny` | `.claude/settings.json:19` |

Hook events: none found. `.claude/settings.json` has no `hooks` key, and none of `hooks`,
`SessionStart`, `PreToolUse` or `PostToolUse` appears in `.claude/`, `ralph/scripts/` or the
Makefiles. No row is listed, so the checker has nothing to match for this kind.

Not counted: `CLAUDE_ARGS` in `ralph/scripts/ralph.sh` is a shell array of the flags above, not a CC
variable. `--output-file` is not a `claude` flag in this repo.

## Owner decisions (2026-12-14, from issue #129)

1. **`--permission-mode auto --permission-prompts none` instead of `--dangerously-skip-permissions`.**
   Done: the example flags in `docs/UserStory.md` and
   `docs/research/engine-model-ui-adapter-contracts.md` now show
   `["-p", "--permission-mode", "auto", "--permission-prompts", "none"]`, the non-bypass mode
   `ralph/README.md` describes. No text in the repo is about a sandboxed container, devcontainer or VM,
   so the bypass flag stays only as history: the "previous default" note at `ralph/README.md:656`, the
   `RALPH_PERMISSION_MODE=bypassPermissions` override, and `ralph/docs/prd.json:40` (a story
   description).
2. **`CLAUDE_CODE_AUTO_COMPACT_WINDOW=200000` instead of `CLAUDE_AUTOCOMPACT_PCT_OVERRIDE=50`.**
   Never set both: the pair compacts at about 100K and thrashes. Done: `.claude/settings.json:4` now
   sets the window, and `.claude/scripts/statusline.sh` is the claude-code-plugins version that
   reads it (qte77/claude-code-plugins#322), so `compact@` follows the window.
