# Contributing to Roost

Thanks for helping. Roost is plain Swift and AppKit, and you only need Apple's Command Line Tools to build it.

## Build and run

```bash
xcode-select --install   # once, if you don't have them
make signing-cert        # once: keeps the Accessibility permission across rebuilds
make                     # builds build/Roost.app (universal)
./install.sh             # installs your build to /Applications and connects it to Claude Code
```

Then start `claude` in any terminal and watch the Touch Bar. **Show Activity Log** in the menu bar **bird** menu shows what the app is doing.

## Where things live

The code is in [`Sources/Roost/`](Sources/Roost). The README's Development section lists what each file does. A good first read is `HookEvent.swift` (the events agents send) and `AgentKind.swift` (how the bar knows which agent it is showing).

## Adding a new agent

Most new agents follow the same path as Grok and T3 Code:

1. Find how the agent reports its state: hooks, a log file, or a local database.
2. Map those states to Thinking, Needs you, Done, Stopped and Failed.
3. Add the agent to `AgentKind.swift` with its own icon and color.
4. If the agent has a usage limit you can read locally, show it in the ring.

Open an issue first with what you found in step 1, so we can agree on the approach.

## Pull requests

- Keep each PR to one change, and say how you tested it on a real Touch Bar.
- Add a screenshot or short clip of the bar for anything visual.
- Roost's only network request is the daily update check in `UpdateChecker.swift`. It should stay the only one.

## Using an AI agent?

Point it at [AGENTS.md](AGENTS.md).
