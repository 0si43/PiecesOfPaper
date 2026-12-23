# GOTCHAS

Pitfalls that neither the code nor an error message shows. When a code comment next to the
relevant line can carry the warning, put it there instead. Issues and PRs hold the details.

## Architecture / layering

The app is View + Store + Repository + Model, with dependencies running one way: View sees only Stores (through `@Environment`), Stores take Repository protocols by injection, Repositories use Model types. `RootSplitView` owns `NoteStore` and `TagStore`; the App owns `PreferenceStore`.

- **`FilePath` reading the iCloud preference directly is a deliberate exception**: it is the one `Model → Repository` dependency, and removing it means touching every path property and roughly thirty call sites. Two costs are accepted: tests that build URLs from `FilePath.inboxUrl` depend on the flag's value in the test process, and `savingUrl` and `noteMetadataCacheFileUrl` read the flag separately, so they are not resolved atomically. Issue #308.

## PencilKit / Canvas

- **Never call `PKDrawing.image(from:scale:)` off the main actor in the app**: one call from a background context breaks `PKCanvasView` stroke rendering process-wide — the Pencil stops drawing and existing notes render blank. Device only; the Simulator and unit tests cannot reproduce it. The QuickLook extensions have no `PKCanvasView` and are exempt. Issue #187, PR #189.
- **The `.default` drawing policy depends on tool picker visibility**: it follows the system "Only Draw with Apple Pencil" setting only while a `PKToolPicker` is visible; without one, only the Pencil draws. Don't add a button or shortcut that hides the chrome regardless of that setting: a finger-drawing user would be left unable to draw. Issue #271.
- **Changing what consumes touches can remove the way out of the screen**: `drawingPolicy`, gestures on `CanvasView` and hit testing decide which touches the canvas swallows. Overriding the Simulator to `.anyInput` once killed the tap that toggles the chrome, leaving Done unreachable, and neither the build nor the tests noticed. Confirm the exit path in each chrome state before merging.
- **The iPadOS 27 lasso keyboard does not show up everywhere**: it reproduces in the iOS 27.2 Simulator with the software keyboard enabled (I/O > Keyboard > Connect Hardware Keyboard off), but not in 18.5 or on an iPad Pro 12.9-inch (5th generation) on 27.2.1. A device that behaves does not show `KeyboardlessCanvasView` is unnecessary. Issue #346.
- **A visible `PKToolPicker` draws a clipped duplicate of itself at the top of the iPad Simulator**: a rendering artifact, not app code. Check on a device before chasing it. Issue #263.
- **`PKDrawing(strokes:)` crashes in the macOS `swift` interpreter**: seed note files from macOS with an empty `PKDrawing()`. Thumbnails come out blank, but the list pipeline is exercised.

## iCloud / UIDocument

- **Never add a timeout around `UIDocument.open()`**: a missing file is treated as an undownloaded iCloud item and waited for by design, `open()` cannot be cancelled, and `close()` after a failed open never calls back. `NoteRepository.open` rejects files that can never arrive before it opens. PR #208, issue #225.
- **A hung `UIDocument` looks like a test crash**: the runner prints "Restarting after unexpected exit, crash, or test timeout", but there is no `.ips` report and a gap of minutes. Trace the document with `xcrun simctl spawn <udid> log show --predicate 'eventMessage CONTAINS "<file>"'`. Issue #198.
- **Never open a second `UIDocument` for the file a canvas is editing**: the two can deadlock without an error, and the strokes are lost on exit. Load notes through `NoteStore.loadNoteResult`. The deadlock depends on timing, so one passing run proves little: strokes every 0.3 s hung 4 of 4 runs, while one run at 0.7 s passed. Issue #336, PR #345.
- **Conflict resolution cannot be unit-tested on iOS**: `NSFileVersion.addOfItem(at:withContentsOf:)` is macOS-only. Verify with two devices syncing over real iCloud. Issue #196, PR #197.

## SwiftUI / sharing

- **An alert attached below a `fullScreenCover` never shows while the cover is up**: errors raised on the canvas need an `.alert` inside the cover. PR #186.
- **`ShareLink` fits neither share call site**: it builds its item during body evaluation, which would rasterize the drawing on every autosave, and it cannot express the note list's asynchronous document open or report its failure. Issue #268.
- **The iPad share popover never shows a header icon**, whatever the metadata says. Verify header changes on an iPhone simulator. Issue #270.

## Xcode / build

- **Confirm that tests actually ran**: the tests use swift-testing, so `Executed 0 tests, with 0 failures` is always printed and means nothing. The real result is the `✔ Test run with N tests in M suites passed` line. A function-level `-only-testing` path can match nothing and still report `** TEST SUCCEEDED **`, so filter by suite.
- **Read individual test names from the `.xcresult`, not the console**: concurrent output interleaves and gets truncated. Use `xcrun xcresulttool get test-results tests --path <run>.xcresult --format json`. PR #307.
- **Asset catalog compilation fails without the matching simulator runtime**: with Xcode 26.6, `CompileAssetCatalogVariant thinned` fails until the iOS 26.5 runtime is installed, although Swift compiles. Run `xcodebuild -downloadPlatform iOS` (about 8.5 GB).

## Signing / distribution

- **Register a new target's bundle ID by hand before the first upload**: Xcode Cloud could not create the App IDs for the two QuickLook extensions, and every export failed with `No profiles for ... were found` although the certificates were valid. Development builds hide the gap, because a target without entitlements is covered by the wildcard App ID. Check that every bundle ID the app ships is listed under Identifiers in the developer portal. Issue #330.
- **The real Xcode Cloud export error is only in the logs artifact**: open `<method>-export-archive-logs/xcodebuild-export-archive.log`. `IDEDistribution.critical.log` is misleading; its App Store Connect authentication error was not the cause.

## project.pbxproj

- **Source files are not listed in the project file**: the top-level folders are synchronized with the file system, so never add `PBXBuildFile`/`PBXFileReference` entries for a `.swift` file. `membershipExceptions` flips the folder's default for the named target: it excludes for the folder's own target and includes for any other, which is how `NoteEntity.swift` and `TagEntity.swift` reach the extensions. Issue #241, PR #242.
- **A build can rewrite `project.pbxproj` on its own**: it has reordered sections and dropped `PiecesOfPaper.entitlements` from `membershipExceptions`, which would copy that file into the bundle. The trigger is unknown. Check `git status` after builds and revert it. PR #264.
- **Hand-added object IDs collide across parallel branches**: Git merges the duplicates cleanly, then Xcode reports "The project is damaged". Start new `A700…` IDs well above the highest one on main, and after merging main check with `rg -o '^\t\t(A7[0-9A-F]{22})' -r '$1' project.pbxproj | sort | uniq -d`. PR #193, PR #236.
