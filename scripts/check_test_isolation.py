"""Run hosted XCTest with a verified sandbox. This alone is not the full release gate."""

import argparse
import hashlib
import json
import os
import plistlib
import subprocess
import tempfile
import uuid
from pathlib import Path

from inspect_cadence_test_host import inspect

CASES = {"AppConfigurationTests/hostHasAnIndependentContainer()",
         "DocumentationScreenshotTests/navigationPreferencesAreIsolated()"}


def file_mark(path):
    if path.is_symlink():
        raise ValueError("Refusing an unexpected preferences symlink.")
    try:
        with path.open("rb") as f:
            s, data = os.fstat(f.fileno()), f.read()
    except FileNotFoundError:
        return None
    # Compare values without printing a key or value. A plist rewrite can change
    # representation, mtime and inode without changing the saved preferences.
    normalized = plistlib.dumps(plistlib.loads(data), fmt=plistlib.FMT_BINARY, sort_keys=True)
    return {"inode": s.st_ino, "size": s.st_size, "mtime": s.st_mtime_ns,
            "bytes": hashlib.sha256(data).digest(), "values": hashlib.sha256(normalized).digest()}


def file_mark_bytes(path):
    return hashlib.sha256(path.read_bytes()).digest()


def compare_marks(before, after):
    if before is None or after is None:
        return ["presence"] if before != after else []
    return [field for field in before if before[field] != after[field]]


def preference_marks():
    domain = "com.qenterra.cadence"
    home = Path.home()
    folders = {"outside-container": home / "Library/Preferences",
               "production-container": home / f"Library/Containers/{domain}/Data/Library/Preferences"}
    return {name: file_mark(folder / (domain + ".plist")) for name, folder in folders.items()}


