"""App Store Connect side of the release workflow (.github/workflows/release.yml).

  asc_release.py preflight --version 4.0.2 --stage submit   # checks, then prints build=<next number>
  asc_release.py wait --version 4.0.2 --build 32            # waits until the upload is processed
  asc_release.py submit --version 4.0.2 --build 32          # metadata, build, App Review

Reads ASC_PRIVATE_KEY, ASC_KEY_ID, ASC_ISSUER_ID and ASC_APP_ID from the environment, and the
What's New text from WHATS_NEW_JA and WHATS_NEW_EN. Every step first looks at what is already in
place, so a run that failed halfway can be repeated.
"""

import argparse
import os
import pathlib
import re
import sys
import time

import jwt
import requests

API = "https://api.appstoreconnect.apple.com"
RELEASE_NOTES = pathlib.Path(__file__).parents[2] / "PiecesOfPaper/Model/ReleaseNote.swift"
WHATS_NEW_LIMIT = 4000
MAX_ATTEMPTS = 4
POLL_SECONDS = 30
PROCESSING_TIMEOUT = 45 * 60

LIVE_STATES = {"READY_FOR_DISTRIBUTION", "REPLACED_WITH_NEW_VERSION"}
EDITABLE_STATES = {
    "PREPARE_FOR_SUBMISSION",
    "DEVELOPER_REJECTED",
    "REJECTED",
    "METADATA_REJECTED",
    "INVALID_BINARY",
}


class ReleaseError(Exception):
    pass


class Client:
    def __init__(self, env):
        names = ("ASC_PRIVATE_KEY", "ASC_KEY_ID", "ASC_ISSUER_ID")
        missing = [name for name in names if not env.get(name, "").strip()]
        if missing:
            raise ReleaseError("Missing environment variables: " + ", ".join(missing))
        self.key, self.key_id, self.issuer = (env[name].strip() for name in names)

    def token(self):
        # Backdated so that a fast clock cannot push `exp` past Apple's 20-minute limit
        issued = int(time.time()) - 60
        return jwt.encode(
            {"iss": self.issuer, "iat": issued, "exp": issued + 15 * 60, "aud": "appstoreconnect-v1"},
            self.key,
            algorithm="ES256",
            headers={"kid": self.key_id, "typ": "JWT"},
        )

    def request(self, method, path, params=None, body=None):
        url = path if path.startswith("https://") else API + path
        # Never send the token anywhere but Apple, including through a pagination link
        if not url.startswith(API + "/"):
            raise ReleaseError("Refusing to send a request outside App Store Connect")
        for attempt in range(1, MAX_ATTEMPTS + 1):
            last = attempt == MAX_ATTEMPTS
            try:
                res = requests.request(
                    method,
                    url,
                    params=params,
                    json=body,
                    headers={"Authorization": f"Bearer {self.token()}"},
                    timeout=60,
                    allow_redirects=False,
                )
            except (requests.ConnectionError, requests.Timeout):
                # A write may have gone through, so only a read is safe to repeat
                if last or method != "GET":
                    raise
            else:
                if 200 <= res.status_code < 300:
                    return res.json() if res.content else {}
                retryable = res.status_code == 429 or (method == "GET" and res.status_code >= 500)
                if last or not retryable:
                    raise ReleaseError(f"{method} {url.split('?')[0]} returned HTTP {res.status_code}: {res.text[:2000]}")
            time.sleep(2**attempt)

    def get_all(self, path, params=None):
        data = []
        while path:
            payload = self.request("GET", path, params)
            data += payload["data"]
            path, params = payload.get("links", {}).get("next"), None
        return data


def parse_version(text):
    if not re.fullmatch(r"\d+\.\d+\.\d+", text):
        raise ReleaseError(f"Invalid version {text!r}: expected X.Y.Z")
    return tuple(int(part) for part in text.split("."))


def whats_new(env):
    texts = {"ja": env.get("WHATS_NEW_JA", "").strip(), "en": env.get("WHATS_NEW_EN", "").strip()}
    for language, text in texts.items():
        if not text:
            raise ReleaseError(f"What's New is empty for {language!r}")
        if len(text) > WHATS_NEW_LIMIT:
            raise ReleaseError(f"What's New for {language!r} is {len(text)} characters, over {WHATS_NEW_LIMIT}")
    return texts


