"""Verify that Since sources load FluidAudio models only from local disk.

Runs without building Swift or fetching SwiftPM dependencies so `make test`
can execute it first on both macOS and Linux.
"""
from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path
import re
import tempfile
import unittest

SOURCES_ROOT = Path(__file__).resolve().parents[1] / "Sources"

# Reviewed FluidAudio 0.18.5 initializers that never download from the network.
# Every allowed form is synchronous (must not be called with `await`).
ALLOWED_LOCAL_FORMS: frozenset[tuple[str, tuple[str, ...]]] = frozenset({
    ("VadManager", ("config", "vadModel")),
    ("LocalVqeManager", ("config", "modelDirectory")),
    ("LocalVqeManager", ("config", "model")),
    ("Nemotron3Models", ("config", "model", "silenceEmbedding")),
})

# Apple framework types that share naming suffixes with FluidAudio loaders.
NON_FLUID_AUDIO_TYPES: frozenset[str] = frozenset({
    "FileManager",
    "MLModel",
})

IMPORT_FLUID_AUDIO_RE = re.compile(
    r"(?:^|[;\n])[ \t]*"
    r"(?:(?:@[A-Za-z_]\w*(?:\([^)]*\))?|(?:public|package|internal|fileprivate|private))[ \t]+)*"
    r"import[ \t]+"
    r"(?:(?:typealias|struct|class|enum|protocol|let|var|func)[ \t]+)?"
    r"FluidAudio\b"
)

LOADER_TYPE_CALL_RE = re.compile(
    r"\b(?:(?P<module>FluidAudio)\s*\.\s*)?"
    r"(?P<type>[A-Z][A-Za-z0-9_]*)"
    r"(?:\s*\.\s*(?P<member>[A-Za-z_][A-Za-z0-9_]*(?:\s*\.\s*[A-Za-z_][A-Za-z0-9_]*)*))?"
    r"\s*\("
)

LOADER_TYPE_NAME_RE = re.compile(
    r"^(?:ModelHub|ModelRegistry|"
    r"[A-Z][A-Za-z0-9_]*(?:Manager|Models|Model|ModelStore|Downloader|Loader|Hub))$"
)

DIRECT_LOADER_CALL_RE = re.compile(
    r"(?:(?P<receiver>\b[A-Za-z_][A-Za-z0-9_]*(?:\s*[?!]?\s*\.\s*[A-Za-z_][A-Za-z0-9_]*)*)\s*[?!]?\s*)?"
    r"\.\s*(?P<method>[A-Za-z_][A-Za-z0-9_]*)\s*\("
)

DIRECT_HUB_REF_RE = re.compile(r"\b(?:FluidAudio\s*\.\s*)?(ModelHub|AssetDownloader|ModelRegistry)\b")

ARG_LABEL_RE = re.compile(r"^(?:`([A-Za-z_][A-Za-z0-9_]*)`|([A-Za-z_][A-Za-z0-9_]*))\s*:(?!:)")

DECL_KEYWORDS = frozenset({
    "func", "class", "struct", "actor", "enum", "protocol", "typealias", "extension",
})

DIRECT_LOADER_METHODS = frozenset({
    "loadModels",
    "loadFromCache",
    "loadWithAutoRecovery",
    "loadUnifiedModel",
    "preloadShared",
    "fetchModel",
    "fetchModels",
})


@dataclass(frozen=True)
class CallSite:
    path: Path
    line: int
    start: int
    end: int
    type_name: str | None
    member: str | None
    labels: tuple[str | None, ...] | None
    awaited: bool
    text: str


