# μdiff

A lightweight, native macOS side-by-side diff viewer built with Swift, AppKit/SwiftUI, and Tree-sitter — designed for both human developers and AI coding agents (Antigravity & Claude Code).

## Features

- **Inputs**: Local git repos (working tree, single commit, `a..b` or `a...b` ranges), GitHub pull requests (individual PR commits via `gh` CLI credentials), remote git repos & GitHub/GitLab commit/compare URLs, `.diff` / `.patch` files, and piped stdin (`git diff | μdiff -`).
- **Side-by-side view**: Old on the left, new on the right, with colour-coded line & intra-line diffs.
- **Tree-sitter syntax highlighting**: Built-in support for **Swift, Rust, C++, JavaScript, TypeScript, and TSX**.
- **Hover word highlighting**: Mouse over any word to highlight all matching occurrences across both panes.
- **Collapsible unchanged sections**: Configurable context lines (default `6`), with `+10` and AST-aware `+block` buttons on each side and `+all` in the center.
- **Inline review comments**: Hover any line's gutter to add inline review comments, copy as Markdown, or submit directly back to a waiting CLI/MCP agent.
- **Agent-ready**: Single native binary serving as macOS GUI app (`μdiff.app`), non-blocking CLI (`μdiff` / `µdiff` / `udiff`), stdio MCP server (`μdiff --mcp`), and Antigravity / Claude Code skill (`skills/udiff/SKILL.md`).

## Build & Install

```bash
# Build dist/μdiff.app (release)
./scripts/build-app.sh

# Build and install /Applications/μdiff.app,
# CLI symlinks ~/.local/bin/{μdiff,µdiff,udiff},
# and the shared skill for Antigravity (~/.gemini/config/skills/udiff)
# and Claude Code (~/.claude/skills/udiff)
./scripts/build-app.sh --install
```

## CLI Usage

`μdiff` (U+03BC), `µdiff` (U+00B5, macOS `Option+M`), and `udiff` (ASCII fallback) are all installed as symlinks to the same binary:

```bash
μdiff                                   # Working tree (or HEAD) of current repo
μdiff HEAD~3..HEAD                      # Commit range
μdiff abc1234                           # Single commit
μdiff path/to/changes.patch             # .diff or .patch file
μdiff https://github.com/org/repo/commit/<sha>
μdiff https://github.com/org/repo/pull/123       # GitHub PR commits (uses `gh` credentials)
μdiff --pr 123                                   # PR #123 in current repo
μdiff --pr org/repo#123                          # PR #123 via shorthand
git diff --staged | μdiff - --title "Staged"

# Wait for inline review comments and return them to an agent:
μdiff --wait --format json --title "Auth refactor review"
```

## MCP Server Configuration

Add μdiff as a stdio MCP server in Antigravity or Claude Code (keeping the `mcpServers` key ASCII as `"udiff"` for tool-name compatibility).

### Antigravity (`~/.gemini/config/mcp_config.json`)

Set `"timeoutSeconds": -1`, `"eager": true`, and `"background": "always"` on `review_diff` so reviews never hit Antigravity's default 3-minute MCP tool timeout, run as named native background tasks (via `toolSummary`), and automatically wake the agent when you click **Submit Review**:

```json
{
  "mcpServers": {
    "udiff": {
      "command": "/Users/<you>/.local/bin/udiff",
      "args": ["--mcp"],
      "timeoutSeconds": -1,
      "tools": {
        "review_diff": {
          "eager": true,
          "background": "always"
        }
      }
    }
  }
}
```

### Claude Code (`.mcp.json` / GUI)

μdiff implements **MCP Tasks (`2025-11-25`)** (`tasks/get`, `tasks/result`, `tasks/list`, `tasks/cancel`) and periodic `notifications/progress` heartbeats, so Claude Code automatically backgrounds `review_diff` without timing out:

```json
{
  "mcpServers": {
    "udiff": {
      "command": "/Users/<you>/.local/bin/udiff",
      "args": ["--mcp"]
    }
  }
}
```

### Exposed MCP Tools

- `open_diff(repo, rev, pr, title, context_lines, wait_for_review)`
- `open_patch(path, diff_text, title, context_lines, wait_for_review)`
- `review_diff(repo, rev, pr, patch_path, title)` — opens the diff and waits for **Submit Review** (supports MCP Tasks and background execution).
- `get_review(id)` — fetches a previously submitted review from persistent local storage (`~/Library/Application Support/udiff/reviews/`).
- `get_latest_review(repo, limit)` — fetches the most recent submitted review (or lists recent reviews when `limit > 1`), useful if Antigravity or Claude Code restarts mid-review.
