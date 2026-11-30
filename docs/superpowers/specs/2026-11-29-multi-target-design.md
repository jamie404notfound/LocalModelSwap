# Multi-target switching (Claude Code · Pi · OpenCode) — design (2026-11-29)

## Intent
The Switch flow currently rewrites only `~/.claude/settings.json`. The user also
runs two other local-model agents on this machine — Pi 1.7.0 and OpenCode 2.4.2 —
and wants one switch to point every enabled agent at the freshly loaded model.

## Verified target formats (probed live on this machine, 2026-11-29)

### Pi 1.7.0 (`~/.local/bin/pi`, agent dir `~/.pi/agent`)
- Agent dir override: `PI_CODING_AGENT_DIR`.
- Providers and models: `models.json`, schema enforced by
  `pi-coding-agent/dist/core/model-config.js`:

```json
{ "providers": { "<id>": {
    "name": "display name",
    "baseUrl": "http://host:12345",
    "api": "openai-completions",
    "apiKey": "literal | $ENV_VAR | !command",
    "models": [ { "id": "model-id", "contextWindow": 262144, "reasoning": true } ]
} } }
```

- Active model: `settings.json` keys `defaultProvider` + `defaultModel`
  (`settings-schema.js`). All other settings.json keys belong to the user.
- Probe: a throwaway agent dir with the block above listed `probe  probe-model`
  in `pi --list-models`. `auth.json` untouched when the key lives in models.json.

### OpenCode 2.4.2 (`~/.opencode/bin/opencode`)
- Global config: `~/.config/opencode/opencode.json` (`.jsonc` variant accepted).
- Current schema (official `config.json` schema + binary strings): top-level
  `providers`; per-provider `package`, `name`, `settings`, `models`; top-level
  `model` = `providerID/modelID`. The legacy `provider`/`npm`/`options` shape is
  deprecated but still parsed.

```json
{ "$schema": "https://opencode.ai/config.json",
  "providers": { "<id>": {
    "package": "@opencode/ai/providers/openai-compatible",
    "name": "display name",
    "settings": { "baseURL": "http://host:port/v1", "apiKey": "..." },
    "models": { "model-id": {} }
  } },
  "model": "<id>/model-id" }
```

- Model ids containing `/` survive the `provider/model` reference (only the
  provider part is delimited); confirm against the real server in Stage 4.
- Probe: throwaway `HOME` with the block above listed `probe/probe-model` in
  `opencode models`.

## Decisions (locked in Stage 0)
1. **Defaults after upgrade: Claude Code only.** Pi and OpenCode start disabled
   and are opted into per install via UI toggles. Upgrade never touches a file
   the user did not enable.
2. **API dialect: OpenAI-compat for both new targets.** Pi gets
   `api: "openai-completions"`; OpenCode gets
   `package: "@opencode/ai/providers/openai-compatible"`. Both servers already
   answer `/v1/models` (discovery depends on it). No Anthropic-dialect path in
   v1.
3. **Model entries: upsert active, never delete.** Each Switch adds/updates the
   provider block and the switched model's entry only. Entries the user
   hand-added or previously switched survive; nothing under our provider id is
   ever removed.
4. **Namespaced provider ids.** Both tools use `localswap-<slug>` where slug is
   the provider name lowercased, non-alphanumerics collapsed to `-`. Never a
   built-in id (`anthropic`, `openai`, …). The slug is stable across switches;
   renaming a provider in Model Switch creates the new id and leaves the old
   block in place (harmless, user can prune).
5. **Scope of managed keys.** For Pi: only `providers.localswap-*`, its
   `models[]` entries, and `defaultProvider`/`defaultModel`. For OpenCode: only
   `providers.localswap-*`, its `models` entries, and top-level `model`. Every
   other key in every other file is preserved (existing JSONValue round-trip).

## Architecture contract

New core protocol (ModelSwitchCore):

