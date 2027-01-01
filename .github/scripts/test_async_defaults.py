"""No parameter in Sources/ may have an `async` closure as its default value.

Swift compiles such a closure again in every module that uses the default. The copies can need
different amounts of memory, and the linker may take the code of one and the size of another. The
program then dies with "freed pointer was not the last allocation", or not, depending on the order of
the linked files: https://github.com/swiftlang/swift/issues/92017 (Swift 6.3.3, Xcode 26.6).
"""

import re
import unittest
from pathlib import Path

SOURCES = Path(__file__).resolve().parents[2] / "Sources"
ASYNC_ALIAS = re.compile(r"\btypealias (\w+) = .*\basync\b")
DEFAULT_CLOSURE = re.compile(r"^(?!.*\b(?:let|var|if|guard)\b).*\w: (?P<type>.*\S) = \{")


def async_defaults(files: dict[str, str]) -> list[str]:
    aliases = {name for text in files.values() for name in ASYNC_ALIAS.findall(text)} | {"async"}
    return [
        f"{path}:{number}"
        for path, text in files.items()
        for number, line in enumerate(text.splitlines(), 1)
        if (found := DEFAULT_CLOSURE.match(line)) and aliases & set(re.findall(r"\w+", found["type"]))
    ]


class AsyncDefaultTests(unittest.TestCase):
    def test_sources(self):
        files = {str(path): path.read_text(encoding="utf-8") for path in SOURCES.rglob("*.swift")}
        self.assertGreater(len(files), 100)
        self.assertEqual(async_defaults(files), [], "Make the parameter optional, and use `?? { ... }` in the body.")

    def test_finds_them(self):
        text = (
            "typealias Opener = @Sendable (String) async throws -> Port\n"
            "  sleep: @escaping (Duration) async -> Void = { _ in },\n"
            "  open: @escaping Opener = { Port($0) },\n"
            "  now: () -> Date = { Date() },\n"
            "  let local: () async -> Void = { }\n"
            "  sleep: ((Duration) async -> Void)? = nil\n"
        )
        self.assertEqual(async_defaults({"a": text}), ["a:2", "a:3"])


if __name__ == "__main__":
    unittest.main()
