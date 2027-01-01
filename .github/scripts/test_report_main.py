import unittest

from report_main import report


class GitHub:
    def __init__(self, issues=(), newer=()):
        self.issues = list(issues)
        self.runs = [{"run_number": 20, "conclusion": "failure"}]
        self.runs += [{"run_number": 21 + index, "conclusion": conclusion} for index, conclusion in enumerate(newer)]
        self.writes = []

    def __call__(self, path, method="GET", **fields):
        if method != "GET":
            self.writes.append((method, path, fields))
        elif "/jobs" in path:
            return {
                "jobs": [
                    {"name": "Build & Test (macOS)", "conclusion": "failure", "html_url": "https://job"},
                    {"name": "Build & Test (Linux)", "conclusion": "success", "html_url": "https://other"},
                ]
            }
        elif "/workflows/5/runs" in path:
            return {"workflow_runs": self.runs}
        else:
            return self.issues


def finished(conclusion, event="push"):
    return {
        "id": 7, "workflow_id": 5, "run_number": 20, "name": "Swift CI", "event": event, "conclusion": conclusion, "html_url": "https://run",
        "head_sha": "0123456789", "head_commit": {"message": "fix: a thing (#1)\n\nDetails"},
    }


class ReportMain(unittest.TestCase):
    def test_first_failure_opens_an_issue(self):
        github = GitHub()
        self.assertEqual(report(finished("failure"), "someone/thing", github), "opened")
        ((method, path, fields),) = github.writes
        self.assertEqual((method, path), ("POST", "repos/someone/thing/issues"))
        self.assertEqual(fields["labels"], ["main-broken"])
        self.assertIn("[Build & Test (macOS)](https://job)", fields["body"])
        self.assertNotIn("Linux", fields["body"])

    def test_next_failure_adds_to_the_same_issue(self):
        github = GitHub([{"number": 3, "title": "Main is broken: Swift CI"}])
        self.assertEqual(report(finished("timed_out"), "a/b", github), "commented")
        self.assertEqual([write[1] for write in github.writes], ["repos/a/b/issues/3/comments"])

    def test_success_closes_only_its_own_issue(self):
        github = GitHub(
            [
                {"number": 3, "title": "Main is broken: Swift CI"},
                {"number": 4, "title": "Main is broken: Swift CI (nightly)"},
            ]
        )
        self.assertEqual(report(finished("success"), "a/b", github), "closed")
        self.assertEqual({write[1].split("/")[4] for write in github.writes}, {"3"})

    def test_an_older_run_started_again_changes_nothing(self):
        issue = {"number": 3, "title": "Main is broken: Swift CI"}
        github = GitHub([issue], newer=["cancelled", "failure"])
        self.assertEqual(report(finished("success"), "a/b", github), "nothing to do")
        self.assertEqual(github.writes, [])
        self.assertEqual(report(finished("success"), "a/b", GitHub([issue], newer=["cancelled"])), "closed")

    def test_a_cancelled_run_changes_nothing(self):
        github = GitHub([{"number": 3, "title": "Main is broken: Swift CI"}])
        report(finished("cancelled"), "a/b", github)
        self.assertEqual(github.writes, [])


if __name__ == "__main__":
    unittest.main()