def check_release_note(source, version):
    """Raises unless the newest entry of the in-app What's New page is for `version`."""
    newest = re.search(r'\bReleaseNote\(\s*version:\s*"([^"]+)"', source)
    if not newest:
        raise ReleaseError(f"No release note found in {RELEASE_NOTES.name}")
    if newest[1] != version:
        raise ReleaseError(
            f"The in-app What's New page starts at {newest[1]}, not {version}. "
            f"Add {version} to {RELEASE_NOTES.name} on main first"
        )


def fetch_versions(client, app_id):
    return client.get_all(
        f"/v1/apps/{app_id}/appStoreVersions",
        {
            "filter[platform]": "IOS",
            "fields[appStoreVersions]": "versionString,appVersionState,releaseType",
            "limit": 200,
        },
    )


def state_of(version):
    return version["attributes"]["appVersionState"]


def check_version(versions, target):
    """Raises unless `target` can be released next. Returns its record if one already exists."""
    wanted = parse_version(target)
    found = None
    for version in versions:
        name, state = version["attributes"]["versionString"], state_of(version)
        if name == target:
            found = version
        elif state not in LIVE_STATES:
            # App Store Connect allows one version in flight; renaming it could discard work
            raise ReleaseError(f"Version {name} is already in progress ({state}). Finish or remove it first")
        if state in LIVE_STATES and re.fullmatch(r"\d+(\.\d+){0,2}", name):
            live = tuple(int(part) for part in name.split("."))
            if wanted <= live + (0,) * (3 - len(live)):
                raise ReleaseError(f"Version {target} is not newer than {name}, which has been released")
    return found


def next_build_number(client, app_id):
    builds = client.get_all("/v1/builds", {"filter[app]": app_id, "fields[builds]": "version", "limit": 200})
    return max((int(b["attributes"]["version"].split(".")[0]) for b in builds), default=0) + 1


def preflight(client, app_id, version, stage, env):
    found = check_version(fetch_versions(client, app_id), version)
    if found and state_of(found) not in EDITABLE_STATES:
        raise ReleaseError(f"Version {version} cannot be edited ({state_of(found)})")
    if stage == "submit":
        whats_new(env)
        open_submission(client, app_id)
    return next_build_number(client, app_id)


def wait_for_build(client, app_id, version, build, timeout=PROCESSING_TIMEOUT):
    deadline = time.monotonic() + timeout
    while True:
        found = client.get_all(
            "/v1/builds",
            {
                "filter[app]": app_id,
                "filter[version]": build,
                "filter[preReleaseVersion.version]": version,
                "fields[builds]": "version,processingState",
            },
        )
        state = found[0]["attributes"]["processingState"] if found else "not listed yet"
        print(f"Build {version} ({build}): {state}", flush=True)
        if state == "VALID":
            return found[0]["id"]
        if state in ("FAILED", "INVALID"):
            raise ReleaseError(f"App Store Connect rejected build {build} ({state}). The reason is in Apple's email")
        if time.monotonic() >= deadline:
            raise ReleaseError(f"Build {build} was not processed in {timeout // 60} minutes. Re-run the failed job")
        time.sleep(POLL_SECONDS)


def open_submission(client, app_id):
    """Returns the submission that is still being put together, if any."""
    submissions = client.get_all(
        "/v1/reviewSubmissions",
        {
            "filter[app]": app_id,
            "filter[platform]": "IOS",
            "filter[state]": "READY_FOR_REVIEW,WAITING_FOR_REVIEW,IN_REVIEW,UNRESOLVED_ISSUES,CANCELING,COMPLETING",
        },
    )
    for submission in submissions:
        if submission["attributes"]["state"] != "READY_FOR_REVIEW":
            raise ReleaseError(
                f"Another review submission is {submission['attributes']['state']}. Resolve it in App Store Connect first"
            )
    return submissions[0] if submissions else None


def ensure_version(client, app_id, version):
    found = check_version(fetch_versions(client, app_id), version)
    if found is None:
        found = client.request("POST", "/v1/appStoreVersions", body={"data": {
            "type": "appStoreVersions",
            "attributes": {"platform": "IOS", "versionString": version, "releaseType": "MANUAL"},
            "relationships": {"app": {"data": {"type": "apps", "id": app_id}}},
        }})["data"]
    elif state_of(found) in EDITABLE_STATES and found["attributes"]["releaseType"] != "MANUAL":
        client.request("PATCH", f"/v1/appStoreVersions/{found['id']}", body={"data": {
            "type": "appStoreVersions",
            "id": found["id"],
            "attributes": {"releaseType": "MANUAL"},
        }})
    return found


