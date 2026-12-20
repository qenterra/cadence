"""Fail closed before running a locally built, signed macOS XCTest host."""

import argparse
import plistlib
import subprocess
from pathlib import Path

HOST_ID = "com.qenterra.cadence.testhost"
SANDBOX = "com.apple.security.app-sandbox"
READ = "com.apple.security.temporary-exception.files.absolute-path.read-only"
MACH = "com.apple.security.temporary-exception.mach-lookup.global-name"
TEST_SERVICES = {"com.apple.testmanagerd", "com.apple.dt.testmanagerd.runner", "com.apple.coresymbolicationd"}


def validate_profile(entitlements, xcode_app):
    """Reject unknown capabilities, writable exceptions, or any extra reads."""
    if (set(entitlements) - {SANDBOX, READ, MACH, "com.apple.security.get-task-allow"}
            or entitlements.get(SANDBOX) is not True
            or entitlements.get(READ) != [str(xcode_app) + "/"]
            or set(entitlements.get(MACH, [])) != TEST_SERVICES):
        raise ValueError("Refusing test host: its sandbox is missing or broader than the local Xcode resources.")


def inspect(host, developer_dir):
    developer_dir = developer_dir.resolve(strict=True)
    xcode_app = developer_dir.parent.parent
    if (not xcode_app.name.endswith(".app") or developer_dir != xcode_app / "Contents/Developer"
            or plistlib.loads((xcode_app / "Contents/Info.plist").read_bytes())["CFBundleIdentifier"] != "com.apple.dt.Xcode"):
        raise ValueError("Expected the Contents/Developer directory of Xcode.app.")
    host = host.resolve(strict=True)
    test_bundle = host / "Contents/PlugIns/CadenceTests.xctest"
    info = plistlib.loads((host / "Contents/Info.plist").read_bytes())
    if (info.get("CFBundleIdentifier") != HOST_ID or info.get("CFBundleExecutable") != "CadenceTestHost"
            or not info.get("LSUIElement") or "CFBundleDocumentTypes" in info or "CFBundleURLTypes" in info
            or any(key.startswith("SU") for key in info)):
        raise ValueError("Expected the background-only test host, without product handlers or updater.")
    for bundle in (host, test_bundle):
        subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(bundle)], check=True)
    result = subprocess.run(["/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", str(host)],
                            capture_output=True, check=True)
    validate_profile(plistlib.loads(result.stdout), xcode_app)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("host", type=Path)
    parser.add_argument("developer_dir", type=Path)
    args = parser.parse_args()
    inspect(args.host, args.developer_dir)
