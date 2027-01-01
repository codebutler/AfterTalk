import unittest

from trim_build_caches import outdated


def cache(key, day, ref="refs/heads/main"):
    return {"key": key, "created_at": f"2027-01-{day:02}T00:00:00Z", "ref": ref}


class TrimBuildCachesTests(unittest.TestCase):
    def test_two_of_each_kind_stay(self):
        linux = [cache(f"Linux-swift-6.4.4-codebutler/AfterTalk-build-v1-{100 + day}-1", day) for day in range(1, 5)]
        other = [cache("macOS-abc-build-v1-101-1", 1), cache("Linux-swift-6.4.4-wasm-gui-v3-101-1", 1)]
        self.assertEqual(outdated(linux + other), [linux[1], linux[0]])

    def test_other_caches_stay(self):
        others = [cache(f"Linux-bun-{day}", day) for day in range(1, 5)]
        others += [cache(f"wasm-gui-bin-swift-6.4.4-{day}", day) for day in range(1, 5)]
        others += [cache(f"macOS-abc-build-v1-{day}-1", day, "refs/pull/1/merge") for day in range(1, 5)]
        self.assertEqual(outdated(others), [])


if __name__ == "__main__":
    unittest.main()
