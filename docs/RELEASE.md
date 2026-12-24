# Releasing

`.github/workflows/release.yml` builds the latest `main` and carries it to App Review. It runs on GitHub-hosted runners and talks to Apple only through the App Store Connect API.

## Stages

| `stage` | What happens | Reaches Apple |
|---|---|---|
| `build` (default) | Checks, archive, App Store signing | Signing assets only |
| `upload` | The above, then upload and wait for processing | A TestFlight build |
| `submit` | The above, then What's New, build selection, submission for review and a draft GitHub release | App Review |

Every stage first checks that the newest entry in `PiecesOfPaper/Model/ReleaseNote.swift` (the in-app What's New page) is for the version being released, and stops if it is not. The workflow does not write that entry: it is app code, so it goes through a pull request.

An approved version is **not** released automatically: the release type is always set to manual.

## Running it

```
gh workflow run release.yml --ref main -f version=4.0.2 -f stage=submit \
  -f whats_new_ja="$(cat ja.txt)" -f whats_new_en="$(cat en.txt)"
```

When an agent is asked to release:

1. List what merged since the last tag, and check that anything needing a physical device (see CLAUDE.md) has been verified on one
2. Draft What's New in Japanese and English, for the store and for the in-app page
3. If `ReleaseNote.swift` has no entry for the version, open a pull request that adds it with its translations, and wait for the maintainer to merge it
4. Show the maintainer the version, the commit and both texts, and run `stage=submit` only after they approve those
5. Follow the run with `gh run watch`, and report the result

After approval, the maintainer releases the version in App Store Connect and publishes the draft GitHub release, which creates the tag.

## Version numbers

The version comes from the `version` input and the build number is the highest one in App Store Connect plus one. Both are passed to `xcodebuild` as build settings, so a release needs no version bump commit.

The `0.0.0 (1)` in `project.pbxproj` is a deliberate placeholder: the repository does not track the version, and a build that shows `0.0.0` was not made by the release workflow. Do not update it for a release.

## Xcode version

`release.yml` pins the Xcode it builds with. Raise it together with the one used for checks on a device. The tests in `test.yml` still run on Xcode 26.

## When it fails

- After the upload: use "Re-run failed jobs". The submission resumes from what is already in place, with the same build
- Before or during the upload: start a new run
- `Cloud signing permission error` or `No profiles for ... were found`: the API key is not an Admin key, or a bundle ID is missing from the developer portal (see Signing / distribution in [GOTCHAS.md](GOTCHAS.md))
- Not automated: screenshots, descriptions, phased release, and answering a rejection

## Setup

The secrets live in the `app-store` environment, which only `main` can use.

| Secret | Value |
|---|---|
| `ASC_PRIVATE_KEY` | Contents of the `.p8` file, including the `BEGIN` and `END` lines |
| `ASC_KEY_ID` | Key ID |
| `ASC_ISSUER_ID` | Issuer ID |
| `DISCORD_WEBHOOK_URL` | Optional. Where the result is posted |

The key must be a **team key with the Admin role**, which cloud signing needs for distribution.