def attached_build(client, version_id):
    data = client.request("GET", f"/v1/appStoreVersions/{version_id}/relationships/build").get("data")
    return data["id"] if data else None


def set_whats_new(client, version_id, texts):
    localizations = client.get_all(
        f"/v1/appStoreVersions/{version_id}/appStoreVersionLocalizations",
        {"fields[appStoreVersionLocalizations]": "locale", "limit": 200},
    )
    languages = {loc["attributes"]["locale"].split("-")[0] for loc in localizations}
    if languages != set(texts):
        raise ReleaseError(f"The store page has {sorted(languages)}, but What's New was given for {sorted(texts)}")
    for loc in localizations:
        client.request("PATCH", f"/v1/appStoreVersionLocalizations/{loc['id']}", body={"data": {
            "type": "appStoreVersionLocalizations",
            "id": loc["id"],
            "attributes": {"whatsNew": texts[loc["attributes"]["locale"].split("-")[0]]},
        }})


def send_to_review(client, app_id, version_id):
    submission = open_submission(client, app_id)
    if submission is None:
        submission = client.request("POST", "/v1/reviewSubmissions", body={"data": {
            "type": "reviewSubmissions",
            "attributes": {"platform": "IOS"},
            "relationships": {"app": {"data": {"type": "apps", "id": app_id}}},
        }})["data"]
    items = client.get_all(
        f"/v1/reviewSubmissions/{submission['id']}/items", {"include": "appStoreVersion", "limit": 200}
    )
    versions = [(item["relationships"].get("appStoreVersion", {}).get("data") or {}).get("id") for item in items]
    if any(found != version_id for found in versions):
        raise ReleaseError("The open review submission holds other items. Check it in App Store Connect")
    if not items:
        client.request("POST", "/v1/reviewSubmissionItems", body={"data": {
            "type": "reviewSubmissionItems",
            "relationships": {
                "reviewSubmission": {"data": {"type": "reviewSubmissions", "id": submission["id"]}},
                "appStoreVersion": {"data": {"type": "appStoreVersions", "id": version_id}},
            },
        }})
    client.request("PATCH", f"/v1/reviewSubmissions/{submission['id']}", body={"data": {
        "type": "reviewSubmissions",
        "id": submission["id"],
        "attributes": {"submitted": True},
    }})


def submit(client, app_id, version, build, env):
    texts = whats_new(env)
    build_id = wait_for_build(client, app_id, version, build)
    record = ensure_version(client, app_id, version)
    if state_of(record) in EDITABLE_STATES:
        set_whats_new(client, record["id"], texts)
        client.request(
            "PATCH",
            f"/v1/appStoreVersions/{record['id']}/relationships/build",
            body={"data": {"type": "builds", "id": build_id}},
        )
    else:
        # An earlier attempt got past the metadata: only go on if it was for this very build
        if attached_build(client, record["id"]) != build_id:
            raise ReleaseError(f"Version {version} is {state_of(record)} with a different build")
        if state_of(record) != "READY_FOR_REVIEW":
            print(f"Version {version} ({build}) has already been submitted")
            return
    send_to_review(client, app_id, record["id"])
    print(f"Submitted {version} ({build}) for review. It stays unreleased until you release it by hand")


def main(argv=None, env=os.environ):
    parser = argparse.ArgumentParser()
    commands = parser.add_subparsers(dest="command", required=True)
    for name in ("preflight", "wait", "submit"):
        command = commands.add_parser(name)
        command.add_argument("--version", required=True)
        if name == "preflight":
            command.add_argument("--stage", choices=("build", "upload", "submit"), required=True)
        else:
            command.add_argument("--build", required=True)
    args = parser.parse_args(argv)
    try:
        parse_version(args.version)
        if args.command == "preflight":
            check_release_note(RELEASE_NOTES.read_text(encoding="utf-8"), args.version)
        app_id = env.get("ASC_APP_ID", "").strip()
        if not app_id:
            raise ReleaseError("Missing environment variables: ASC_APP_ID")
        client = Client(env)
        if args.command == "preflight":
            print(f"build={preflight(client, app_id, args.version, args.stage, env)}")
        elif args.command == "wait":
            wait_for_build(client, app_id, args.version, args.build)
        else:
            submit(client, app_id, args.version, args.build, env)
    except (ReleaseError, requests.RequestException) as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