```swift
public protocol AgentConfigWriter: Sendable {
    var target: AgentTarget { get }            // .claude | .pi | .opencode
    func isInstalled() -> Bool
    func snapshot() -> AgentSnapshot?          // current baseURL+model, if any
    func apply(_ request: AgentApplyRequest) throws -> AgentApplyResult
}

public struct AgentApplyRequest: Sendable {
    public var provider: ProviderConfiguration
    public var modelID: String
    public var contextTokens: String
}
```

- `ClaudeCodeAdapter` wraps today's `SettingsMapping` + `SettingsStore` +
  `ProviderApplier` unchanged.
- `PiAdapter` / `OpenCodeAdapter` merge via `JSONValue` (order-preserving).
- Shared backup/atomic-write helper extracted from `SettingsStore`
  (timestamped `.bak` next to each target dir, keep 20, preserve file mode).
- `SwitchRequest` gains `targets: [AgentTarget: TargetSettings]`; the
  `.writingSettings` phase loops enabled targets and emits one sub-step each.
  `SwitchSuccess.backup` becomes `[AgentApplyResult]`. If a later target fails
  mid-loop, earlier writes stand and the failure message names every file's
  outcome (load already succeeded; rolling back files is not attempted).
- `~/.model-switch.json` schema v2:

```json
{ "version": 2,
  "providers": [ … ],
  "targets": {
    "claude":   { "enabled": true },
    "pi":       { "enabled": false, "agentDir": null },
    "opencode": { "enabled": false, "configURL": null }
  } }
```

  Missing `targets` (v1 file) migrates to the defaults above. `agentDir` /
  `configURL` are overrides; null uses the discovered default (incl.
  `PI_CODING_AGENT_DIR` when set in the app environment).

## Safety rules (all targets)
- Settings files are written **only after** the model load is verified —
  unchanged global invariant.
- Never write: `~/.pi/agent/auth.json`, OpenCode project-local
  `opencode.json(c)` (project scope shadows global — surface as a warning
  instead, same treatment as `settings.local.json` today), any
  `providers.json`.
- OpenCode JSONC comments: `JSONValue` cannot preserve `//` comments. If the
  global config parses as JSON we rewrite it; if it fails to parse (comments
  present) we refuse, show the reason, and offer a one-click "move your config
  to plain JSON" path. No silent comment stripping.
- Every write is backed up first; masked keys only in UI, never logged.

## Non-goals (v1)
- Per-target timeout/small-model equivalents (no clean mapping; Claude keeps
  `API_TIMEOUT_MS`/`ANTHROPIC_SMALL_FAST_MODEL`).
- Pi `maxTokens`/`reasoning`/`cost` per model — entry gets id + contextWindow
  only; user edits the rest by hand and we preserve it.
- Uninstall/cleanup flow (removing our provider blocks from both tools).
- Writing opencode model `limit` blocks — confirm exact field in Stage 1
  against the schema; if absent, context is simply not expressed there yet.

## Stages
1. **Core adapters** — protocol, three adapters, shared file-edit helper, unit
   tests per adapter (temp dirs, same style as `ProviderApplierTests`).
2. **Engine + config v2** — targets on `SwitchRequest`, multi-write phase,
   migration, fixtures gain fake pi/opencode dirs.
3. **UI** — target toggles with current-model readouts, generalized settings
   sheet, confirm sheet lists every file/key path, per-tool restart reminder.
4. **Hardening + docs** — install detection, shadowed-config warnings,
   README files-owned table + troubleshooting, live end-to-end against sushi
   and oMLX.

## Risks
- Schema drift: Pi and OpenCode both ship fast. Mitigation: merge-preserving
  writes, namespaced ids, version probes in Stage 4 tests, adapters isolated
  per tool.
- OpenCode legacy `provider` key present while we write `providers`: both are
  parsed and legacy wins ambiguity risk — detection should warn when the user
  has a legacy block with the same model reference.
- `pi` env interpolation of apiKey: we write literal keys (schema-legal); if
  the user later converts to `$ENV`, we preserve it (upsert only touches
  baseUrl/apiKey/model entry fields it manages).

