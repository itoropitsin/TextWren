# AGENTS.md

Notes for AI coding agents (and people) working on TextWren (called TinyAI before 2.1.0). The user-facing documentation is in
[README.md](README.md). This file covers how to build, test, ship and change the code safely.

## Project at a glance

- **Naming.** Users see **TextWren**. Internal names keep **TinyAI**, so existing installs keep
  their settings, Keychain items, permissions and models: the Xcode target, schemes and Swift
  module, the `TinyAI/` folders, bundle ID `IT.TinyAI`, the Keychain service, the log subsystem,
  and `~/Library/Application Support/TinyAI`. Do not rename them without a migration.
- A native macOS app in SwiftUI and AppKit, for macOS 14.6+. The project uses Swift 5 language
  mode with Xcode 27.
- Every source file sits flat in `TinyAI/`. There are no packages or subfolders.
- Tests use Swift Testing (`import Testing`, `@Test`, `#expect`) in `TinyAITests/`. UI tests use
  XCTest in `TinyAIUITests/`.
- Native engines are prebuilt frameworks in `Vendor/`, which git ignores. The build downloads them:
  - `scripts/fetch_transcribe_cpp.sh` downloads transcribe.cpp for local speech-to-text.
  - `scripts/fetch_llama_cpp.sh` downloads llama.cpp for the on-device text model.
  - Both scripts pin a release and check its SHA-256.
- The GitHub repository is public. Anything pushed, including this file, is visible to everyone.

## Shipping a change

The maintainer's agents do all of this without asking:

1. Start from a clean, current `main`: `git pull --rebase`.
2. Make the change, with tests. Update the README in the same commit when features, settings or
   the model list change.
