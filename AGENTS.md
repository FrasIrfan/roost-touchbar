# AGENTS.md

Instructions for AI coding agents (Claude Code, Codex, Cursor, …) working in this repository.

There are two kinds of task: **installing the app for the user**, and **changing the code**. Read the section for your task.

---

## Installing Roost for the user

The user wants the app running on their Touch Bar. Follow these steps in order. Tell the user what you're doing in plain words as you go.

### 1. Check the Mac can run it

```bash
sw_vers -productVersion                 # needs 12.0 or later
pgrep -x TouchBarServer >/dev/null && echo "Touch Bar: yes" || echo "Touch Bar: NO"
command -v claude >/dev/null && echo "Claude Code: yes" || echo "Claude Code: NO"
xcode-select -p                         # Command Line Tools path, or an error
```

- **No Touch Bar:** stop. Tell the user this app only works on MacBook Pros with a Touch Bar.
- **macOS older than 12:** stop and tell the user.
- **No Claude Code:** tell the user the app needs Claude Code; it can still be installed.
- **`xcode-select -p` fails:** run `xcode-select --install`. It opens a macOS dialog the user must click through. Wait for them to confirm it finished, then continue.

Full Xcode is **not** needed.

### 2. Build

```bash
make signing-cert    # once: a free, self-signed certificate so the permission survives rebuilds
make pkg
```

Expect `Built build/Roost.pkg`. If the build fails, read the compiler error; do not change the `-target` flags in the Makefile (see "Gotchas").

### 3. Install

Prefer the installer package, because it's what users normally run:

```bash
open build/Roost.pkg
```

This opens the macOS Installer. **The user must click through it and enter their password.** Ask them to do that and tell you when it says the installation was successful.

If the user would rather not use the installer, use the developer install instead. It needs no password on an admin account, but it can't replace a copy that a `.pkg` installed earlier (that copy belongs to the system; use the `.pkg` again):

```bash
./install.sh
```

Both copy the app to `/Applications`, connect it to Claude Code (`--install-hooks`), add a login item, and open the app.

### 4. Accessibility permission (the user must do this)

macOS shows a prompt asking to let **Roost** control the computer. Ask the user to allow it in **System Settings → Privacy & Security → Accessibility**. You can open that page for them:

```bash
open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
```

You cannot grant this yourself. Without it the Touch Bar still shows status, but its buttons can't type.

### 5. Verify

```bash
pgrep -lf Roost                                     # the app is running
cat ~/.roost/accessibility.txt                      # "trusted" once allowed
grep -c roost-relay ~/.claude/settings.json         # 11 hooks
grep -c roost-statusline ~/.claude/settings.json    # 1: the status line (plan usage)
ls ~/Library/LaunchAgents/com.frasirfan.roost.plist # starts at login
```

Hooks load into running Claude Code sessions straight away, so your own session's next tool call reaches the app. To see the Touch Bar yourself:

```bash
screencapture -b -x /tmp/touchbar.png    # -b captures the Touch Bar
```

Look at the image: a small coral pixel creature or starburst should be in the Control Strip on the right.

### 6. Tell the user

Tell them, in plain words:

- The pixel Claude appears in the Control Strip while a Claude session is running. Still = idle, spinning = working, blinking = needs permission.
- Tap it for status, model and effort. Tap the model or effort (while Claude is idle) to switch.
- Permission prompts pop up on the bar with Allow Once / Always Allow / Reject.
- Uninstall any time from the bird in the menu bar → **Uninstall Roost…**

### If something's wrong

- **Icon never appears:** check the hooks (step 5). Reinstall them with `"/Applications/Roost.app/Contents/MacOS/Roost" --install-hooks`. The Touch Bar must be set to show the Control Strip.
- **Buttons don't type / the Mac beeps:** Accessibility isn't granted for this build (`~/.roost/accessibility.txt` says `NOT trusted`). Ask the user to remove Roost from the Accessibility list with **−** and add `/Applications/Roost.app` again with **+**.
- **Need details:** `tail -f ~/.roost/activity.log` while the user taps. A line starting with `STOP:` explains why a tap did nothing.

---

## Changing the code

### Build and run

