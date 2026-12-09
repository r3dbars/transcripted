#!/usr/bin/env python3
"""Keep synced copies in step.

CaptureLibraryPathSafety.swift exists as three real files, one per build unit
that cannot share a module with the others (a git symlink breaks checkouts with
core.symlinks=false). If one copy drifts, the build units disagree about which
paths are safe for the capture library. Edit all three together.

CustomDictionaryFormat.swift, CustomDictionaryTransaction.swift and
CustomDictionaryRequests.swift exist twice, in the app and in
TranscriptedCaptureKit (the CLI writes dictionary words and the MCP helper
stages them for the app's approval). If the copies drift, the app and the
tools disagree about the format, the lock, or the request files.

AgentActivityLog.swift also exists twice: the MCP helper appends the local
record of what AI tools asked for, and the app reads and clears it on the
Agents page. If the copies drift, the two sides disagree about the line format.

The agent search model's pin and paths are hand-copied literals in two build
units: the app (Sources/Support/AgentSearchModel.swift, which downloads the
model and copies the program) and the MCP helper
(Tools/TranscriptedMCP/.../EmbeddingConfiguration.swift, which refuses any
other file). If they drift, the helper rejects the file the app keeps
downloading. The file name, byte count, sha256, `models/agent-search`,
`mcp/llama-server`, `mcp/embedding-server/wanted` and
`mcp/embedding-server/model-failure.json` (the helper writes it when the
model fails its hash; the app then hashes it again and repairs it) must match.

    python3 scripts/dev/check-synced-copies.py
    python3 scripts/dev/check-synced-copies.py --self-test

Offline, python3 stdlib only, writes nothing.
"""

from __future__ import annotations

import argparse
import re
import sys
import tempfile
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]

SYNCED_GROUPS = [
    [
        "Sources/Support/CaptureLibraryPathSafety.swift",
        "Sources/TranscriptedCore/Services/CaptureLibraryPathSafety.swift",
        "Tools/TranscriptedCaptureKit/Sources/TranscriptedCaptureKit/CaptureLibraryPathSafety.swift",
    ],
    [
        "Sources/Support/CustomDictionaryFormat.swift",
        "Tools/TranscriptedCaptureKit/Sources/TranscriptedCaptureKit/CustomDictionaryFormat.swift",
    ],
    [
        "Sources/Support/CustomDictionaryTransaction.swift",
        "Tools/TranscriptedCaptureKit/Sources/TranscriptedCaptureKit/CustomDictionaryTransaction.swift",
    ],
    [
        "Sources/Support/CustomDictionaryRequests.swift",
        "Tools/TranscriptedCaptureKit/Sources/TranscriptedCaptureKit/CustomDictionaryRequests.swift",
    ],
    [
        "Sources/Support/AgentActivityLog.swift",
        "Tools/TranscriptedCaptureKit/Sources/TranscriptedCaptureKit/AgentActivityLog.swift",
    ],
]


AGENT_SEARCH_APP = "Sources/Support/AgentSearchModel.swift"
AGENT_SEARCH_HELPER = "Tools/TranscriptedMCP/Sources/TranscriptedMCP/EmbeddingConfiguration.swift"

# Each value: what it is, how to compare it ("text", "number": underscores
# dropped, "hex": case dropped), then how to read it from each file. A
# ("regex", p) reader takes group 1 of the first match; a ("layout-path",
# name) reader resolves the helper's `var name: URL { ... }` chain of
# appendingPathComponent("...") literals under the support root.
APP_PIN = r'static let agentSearch = PinnedModelAsset\([^)]*?'
HELPER_PIN = r'static let embeddingGemma2 = EmbeddingModelPin\([^)]*?'
SYNCED_VALUES = [
    {
        "name": "agent search model pin and paths",
        "files": {"app": AGENT_SEARCH_APP, "helper": AGENT_SEARCH_HELPER},
        "values": [
            ("model file name", "text",
             ("app", ("regex", APP_PIN + r'fileName: "([^"]+)"')),
             ("helper", ("regex", HELPER_PIN + r'fileName: "([^"]+)"'))),
            ("model byte count", "number",
             ("app", ("regex", APP_PIN + r'expectedBytes: ([0-9_]+)')),
             ("helper", ("regex", HELPER_PIN + r'bytes: ([0-9_]+)'))),
            ("model sha256", "hex",
             ("app", ("regex", APP_PIN + r'sha256: "([0-9a-fA-F]+)"')),
             ("helper", ("regex", HELPER_PIN + r'sha256: "([0-9a-fA-F]+)"'))),
            ("model folder", "text",
             ("app", ("regex", r'static let modelsFolderPath = "([^"]+)"')),
             ("helper", ("layout-path", "modelURL"))),
            ("embedding program", "text",
             ("app", ("regex", r'static let programPath = "([^"]+)"')),
             ("helper", ("layout-path", "programURL"))),
            ("wanted marker", "text",
             ("app", ("regex", r'static let wantedMarkerPath = "([^"]+)"')),
             ("helper", ("layout-path", "wantedURL"))),
            ("model failure marker", "text",
             ("app", ("regex", r'static let modelFailurePath = "([^"]+)"')),
             ("helper", ("layout-path", "modelFailureURL"))),
        ],
    },
    {
        "name": "mcp search sources config file name",
        "files": {
            "app": "Sources/Support/MCPSearchSourcesStore.swift",
            "helper": "Tools/TranscriptedMCP/Sources/TranscriptedMCP/MCPSearchSourcesConfig.swift",
        },
        "values": [
            ("search sources config filename", "text",
             ("app", ("regex", r'static let fileName = "([^"]+)"')),
             ("helper", ("regex", r'static let fileName = "([^"]+)"'))),
        ],
    },
]


