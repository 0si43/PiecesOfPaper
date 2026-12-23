# CLAUDE.md

- Known pitfalls (PencilKit, Xcode, pbxproj): see [docs/GOTCHAS.md](docs/GOTCHAS.md)
- When resuming work, check the open issues and pull requests. The reasoning behind a change goes in its PR body; a pitfall that the code cannot show goes in docs/GOTCHAS.md
- Releasing to the App Store, or being asked to: follow [docs/RELEASE.md](docs/RELEASE.md)

## Scope

- This is a free app maintained by one person. A defect in what the app *says* is worth fixing on
  the spot; a defect that needs new code to cover a rare state is a judgement call for the
  maintainer. Bring it with its cost and the alternatives rather than building it by reflex — the
  finger-drawing notice appearing on a fresh install was reviewed, costed and deliberately left
  alone (PR #305).

## Language

- All GitHub-facing text is written in English: PR titles/bodies, issue titles/bodies, commit messages, and code comments.
- Conversation with the user may be in Japanese; the repository's written artifacts stay in English.

## Build & test

```
xcodebuild -project <absolute path>/PiecesOfPaper.xcodeproj -scheme PiecesOfPaper \
  -destination 'platform=iOS Simulator,name=<simulator name>' build   # or: test
```

- Pass `-project` as an absolute path: the shell can fall back to its launch directory, and a relative path then builds another checkout's project.
- Keep the `platform=iOS Simulator,` prefix: without it, xcodebuild intermittently fails with "Unable to find a destination".

## Lint

- Run `swiftlint` before each commit, not after batching several. Opt-in rules
  (e.g. `force_unwrapping`) apply to `PiecesOfPaperTests` too, and fixing a
  warning after later commits exist forces a history rewrite.
- `xcodebuild` includes a SwiftLint autocorrect build phase ("Correcting ..."),
  so a build or test run can rewrite source files. Check `git status` after
  builds before assuming the working tree still matches the last commit.

## Verification

- Changes that touch the canvas or PencilKit rendering (PKCanvasView, PKDrawing, thumbnails) must be verified on a physical iPad with an Apple Pencil before merge. PencilKit keeps process-wide renderer state that the Simulator and unit tests cannot exercise — rendering `PKDrawing.image` off the main thread breaks stroke drawing app-wide on device only (#187). More PencilKit pitfalls: docs/GOTCHAS.md.

## Simulator testing

- Read [docs/SIMULATOR_E2E.md](docs/SIMULATOR_E2E.md) before driving the app in the Simulator: it covers how the Simulator build differs from the device, and command-line E2E via idb.

## Repository-wide mechanical changes

- A commit that rewrites many files mechanically (header removal, reformatting) must have its SHA appended to `.git-blame-ignore-revs`, in a follow-up commit within the same PR. GitHub honors the file automatically; locally it needs `git config blame.ignoreRevsFile .git-blame-ignore-revs`.
