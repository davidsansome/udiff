# μdiff

A lightweight, native side-by-side diff viewer for macOS (AppKit/SwiftUI) and Windows 11 (Qt), built on a shared Swift and Tree-sitter engine — designed for both human developers and AI coding agents (Antigravity & Claude Code).

## Features

- **Inputs**: Local git repos (working tree, single commit, `a..b` or `a...b` ranges), GitHub pull requests (individual PR commits via `gh` CLI credentials), remote git repos & GitHub/GitLab commit/compare URLs, `.diff` / `.patch` files, and piped stdin (`git diff | μdiff -`).
- **Side-by-side view**: Old on the left, new on the right, with colour-coded line & intra-line diffs.
- **Tree-sitter syntax highlighting**: Built-in support for **Swift, Rust, C++, JavaScript, TypeScript, and TSX**.
- **Hover word highlighting**: Mouse over any word to highlight all matching occurrences across both panes.
- **Collapsible unchanged sections**: Configurable context lines (default `6`), with `+10` and AST-aware `+block` buttons on each side and `+all` in the center.
- **Inline review comments**: Hover any line's gutter to add inline review comments, copy as Markdown, or submit directly back to a waiting CLI/MCP agent.
- **Agent-ready**: Native GUI app, non-blocking CLI (`μdiff` / `µdiff` / `udiff`), stdio MCP server (`μdiff --mcp`), and Antigravity / Claude Code skill (`skills/udiff/SKILL.md`).

## Build & Install (macOS)

```bash
# Build dist/μdiff.app (release)
./scripts/build-app.sh

# Build and install /Applications/μdiff.app,
# CLI symlinks ~/.local/bin/{μdiff,µdiff,udiff},
# and the shared skill for Antigravity (~/.gemini/config/skills/udiff)
# and Claude Code (~/.claude/skills/udiff)
./scripts/build-app.sh --install
```

## Build & Install (Windows 11, x64)

You need:

- Swift 6.4 or later: `winget install Swift.Toolchain` (it also needs the Visual Studio C++ build tools)
- [Qt](https://www.qt.io/download-qt-installer) 6.8 or later with the **MinGW 64-bit** kit, plus the matching MinGW, CMake, and Ninja tools
- [NSIS](https://nsis.sourceforge.io) 3 to build the setup program: `winget install NSIS.NSIS`
- Git, and the [GitHub CLI](https://cli.github.com) for pull requests

```powershell
# Build dist\udiff-<version>-windows-x64-setup.exe
.\scripts\build-windows.ps1

# Also install for the current user: %LOCALAPPDATA%\Programs\udiff, PATH,
# a Start menu shortcut, "Open with" for .diff/.patch, and the agent skill
.\scripts\build-windows.ps1 -Install
```

To install on another PC, run the setup program there. It needs no other software. The build isn't code-signed, so Windows may show a SmartScreen warning. Uninstall from **Settings > Apps**.

Setup asks who to install for:

| | Just me (default) | Everyone who uses this PC |
| --- | --- | --- |
| Folder | `%LOCALAPPDATA%\Programs\udiff` | `C:\Program Files\udiff` |
| Needs an administrator | No | To install, update, and uninstall |
| Agent skill | Added to your account | Added to your account only |

To install silently, use `/S`, or `/ALLUSERS /S` for everyone. Setup always updates an existing copy for everyone if there is one.

Differences from macOS:

- The main command is `udiff`. `μdiff` also works in a terminal, but use `udiff.exe` in agent configs.
- Shortcuts use Ctrl: `Ctrl+O` open, `Ctrl+F` find, `F3` next match, `Ctrl+Enter` save comment.
- HEIC, AVIF, and other less common image formats only appear if Windows has a codec for them.
- Windows sometimes won't let μdiff take focus. If so, its taskbar button flashes instead.

The window lives in `windows/` (Qt, C++) and talks to the Swift engine in `UDiffBridge.dll` through the C interface in `windows/udiff_bridge.h`.

## CLI Usage

`μdiff` (U+03BC), `µdiff` (U+00B5, macOS `Option+M`), and `udiff` (ASCII fallback) are all installed as symlinks to the same binary on macOS (on Windows, use `udiff`):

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

On Windows, use `"command": "C:\\Users\\<you>\\AppData\\Local\\Programs\\udiff\\udiff.exe"` in the examples below (or `"C:\\Program Files\\udiff\\udiff.exe"` if installed for everyone).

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
- `get_review(id)` — fetches a previously submitted review from persistent local storage (`~/Library/Application Support/udiff/reviews/`, or `%LOCALAPPDATA%\udiff\reviews\` on Windows).
- `get_latest_review(repo, limit)` — fetches the most recent submitted review (or lists recent reviews when `limit > 1`), useful if Antigravity or Claude Code restarts mid-review.
