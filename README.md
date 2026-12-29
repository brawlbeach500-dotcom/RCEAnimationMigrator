# RCE Animation Migrator (Studio Plugin)

> # ⚠️⚠️ ARCHIVE WARNING: READ THIS FIRST ⚠️⚠️
>
> ## This plugin will be ARCHIVED on **30 January 2027**
>
> - On that date this repository will be set to **READ-ONLY** and **ARCHIVED**.
> - After archiving, **no further changes, bug fixes, or releases** will be published here.
> - The automatic release workflow will **stop running**.
> - The plugin keeps working after archiving, and the repository and its releases stay available to download.
> - Download the latest release and make sure your local copy works **before** 30 January 2027.
> - If you depend on this tool for ongoing work, plan a replacement or a fork before that date.

---

## Support

Support for this plugin continues after the archive date (30 January 2027). Because of my workload,
support may be limited and slow.

- **Where to ask:** contact **prismatictobiasderallerechte** on Discord. This is the only support contact for this plugin.
- **Please don't contact** other members or helpers in the chuhkee sell Discord, or chuhkee himself, for help with this plugin. They are not support contacts for it, so please don't reach out to them about it.

---

Recursively publishes `KeyframeSequence` instances from:

```
ReplicatedFirst["Animations To Reupload"]
```

and rewires the matching `Animation.AnimationId` at the same relative path under:

```
ReplicatedStorage.RCE_Engine.Animations
```

Folders are matched by name/path and created automatically in the destination if missing.
Existing `Animation` instances at the destination are overwritten in place (their `AnimationId`
is updated to point at the freshly-published asset).

This is a first-party dev tool: it only ever touches instances inside the place you have open
in Studio, using your own logged-in publish permissions. No cookies, no external HTTP calls.

---

## Important: this must be installed as a Local Plugin, not published to the Marketplace

**Do not use Studio's "Configure/Publish as Plugin" flow to publish this to the Roblox Plugin
Marketplace.** Marketplace-published plugins run in a more restricted Studio sandbox than local
plugins, and this tool relies on calling `AssetService:CreatePlatformContentAsync` directly on your own
logged-in session to publish assets under your account/group. That will not work reliably (or at
all) from a plugin installed through the Marketplace — this is a **local-only** dev tool.

The supported install path is always one of:

- **Option A below** — copy `src/init.server.lua` straight into your local Plugins folder, or
- **Option B below** — build it with Rojo into an `.rbxm`, insert that `.rbxm` into a place, then
  right-click it in the Explorer and choose **Save as Local Plugin**.

Both end with the plugin registered locally in Studio's own Plugins Folder — never through the
Marketplace.

---

## Important: group-owned games must publish to the Group, not a personal account

**If the place you have open is owned by a Group, you must set "Upload to" to that Group.**
Publishing under "My Account (User)" is broken for group-owned games — every upload will fail.
This isn't optional or a preference, it's a hard requirement tied to how the place itself is owned.

The plugin detects this automatically: on first open, a group-owned place defaults to **Group**
with the correct Group ID filled in. If the destination does not match the place owner, the
automatic checks show a red item with a **"Use this Group"** button that fixes it in one click.
If you ever see repeated `PermissionDenied`-style failures, this is the first thing to check.

---

## Quick start walkthrough

Full step-by-step from a fresh Studio install to your first migration run:

1. **Open your place** in Roblox Studio (the one containing both
   `ReplicatedFirst["Animations To Reupload"]` and `ReplicatedStorage.RCE_Engine.Animations`).
2. **Allow local plugin uploads:** File → Studio Settings → **Advanced** → turn on
   **"Allow Local Plugins To Create Assets"**. Roblox turned this on-off gate on in December 2026;
   it is off by default and every upload fails without it (see Troubleshooting).
3. **Restart Studio completely** if uploads still fail after turning the setting on.
4. **Reopen the same place.**
5. **(Optional) Check "Allow HTTP Requests"** — Home tab → Game Settings → Security. This plugin's
   publish calls go through `AssetService:CreatePlatformContentAsync`, a native engine API, not
   `HttpService`, so it isn't a confirmed requirement for this plugin specifically. It's harmless
   to have on regardless, and worth checking if you run other HTTP-based tools in the same place.
6. **Install the plugin:** copy `src/init.server.lua` into your local Plugins folder (Plugins tab
   → Plugins Folder — see "Option A" below for the exact steps), then restart Studio once more so
   it loads.
7. **Open the panel:** Plugins → Animation Migrator. The plugin checks your place, scans the
   source folder, and shows whether it is ready to migrate.
8. Pick **User** or **Group** as the destination (a group-owned place is pre-filled with its
   Group ID). Click **Start Migration** and confirm. Publishing starts at once.

The rest of this README covers each of these steps (and the Rojo-based install path) in more
detail.