def strip_swift_comments_and_strings(source: str) -> str:
    """Replace Swift comments and string contents with spaces, preserving offsets and newlines."""
    n = len(source)
    out = list(source)

    def blank(start: int, end: int) -> None:
        for k in range(start, end):
            if out[k] != "\n":
                out[k] = " "

    def scan_code(i: int, stop_on_paren: bool) -> int:
        paren_depth = 0
        while i < n:
            ch = source[i]
            if stop_on_paren:
                if ch == "(":
                    paren_depth += 1
                    i += 1
                    continue
                if ch == ")":
                    if paren_depth == 0:
                        return i + 1
                    paren_depth -= 1
                    i += 1
                    continue

            # Line comment
            if ch == "/" and i + 1 < n and source[i + 1] == "/":
                start = i
                i += 2
                while i < n and source[i] != "\n":
                    i += 1
                blank(start, i)
                continue

            # Nested block comment
            if ch == "/" and i + 1 < n and source[i + 1] == "*":
                start = i
                depth = 1
                i += 2
                while i < n and depth > 0:
                    if source[i] == "/" and i + 1 < n and source[i + 1] == "*":
                        depth += 1
                        i += 2
                    elif source[i] == "*" and i + 1 < n and source[i + 1] == "/":
                        depth -= 1
                        i += 2
                    else:
                        i += 1
                blank(start, i)
                continue

            # String literal (regular, multiline, or raw with leading #)
            hashes = 0
            if ch == "#":
                j = i
                while j < n and source[j] == "#":
                    j += 1
                if j < n and source[j] == '"':
                    hashes = j - i
                    i = scan_string(i, hashes)
                    continue
            elif ch == '"':
                i = scan_string(i, 0)
                continue

            i += 1
        return i

    def scan_string(start: int, hashes: int) -> int:
        quote_pos = start + hashes
        if source[quote_pos:quote_pos + 3] == '"""':
            quote_len = 3
        else:
            quote_len = 1
        close_delim = ('"' * quote_len) + ("#" * hashes)
        escape_prefix = "\\" + ("#" * hashes)

        i = quote_pos + quote_len
        while i < n:
            if source.startswith(close_delim, i):
                end = i + len(close_delim)
                # Keep outer quotes so adjacent tokens cannot merge; interior chars
                # outside \(...) interpolations were already blanked above.
                if hashes:
                    blank(start, start + hashes)
                    blank(i + quote_len, end)
                return end
            if source.startswith(escape_prefix, i):
                after_esc = i + len(escape_prefix)
                if after_esc < n and source[after_esc] == "(":
                    # Preserve code inside Swift string interpolation \(...).
                    blank(i, after_esc + 1)
                    end_interp = scan_code(after_esc + 1, stop_on_paren=True)
                    if end_interp > 0 and source[end_interp - 1] == ")":
                        blank(end_interp - 1, end_interp)
                    i = end_interp
                    continue
                if after_esc < n:
                    blank(i, after_esc + 1)
                    i = after_esc + 1
                    continue
            if out[i] != "\n":
                out[i] = " "
            i += 1
        return n

    scan_code(0, stop_on_paren=False)
    return "".join(out)


def imports_fluid_audio(masked: str) -> bool:
    return bool(IMPORT_FLUID_AUDIO_RE.search(masked))


def find_fluid_audio_files(sources_root: Path) -> list[Path]:
    matched: list[Path] = []
    for path in sorted(sources_root.rglob("*.swift")):
        source = path.read_text(encoding="utf-8")
        if "FluidAudio" not in source:
            continue
        if imports_fluid_audio(strip_swift_comments_and_strings(source)):
            matched.append(path)
    return matched


def _prev_non_ws_index(text: str, pos: int) -> int:
    i = pos - 1
    while i >= 0 and text[i].isspace():
        i -= 1
    return i


def _prev_word(text: str, pos: int) -> tuple[str, int] | None:
    i = _prev_non_ws_index(text, pos)
    if i < 0:
        return None
    if text[i] in "?!" and i > 0 and (text[i - 1].isalnum() or text[i - 1] == "_"):
        end = i + 1
        j = i - 1
        while j >= 0 and (text[j].isalnum() or text[j] == "_"):
            j -= 1
        return text[j + 1:end], j + 1
    if text[i].isalnum() or text[i] == "_":
        end = i + 1
        j = i
        while j >= 0 and (text[j].isalnum() or text[j] == "_"):
            j -= 1
        return text[j + 1:end], j + 1
    return None


def _is_preceded_by_decl_keyword(masked: str, pos: int) -> bool:
    prev = _prev_word(masked, pos)
    return prev is not None and prev[0] in DECL_KEYWORDS


def _preceding_await_start(masked: str, pos: int) -> int | None:
    """Return the start offset of `await` if it applies directly to the call at `pos`."""
    cursor = pos
    while True:
        idx = _prev_non_ws_index(masked, cursor)
        if idx < 0:
            return None
        if masked[idx] == "(":
            # Only cross grouping parentheses, not call arguments like `await foo(Bar())`.
            before_paren = _prev_non_ws_index(masked, idx)
            if before_paren >= 0 and (
                masked[before_paren].isalnum() or masked[before_paren] in "_)]}?!"
            ):
                return None
            cursor = idx
            continue
        prev = _prev_word(masked, cursor)
        if prev is None:
            return None
        word, word_start = prev
        if word == "await":
            before_await = _prev_non_ws_index(masked, word_start)
            if before_await >= 0 and masked[before_await] == ".":
                return None
            return word_start
        if word in ("try", "try?", "try!"):
            cursor = word_start
            continue
        return None


