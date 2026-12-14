# Agents

## Issues

This project tracks its work with git-native-issuez (`git issue`): issues
live in the repository's `refs/issues/*`. Track every task, bug and plan
there: not in TODO files, plan files or a `tasks/` folder, and not in a
forge's issues.

- Use the `git-issue` MCP tools. Before creating an issue, look for one
  with `list_issues`, `search_issues` and `show_issue`. Without the tools,
  use the `git issue` CLI (`git issue <command> --help`) and tell the user
  the server is missing.
- Label every issue you create `ai`.
- A feature is a parent issue with a sub-issue per step (`parent`), in the
  order given by `blocked_by`. The plan goes into the issues.
- Set `workflow` as the work goes (backlog, ready, in-progress, review),
  and record decisions and progress with `comment_issue`.
- Close an issue (`set_issue_state`, reason `completed`, `fixed_by` the
  commit) once its work is committed and verified. Commit messages name
  the issue by its short ID.
- Pass `expect_version` when editing an issue you read earlier, so a
  change made meanwhile isn't overwritten.
- Don't sync: `git issue sync origin` shares the issues, only when asked,
  like a push.

Setup: `git issue mcp install --client <client>` (`claude`, `codex`
or `opencode`). See `git issue mcp --help` for shared project setup.

## Style

All code follows [TIGER_STYLE.md](TIGER_STYLE.md). Read it before writing
code. In short:

- Safety, then performance, then developer experience.
- Simple, explicit control flow; no recursion; put a limit on everything
  (loops, queues, sizes).
- Assert preconditions, postconditions and invariants: on average at least
  two assertions per function.
- Functions stay at or under 70 lines; lines at or under 100 columns.
- Handle every error; no warnings.
- Names say what things are, with units and qualifiers last
  (`latency_ms_max`); no abbreviations.
- Zig only: static allocation at startup, explicitly sized types (`u32`,
  not `usize`), `zig fmt`. Run zig through mise (`mise x -- zig build`)
  unless mise is active in the shell: `mise.toml` keeps the caches out of
  the repo.