---

## Required one-time setup: allow local plugins to create assets

This plugin publishes animations using `AssetService:CreatePlatformContentAsync`, Roblox's new
unified Luau API for programmatic asset creation (released in December 2026). It replaces
`CreateAssetAsync` and reports failures as Structured Errors (a table with `Code`, `Message`,
and extra fields). Studio has a permission gate for local plugins:

1. In Studio: **File → Studio Settings → Advanced**.
2. Turn on **"Allow Local Plugins To Create Assets"**.
3. If uploads still fail, restart Studio and reopen the place.

If you skip this, every upload fails with a `NotAllowed` error with `Reason = "SettingOff"`.
The error message names the setting. The terminal log shows it as
`NotAllowed: <message> (NotAllowed / SettingOff)`.

The plugin detects this error and stops the run at once. It keeps all unfinished animations and
tries again automatically every 10 seconds (each try costs one upload call). After you turn the
setting on, the next try continues the migration on its own. You can also click **Retry now (N)**
to try at once, or **Cancel** to stop auto-retry.

The start screen also checks this setting automatically. Studio has no API to read the setting
directly, so the plugin sends one test `CreatePlatformContentAsync` call with a Folder as the
object for an Animation asset. A Folder is not an animation, so that call can never upload an
asset. If Studio answers `NotAllowed` / `SettingOff`, the **Publish API** check turns red, the
start button stays locked, and the banner says to turn the setting on. Turn it on, then click
**Re-check** (or reopen the panel) to run the check again. The result is printed in the Output
window as `[RCE Migrator] Upload permission probe: ...`.

---

## Option A — Fastest: just copy the script (no build tools needed)

1. Open `src/init.server.lua` in this project.
2. Copy its entire contents.
3. In Roblox Studio: **Plugins tab → Plugins Folder** (opens your local plugins directory).
4. Create a new file there named `RCEAnimationMigrator.lua` and paste the code in.
5. Restart Studio (or use **Plugins → Manage Plugins → Reload**).
6. A new **"RCE Animation Migrator"** toolbar section with an **Animation Migrator** button
   appears — click it to open the panel.

## Option B — Build with Rojo (recommended if you'll keep editing this)

### Prerequisites
- Install Rojo: https://rojo.space/docs/v7/getting-started/installation/

### Build a standalone plugin file
```bash
rojo build default.project.json --output RCEAnimationMigrator.rbxm
```

You now have `RCEAnimationMigrator.rbxm` — an ordinary Roblox model file, **not yet a plugin**.
Turn it into a local plugin like this:

1. Open any place in Studio (a scratch/empty one is fine — you'll remove this model from it after).
2. Insert the model into the place: right-click **Workspace** (or anywhere) in the Explorer →
   **Insert from File...** → pick `RCEAnimationMigrator.rbxm`. (Drag-and-drop the file onto the
   Explorer/Viewport works too.)
3. Select the inserted `RCEAnimationMigrator` item in the Explorer, **right-click it**, and choose
   **Save as Local Plugin**.
4. Delete the item from the place now (it's no longer needed there — it's saved separately as a
   plugin) and restart Studio, or use **Plugins → Manage Plugins → Reload**.

Studio writes the plugin into your local Plugins folder for you as part of step 3 — you don't need
to touch that folder manually with this method. This is the officially-supported way to turn a
built `.rbxm` into a real local plugin (as opposed to just dropping the raw file in the Plugins
folder, which also works but skips Studio's own plugin registration).

### Or live-sync while developing
```bash
rojo serve default.project.json
```
Install the Rojo plugin from the toolbox and click **Connect** to stream changes live.

## Option C — Download a pre-built release

Every tagged release on this repo's [Releases page](../../releases) is built automatically by
GitHub Actions and contains exactly one file: `RCEAnimationMigrator.rbxm`. Download it and follow
steps 1–4 under **Option B → Build a standalone plugin file** above (insert it into a place, then
right-click → **Save as Local Plugin**) — no need to install Rojo yourself.

---

## Using the panel

The panel is one automatic screen. No tabs, no wizard, no theme setting.

### Automatic checks

Every check runs by itself when the panel opens, when you change the destination, and when the
source folder changes. A banner at the top says **"Ready to migrate N animation(s)."** or shows
what is missing:

- **Publish API and upload permission:** detects `AssetService:CreatePlatformContentAsync` and checks
  that **"Allow Local Plugins To Create Assets"** is on. The check runs a test
  `CreatePlatformContentAsync` call with a Folder as the object for an Animation asset, so it
  never uploads anything. If the permission is off, the check turns red,
  **Start Migration** is blocked, and a **Copy steps** button copies the enable/restart
  instructions to the clipboard. Turn the setting on and click **Re-check**.
- **Destination and place ownership:** detects whether the place belongs to a Group. A wrong
  destination shows a **Use this Group** button that sets the correct Group ID in one click.
- **Plugin version (GitHub update check):** asks GitHub for the latest release of this repo and
  compares it with the build you have. When a newer release exists, the check turns red,
  **Start Migration** is blocked, and a **Copy link** button copies the releases page URL. Old
  versions may not work correctly, so download the latest release, replace your local plugin,
  and restart Studio. If GitHub cannot be reached (offline, rate limit), the check turns yellow
  with a warning and the migration still works.
- **Source folder:** checks `ReplicatedFirst["Animations To Reupload"]`.
- **Animations to migrate:** shows how many `KeyframeSequence` instances were found.

The destination folder `ReplicatedStorage.RCE_Engine.Animations` is created automatically when
missing. The **Re-check** button repeats the checks at any time.

### Destination

Choose **User (my account)** or **Group**. Choosing Group shows a Group ID field. Your choice and
the Group ID are remembered between sessions. For a group-owned place, Group is selected and the
Group ID is filled in for you.

### Start Migration

Click **Start Migration**. If the place is not ready, the banner says exactly what to fix. When it
is ready, a confirmation dialog shows how many animations will be published and where. Click
**Yes, start migration**. Nothing is published before you confirm.

The panel then switches to the run view. The top half is a **summary card**:

- **Status line** shows what is happening right now (starting, migrating N of M, retrying,
  cancelling, complete, finished with errors).
- **Progress bar** tracks overall completion.
- **Stat tiles** show Success / Failed / Remaining / Retries.
- **Elapsed** line shows time used and how many items are retrying now.
- **Buttons**: **Cancel**, **Retry now (N)**, **Back to overview**, **Show terminal**.

The bottom half is a **terminal** with the logs. It is hidden by default. Click **Show terminal**
to open it and **Hide terminal** to close it. The log lists every result and is mirrored to the
Output window. Failed items show the error message. Click a line to expand the full per-attempt
error history.

When a run ends with failed items, **Retry now (N)** retries only those items. If the run stopped
because the upload permission is off, the plugin **retries automatically** every 10 seconds (see
below). **Cancel** stops auto-retry. **Back to overview** returns to the main screen.

---

## Speed, pacing, and automatic retries

**Animations publish up to 16 at a time.** Sixteen workers take animations from the list, so a
batch finishes fast. Each worker waits 0.05 seconds after a success before it takes the next
animation. Change `MAX_PARALLEL` and `PUBLISH_INTERVAL` at the top of
`src/init.server.lua` to tune this. Lower `MAX_PARALLEL` if rate limits show up often.

**Temporary upload failures retry automatically inside the run.** Rate limits (`RateLimited`),
network errors (`UploadFailed`, `Unknown`) and similar errors do not stop the run. The plugin
waits and tries the same animation again: 2s, 4s, 8s, 16s, then 30s between attempts, up to 8
attempts per animation. When Studio returns `RetryAfter`, the plugin waits that long instead
(capped at 60s). The status line shows how many items are retrying, and the log shows each retry.
No click is needed.

**Permanent errors fail the item at once.** `InvalidArgument`, `PermissionDenied`, `TooLarge` and
`UnsupportedContext` cannot be fixed by retrying, so the item is marked **FAILED** and the run
continues with the next animation. An animation that used all 8 attempts is also marked
**FAILED**, kept in the list, and the run continues. **Retry now (N)** retries failed items by
hand.

**A setup error stops the run and retries by itself.** If uploads are not allowed yet (the
permission check fails), the plugin stops the run at once, keeps the remaining animations, waits
10 seconds and starts one test upload. It repeats this every 10 seconds. The status line shows a
countdown. Click **Cancel** to stop auto-retry. A cancelled run does not auto-retry.

The stats bar shows **"Retrying now"** (items past their first failed attempt) and **"Retries"**
(a running count for the batch). Destination `Animation.AnimationId` values are only updated on
actual success, so nothing is left half-migrated.

**Honest expectation-setting:** the real ceiling on throughput is Roblox's server-side rate limit
for asset creation, which isn't publicly documented and can vary — firing everything at once may
mean a large batch sees a wave of retries in the first few seconds before things settle, rather
than a smooth ramp. It should still finish faster overall for most batch sizes since there's no
artificial pacing at all, but for very large batches (hundreds of animations) that wave of retries
is expected behavior, not a bug — watch "Retrying now" in the stats bar rather than assuming
something's wrong.

---

## Troubleshooting

**"Update required" on the plugin version check**
Your local plugin is older than the latest GitHub release. Download the newest
`RCEAnimationMigrator.rbxm` from https://github.com/brawlbeach500-dotcom/RCEAnimationMigrator/releases/latest,
replace your local plugin with it (see Option B or Option C above), and restart Studio. The check
runs again on startup and on **Re-check**. If you just published a new release yourself, make
sure its tag is higher than `PLUGIN_VERSION` in `src/init.server.lua` (the release workflow copies
the tag version into that line before it builds).

**"Could not check GitHub for the latest version" in the plugin version check**
The plugin could not reach GitHub (no internet, firewall, or GitHub API rate limit). You can
still migrate. Click **Re-check** later to try the update check again.

**`NotAllowed` error with `Reason = "SettingOff"` (message names "Allow Local Plugins To Create Assets")**
Turn on **File → Studio Settings → Advanced → Allow Local Plugins To Create Assets**. If the
plugin was open before you changed it, restart Studio. The plugin stops the run at once on this
error, keeps the remaining animations, and retries automatically every 10 seconds. Click
**Retry now (N)** to try at once.

**`PermissionDenied` or `UploadFailed` error code**
First check whether this place is owned by a Group and you're uploading under **User**
instead — that's broken and will always fail for a group-owned game. The automatic checks flag
this with a **Use this Group** fix; see "Important: group-owned games..." near the top of this
README. If that's not it, the logged-in Studio account may not have permission to publish
assets for this place/group — confirm you can publish an animation manually via Studio's built-in
Animation Editor (Avatar tab → Animation Editor → open a KeyframeSequence → Publish) to rule out
account-level issues, and if using Group upload, confirm your account has asset-creation
permissions in that group.

**Some items fail partway through a large batch**
Temporary errors (for example `RateLimited` or `UploadFailed`) retry automatically inside the run
with backoff up to 8 attempts (watch "Retrying now" and "Retries" in the stats bar). Items that
still fail are listed as FAILED in the log with the error code and message (`Code: Message`). If
many items fail with a permanent code, check your account/group publish permissions. Click
**Retry now (N)** to retry failed items.

**I pressed Cancel and now some animations are missing / not migrated**
Expected — Cancel stops retries. Anything that had not succeeded yet is kept, and
**Retry now (N)** appears. Click it to finish only those items.

**Start Migration does nothing**
It no longer fails silently. If the place is not ready, the banner shows the reason in red. If the
migration cannot start, the reason is shown in the banner and written to Output. If a run is
already in progress, the button is hidden behind the progress view.

**The panel doesn't show up / toolbar button does nothing**
Check Output for `[RCE Migrator] Plugin loaded. Open the panel from the Plugins toolbar.` on
Studio startup. If you don't see it, the file likely isn't in the right Plugins folder location,
or Studio needs a restart after adding it.

**I published this to the Roblox Plugin Marketplace and publishing/uploads fail or the plugin
misbehaves**
Expected — see "Important: this must be installed as a Local Plugin" near the top of this README.
Marketplace-published plugins run with more restricted permissions than local ones and this tool
is not designed to run that way. Uninstall the marketplace version and install it locally instead
(Option A, Option B, or Option C).

---

## Automated builds & releases (GitHub Actions)

Three workflows live under `.github/workflows/`:

- **`build.yml`** — pure build check. Runs `rojo build` on every push (any branch) and PR to catch
  build breakage. Doesn't tag or release anything.
- **`release.yml`** — auto-versioning. **Every push to `main` automatically bumps the patch
  version by one** (e.g. `v1.0.1` → `v1.0.2`), builds `RCEAnimationMigrator.rbxm`, and publishes it
  as a GitHub Release with that `.rbxm` as the **only** attached file (see Option C above). You
  don't need to tag anything yourself for normal changes. Before the build, the workflow writes
  the release version into the `PLUGIN_VERSION` line of `src/init.server.lua`, so the built plugin
  always knows its own version and can compare it with the latest release.
  - To push to `main` **without** cutting a release (e.g. a docs-only change), put
    `[skip release]` anywhere in the commit message.
  - To intentionally jump to a specific version instead of the automatic patch bump (a minor or
    major release), push a tag yourself and that exact version is used instead:
    ```bash
    git tag v1.1.0
    git push origin v1.1.0
    ```
- **`lint.yml`** — syntax/validity checks: `default.project.json` is valid JSON, every workflow
  file is valid YAML and passes [actionlint](https://github.com/rhysd/actionlint), and
  `src/init.server.lua` parses as valid Luau (via `luau-analyze`, checking for real syntax errors
  only — it doesn't know Roblox's own globals like `game`/`plugin`, so it ignores those).

---

## File structure

```
RCEAnimationMigrator/
├── .github/
│   └── workflows/
│       ├── build.yml       # CI build check (every push/PR)
│       ├── release.yml     # auto-versioning + tagged GitHub Releases
│       └── lint.yml        # JSON/YAML/Luau syntax checks
├── default.project.json   # Rojo project manifest
├── src/
│   └── init.server.lua    # entire plugin -- GUI + migration logic
└── README.md               # this file
```