## Stage 1 outcome (2026-11-29, done)
- Landed: `AgentConfigWriter.swift` (protocol + types + slug + OpenAI `/v1`
  helper), `JSONFileEdit.swift` (shared backup/atomic-write cycle;
  `SettingsStore.apply` now forwards to it — all 85 tests green),
  `ClaudeCodeAdapter.swift`, `PiAdapter.swift`, `OpenCodeAdapter.swift`, plus
  `PiAdapterTests` / `OpenCodeAdapterTests` / `ClaudeCodeAdapterTests`.
- Live-verified against installed tools with the exact bytes the adapters
  write: Pi lists `localswap-*` models with `/` in the id and numeric
  `contextWindow`; OpenCode lists `localswap-probe/beamster/GLM-5.3-Flash/2.4bpw`
  with `limit.context` accepted. The OpenCode non-goals line about `limit`
  is superseded: `limit.context` is written when numeric.
- Context semantics note: `ProviderConfiguration.contextTokens(for:)` never
  returns empty (hard 262144 fallback), so `contextWindow`/`limit.context`
  are omitted only when every source is non-numeric (e.g. default "128k").
- Stage 2 next: targets on `SwitchRequest`, multi-write `.writingSettings`
  phase, config schema v2 + migration, fixture dirs.

## Stage 2 outcome (2026-11-29, done)
- Landed: `AgentTargetSettings` (enabled + `agentDir`/`configURL` overrides,
  `~`-expanded) and `AgentTargets.writer(for:claudePaths:settings:)` factory in
  `AgentConfigWriter.swift`; `SwitchRequest.targets`
  (`[AgentTarget: AgentTargetSettings]`, default = Claude-only, so existing
  behavior is unchanged); `.writingSettings` now loops
  `AgentTarget.allCases` in fixed order and emits one step per enabled target;
  `SwitchSuccess.backup` → `SwitchSuccess.results: [AgentApplyResult]`
  (`backup` survives as a Claude-only convenience computed property);
  `SwitchFailure.results` carries the writes that landed before a partial
  failure, message names every file ("… already written: <paths>"); earlier
  writes are never rolled back (load already succeeded).
- Config schema v2: `ModelSwitchConfig.targets` + `enabledTargets`; load
  merges stored `targets` over defaults (missing key or missing `targets`
  block = v1 → Claude-only), unknown target ids ignored; save always writes
  `version: 2` with the full targets block (nil overrides omitted, sorted
  keys). A v1 file keeps its stored `version` until first save.
- Fixtures: `Fixtures.fixtureTargets(support:)` enables all three targets
  pointed inside the fixture root (`pi-agent/`, `opencode/opencode.json`);
  fresh fixture configs save as v2. An existing fixture `model-switch.json`
  is left alone (v1 semantics until regenerated).
- App wiring: `AppModel.startSwitch` passes `config.targets`; progress sheet
  lists every written file + backup per target. UI toggles/readouts stay in
  Stage 3.
- Tests: 95 total (`MultiTargetSwitchTests`: order, per-target steps, partial
  failure keeps earlier writes, disabled targets never opened, default
  request = Claude only; `ModelSwitchConfigV2Tests`: v1 migration, round-trip,
  unknown keys, tilde expansion, factory overrides, fixture targets).
- Stage 3 next: target toggles + current-model readouts in the main window,
  "Agent Settings…" sheet, confirm sheet lists every file/key, shadow
  warnings, per-tool restart reminder.

## Stage 3 outcome (2026-11-29, done)
- Landed: `AgentConfigWriter.configFiles` (paths each target touches);
  `AgentTarget.restartNote` + `scopeNote(toolProviderID:)`;
  `AgentDiagnostics.status(for:claudePaths:settings:)` →
  `AgentStatus{installed, snapshot, warning}` (not-plain-JSON detection for
  Pi/OpenCode; Claude parse problems keep surfacing via `settingsError`).
