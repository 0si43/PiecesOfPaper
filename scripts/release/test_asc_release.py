import unittest
from unittest import mock

import asc_release
from asc_release import ReleaseError

ENV = {"WHATS_NEW_JA": "修正", "WHATS_NEW_EN": "Fixes"}


def version(name, state, release_type="MANUAL"):
    return {
        "id": f"v{name}",
        "attributes": {"versionString": name, "appVersionState": state, "releaseType": release_type},
    }


class FakeClient:
    """Answers reads from fixed data and records writes."""

    def __init__(self, versions=(), builds=(), submissions=(), items=(), locales=("ja", "en-US"), attached=None):
        self.versions, self.builds, self.submissions = list(versions), list(builds), list(submissions)
        self.items, self.locales, self.attached = list(items), locales, attached
        self.writes = []

    def get_all(self, path, params=None):
        if path.endswith("/appStoreVersions"):
            return self.versions
        if path == "/v1/builds":
            wanted = (params or {}).get("filter[version]")
            return [b for b in self.builds if wanted in (None, b["attributes"]["version"])]
        if path == "/v1/reviewSubmissions":
            return self.submissions
        if path.endswith("/items"):
            return self.items
        if path.endswith("/appStoreVersionLocalizations"):
            return [{"id": f"l-{name}", "attributes": {"locale": name}} for name in self.locales]
        raise AssertionError(path)

    def request(self, method, path, params=None, body=None):
        if method == "GET":
            return {"data": {"type": "builds", "id": self.attached} if self.attached else None}
        self.writes.append((method, path, body["data"]))
        created = dict(body["data"], id="new")
        if path == "/v1/appStoreVersions":
            created["attributes"] = dict(created["attributes"], appVersionState="PREPARE_FOR_SUBMISSION")
        return {"data": created}

    def paths(self):
        return [(method, path) for method, path, _ in self.writes]


def build(number, state="VALID"):
    return {"id": f"b{number}", "attributes": {"version": str(number), "processingState": state}}


class PreflightTests(unittest.TestCase):
    def test_build_number_is_one_above_the_numeric_maximum(self):
        client = FakeClient([version("4.0.1", "READY_FOR_DISTRIBUTION")], [build(9), build(89), build(31)])
        self.assertEqual(asc_release.preflight(client, "1", "4.0.2", "build", {}), 90)
        self.assertEqual(client.writes, [])

    def test_rejects_versions_that_are_not_newer(self):
        for live in ("4.0.2", "4.0.10", "4.1"):
            with self.subTest(live=live), self.assertRaisesRegex(ReleaseError, "not newer"):
                asc_release.check_version([version(live, "READY_FOR_DISTRIBUTION")], "4.0.2")

    def test_rejects_when_another_version_is_in_progress(self):
        with self.assertRaisesRegex(ReleaseError, "4.0.3 is already in progress"):
            asc_release.check_version([version("4.0.3", "PREPARE_FOR_SUBMISSION")], "4.0.2")

    def test_rejects_a_malformed_version(self):
        for text in ("4.0", "v4.0.2", "4.0.2; ls", "4.0.2\n"):
            with self.subTest(text=text), self.assertRaises(ReleaseError):
                asc_release.parse_version(text)

    def test_submit_stage_needs_both_languages(self):
        with self.assertRaisesRegex(ReleaseError, "empty for 'en'"):
            asc_release.preflight(FakeClient(), "1", "4.0.2", "submit", {"WHATS_NEW_JA": "修正"})

    def test_submit_stage_stops_on_an_unresolved_submission(self):
        client = FakeClient(submissions=[{"id": "s", "attributes": {"state": "UNRESOLVED_ISSUES"}}])
        with self.assertRaisesRegex(ReleaseError, "UNRESOLVED_ISSUES"):
            asc_release.preflight(client, "1", "4.0.2", "submit", ENV)


class ReleaseNoteTests(unittest.TestCase):
    def test_only_the_newest_entry_counts(self):
        source = """
            let version: String
            static let all: [ReleaseNote] = [
                ReleaseNote(
                    version: "4.0.2",
                    highlights: ["Fixes"]
                ),
                ReleaseNote(version: "4.0.1", highlights: [])
            ]
        """
        asc_release.check_release_note(source, "4.0.2")
        for version in ("4.0.3", "4.0.1"):
            with self.subTest(version=version), self.assertRaisesRegex(ReleaseError, "starts at 4.0.2"):
                asc_release.check_release_note(source, version)

    def test_stops_when_no_entry_is_found(self):
        with self.assertRaisesRegex(ReleaseError, "No release note"):
            asc_release.check_release_note("static let all: [ReleaseNote] = []", "4.0.2")

    def test_reads_the_real_file(self):
        # Fails in CI, not on release day, if the file moves or changes shape
        with self.assertRaisesRegex(ReleaseError, r"starts at \d+\.\d+\.\d+, not 0\.0\.0"):
            asc_release.check_release_note(asc_release.RELEASE_NOTES.read_text(encoding="utf-8"), "0.0.0")

    def test_preflight_stops_before_contacting_apple(self):
        with mock.patch.object(asc_release, "Client") as client:
            code = asc_release.main(["preflight", "--version", "0.0.0", "--stage", "build"], {"ASC_APP_ID": "1"})
        self.assertEqual(code, 1)
        client.assert_not_called()


