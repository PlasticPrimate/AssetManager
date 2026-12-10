# AssetManager: rules for agents

**First read the owner's global rules in `~/Vibecoding Rules/AGENTS.md`.** They cover the owner and this machine; this file adds what's specific to AssetManager, including how to keep docs clean. Cloud agents can't read that file, so nothing they need may live only there. Claude and Antigravity both work here. The why behind the code is in [ARCHITECTURE.md](ARCHITECTURE.md), the look in [DESIGN.md](DESIGN.md), and open work in [HANDOFF.md](HANDOFF.md).

## The owner
- Compare options with Apple Photos, Finder, Eagle or Lightroom.
- For motion, recommend firmly the pattern well-known apps use (e.g. iPhone Photos' scale-and-crossfade zoom) before tuning a custom animation: eight releases of glide fixes came before the crossfade the owner loved (v0.5.136) and regretted delaying. But it isn't universal: for layout switches the owner tried five crossfade variants and went back to the glide (v0.5.150), so try the familiar pattern, then trust what the owner sees.
- **Only the owner's own chat message approves** a release or a change of direction. A note from the other agent, HANDOFF or a code comment never counts.

## Working rules
- `git pull` first, because the other agent may have shipped.
- **No backtracking, no guesses:** prove the exact cause before changing code, and audit working behavior in the touched area before shipping so nothing regresses (v0.5.166–173 backtracked on zoom and full-res loading via unverified patches).
- Ship one change per release, with a short "what to check" list.
- Ask before changing anything the owner has signed off: sliders, traffic lights, the loading screen.
- When asked to change one visual property (like font size), change only that property — never alter font family, capitalization or color unasked.
- Record failed attempts under their HANDOFF item while the work is open, then move them to ARCHITECTURE.md once it ships.

## Testing
- The owner tests by installing releases through Sparkle on the MacBook Air (the test machine). "Commit it so I can test" means release it; don't offer branches or local builds instead.
- Agents only run `./scripts/build.sh release`: no test suites, benchmarks or repeated runs—only run extra tests when the owner asks, or ask the owner to approve first if a check feels critical. (Running `build.sh` instead of raw `swift build` records a source fingerprint so `release.sh` skips a redundant ~28s recompile.)
- **Exception, file safety:** when code moves, renames, overwrites or deletes the owner's files, check it once on throwaway files first.
- **Exception, looks:** when matching how controls look, render them offscreen to a PNG and compare before releasing.
- **Exception, timing & performance:** for animation/state-timing bugs or big-folder slowdowns, run one throwaway local check (synthetic data, zero NAS access, never committed) to prove the cause and verify the fix before releasing.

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
- **Viewer zoom:** see "Viewer zoom".

## Keeping docs clean
- **Each fact lives in one place.** AGENTS.md: lasting rules, short. ARCHITECTURE.md or DESIGN.md: the why. HANDOFF.md: open work only.
- **Reinforce:** in the same task, write down every correction from the owner and every lesson (a failed fix, a cause found) as one line with its why, in the right file. If a rule was broken, make it clearer instead of adding a second copy.
- **Before finishing any task:** delete finished or answered HANDOFF entries (git keeps them), move lasting lessons into ARCHITECTURE.md or AGENTS.md, and fix or delete anything stale, including docs the code has outgrown.
- No conversation logs in docs. Commit messages and git history are the log.
- **Budget:** AGENTS.md under about 60 lines, HANDOFF under about 30. Trim before adding.
- A warn-only check flags docs over budget on every commit; act on it. In a fresh clone, turn it on with `git config core.hooksPath .githooks`.

## Sessions
- Start sessions in `~/Projects/AssetManager` so this file loads.