```bash
make            # build/Roost.app (universal: arm64 + x86_64)
./install.sh    # replace /Applications/Roost.app with your build and open it
make pkg        # installer package
make icon       # redraw the logo (packaging/AppIcon.png) with scripts/make-icon.swift and rebuild packaging/AppIcon.icns
```

Everything builds with `swiftc` and the Command Line Tools. There is no Xcode project; `Package.swift` is not used by the build.

### Where things are

- `Sources/Roost/` — all Swift code (see the table in README.md)
- `hooks/roost-relay.sh` — the hook script. It is bundled into the app and copied to `~/.roost/` by `--install-hooks`
- `hooks/roost-statusline.sh` — the status line script: forwards plan usage (`rate_limits`) to the app as a `RoostStatusLine` event, then runs the user's previous status line (saved in `~/.roost/previous-statusline-command`) so theirs keeps working
- `packaging/` — `Info.plist`, the icon, and the `.pkg` `preinstall`/`postinstall` scripts
- `scripts/` — the logo and README banner generators
- `docs/images/` — README screenshots

### Gotchas

- **Always pass `-target`.** Some toolchains default to a macOS version newer than the one installed, and macOS then refuses to open the app (`LSOpenURLsWithCompletionHandler … -10825`). The Makefile targets macOS 12 for both architectures; keep it that way.
- **Sign with a stable certificate, or Accessibility breaks.** macOS ties the typing permission to the app's signature. An ad-hoc build looks like a new app every time, so the permission silently stops working (the toggle still shows on, but belongs to the old build). `make` signs with the "Claude Touchbar Signing" certificate when it exists and says so; run `make signing-cert` once to create it (free, self-signed, in the login keychain, backup in `~/Library/Application Support/Claude Touchbar Signing/`). Releases must always be signed with the same certificate, or every user loses the permission on update. If a build was ad-hoc signed, fix it with `tccutil reset Accessibility com.frasirfan.roost`, reopen the app and allow it again.
- **Roost was called Claude Touchbar up to 0.1.** `HookInstaller.Legacy` lists what that version left (`~/.claude-touchbar`, its hook scripts, login item and Grok hooks file): `--install-hooks` carries over the files worth keeping and replaces the old hooks, and the app still accepts the old `ClaudeTouchbarStatusLine`/`ClaudeTouchbarDebug` event names. The signing certificate keeps its old name, "Claude Touchbar Signing", on purpose: releases must use the same one.
- **Keystrokes go to the frontmost app.** The relay adds `touchbar_host` (the session's app, from `$__CFBundleIdentifier`) to each event so the app can switch to the right one. Don't assume Terminal: many people run Claude Code inside Cursor or VS Code.
- **Model and effort come from the transcript.** Assistant entries carry `message.model` and a top-level `effort`.
- **Never hard-code Claude's models.** `ClaudeModels.swift` asks Claude Code with the `initialize` request the Agent SDK's `supportedModels()` uses, and falls back to its last answer (`~/.roost/models.json`), then to the family names (`opus`, …). Keep `disableAllHooks` on that call: without it, asking looks like a new session to Roost itself.
- **Releases** are built by `.github/workflows/release.yml` from a version tag, as a draft (README, "Publishing a release"). Publishing the draft is what notifies users. To test the notification: `{"hook_event_name":"RoostDebug","message":"update:v9.9"}` through the relay; it shows once per version (`defaults delete com.frasirfan.roost announcedUpdate` to see it again).
- **Touch Bar screenshots:** `screencapture -b`. To open a view without tapping, send `{"hook_event_name":"RoostDebug","message":"model"}` (or `effort`, `usage`, `bar`) through `~/.roost/roost-relay.sh`. `escape` counts as a tap on the bar's esc without sending the key, to test how the bar notices a cancelled turn.
- **Plan usage** only reaches the app through the status line, and only on Pro/Max/Ultra plans. The app keeps the last numbers in `~/.roost/usage.json`; delete it after testing with made-up numbers.
- **The undocumented Touch Bar functions** live only in `SystemModalTouchBar.swift`. They're looked up at runtime; keep it that way so the app degrades instead of crashing.

### Before you finish

- `make` builds with no errors or warnings.
- Install your build and check the changed behaviour on the real Touch Bar (`screencapture -b`), not just that it compiles.
- If you changed what the user sees, update README.md and its screenshots.
