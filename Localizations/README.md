# FastPort localization

Both Xcode projects use individual catalogs. English is the development language. The other project localizations are `de`, `es`, `fr`, `hi`, `it`, `ja`, `pt-BR` and `zh-Hans`.

| Catalog | Target membership |
| --- | --- |
| `Localizable.xcstrings` | iOS/iPadOS viewer, macOS viewer, macOS host, widget extension and Watch app |
| `iOS/InfoPlist.xcstrings` | iOS/iPadOS viewer permissions |
| `iOS/AppShortcuts.xcstrings` | iOS/iPadOS Siri phrases |
| `MacHost/InfoPlist.xcstrings` | macOS Host permissions |

Copy Bundle Resources includes each applicable catalog once per target. The iOS permission strings follow the five usage descriptions in `iOS/Info.plist`. The Mac host uses all five descriptions from `Host/Info.plist` in both projects. Keep each shortcut parameter and the application name token exactly once where present in the original phrase. Translations can reorder these tokens.

## Verification

From the repository root with Xcode selected, run `Scripts/test-localizations.py`. It compiles all four catalogs with `xcrun xcstringstool` in a fresh temporary directory and compares all compiled tables to the source values. It also checks locale sets, translation states, ordered format tokens, duplicate JSON keys, permission keys and Siri tokens. Pass `--app path/to/FastPort.app` to validate phrases against the App Intents metadata from a built iOS viewer. Pass `--host 'path/to/FastPort Host.app'` to verify macOS permission strings. Both options check the final Info.plist defaults and every bundled InfoPlist.strings table.

For coverage, pass directories containing Swift frontend `.stringsdata` from the relevant targets to `Scripts/test-localizations.py --extracted DIR [DIR ...]`. Use fresh outputs from `-emit-localized-strings -emit-localized-strings-path DIR` with object emission. Keep outputs from separate targets in separate directories. This checks the Localizable table and permits extra manual keys.

Extract all five targets from an isolated source copy, including the widget extension with `-D WIDGET_EXTENSION`. Include the shared intent in both the widget and iOS viewer, and the shared Watch protocol in both the Watch app and iOS viewer. The shared catalog uses manual management so extracting a single target cannot discard another target’s entries. Check for stale keys when changing source text.

## Maintaining coverage

Keep host names, user text, protocol values and asset identifiers separate from translated labels. Use `String(localized:)` for messages stored as strings. The browser uses **Forward** and Mail uses **Forward message**.

Catalog validation checks keys and format strings. Exercise compact and accessibility layouts, VoiceOver and system permission prompts on devices. Native speakers should review the translations before release.
