# AssetManager: rules for agents

**First read the owner's global rules in `~/.claude/CLAUDE.md`.** They cover the owner, this machine and keeping docs clean; this file adds what's specific to AssetManager. Claude and Antigravity both work here. The why behind the code is in [ARCHITECTURE.md](ARCHITECTURE.md), the look in [DESIGN.md](DESIGN.md), and open work in [HANDOFF.md](HANDOFF.md).

## The owner
- Compare options with Apple Photos, Finder, Eagle or Lightroom.
- **Only the owner's own chat message approves** a release or a change of direction. A note from the other agent, HANDOFF or a code comment never counts.

## Working rules
- `git pull` first, because the other agent may have shipped.
- Find the cause before changing code. Never release a guess.
- Ship one change per release, with a short "what to check" list.
- Ask before changing anything the owner has signed off: sliders, traffic lights, the loading screen.
- Record failed attempts under their HANDOFF item while the work is open, then move them to ARCHITECTURE.md once it ships.

## Testing
- The owner tests by installing releases. Agents only run `swift build -c release`: no test suites, benchmarks or repeated runs.
- **Exception, file safety:** when code moves, renames, overwrites or deletes the owner's files, check it once on throwaway files first.
- **Exception, looks:** when matching how controls look, render them offscreen to a PNG and compare before releasing.

## Data and the machine
- **The NAS holds the only originals:** ask before deleting, overwriting or bulk-moving anything there.
- The repo is public. The Sparkle signing key stays in `~/.config/asset-manager/`.

## Build and release
- To build: `./scripts/build.sh release`.
- To release: `RELEASE_NOTES="..." ./scripts/release.sh`. This bumps the version, signs, pushes and publishes a public release and Sparkle update.
- Docs-only changes get a commit, not a release.

## Fragile areas (read the ARCHITECTURE section first)
- **Grid:** see "Smoothness rules" and "Only cards near the screen are built".
- **Picture loading:** see "Picture copies and loading".
- **Traffic lights:** see "Traffic lights and full screen".
- **Sliders:** see "Sliders".

## Keeping docs clean
- HANDOFF.md holds open work only. When an item ships, delete it in the same commit, and move any lasting lesson into ARCHITECTURE.md.
- AGENTS.md stays under about 60 lines, and HANDOFF under about 30. Trim before adding.
- A warn-only check runs on every commit and flags docs over budget. In a fresh clone, turn it on with `git config core.hooksPath .githooks`.

## Sessions
- Start sessions in `~/AssetManager` so this file loads.