def url_property_bodies(text: str) -> dict[str, str]:
    """`var name: URL { body }` bodies, by name (braces matched)."""
    bodies: dict[str, str] = {}
    for match in re.finditer(r"\bvar (\w+): URL \{", text):
        depth, index = 1, match.end()
        while index < len(text) and depth:
            depth += {"{": 1, "}": -1}.get(text[index], 0)
            index += 1
        bodies[match.group(1)] = text[match.end():index - 1]
    return bodies


def layout_path(text: str, name: str, seen: tuple[str, ...] = ()) -> str | None:
    """The literal path components of a URL property, relative to
    `supportRoot`. Non-literal components (like `pin.fileName`) are left out."""
    bodies = url_property_bodies(text)
    body = bodies.get(name)
    if body is None or name in seen:
        return None
    base = re.match(r"\s*(\w+)", body)
    if not base:
        return None
    parts: list[str] = []
    if base.group(1) != "supportRoot":
        prefix = layout_path(text, base.group(1), seen + (name,))
        if prefix is None:
            return None
        parts.append(prefix)
    parts.extend(re.findall(r'appendingPathComponent\(\s*"([^"]+)"', body))
    return "/".join(part for part in parts if part)


def read_value(text: str, reader: tuple[str, str], normalize: str) -> str | None:
    kind, spec = reader
    if kind == "regex":
        match = re.search(spec, text)
        value = match.group(1) if match else None
    elif kind == "layout-path":
        value = layout_path(text, spec)
    else:
        raise ValueError(f"unknown reader {kind}")
    if value is None:
        return None
    if normalize == "number":
        return value.replace("_", "")
    if normalize == "hex":
        return value.lower()
    return value


def check_values(root: Path, rule: dict) -> list[str]:
    problems: list[str] = []
    texts: dict[str, str] = {}
    for side, rel in rule["files"].items():
        path = root / rel
        if not path.is_file():
            problems.append(f"{rel}: missing ({rule['name']})")
            continue
        texts[side] = path.read_text(encoding="utf-8")
    if problems:
        return problems
    for label, normalize, *readers in rule["values"]:
        found: dict[str, str] = {}
        for side, reader in readers:
            value = read_value(texts[side], reader, normalize)
            if value is None:
                problems.append(
                    f"{rule['files'][side]}: couldn't find the {label} for {rule['name']}; "
                    "update scripts/dev/check-synced-copies.py if it moved"
                )
            else:
                found[side] = value
        if len(found) == len(readers) and len(set(found.values())) > 1:
            said = ", ".join(f"{rule['files'][side]} says {value!r}" for side, value in found.items())
            problems.append(f"{rule['name']}: the {label} differs: {said}. Change them together.")
    return problems


def check_group(root: Path, group: list[str]) -> list[str]:
    problems: list[str] = []
    contents: dict[str, bytes] = {}
    for rel in group:
        path = root / rel
        if path.is_symlink() or not path.is_file():
            problems.append(f"{rel}: expected a real (non-symlink) file")
            continue
        contents[rel] = path.read_bytes()
    if not contents:
        return problems
    reference_rel = next(iter(contents))
    for rel, data in contents.items():
        if data != contents[reference_rel]:
            problems.append(
                f"{rel} has drifted from {reference_rel}. Edit all copies together: {', '.join(group)}"
            )
    return problems


def run(root: Path, groups: list[list[str]], value_rules: list[dict] | None = None) -> int:
    value_rules = SYNCED_VALUES if value_rules is None else value_rules
    problems = [p for group in groups for p in check_group(root, group)]
    problems += [p for rule in value_rules for p in check_values(root, rule)]
    if problems:
        print("Synced copies are out of sync:")
        for item in problems:
            print(f"  - {item}")
        return 1
    count = sum(len(g) for g in groups)
    values = sum(len(rule["values"]) for rule in value_rules)
    print(
        f"synced copies OK: {count} file(s) in {len(groups)} group(s) are byte-identical; "
        f"{values} value(s) in {len(value_rules)} pin rule(s) match."
    )
    return 0


