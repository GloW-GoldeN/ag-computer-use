---
name: ag-pilot
description: >-
  Windows desktop vision and automation via the ag-pilot MCP tools (screen_view,
  desktop_control, desktop_sequence), ported from momasiku/dsh-pilot. Use when
  operating general Windows desktop apps (CAD, WPS/Office, browsers, WeChat, etc.)
  with fast batched actions, DPI-aware coordinate rulers, UI Automation control
  trees, and Esc cancellation.
---

# AG Pilot (Windows Desktop Automation)

Use the `ag-pilot` MCP server tools (`screen_view`, `desktop_control`, `desktop_sequence`) to inspect and operate Windows desktop applications.

## Recommended Workflow

1. **Inspect first**:
   - Call `desktop_control` with `action: "windows"` to discover open windows and their handles (`hwnd`).
   - For standard Windows UI apps, call `desktop_control` with `action: "controls"` and the target `title` or `hwnd` to read operable UI Automation controls with exact indices.
   - For canvas/drawing/Electron apps or visual verification, call `screen_view` (prefer `window` / `hwnd` / `region` over full screen when possible). Ruler ticks along the top and left edges are physical screen coordinates.
2. **Batch low-risk steps**:
   - Use `desktop_sequence` to execute multi-step workflows (focus → click → type → key → wait) in a single round trip with one end-of-batch screenshot.
   - Lock steps to `hwnd` whenever possible so input never lands in the wrong window.
3. **Safety**:
   - Always declare `risk: "medium"` or `"high"` on destructive, sending, purchasing, or irreversible batches, and ask the user for approval before passing `confirm: true`.
   - Pressing `Esc` cancels an in-flight batch immediately.
