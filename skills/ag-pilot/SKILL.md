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

1. **Inspect fast (minimize round trips)**:
   - Call `desktop_control` (`action: "windows"`) + `screen_view` in parallel when you need both window handles (`hwnd`) and visual layout.
   - Only call `action: "controls"` when operating native Windows desktop UI with many named buttons; skip it for web pages/canvas/self-drawn apps where `screen_view` ruler coordinates are already direct.
   - `screen_view` automatically downscales to crisp 1280px JPEG with post-scale red rulers whose labels are **already exact physical screen coordinates** (pass `fullRes: true` only when reading tiny sub-pixel details).
2. **Batch low-risk steps**:
   - Use `desktop_sequence` to execute multi-step workflows (focus → clicks → scroll → type → key) in a single round trip with `capture: "end"` (or `"none"` on final confirmed actions) and minimal `settleMs` (0–50ms for instant UI clicks).
   - Lock steps to `hwnd` whenever possible so input never lands in the wrong window.
3. **Safety**:
   - Before sending any chat/messaging action (WeChat, IM, email), always verify the target recipient header in a fresh screenshot before typing/sending.
   - Always declare `risk: "medium"` or `"high"` on destructive, sending, purchasing, or irreversible batches, and ask the user for approval before passing `confirm: true`.
   - Pressing `Esc` cancels an in-flight batch and unlocks the physical mouse immediately.