def self_test() -> None:
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        group = ["a/X.swift", "b/X.swift", "c/X.swift"]
        for rel in group:
            (root / rel).parent.mkdir(parents=True)
            (root / rel).write_text("let x = 1\n")
        assert check_group(root, group) == []
        (root / "b/X.swift").write_text("let x = 1 \n")  # one byte of drift
        problems = check_group(root, group)
        assert len(problems) == 1 and "b/X.swift" in problems[0]
        (root / "b/X.swift").write_text("let x = 1\n")
        (root / "c/X.swift").unlink()
        (root / "c/X.swift").symlink_to(root / "a/X.swift")
        assert any("non-symlink" in p for p in check_group(root, group))
        (root / "c/X.swift").unlink()
        assert any("non-symlink" in p for p in check_group(root, group))
    self_test_values()
    print("check-synced-copies self-test passed")


SELF_TEST_APP = '''
    static let agentSearch = PinnedModelAsset(
        identifier: "fictional-model",
        fileName: "fictional-Q8_0.gguf",
        expectedBytes: 1_234_567,
        sha256: "ab12"
    )
    static let modelsFolderPath = "models/agent-search"
    static let programPath = "mcp/llama-server"
    static let wantedMarkerPath = "mcp/embedding-server/wanted"
    static let modelFailurePath = "mcp/embedding-server/model-failure.json"
'''

SELF_TEST_HELPER = '''
    static let embeddingGemma2 = EmbeddingModelPin(
        fileName: "fictional-Q8_0.gguf",
        bytes: 1234567,
        sha256: "AB12"
    )
    var modelURL: URL {
        supportRoot
            .appendingPathComponent("models", isDirectory: true)
            .appendingPathComponent("agent-search", isDirectory: true)
            .appendingPathComponent(pin.fileName, isDirectory: false)
    }

    var mcpDirectory: URL { supportRoot.appendingPathComponent("mcp", isDirectory: true) }
    var programURL: URL { mcpDirectory.appendingPathComponent("llama-server", isDirectory: false) }
    var serverDirectory: URL { mcpDirectory.appendingPathComponent("embedding-server", isDirectory: true) }
    var wantedURL: URL { serverDirectory.appendingPathComponent("wanted", isDirectory: false) }
    var modelFailureURL: URL { serverDirectory.appendingPathComponent("model-failure.json", isDirectory: false) }
'''


def self_test_values() -> None:
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        rule = dict(SYNCED_VALUES[0])
        for rel, text in ((AGENT_SEARCH_APP, SELF_TEST_APP), (AGENT_SEARCH_HELPER, SELF_TEST_HELPER)):
            (root / rel).parent.mkdir(parents=True, exist_ok=True)
            (root / rel).write_text(text)
        assert check_values(root, rule) == [], check_values(root, rule)
        assert layout_path(SELF_TEST_HELPER, "wantedURL") == "mcp/embedding-server/wanted"
        assert layout_path(SELF_TEST_HELPER, "modelFailureURL") == "mcp/embedding-server/model-failure.json"

        def drifted(rel: str, old: str, new: str) -> list[str]:
            path = root / rel
            original = path.read_text()
            path.write_text(original.replace(old, new))
            try:
                return check_values(root, rule)
            finally:
                path.write_text(original)

        for rel, old, new, label in (
            (AGENT_SEARCH_HELPER, '"AB12"', '"AB13"', "sha256"),
            (AGENT_SEARCH_APP, "1_234_567", "1_234_568", "byte count"),
            (AGENT_SEARCH_APP, '"fictional-Q8_0.gguf"', '"fictional-Q4.gguf"', "file name"),
            (AGENT_SEARCH_HELPER, '"agent-search"', '"agent-search-2"', "model folder"),
            (AGENT_SEARCH_HELPER, '"llama-server"', '"llama-server-2"', "embedding program"),
            (AGENT_SEARCH_APP, "mcp/embedding-server/wanted", "mcp/embedding/wanted", "wanted marker"),
            (AGENT_SEARCH_HELPER, '"model-failure.json"', '"model-failed.json"', "model failure marker"),
            (AGENT_SEARCH_APP, "embedding-server/model-failure.json", "embedding/model-failure.json",
             "model failure marker"),
        ):
            problems = drifted(rel, old, new)
            assert len(problems) == 1 and label in problems[0], (label, problems)

        problems = drifted(AGENT_SEARCH_APP, "static let programPath", "static let otherPath")
        assert len(problems) == 1 and "couldn't find the embedding program" in problems[0], problems
        problems = drifted(AGENT_SEARCH_HELPER, "var wantedURL", "var otherURL")
        assert len(problems) == 1 and "couldn't find the wanted marker" in problems[0], problems
        problems = drifted(AGENT_SEARCH_HELPER, "var modelFailureURL", "var otherFailureURL")
        assert len(problems) == 1 and "couldn't find the model failure marker" in problems[0], problems
        (root / AGENT_SEARCH_HELPER).unlink()
        assert any("missing" in p for p in check_values(root, rule))


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    if args.self_test:
        self_test()
        return 0
    return run(REPO_ROOT, SYNCED_GROUPS)


if __name__ == "__main__":
    sys.exit(main())