def case_results(node):
    if isinstance(node, dict):
        if node.get("nodeType") == "Test Case":
            yield node["nodeIdentifier"], node["result"]
        for value in node.values():
            yield from case_results(value)
    elif isinstance(node, list):
        for value in node:
            yield from case_results(value)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--developer-dir", type=Path, required=True)
    p.add_argument("--derived-data", type=Path, help="Dedicated disposable build cache from this checkout.")
    selection = p.add_mutually_exclusive_group()
    selection.add_argument("--all-tests", action="store_true", help="Run the complete native suite, including fixture windows.")
    selection.add_argument("--only-testing", action="append", metavar="SUITE[/TEST]",
                           help="Targeted diagnostics; not a full native run.")
    p.add_argument("--locale", choices=("system", "en-US"), default="en-US",
                   help="Locale of this test process only; system leaves it unchanged.")
    p.add_argument("--index-store", type=Path, help="Use the full gate's common Swift index store.")
    p.add_argument("--configuration", choices=("Debug", "Release"), default="Debug")
    p.add_argument("--result-bundle", type=Path, help="Use this new xcresult path.")
    p.add_argument("--screenshot-capture-id", type=uuid.UUID)
    p.add_argument("--frame-pacing-run", type=uuid.UUID)
    args = p.parse_args()
    if (args.screenshot_capture_id or args.frame_pacing_run) and not args.only_testing:
        p.error("A recording or measurement must use an explicit isolated test selection.")
    dev = args.developer_dir.resolve(strict=True)
    xcode = dev.parent.parent
    if not xcode.name.endswith(".app") or xcode / "Contents/Developer" != dev:
        p.error("Expected the Contents/Developer directory of Xcode.app")
    root = Path(__file__).resolve().parents[1]
    work = Path(tempfile.mkdtemp(prefix="cadence-isolation-"))
    dd = args.derived_data.resolve() if args.derived_data else work / "DerivedData"
    if (dd / "Build/Products" / args.configuration / "Cadence.app").exists():
        p.error("The supplied DerivedData must not contain a production app; use a separate path.")
    print(f"Verification directory: {work}", flush=True)
    env = {key: value for key, value in os.environ.items()
           if not key.startswith(("CADENCE_SCREENSHOT_", "TEST_RUNNER_CADENCE_SCREENSHOT_", "TEST_RUNNER_CADENCE_FRAME_PACING_"))}
    env["DEVELOPER_DIR"] = str(dev)
    if args.screenshot_capture_id:
        env["TEST_RUNNER_CADENCE_SCREENSHOT_CAPTURE_ID"] = str(args.screenshot_capture_id).upper()
    if args.frame_pacing_run:
        env["TEST_RUNNER_CADENCE_FRAME_PACING_RUN"] = str(args.frame_pacing_run).upper()
    scheme = "CadenceIsolatedTests" if args.locale == "system" else "CadenceIsolatedTestsEnglish"
    command = ["/usr/bin/xcodebuild", "-project", "Cadence.xcodeproj", "-scheme", scheme,
               "-configuration", args.configuration, "-derivedDataPath", str(dd), "-destination", "platform=macOS,arch=arm64",
               "-onlyUsePackageVersionsFromResolvedFile", "-jobs", "2", "CADENCE_TEST_XCODE_APP=" + str(xcode)]
    if args.configuration == "Release":
        command.extend(["ENABLE_TESTABILITY=YES", "ONLY_ACTIVE_ARCH=YES", "ARCHS=arm64"])
    if args.index_store:
        command.append("INDEX_DATA_STORE_DIR=" + str(args.index_store.resolve()))
    subprocess.run(command + ["build"], cwd=root, env=env, check=True)
    products = dd / "Build/Products" / args.configuration
    if (products / "Cadence.app").exists():
        raise RuntimeError("Unexpected production app in the test-only scheme")
    host = products / "CadenceTestHost.app"
    inspect(host, dev)
    before = preference_marks()
    bundle = args.result_bundle or work / ("full-native.xcresult" if args.all_tests else "targeted.xcresult" if args.only_testing else "smoke.xcresult")
    receipt = work / "preference-observation.json"
    fd, marker = tempfile.mkstemp(prefix=".cadence-sandbox-proof.", dir=Path.home())
    marker = Path(marker)
    with os.fdopen(fd, "wb") as stream:
        stream.write(os.urandom(64))
    expected_marker = file_mark_bytes(marker)
    env["TEST_RUNNER_CADENCE_ISOLATION_SENTINEL"] = str(marker)
    selected = [] if args.all_tests else ["-only-testing:CadenceTests/" + name
                                        for name in args.only_testing or sorted(CASES)]
    locale_options = [] if args.locale == "system" else ["-testLanguage", "en", "-testRegion", "US"]
    try:
        subprocess.run(command + ["-parallel-testing-enabled", "NO", "-resultBundlePath", str(bundle)]
                       + locale_options + selected + ["test-without-building"],
                       cwd=root, env=env, check=True)
    finally:
        try:
            after = preference_marks()
            changes = {name: fields for name in before if (fields := compare_marks(before[name], after[name]))}
            marker_intact = file_mark_bytes(marker) == expected_marker
            receipt.write_text(json.dumps({"changedFields": changes, "syntheticMarkerUnchanged": marker_intact},
                                          indent=2) + "\n")
            if not marker_intact:
                raise RuntimeError("Synthetic isolation marker changed unexpectedly.")
            if any(set(fields) & {"presence", "values"} for fields in changes.values()):
                raise RuntimeError(f"Production preference values or presence changed. No automatic restore. See {receipt}")
            inspect(host, dev)
        finally:
            marker.unlink(missing_ok=True)
    result_command = ["/usr/bin/xcrun", "xcresulttool", "get", "test-results"]
    nodes = json.loads(subprocess.check_output(result_command + ["tests", "--path", str(bundle)], env=env))
    actual = list(case_results(nodes))
    if args.only_testing:
        if not actual or not any(result == "Passed" for _, result in actual):
            raise RuntimeError("The selected diagnostics did not execute a passing test.")
    elif not all(dict(actual).get(key) == "Passed" for key in CASES) or (not args.all_tests and len(actual) != 2):
        raise RuntimeError("Both named isolation tests must pass.")
    print(f"Native XCTest completed, production preference values unchanged. Not the full gate. Results: {bundle}")


if __name__ == "__main__":
    main()
