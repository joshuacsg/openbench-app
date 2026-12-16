# FastPort localization

Both Xcode projects use individual catalogs. English is the development language. The other project localizations are `de`, `es`, `fr`, `hi`, `it`, `ja`, `pt-BR` and `zh-Hans`.

| Catalog | Target membership |
| --- | --- |
| `Localizable.xcstrings` | iOS/iPadOS viewer, macOS viewer, macOS host, widget extension and Watch app |
| `iOS/InfoPlist.xcstrings` | iOS/iPadOS viewer only |

Copy Bundle Resources includes each applicable catalog once per target. The iOS permission strings follow the five usage descriptions in `iOS/Info.plist`. Mac host permission strings and App Shortcuts invocation phrases need separate localization.

## Verification

From the repository root with Xcode selected, run `Scripts/test-localizations.py`. It compiles both catalogs with `xcrun xcstringstool` in a fresh temporary directory and compares all compiled tables to the source values. It also checks locale sets, translation states, ordered format tokens, duplicate JSON keys and iOS permission text.

For coverage, pass directories containing Swift frontend `.stringsdata` from the relevant targets to `Scripts/test-localizations.py --extracted DIR [DIR ...]`. Use fresh outputs from `-emit-localized-strings -emit-localized-strings-path DIR` with object emission. Keep outputs from separate targets in separate directories. This checks the Localizable table and permits extra manual keys.

Extract all five targets from an isolated source copy, including the widget extension with `-D WIDGET_EXTENSION`. Include the shared intent in both the widget and iOS viewer, and the shared Watch protocol in both the Watch app and iOS viewer. The shared catalog uses manual management so extracting a single target cannot discard another target’s entries. Check for stale keys when changing source text.

## Maintaining coverage

Keep host names, user text, protocol values and asset identifiers separate from translated labels. Use `String(localized:)` for messages stored as strings. The browser uses **Forward** and Mail uses **Forward message**.

Catalog validation checks keys and format strings. Exercise compact and accessibility layouts, VoiceOver and system permission prompts on devices. Native speakers should review the translations before release.