def _find_matching_paren(masked: str, open_idx: int) -> int | None:
    depth = 0
    for i in range(open_idx, len(masked)):
        ch = masked[i]
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
            if depth == 0:
                return i
    return None


def _parse_argument_labels(args_masked: str) -> tuple[str | None, ...]:
    if not args_masked.strip():
        return ()

    segments: list[str] = []
    depth = 0
    start = 0
    for i, ch in enumerate(args_masked):
        if ch in "([{":
            depth += 1
        elif ch in ")]}":
            depth = max(0, depth - 1)
        elif ch == "," and depth == 0:
            segments.append(args_masked[start:i])
            start = i + 1
    segments.append(args_masked[start:])

    # Swift allows a trailing comma after the last argument.
    if len(segments) > 1 and not segments[-1].strip():
        segments.pop()

    labels: list[str | None] = []
    for seg in segments:
        stripped = seg.strip()
        match = ARG_LABEL_RE.match(stripped)
        if match:
            labels.append(match.group(1) or match.group(2))
        else:
            labels.append(None)
    return tuple(labels)


def _is_direct_loader_method(receiver: str, method: str) -> bool:
    root = receiver.split(".")[0].strip()
    if root == "MLModel" and method == "load":
        return False
    low = method.lower()
    if low.startswith("download") or "huggingface" in low:
        return True
    if method in DIRECT_LOADER_METHODS:
        return True
    if root == "FluidAudio" and low.startswith(("load", "fetch", "download")):
        return True
    return False


def _is_allowed_local_call(call: CallSite) -> bool:
    return (
        call.member is None
        and not call.awaited
        and call.type_name is not None
        and call.labels is not None
        and (call.type_name, call.labels) in ALLOWED_LOCAL_FORMS
    )


def scan_source(source: str, path: Path) -> tuple[list[CallSite], list[str]]:
    """Find FluidAudio model-loading calls in a Swift source and return (calls, violations)."""
    masked = strip_swift_comments_and_strings(source)
    calls: list[CallSite] = []
    seen_open_parens: set[int] = set()
    callee_spans: list[tuple[int, int]] = []

    for match in LOADER_TYPE_CALL_RE.finditer(masked):
        prev_idx = _prev_non_ws_index(masked, match.start())
        if prev_idx >= 0 and masked[prev_idx] == ".":
            continue
        if _is_preceded_by_decl_keyword(masked, match.start()):
            continue

        module = match.group("module")
        type_name = match.group("type")
        if module is None and type_name in NON_FLUID_AUDIO_TYPES:
            continue
        if not LOADER_TYPE_NAME_RE.match(type_name):
            continue

        open_idx = match.end() - 1
        if open_idx in seen_open_parens:
            continue
        close_idx = _find_matching_paren(masked, open_idx)

        raw_member = match.group("member")
        member = re.sub(r"\s+", "", raw_member) if raw_member else None
        if member == "init":
            member = None

        labels = _parse_argument_labels(masked[open_idx + 1:close_idx]) if close_idx is not None else None
        end_idx = close_idx + 1 if close_idx is not None else open_idx + 1
        await_start = _preceding_await_start(masked, match.start())
        snippet_start = await_start if await_start is not None else match.start()
        line = source.count("\n", 0, match.start()) + 1

        seen_open_parens.add(open_idx)
        callee_spans.append((match.start(), open_idx))
        calls.append(CallSite(
            path=path,
            line=line,
            start=match.start(),
            end=end_idx,
            type_name=type_name,
            member=member,
            labels=labels,
            awaited=await_start is not None,
            text=source[snippet_start:end_idx].strip(),
        ))

    for match in DIRECT_LOADER_CALL_RE.finditer(masked):
        open_idx = match.end() - 1
        if open_idx in seen_open_parens:
            continue
        if _is_preceded_by_decl_keyword(masked, match.start()):
            continue

        raw_receiver = match.group("receiver") or ""
        receiver = re.sub(r"\s+", "", raw_receiver)
        method = match.group("method")
        if not _is_direct_loader_method(receiver, method):
            continue

        close_idx = _find_matching_paren(masked, open_idx)
        labels = _parse_argument_labels(masked[open_idx + 1:close_idx]) if close_idx is not None else None
        end_idx = close_idx + 1 if close_idx is not None else open_idx + 1
        await_start = _preceding_await_start(masked, match.start())
        snippet_start = await_start if await_start is not None else match.start()
        line = source.count("\n", 0, match.start()) + 1

        seen_open_parens.add(open_idx)
        callee_spans.append((match.start(), open_idx))
        calls.append(CallSite(
            path=path,
            line=line,
            start=match.start(),
            end=end_idx,
            type_name=receiver or None,
            member=method,
            labels=labels,
            awaited=await_start is not None,
            text=source[snippet_start:end_idx].strip(),
        ))

    for match in DIRECT_HUB_REF_RE.finditer(masked):
        if any(start <= match.start() < open_idx for start, open_idx in callee_spans):
            continue
        line = source.count("\n", 0, match.start()) + 1
        calls.append(CallSite(
            path=path,
            line=line,
            start=match.start(),
            end=match.end(),
            type_name=match.group(1),
            member=None,
            labels=None,
            awaited=False,
            text=source[match.start():match.end()].strip(),
        ))

    calls.sort(key=lambda c: c.start)
    violations: list[str] = []
    for call in calls:
        if _is_allowed_local_call(call):
            continue
        reason = (
            "async `await` form is disallowed"
            if call.awaited and call.member is None and (call.type_name, call.labels) in ALLOWED_LOCAL_FORMS
            else "unreviewed or downloading FluidAudio model loader call"
        )
        violations.append(f"{call.path}:{call.line}: {reason}: {call.text}")
    return calls, violations