class SubmitTests(unittest.TestCase):
    def test_creates_the_version_and_submits_last(self):
        client = FakeClient([version("4.0.1", "READY_FOR_DISTRIBUTION")], [build(32)])
        asc_release.submit(client, "1", "4.0.2", "32", ENV)
        self.assertEqual(client.paths(), [
            ("POST", "/v1/appStoreVersions"),
            ("PATCH", "/v1/appStoreVersionLocalizations/l-ja"),
            ("PATCH", "/v1/appStoreVersionLocalizations/l-en-US"),
            ("PATCH", "/v1/appStoreVersions/new/relationships/build"),
            ("POST", "/v1/reviewSubmissions"),
            ("POST", "/v1/reviewSubmissionItems"),
            ("PATCH", "/v1/reviewSubmissions/new"),
        ])
        self.assertEqual(client.writes[0][2]["attributes"]["releaseType"], "MANUAL")
        self.assertEqual(client.writes[2][2]["attributes"], {"whatsNew": "Fixes"})
        self.assertEqual(client.writes[-1][2]["attributes"], {"submitted": True})

    def test_resumes_a_half_finished_submission(self):
        client = FakeClient(
            [version("4.0.2", "READY_FOR_REVIEW")],
            [build(32)],
            submissions=[{"id": "s", "attributes": {"state": "READY_FOR_REVIEW"}}],
            items=[{"relationships": {"appStoreVersion": {"data": {"id": "v4.0.2"}}}}],
            attached="b32",
        )
        asc_release.submit(client, "1", "4.0.2", "32", ENV)
        self.assertEqual(client.paths(), [("PATCH", "/v1/reviewSubmissions/s")])

    def test_refuses_a_locked_version_with_another_build(self):
        client = FakeClient([version("4.0.2", "IN_REVIEW")], [build(32)], attached="b31")
        with self.assertRaisesRegex(ReleaseError, "different build"):
            asc_release.submit(client, "1", "4.0.2", "32", ENV)

    def test_switches_an_existing_version_to_manual_release(self):
        client = FakeClient([version("4.0.2", "PREPARE_FOR_SUBMISSION", "AFTER_APPROVAL")], [build(32)])
        asc_release.submit(client, "1", "4.0.2", "32", ENV)
        self.assertEqual(client.writes[0][1:], ("/v1/appStoreVersions/v4.0.2", {
            "type": "appStoreVersions", "id": "v4.0.2", "attributes": {"releaseType": "MANUAL"},
        }))

    def test_does_nothing_when_already_submitted(self):
        client = FakeClient([version("4.0.2", "WAITING_FOR_REVIEW")], [build(32)], attached="b32")
        asc_release.submit(client, "1", "4.0.2", "32", ENV)
        self.assertEqual(client.writes, [])

    def test_refuses_a_submission_holding_something_else(self):
        client = FakeClient(
            [version("4.0.2", "PREPARE_FOR_SUBMISSION")],
            [build(32)],
            submissions=[{"id": "s", "attributes": {"state": "READY_FOR_REVIEW"}}],
            items=[{"relationships": {"appEvent": {"data": {"id": "e"}}}}],
        )
        with self.assertRaisesRegex(ReleaseError, "other items"):
            asc_release.submit(client, "1", "4.0.2", "32", ENV)
        self.assertNotIn(("PATCH", "/v1/reviewSubmissions/s"), client.paths())

    def test_refuses_a_store_language_without_text(self):
        client = FakeClient([], [build(32)], locales=("ja", "en-US", "fr-FR"))
        with self.assertRaisesRegex(ReleaseError, "fr"):
            asc_release.submit(client, "1", "4.0.2", "32", ENV)


class WaitTests(unittest.TestCase):
    def test_waits_through_processing(self):
        client = FakeClient()
        answers = iter([[], [build(32, "PROCESSING")], [build(32)]])
        client.get_all = lambda path, params=None: next(answers)
        with mock.patch.object(asc_release.time, "sleep"):
            self.assertEqual(asc_release.wait_for_build(client, "1", "4.0.2", "32"), "b32")

    def test_stops_on_an_invalid_build(self):
        with self.assertRaisesRegex(ReleaseError, "INVALID"):
            asc_release.wait_for_build(FakeClient(builds=[build(32, "INVALID")]), "1", "4.0.2", "32")

    def test_gives_up_after_the_timeout(self):
        with self.assertRaisesRegex(ReleaseError, "not processed"):
            asc_release.wait_for_build(FakeClient(), "1", "4.0.2", "32", timeout=0)


class ClientTests(unittest.TestCase):
    def client(self):
        client = asc_release.Client({"ASC_PRIVATE_KEY": "k", "ASC_KEY_ID": "i", "ASC_ISSUER_ID": "s"})
        client.token = lambda: "t"
        return client

    def test_never_leaves_app_store_connect(self):
        with mock.patch.object(asc_release.requests, "request") as sent:
            for url in ("https://example.com/v1", asc_release.API + ".example.com/v1"):
                with self.assertRaises(ReleaseError):
                    self.client().request("GET", url)
        sent.assert_not_called()

    def test_does_not_repeat_a_failed_write(self):
        answer = mock.Mock(status_code=500, text="down")
        with mock.patch.object(asc_release.requests, "request", return_value=answer) as sent:
            with self.assertRaises(ReleaseError):
                self.client().request("POST", "/v1/reviewSubmissions", body={})
        self.assertEqual(sent.call_count, 1)


if __name__ == "__main__":
    unittest.main()