3. Pass the [required checks](#test). If the UI changed, or users will notice the change, also run
   the UI tests now.
4. For a code change, raise the [build number](#versions) and
   [install the app](#install-on-the-maintainers-mac). If step 6 will release this change, raise the
   version in the same commit. Skip this step when only docs, tests or CI changed.
5. Commit and push to `main`, then [watch CI](#github).
6. If users will notice the change, [publish a release](#releases) once CI is green.

Outside contributors open a pull request instead and skip steps 4 to 6.

## Test

Full Xcode is required, not only the Command Line Tools. If `xcode-select` points at the CLT, as it
does on the maintainer's Mac, run `export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`
first. Shell variables may not survive between an agent's commands, so set it in every call that
runs `xcodebuild`.

**Required for every code change.** CI runs the first two on every PR and every push to `main`.

```bash
# Unit tests (no signing certificate needed)
xcodebuild test -scheme TinyAI-UnitTests -destination 'platform=macOS' \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual CODE_SIGNING_REQUIRED=NO DEVELOPMENT_TEAM=

# The app via swiftc, without installing it
zsh scripts/build_and_install.sh --build-only

# Only when the installer or compare_releases.awk changed; CI does not run this
zsh scripts/test_build_and_install.sh
```

- To run one suite while working, add `-only-testing:TinyAITests/ModelCatalogTests`.
- xcodebuild prints a line saying XCTest executed 0 tests. Swift Testing reports separately:
  look for `Test run with N tests ... passed`.
- Tests that need downloaded speech or text models skip themselves when the models are missing.
  CI has no models, so run the unit tests on a Mac that has them after changing `LocalLLM.swift` or
  `LocalTranscription.swift`.
- A fresh clone or git worktree has no `Vendor/`. Run both fetch scripts first, or let the Xcode
  build phase run them.
- Fix a bug together with a test that fails without the fix, when it can be tested.

**UI tests: after UI changes and before every release.** CI does not run them. They open the app
and take over the mouse and keyboard, so tell the user right before you start them.

```bash
xcodebuild test -scheme TinyAI-UITests -destination 'platform=macOS' \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual CODE_SIGNING_REQUIRED=NO DEVELOPMENT_TEAM=
```

**Manual checks.** Automated tests do not cover global hotkeys, Replace in other apps, the
microphone or the menu bar. After changing those, try them in the installed app. For formatting,
use the samples in `scripts/manual-test-kit.html`. Say in your report what you could not check.

Logs from the installed app:

```bash
/usr/bin/log show --last 5m --predicate 'subsystem == "IT.TinyAI"' --style compact
```

## Versions

The version lives in two places that must match:

- `version` and `build_number` at the top of `scripts/build_and_install.sh`;
- `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in `TinyAI.xcodeproj/project.pbxproj`, in all
  three configurations of the app target (Debug, Release, UITesting). The test targets stay at
  1.0 (1).

`build_and_install.sh` stops if they differ, but it reads only the Release configuration. Check the
others yourself:

```bash
grep -E 'MARKETING_VERSION|CURRENT_PROJECT_VERSION' TinyAI.xcodeproj/project.pbxproj | sort | uniq -c
```

When to change them:

- **Build number:** raise it by one for every code change. It never goes back or restarts. A
  `git revert` also restores the old number, so raise it above the reverted one and install again.
- **Version:** raise it only for a release. Use a patch version (2.1.x) for fixes and small
  additions such as new models, and a minor version (2.x.0) for new features.
- If another agent took your number, use the next free one after `git pull --rebase`. Then amend your
  unpushed commit, including the number in its subject, and install again.

## Install on the maintainer's Mac

```bash
zsh scripts/build_and_install.sh
```

- The script builds, signs, quits the running app, replaces `/Applications/TextWren.app` and starts
  it again. If the new build does not start, it puts the previous one back. In that case fix the
  problem before you commit.
- It refuses to replace the same or a newer version ("Install cancelled: … already installed or
  newer"). Bump the build number. Do not delete the installed app to get around this.
- It signs with the `TinyAI Local Code Signing` certificate, so macOS keeps the Accessibility and
  Microphone grants. That certificate works only on this Mac. Never use it for published builds.
- This build is arm64 only. The release build is universal.

## GitHub

- **Work on `main`.** Use a branch or worktree only for work that really runs in parallel. Merge it
  into `main` yourself, then delete the branch locally and on GitHub, and remove the worktree.
- **Push as soon as the checks pass.** Leave no uncommitted or unpushed work behind. If the push is
  rejected, run `git pull --rebase`, test again and push. Never force-push `main`.
- **Commit messages.** The subject is in the imperative, with the build in brackets for code
  changes, such as `Retry a model request once when the connection drops (build 107)` or
  `Fix … (2.1.1 build 108)` when the version changes. The body says what was wrong and why this
  fixes it.
- **Watch CI after every push.** `main` is not protected, so nothing else stops a broken build:

  ```bash
  until id="$(gh run list --workflow tests.yml --commit "$(git rev-parse HEAD)" \
    --json databaseId --jq '.[0].databaseId')"; [[ -n "$id" ]]; do sleep 3; done
  gh run watch --exit-status "$id"
  ```

  If CI fails, fix or revert at once. Failed runs have `TestResults` attached. A newer push to `main`
  cancels the older run, and `gh run watch` reports that as a failure too. It is not one: watch the
  run of the newer commit and release from that commit.
- **Pull requests** are for outside contributors. Keep them small, and describe what changed, why,
  and how it was verified. CI must pass before merging.
- **Never commit** keys, `.env` files, personal data, or anything from `Vendor/` and `.build/`.

## Releases

Publish a release for every change users will notice, without asking. Refactoring, tests, docs and CI
alone do not need one. First check that:

- the version is raised in both places, committed and pushed;
- CI is green for exactly this commit, and the working tree is clean;
- the UI tests passed.

Build with Xcode, not with `build_and_install.sh`, and sign ad hoc:

```bash
version=X.Y.Z
products=.build/release/Build/Products/Release

rm -rf .build/release
xcodebuild build -scheme TinyAI -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath .build/release \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual CODE_SIGNING_REQUIRED=NO DEVELOPMENT_TEAM=
zsh scripts/sign_release_ad_hoc.sh "$products/TextWren.app"

# Expect the new version, and both x86_64 and arm64
/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$products/TextWren.app/Contents/Info.plist"
lipo -archs "$products/TextWren.app/Contents/MacOS/TextWren"

(cd "$products" && ditto -c -k --sequesterRsrc --keepParent TextWren.app TextWren.zip &&
  shasum -a 256 TextWren.zip > SHA256SUMS.txt)
```

Write the notes to `.build/release-notes.md`. Start from the previous release and keep its sections
(What's changed, Updating, Install, Full Changelog). Update the version in the heading and both
versions in the changelog link:

```bash
gh release view --json body --jq .body > .build/release-notes.md
git log --oneline "$(git describe --tags --abbrev=0)..HEAD"
```

Describe what users will notice, not the code. Then publish:

```bash
version=X.Y.Z
products=.build/release/Build/Products/Release

gh release create "v$version" "$products/TextWren.zip" "$products/SHA256SUMS.txt" \
  --target "$(git rev-parse HEAD)" --title "TextWren $version" --notes-file .build/release-notes.md
git fetch --tags
```

- Keep both file names. The README tells users to download `TextWren.zip`.
- If a published release is broken, publish a new patch version. Do not move the tag or replace the
  files.

## Rules that are easy to break

- **New Swift files must be added to `TinyAI.xcodeproj`.** The project uses explicit file
  references, not synchronized folders. `build_and_install.sh` compiles `TinyAI/*.swift` with
  `swiftc`, so a file missing from the project still builds there but fails in Xcode and CI.
- **MainActor by default.** `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` is set. Mark code that runs
  off the main thread as `nonisolated`. Examples are audio taps, the event-tap callback and the
  engines.
- **Imports are explicit.** `MemberImportVisibility` is on, so you must import the module that
  defines what you use. For example, `Timer.publish(...).autoconnect()` needs `import Combine`,
  even though SwiftUI is already imported.
- **Keep the two build paths in sync.** When you change Swift flags, upcoming features or linked
  frameworks in Xcode, change the `swiftc` call in `scripts/build_and_install.sh` too. The `swiftc`
  build does not compile the asset catalog, so draw images in code or use SF Symbols.
- **Do not use AppKit's HTML importer** (`NSAttributedString(html:)` and similar). It crashes on
  macOS 27 for HTML with links. Use `RichTextHTMLParser` and `RichTextHTMLSanitizer` in
  `RichTextPayload.swift`.
- **Never call `installTap` directly.** When the microphone changed since the engine was set up, it
  raises an Objective-C exception that Swift can't catch, and the app quits. Use `installTapOrThrow`
  in `AudioCapture.swift`, and replace the `AVAudioEngine` after a device change.
- **Keep `FirstMouseHostingView` concrete.** A generic `NSHostingView` subclass crashed the Swift 6.3
  Release optimizer.
- **Tests must not touch the user's settings.** Use `TinyAIRuntime.userDefaults` and check
  `TinyAIRuntime.isTestEnvironment`. Tests run with their own defaults suite and never prompt for
  permissions.
- **Secrets go to the Keychain** through `KeychainStore`. API keys, connection headers and OAuth
  tokens are never stored in `UserDefaults` or files.
- **Test data stays neutral.** Do not put real people, companies or private URLs in tests or UI
  placeholders.

## Where things are

| Area | Files |
| --- | --- |
| App entry, permissions, popup window | `TinyAIApp.swift`, `DraggableWindow.swift` |
| Main window | `MainTranslationView.swift` |
| Popup | `TranslationPopupView.swift` |
| Settings and Help | `SettingsView.swift`, `VoiceSettingsView.swift`, `HelpView.swift` |
| Menu bar icon and the popup under it | `StatusBarController.swift`, `StatusHUD.swift` |
| Global hotkeys (CGEvent tap) | `KeyboardMonitor.swift` |
| Model catalog, requests, prompts | `TranslationService.swift` (`ModelCatalog`, `LLMRequestPolicy`) |
| On-device text model (llama.cpp) | `LocalLLM.swift` |
| Model downloads, local speech-to-text | `LocalTranscription.swift` (`LocalModelManager`) |
| OpenAI speech-to-text | `OpenAITranscriptionClient.swift` |
| Voice flow | `VoiceCoordinator.swift`, `AudioCapture.swift`, `SpeechPlayer.swift`, `VoiceSettings.swift`, `VoiceSettingsStore.swift` |
| Agents and live mode (beta) | `AgentDispatcher.swift`, `AgentResponsePanel.swift`, `HTTPAgentClient.swift`, `MCPClient.swift`, `OAuthBrowserAuthorizer.swift`, `LiveAgentSession.swift`, `LiveProtocol.swift` |
| Rich text (HTML, RTF, Markdown) | `RichTextPayload.swift`, `MarkdownTextView.swift` |
| Paste and replace in other apps | `TextInserter.swift` |
| Keychain | `KeychainStore.swift` |
| Tests | `VoiceFeatureTests.swift` (voice, agents, live mode), `TinyAITests.swift` (everything else) |
| App icon | `design/textwren-icon.svg`, rendered by `scripts/export_app_icon.sh` (needs `rsvg-convert`) |

## Permissions

- **Accessibility** covers both the global event tap and text replacement. No separate Input
  Monitoring grant is needed.
- **Microphone** is needed for voice.
- Signatures matter for both grants. The release is ad hoc signed, so macOS may keep a stale
  entry for an older build. The README and the Settings text explain how to reset it.

## Style

- Code, comments, UI text, script output, commits, PRs and release notes are in English.
- Keep comments short and about *why*. Match the surrounding code.
- Model output has em dashes replaced with hyphens. Keep that behavior when you touch output
  handling.
- Keep each change small and focused.
