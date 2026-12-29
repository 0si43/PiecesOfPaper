# Releasing

Releases are built on the maintainer's Mac and submitted through the App Store Connect API, by a tool shared with the maintainer's other apps. It lives outside this repository, in the `app-store-release` Claude Code skill (`~/.claude/skills/app-store-release/`), whose `SKILL.md` has the steps.

It checks out the latest `main` apart from any working copy, runs the tests, signs, uploads, fills in What's New and submits for review. Nothing is submitted without the maintainer's approval of the commit and the texts, and an approved version is released by hand.

## What this repository has to provide

- **An entry for the version at the top of `PiecesOfPaper/Model/ReleaseNote.swift`** (the in-app What's New page). The release stops without it. It is app code, so it goes through a pull request
- **A Japanese translation of that entry in `PiecesOfPaper/Localizable.xcstrings`**. Nothing checks for it: an untranslated highlight shows up in English on a Japanese device
- **`ITSAppUsesNonExemptEncryption` in `Info.plist`**, which answers the export compliance question

## Version numbers

The version is given when releasing, and the build number is the highest one in App Store Connect plus one. Both are passed to `xcodebuild` as build settings, so a release needs no version bump commit.

The `0.0.0 (1)` in `project.pbxproj` is a deliberate placeholder: the repository does not track the version. Do not update it for a release.
