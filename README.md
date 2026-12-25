# Bloom

A fast, privacy-first macOS voice and desktop assistant built with Swift, SwiftUI, and macOS Accessibility.

## Install (macOS 14+, Apple Silicon)

### 1. Terminal One-Liner (Recommended)

Run this in Terminal — it skips macOS browser quarantine warnings completely:

```bash
curl -fsSL https://raw.githubusercontent.com/Sleepypanda767/Bloom/main/install.sh | bash
```

### 2. Direct DMG Download

Download [`Bloom.dmg`](https://github.com/Sleepypanda767/Bloom/releases/latest/download/Bloom.dmg), open it, and drag **Bloom** into **Applications**.

> If macOS blocks the first launch because it isn't notarized, open **System Settings → Privacy & Security → Open Anyway** (or run `xattr -cr /Applications/Bloom.app` once in Terminal).

## Highlights

- **Local-First & Hybrid Intelligence:** Run fully local (LM Studio / compatible OpenAI endpoints), hybrid with cloud fallback (Google Gemini, OpenAI, Anthropic, or custom BYOK), or full API + MCP tools.
- **Hands-Free or Push-to-Talk:** Wake Bloom with `"Hey Bloom"` (on-device passive listening, `AEC=false`) or use Push-to-Talk from the top menu bar / `⌃Space` / Right `⌘`.
- **Execution Modes:** `Background` (AX-first without moving your cursor), `Drive`, `Dry Run`, and `Guide`.
- **Native macOS Tools:** Window management & Split View, Apple Clock timers, EventKit Reminders & Calendar, file utilities (Trash-only deletes), offline Vision OCR, screen capture, system controls, sandboxed local scripts, and recurring task-agnostic Automations.
- **Safety & Privacy:** `SafetyGate` confirmations for destructive/send actions, tainted-session voice-intent locking, password-manager window exclusion, scrubbed typed-text logs, and owner-only (`0600`) local API key storage (`~/Library/Application Support/Bloom/.apikeys.json`).
- **Animated ASCII Rose HUD:** Transparent, zero-idle-overhead floating HUD (`AsciiRoseView`) with a pure monochrome Bloom Control interface.

## Build from Source

```bash
swift build -c release
```

Requires macOS 14+ and Swift 5.10+ (Xcode or Command Line Tools).

## Security

Never commit `.apikeys.json`, `.bloom_api_key`, or personal credentials. API keys are stored strictly on your Mac inside `~/Library/Application Support/Bloom/.apikeys.json` with `0600` owner-only permissions.
