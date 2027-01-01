import tempfile
import unittest
from pathlib import Path

from mac_tests_for_changes import test_targets as targets_for


class MacTestsForChanges(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.write("Tests/CoreTests/PlainTests.swift", "import Testing\n")
        self.write("Tests/CoreTests/BPFTests.swift", "  #if os(macOS) && DEBUG\n  #endif\n")
        self.write("Tests/AfterTalkHelperTests/A.swift", "")
        self.write("Tests/TestSupport/Mac.swift", "#if os(macOS)\n#endif\n")
        self.write("Sources/Core/BPF.swift", "#if os(Linux)\n#elseif os(macOS)\n#endif\n")
        self.write("Tests/CoreTests/GIFTests.swift", "#if canImport(ImageIO)\n#endif\n")
        self.write("Sources/Core/Plain.swift", "#if canImport(Darwin)\n#endif\n// Like os(macOS), but everywhere\n")
        self.write("Sources/NoTests/Mac.swift", "#if os(macOS)\n#endif\n")

    def write(self, name, text):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def test_only_files_with_mac_code_count(self):
        self.assertEqual(targets_for(["Sources/Core/BPF.swift"], self.root), ["CoreTests"])
        self.assertEqual(targets_for(["Tests/CoreTests/BPFTests.swift"], self.root), ["CoreTests"])
        self.assertEqual(targets_for(["Tests/CoreTests/GIFTests.swift"], self.root), ["CoreTests"])
        self.assertEqual(targets_for(["Sources/Core/Plain.swift", "Tests/CoreTests/PlainTests.swift"], self.root), [])

    def test_the_helper_counts_also_when_a_file_is_gone(self):
        self.assertEqual(targets_for(["Sources/AfterTalkHelper/Gone.swift"], self.root), ["AfterTalkHelperTests"])

    def test_modules_without_tests_and_other_files_are_left_out(self):
        changed = ["Sources/NoTests/Mac.swift", "Tests/TestSupport/Mac.swift", "Package.swift", "Sources/Core/Gone.swift"]
        self.assertEqual(targets_for(changed, self.root), [])


if __name__ == "__main__":
    unittest.main()
