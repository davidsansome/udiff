# udiff

A lightweight, native macOS side-by-side diff viewer built with Swift, AppKit/SwiftUI, and Tree-sitter — designed for both human developers and AI coding agents (Antigravity & Claude Code).

## Features

- **Inputs**: Local git repos (working tree, single commit, `a..b` or `a...b` ranges), remote git repos & GitHub/GitLab commit/compare URLs, `.diff` / `.patch` files, and piped stdin (`git diff | udiff -`).
- **Side-by-side view**: Old on the left, new on the right, with colour-coded line & intra-line diffs.
- **Tree-sitter syntax highlighting**: Built-in support for **Swift, Rust, C++, JavaScript, TypeScript, and TSX**.
- **Hover word highlighting**: Mouse over any word to highlight all matching occurrences across both panes.
- **Collapsible unchanged sections**: Configurable context lines (default `6`), with `+10` and AST-aware `+block` buttons on each side and `+all` in the center.
- **Inline review comments**: Hover any line's gutter to add inline review comments, copy as Markdown, or submit directly back to a waiting CLI/MCP agent.
- **Agent-ready**: Single native binary serving as macOS GUI app, non-blocking CLI (`udiff`), stdio MCP server (`udiff --mcp`), and Antigravity / Claude Code skill (`skills/udiff/SKILL.md`).

## Build & Install

```bash
# Build dist/udiff.app (release)
./scripts/build-app.sh

# Build and install /Applications/udiff.app, ~/.local/bin/udiff,
# and the shared skill for Antigravity (~/.gemini/config/skills/udiff)
# and Claude Code (~/.claude/skills/udiff)
./scripts/build-app.sh --install
```

## CLI Usage

```bash
udiff                                   # Working tree (or HEAD) of current repo
udiff HEAD~3..HEAD                      # Commit range
udiff abc1234                           # Single commit
udiff path/to/changes.patch             # .diff or .patch file
udiff https://github.com/org/repo/commit/<sha>
git diff --staged | udiff - --title "Staged"

# Wait for inline review comments and return them to an agent:
udiff --wait --format json --title "Auth refactor review"
```

## MCP Server Configuration

Add `udiff` as a stdio MCP server in Antigravity or Claude Code:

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

Exposed MCP tools:
- `open_diff(repo, rev, title, context_lines, wait_for_review)`
- `open_patch(path, diff_text, title, context_lines, wait_for_review)`
- `review_diff(repo, rev, patch_path, title)`
