---
name: udiff
description: Open a lightweight native side-by-side diff viewer (`μdiff`, CLI `udiff`) to visually inspect git commits, commit ranges, remote repos, or `.diff`/`.patch` files, and optionally collect inline review comments from the user.
---

# μdiff — Native Diff Viewer Skill

Use μdiff (invoke via `udiff`; `μdiff` and `µdiff` are also installed as CLI aliases) whenever the user wants to visually inspect a diff, review a commit or branch range, open a `.diff`/`.patch` file, or leave inline code review comments.

## Quick Commands (CLI)

`udiff` is non-blocking by default (returns immediately after opening the native window):

- **Current repo working tree (or HEAD if clean):**
  ```bash
  udiff
  ```
- **Specific commit or commit range:**
  ```bash
  udiff HEAD~3..HEAD
  udiff main..feature
  udiff <commit-sha>
  ```
- **GitHub Pull Request (lists each PR commit individually using `gh` CLI credentials):**
  ```bash
  udiff https://github.com/owner/repo/pull/123
  udiff --pr 123
  udiff --pr owner/repo#123
  ```
- **Specific local repo or remote repo / GitHub URL:**
  ```bash
  udiff --repo /path/to/repo main..HEAD
  udiff https://github.com/owner/repo/commit/<sha>
  udiff --repo https://github.com/owner/repo.git v1.0..v2.0
  ```
- **A `.diff` or `.patch` file, or piped stdin:**
  ```bash
  udiff path/to/changes.patch
  git diff --staged | udiff - --title "Staged Changes"
  ```

## Interactive Review Mode (`--wait`)

When the user wants to review your changes and send inline comments back to you:

```bash
udiff --wait --format json --title "Review: <summary>"
```

Run this as a background command and wait for it to finish: a review can outlast a foreground command timeout.

μdiff will open the native window with a **Submit Review** button. Once the user adds inline comments on any lines and clicks **Submit Review**, the command exits and prints the structured comments (file path, side, line number, code snippet, and comment text) to stdout.

## MCP Server Mode

If μdiff is configured as an MCP server (`udiff --mcp`), prefer its structured tools:
- `open_diff(repo, rev, pr, title, context_lines, wait_for_review)`
- `open_patch(path, diff_text, title, context_lines, wait_for_review)`
- `review_diff(repo, rev, pr, patch_path, title)` — opens the diff and waits for the user's inline review comments (supports MCP Tasks in Claude Code and `"eager": true` + `"background": "always"` + `"timeoutSeconds": -1` in Antigravity).
- `get_review(id)` — retrieves a saved review by ID from persistent local storage.
- `get_latest_review(repo, limit)` — retrieves the most recent saved review (optionally filtered by repo), useful for recovering comments if the host restarted mid-review.