- Sidebar: "Agent settings · switch targets" block — checkbox per target
  (`setTargetEnabled` saves the v2 registry immediately) with per-target
  readout: current model (monospaced, hover shows provider/base URL),
  "not detected", "not configured", or orange warning when enabled and the
  config would be refused. Warnings also roll up into the banner area.
- `ClaudeSettingsSheet` → `AgentSettingsSheet` (git mv): provider/model/
  context form kept; adds "Apply to" target picker (default = enabled
  targets, snapshot readouts per row) and calls
  `AppModel.applyAgentSettings(targets:)` — direct rewrite without a server
  load, same partial-failure reporting as the engine (`already written:
  …`). `applyClaudeSettings` is gone; result view lists every written file +
  backup per target. Sheet/menu renamed "Agent Settings…" (window, app
  menu, menu bar).
- Confirm sheet: title adapts ("Switch Claude to" only when Claude is the
  sole target) and lists, per enabled target, the managed key scope and the
  exact file paths to be written. Footer switch button names every enabled
  tool. `saveProvider` now fans the active provider's URL/key edit out to
  the other enabled targets (Claude env path unchanged).
- `restartReminder` composes one line per enabled target from
  `restartNote`; used by the reminder box and "Copy reminder".
- Tests: 101 total (+6 `AgentDiagnosticsTests`). Project-local
  `opencode.json` shadow detection and the legacy-`provider` collision
  warning are not detectable from a GUI process (unknown agent cwd) —
  moved to Stage 4 as README troubleshooting guidance instead of a banner.
- Stage 4 next: install detection polish, README files-owned table +
  troubleshooting (shadowing, commented configs), live end-to-end.

## Stage 4 outcome (2026-11-29, done except user-side live switch)
- Install detection: `AgentToolLocator.findBinary(for:environment:extraDirs:)`
  searches PATH plus `~/.local/bin`, `~/.opencode/bin`, `/usr/local/bin`,
  `/opt/homebrew/bin` (GUI PATHs are short). `AgentStatus` gains
  `binaryFound` (separate from config-dir `installed`) and `advisory`
  (non-blocking). Sidebar/sheet readouts distinguish: model · not configured ·
  no config yet (binary, no config dir) · not detected (neither).
- OpenCode legacy collision advisory: diagnostics flags provider ids present
  in both legacy `provider` and current `providers` blocks; shown in the
  banner area and inline when the target is enabled. Project-local
  `opencode.json` shadowing stays documentation-only (undetectable from a
  GUI process) — README troubleshooting.
- README: multi-agent intro + features, opt-in flow, files-owned table with
  Pi/OpenCode rows (incl. "auth.json never touched", per-tool backups),
  schema v2 with `targets` + migration semantics, fixture mode now fakes all
  three tool configs, troubleshooting: comment refusal, shadowed project
  config, legacy collision, renamed-provider stale block, uninstall recipe.
- Bug found by the fixture smoke run and fixed: `Fixtures.makeConfig(targets:)`
  accepted the parameter but did not pass it to the config init, so fresh
  fixtures saved Claude-only targets. Regression test
  `testFixtureMakeConfigCarriesFixtureTargets`.
- Live verification (read-only, this machine): binaries `claude`, `pi`,
  `opencode` all found in the locator's expected dirs; real
  `~/.model-switch.json` is v1 → loads as Claude-only defaults (upgrade is a
  no-op until the user enables a target); `~/.pi/agent/models.json` and the
  global OpenCode config do not exist yet → first opt-in switch creates them
  (creation path proven by Stage 1 adapters + Stage 2 engine tests); fixture
  app launched clean (7 s, no crash) and regenerated its registry as v2.
- Remaining for the user: first real end-to-end switch with sushi/oMLX up
  (servers were down during this session; port probes 12345/4200 closed on
  loopback). Steps: enable Pi/OpenCode toggles → switch a loaded model →
  confirm sheet lists all three targets → `pi --list-models` /
  `opencode models` show the `localswap-*` entry.
