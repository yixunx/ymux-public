# ymux

Native macOS workspace for Codex orchestration. Work directly on this repository's main branch; the user explicitly waived worktrees for this new repository.

- Keep Session identity independent of Codex turns, hosts, and terminal attachments.
- A manager lives in a meta project and can manage all catalog projects. Home project is not scope.
- Core owns dispatch, control, and persistence; Codex transport owns wire protocol; UI owns presentation.
- YmuxCore and YmuxProtocol must build and pass their tests on Linux (`scripts/linux-test.sh`); YmuxProtocol imports only Foundation, for iOS. Phone access is optional (#310): its Mac code is in YmuxPhone and its pairing types in YmuxPairing (Foundation only, for iOS); the app names them only in `Sources/YmuxMain/PhoneExtension.swift`, and `YMUX_NO_PHONE=1` builds without them (docs/development.md, "Builds without phone access"); keep that build working. The host API contract is docs/host-api.md; the iPhone app (`ios/`) is in docs/ios.md and is tested against `ymux-probe --phone-fixture`, never the owner's data. Mac-only code goes in YmuxMac or YmuxApp and reaches core through injected closures (docs/architecture.md, "Module layout and portability").
- What ymux tells agents (roles' instructions, `ymux_guide` topics, the writing guide) is Markdown in `prompts/`, compiled into the binary. Edit it there, never as Swift literals, then run `scripts/render-prompts.sh` and commit `prompts/rendered/`, also after changing a tool's description. `prompts/README.md` has the index and the markers (#507).
- Use private test hosts. Never restart or kill the user's shared Codex daemon.
- Do not print credentials or full environment/configuration snapshots.
- Run `scripts/run-tests.py` (builds, then runs every Mac test in about 1.2 minutes; `--filter <regex>` picks some; `swift test` works too, but takes 8 to 10), `scripts/linux-test.sh --parallel` for core changes, and the iOS UI suites for the screens you changed; docs/verification.md lists the commands. Live probes may make short Codex calls; document exactly what was verified.
- Document changes to contracts and limitations in docs and README.

## Goal Manager App-Action Parity Principle

Every change to a user-facing action, toggle or setting on Mac, iOS or a host must make it discoverable and executable by the root Goal Manager in the same change. Reuse an appropriate Goal Manager tool or add a validated action to `ymux_app_action`. Check host scope and unsupported clients. The only exception is an explicit security boundary. Document its rationale in [the architecture](docs/architecture.md#goal-manager-app-action-parity-principle).

Update `ManagerAppActionTests` for discovery, execution and rejection paths when actions change. Run `./scripts/render-prompts.sh` and commit any resulting prompt changes.

## Development and distribution

- Use `./scripts/dev.sh` and the fixed `~/Applications/ymux Dev.app` identity for all UI tests. Quit Dev normally before `--launch` to load the new binary. Keep Dev data separate; never use task-specific bundle IDs or ad-hoc signing.
- For agent Dev verification, use `./scripts/dev.sh --launch --background` or set `YMUX_STAY_BEHIND=1` when launching the signed Dev executable with fixture data. Use foreground mode only for checks that require real key-window focus, and explain the exception in the report. Detailed Dev verification recipes and gotchas live in `docs/dev-verification-gotchas.md`.
- Developer ID team `4ZD796937Q` signs both fixed identities; preserve designated requirements and stable install paths. Do not reset privacy permissions or change global Codex approvals.
- Run `python3 -m unittest discover -s scripts/tests -v` for distribution changes, plus Swift tests. No Python packages are required.
- Use `scripts/install.sh`, `bump-version.sh`, and `release.sh`; read `docs/development.md`. Releases require notarization acceptance and verified downloaded assets. Never overwrite a published release.
- Installation must not signal or relaunch production or destroy app/session data. An existing process keeps its old binary until normal restart. Never delete a running app's bundle: TCC then denies Documents access to everything it hosts; `replace_app` keeps it under `replaced-bundles` until its process exits.
- Repository-owned skills: the issue runner `skills/ymux-github-issue-runner/SKILL.md` and the public mirror `skills/ymux-public-mirror/SKILL.md` (publishes releases to `yixunx/ymux-public` with `scripts/public-mirror/`; notes in `docs/public-mirror-notes.md`). Install with `./scripts/install-tools.sh`; invoke only when requested.
