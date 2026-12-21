#!/usr/bin/env python3
"""Verify one synthetic library across three launches of Cadence's isolated XCTest host."""
import argparse
import json
import os
import re
import subprocess
import sys
import uuid
from pathlib import Path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--developer-dir", type=Path, required=True)
    parser.add_argument("--derived-data", type=Path, required=True, help="Cache for the test-only scheme.")
    parser.add_argument("--results", type=Path, required=True, help="A new directory to retain xcresults and receipts.")
    args = parser.parse_args()
    output = args.results.resolve()
    output.mkdir(parents=True, exist_ok=False)
    token = str(uuid.uuid4()).upper()
    env = dict(os.environ, DEVELOPER_DIR=str(args.developer_dir.resolve()), TEST_RUNNER_CADENCE_SCENARIO_JOURNEY_ID=token)
    guard = Path(__file__).with_name("check_test_isolation.py")
    cases = {"AppConfigurationTests/hostHasAnIndependentContainer()", "OfflineLibraryJourneyTests/offlineRemount()"}
    hosts = {}
    for step in ("seed", "offline", "restored"):
        env["TEST_RUNNER_CADENCE_SCENARIO_JOURNEY_STEP"] = step
        log = output / f"{step}.log"
        bundle = output / f"{step}.xcresult"
        command = [sys.executable, "-B", str(guard), "--developer-dir", env["DEVELOPER_DIR"], "--derived-data",
                   str(args.derived_data.resolve()), "--locale", "en-US", "--result-bundle", str(bundle),
                   "--only-testing", "AppConfigurationTests/hostHasAnIndependentContainer()",
                   "--only-testing", "OfflineLibraryJourneyTests"]
        with log.open("w") as stream:
            subprocess.run(command, env=env, stdout=stream, stderr=subprocess.STDOUT, check=True)
        raw = subprocess.check_output(["/usr/bin/xcrun", "xcresulttool", "get", "test-results", "tests",
                                      "--path", str(bundle)], env=env)
        if dict(test_cases(json.loads(raw))) != {name: "Passed" for name in cases}:
            raise RuntimeError(f"Missing a passing test in {bundle}")
        marker = re.search(rf"CadenceOfflineJourney phase={step} token={token} pid=(\d+)", log.read_text())
        if not marker or marker[1] in hosts.values():
            raise RuntimeError(f"Missing independent test host evidence in {log}")
        hosts[step] = marker[1]
        print(f"{step}: 2/2; independent test host PID {marker[1]}", flush=True)
    (output / "journey-receipt.json").write_text(json.dumps({"journey": token, "processes": hosts}, indent=2) + "\n")


def test_cases(node):
    if isinstance(node, dict):
        if node.get("nodeType") == "Test Case":
            yield node["nodeIdentifier"], node["result"]
        for value in node.values():
            yield from test_cases(value)
    elif isinstance(node, list):
        for value in node:
            yield from test_cases(value)


if __name__ == "__main__":
    main()