def audit_sources(sources_root: Path) -> tuple[list[Path], list[CallSite], list[str]]:
    """Scan all Swift files under `sources_root` that import FluidAudio."""
    files = find_fluid_audio_files(sources_root)
    all_calls: list[CallSite] = []
    all_violations: list[str] = []
    for path in files:
        source = path.read_text(encoding="utf-8")
        calls, violations = scan_source(source, path)
        all_calls.extend(calls)
        all_violations.extend(violations)
    return files, all_calls, all_violations


class FluidAudioSources(unittest.TestCase):
    def test_sources_use_only_reviewed_local_initializers(self):
        files, calls, violations = audit_sources(SOURCES_ROOT)
        scanned_names = {path.name for path in files}
        self.assertTrue(
            {"SpeechActivityFilter.swift", "LocalModels.swift", "EchoAudio.swift", "VoiceFingerprint.swift"}
            <= scanned_names,
            f"Expected FluidAudio source files to be discovered automatically, got: {sorted(scanned_names)}",
        )
        self.assertEqual(violations, [], "\n".join(violations))
        seen_types = {call.type_name for call in calls}
        self.assertEqual(seen_types, {"VadManager", "LocalVqeManager", "Nemotron3Models"})

    def test_synthetic_allows_reviewed_local_forms_and_skips_non_importing_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "Sources"
            (root / "SampleTarget").mkdir(parents=True)
            (root / "OtherTarget").mkdir(parents=True)

            (root / "SampleTarget" / "LocalLoaders.swift").write_text(
                """\
                @preconcurrency import FluidAudio
                import CoreML
                import Foundation

                func loadAll(config: VadConfig, vqeConfig: LocalVqeConfig, nemotronConfig: Nemotron3Config,
                             model: MLModel, embedding: [Float], directory: URL) async throws {
                    // VadManager(config: .default) in a comment must be ignored.
                    /* ModelHub.loadModels(.vad) in a block comment must be ignored. */
                    let note = "VadManager(config: .default) and LocalVqeManager(config: .default)"
                    _ = (note, VadManager.chunkSize, FileManager.default.fileExists(atPath: directory.path))
                    let coreML = try await MLModel.load(contentsOf: directory, configuration: MLModelConfiguration())
                    let vad = VadManager(config: config, vadModel: coreML)
                    let vqeDir = try LocalVqeManager(
                        config: .init(variant: .v12, chunk: .batch256ms, computeUnits: .cpuOnly),
                        modelDirectory: directory
                    )
                    let vqeModel = FluidAudio.LocalVqeManager.init(config: vqeConfig, model: model)
                    let nemotron = try Nemotron3Models(
                        config: nemotronConfig,
                        model: model,
                        silenceEmbedding: embedding
                    )
                    _ = (vad, vqeDir, vqeModel, nemotron)
                }
                """,
                encoding="utf-8",
            )
            (root / "OtherTarget" / "NoImport.swift").write_text(
                """\
                import Foundation

                func unrelated() {
                    _ = VadManager(config: .default)
                    _ = RecordingModel()
                }
                """,
                encoding="utf-8",
            )

            files, calls, violations = audit_sources(root)
            self.assertEqual([path.name for path in files], ["LocalLoaders.swift"])
            self.assertEqual(violations, [], "\n".join(violations))
            seen_forms = {(call.type_name, call.labels) for call in calls}
            self.assertEqual(seen_forms, ALLOWED_LOCAL_FORMS)

    def test_synthetic_rejects_downloading_forms_and_model_hub(self):
        cases = [
            ("VadManager(config: .default)", "let d = try await VadManager(config: .default)"),
            ("VadManager()", "let d = try await VadManager()"),
            (
                "VadManager(config: .default, modelDirectory: dir)",
                "let d = try await VadManager(config: .default, modelDirectory: dir)",
            ),
            (
                "await LocalVqeManager(config: .default)",
                "let m = try await LocalVqeManager(config: .default)",
            ),
            (
                "await LocalVqeManager(config: config, modelDirectory: dir)",
                "let m = try await LocalVqeManager(config: config, modelDirectory: dir)",
            ),
            (
                "ModelHub.loadModels(.vad, directory: dir)",
                "let h = try await ModelHub.loadModels(.vad, directory: dir)",
            ),
            (
                "FluidAudio.ModelHub.download(.localVqe)",
                "let h = try await FluidAudio.ModelHub.download(.localVqe)",
            ),
            (
                "VadManager.init(config: .default)",
                "let d = try await VadManager.init(config: .default)",
            ),
            (
                "ModelHub",
                "let d = VadManager(config: .default, vadModel: ModelHub.shared)",
            ),
        ]
        for expected_call, snippet in cases:
            with self.subTest(call=expected_call):
                with tempfile.TemporaryDirectory() as tmp:
                    root = Path(tmp) / "Sources"
                    target = root / "FictionalTarget"
                    target.mkdir(parents=True)
                    swift_file = target / "Sample.swift"
                    swift_file.write_text(
                        f"import FluidAudio\n\nfunc run() async throws {{\n    {snippet}\n}}\n",
                        encoding="utf-8",
                    )
                    _, _, violations = audit_sources(root)
                    self.assertEqual(len(violations), 1, violations)
                    self.assertIn(str(swift_file), violations[0])
                    self.assertIn(expected_call, violations[0])

    def test_synthetic_rejects_unknown_fictional_fluid_audio_loaders(self):
        cases = [
            ("FictionalSpeechManager(config: .default)", "let m = try await FictionalSpeechManager(config: .default)"),
            ("FictionalDiarizerModels.downloadAndLoad()", "let m = try await FictionalDiarizerModels.downloadAndLoad()"),
            ("FictionalModelLoader.load(from: dir)", "let m = try await FictionalModelLoader.load(from: dir)"),
            ("FictionalAudioPipeline.downloadAndLoad()", "let m = try await FictionalAudioPipeline.downloadAndLoad()"),
            ("FictionalAssetDownloader.fetch(from: url)", "let m = try await FictionalAssetDownloader.fetch(from: url)"),
            ("VadManager(config: .default)", 'let s = "\\(try await VadManager(config: .default))"'),
            ("client?.downloadModels()", "let m = try await client?.downloadModels()"),
        ]
        for expected_call, snippet in cases:
            with self.subTest(call=expected_call):
                with tempfile.TemporaryDirectory() as tmp:
                    root = Path(tmp) / "Sources"
                    target = root / "NewTarget"
                    target.mkdir(parents=True)
                    swift_file = target / "FictionalLoader.swift"
                    swift_file.write_text(
                        f"@preconcurrency import FluidAudio\n\nfunc run() async throws {{\n    {snippet}\n}}\n",
                        encoding="utf-8",
                    )
                    _, _, violations = audit_sources(root)
                    self.assertEqual(len(violations), 1, violations)
                    self.assertIn(str(swift_file), violations[0])
                    self.assertIn(expected_call, violations[0])


if __name__ == "__main__":
    unittest.main()
