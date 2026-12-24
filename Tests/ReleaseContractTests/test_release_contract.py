from __future__ import annotations

import json
import itertools
import os
import plistlib
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))

from release_contract import (  # noqa: E402
    ReleaseContractError,
    environment_values,
    validate_product_surfaces,
    validate_public_release_environment,
)


class CadenceReleaseContractTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary_directory = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary_directory.name)
        manifest = {
            "schemaVersion": 1,
            "product": {
                "name": "Cadence",
                "artifactStem": "Cadence",
                "bundleIdentifier": "com.qenterra.cadence",
                "humanReleaseName": "Cadence 0.2.0 Beta 1 (2)",
            },
            "release": {
                "marketingVersion": "0.2.0",
                "build": 2,
                "channel": "beta",
                "iteration": 1,
                "version": "0.2.0-beta.1",
                "tag": "v0.2.0-beta.1",
            },
            "platform": {
                "name": "macOS",
                "minimumVersion": "26.0",
                "architecture": "arm64",
            },
            "distribution": {
                "signing": "ad-hoc",
                "notarized": False,
                "gatekeeperDisclosure": True,
            },
            "updates": {
                "provider": "sparkle",
                "enabled": True,
                "feedURL": "https://example.invalid/appcast.xml",
                "keyAccount": "com.qenterra.cadence",
                "publicKey": "fixture-public-key",
                "embedReleaseNotes": True,
            },
            "installer": {
                "format": "dmg",
                "style": "soft-graphite-monochrome",
                "applicationsAlias": True,
            },
            "artifacts": {
                "installer": "Cadence-0.2.0-beta.1-arm64.dmg",
                "update": "Cadence-0.2.0-beta.1-arm64.zip",
                "checksums": "Cadence-0.2.0-beta.1-SHA256SUMS.txt",
            },
        }
        (self.root / "release-contract.json").write_text(json.dumps(manifest), encoding="utf-8")
        (self.root / "project.yml").write_text(
            'deploymentTarget:\n  macOS: "26.0"\n'
            'MARKETING_VERSION: "0.2.0"\n'
            'CURRENT_PROJECT_VERSION: "2"\n'
            'PRODUCT_BUNDLE_IDENTIFIER: com.qenterra.cadence\n'
            'SUFeedURL: https://example.invalid/appcast.xml\n'
            'SUPublicEDKey: fixture-public-key\n',
            encoding="utf-8",
        )
        (self.root / "README.md").write_text(
            "Version 0.2.0-beta.1\n"
            "Cadence-0.2.0-beta.1-arm64.dmg\n"
            "This ad-hoc beta is not notarized and macOS may show Gatekeeper friction.\n"
            "Use manual download; no automatic update is published.\n",
            encoding="utf-8",
        )
        (self.root / "CHANGELOG.md").write_text(
            "## [0.2.0-beta.1] - 2026-08-13\n",
            encoding="utf-8",
        )
        (self.root / "docs").mkdir()
        (self.root / "docs" / "UPDATES.md").write_text(
            "Cadence 0.2.0 Beta 1 (2)\n"
            "v0.2.0-beta.1\n"
            "Cadence-0.2.0-beta.1-arm64.dmg\n"
            "Cadence-0.2.0-beta.1-arm64.zip\n"
            "Cadence-0.2.0-beta.1-SHA256SUMS.txt\n",
            encoding="utf-8",
        )

    def tearDown(self) -> None:
        self.temporary_directory.cleanup()

    def test_aligned_product_surfaces_pass(self) -> None:
        self.assertEqual(validate_product_surfaces(self.root), [])

    def test_public_version_does_not_require_a_displayed_build_number(self) -> None:
        updates = self.root / "docs" / "UPDATES.md"
        updates.write_text(updates.read_text(encoding="utf-8").replace(" (2)", ""), encoding="utf-8")
        self.assertEqual(validate_product_surfaces(self.root), [])

        project = self.root / "project.yml"
        project.write_text(
            project.read_text(encoding="utf-8").replace('CURRENT_PROJECT_VERSION: "2"', 'CURRENT_PROJECT_VERSION: "1"'),
            encoding="utf-8",
        )
        self.assertIn("CURRENT_PROJECT_VERSION", "\n".join(validate_product_surfaces(self.root)))

    def test_version_and_artifact_drift_fail_together(self) -> None:
        project = self.root / "project.yml"
        project.write_text(
            project.read_text(encoding="utf-8").replace('"0.2.0"', '"0.3.0"'),
            encoding="utf-8",
        )
        readme = self.root / "README.md"
        readme.write_text(
            readme.read_text(encoding="utf-8").replace(
                "Cadence-0.2.0-beta.1-arm64.dmg",
                "Cadence-latest.dmg",
            ),
            encoding="utf-8",
        )

        errors = "\n".join(validate_product_surfaces(self.root))

        self.assertIn("MARKETING_VERSION", errors)
        self.assertIn("README.md must include Cadence-0.2.0-beta.1-arm64.dmg", errors)

    def test_manifest_emits_packaging_values_without_renaming(self) -> None:
        values = environment_values(self.root)

        self.assertEqual(values["PUBLIC_VERSION"], "0.2.0-beta.1")
        self.assertEqual(values["TAG"], "v0.2.0-beta.1")
        self.assertEqual(values["DMG_NAME"], "Cadence-0.2.0-beta.1-arm64.dmg")
        self.assertEqual(values["ZIP_NAME"], "Cadence-0.2.0-beta.1-arm64.zip")
        self.assertEqual(
            values["CHECKSUMS_NAME"],
            "Cadence-0.2.0-beta.1-SHA256SUMS.txt",
        )
        self.assertEqual(values["SPARKLE_KEY_ACCOUNT"], "com.qenterra.cadence")
        self.assertEqual(values["SPARKLE_PUBLIC_KEY"], "fixture-public-key")

    def test_sparkle_public_key_drift_fails_product_surfaces(self) -> None:
        project = self.root / "project.yml"
        project.write_text(
            project.read_text(encoding="utf-8").replace(
                "SUPublicEDKey: fixture-public-key",
                "SUPublicEDKey: wrong-key",
            ),
            encoding="utf-8",
        )

        self.assertIn("SUPublicEDKey", "\n".join(validate_product_surfaces(self.root)))

    def test_public_release_rejects_missing_credentials(self) -> None:
        self.set_distribution("developer-id", True, False)
        errors = validate_public_release_environment(self.root, {})

        self.assertIn("CADENCE_DEVELOPER_ID_APPLICATION is required", errors)
        self.assertIn("CADENCE_DEVELOPMENT_TEAM is required", errors)
        self.assertIn("CADENCE_NOTARY_KEYCHAIN_PROFILE is required", errors)

    def test_public_ad_hoc_release_accepts_disclosure_without_credentials(self) -> None:
        self.assertEqual(validate_public_release_environment(self.root, {}), [])
        self.assertEqual(environment_values(self.root)["DISTRIBUTION_SIGNING"], "ad-hoc")

    def test_public_ad_hoc_release_requires_each_disclosure(self) -> None:
        readme = self.root / "README.md"
        original = readme.read_text(encoding="utf-8")
        for disclosure in ("ad-hoc", "not notarized", "Gatekeeper", "manual download"):
            with self.subTest(disclosure=disclosure):
                readme.write_text(original.replace(disclosure, "omitted"), encoding="utf-8")
                self.assertIn(
                    f"README.md Gatekeeper disclosure must include {disclosure}",
                    validate_public_release_environment(self.root, {}),
                )

    def test_mixed_distribution_claims_fail_before_packaging(self) -> None:
        for signing, notarized, disclosure in itertools.product(
            ("developer-id", "ad-hoc", "unknown"), (False, True), (False, True)
        ):
            if (signing, notarized, disclosure) in {
                ("developer-id", True, False), ("ad-hoc", False, True)
            }:
                continue
            with self.subTest(signing=signing, notarized=notarized, disclosure=disclosure):
                self.set_distribution(signing, notarized, disclosure)
                with self.assertRaisesRegex(ReleaseContractError, "mixed claims"):
                    environment_values(self.root)
                with self.assertRaisesRegex(ReleaseContractError, "mixed claims"):
                    validate_public_release_environment(self.root, {})

    def set_distribution(self, signing: str, notarized: bool, disclosure: bool) -> None:
        path = self.root / "release-contract.json"
        manifest = json.loads(path.read_text(encoding="utf-8"))
        manifest["distribution"] = {
            "signing": signing,
            "notarized": notarized,
            "gatekeeperDisclosure": disclosure,
        }
        path.write_text(json.dumps(manifest), encoding="utf-8")

    def test_public_release_accepts_complete_distribution_contract(self) -> None:
        manifest_path = self.root / "release-contract.json"
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        manifest["distribution"] = {
            "signing": "developer-id",
            "notarized": True,
            "gatekeeperDisclosure": False,
        }
        manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
        environment = {
            "CADENCE_DEVELOPER_ID_APPLICATION": "Developer ID Application: QenTerra",
            "CADENCE_DEVELOPMENT_TEAM": "ABCDE12345",
            "CADENCE_NOTARY_KEYCHAIN_PROFILE": "cadence-notary",
        }

        self.assertEqual(
            validate_public_release_environment(self.root, environment),
            [],
        )


class GitLFSBootstrapTests(unittest.TestCase):
    def test_bootstrap_pins_filters_to_absolute_executable_for_xcode(self) -> None:
        with tempfile.TemporaryDirectory() as directory_name:
            directory = Path(directory_name)
            shim_directory = directory / "bin"
            shim_directory.mkdir()
            git_lfs = shim_directory / "git-lfs"
            git_lfs.write_text(
                "#!/usr/bin/env bash\n"
                "set -euo pipefail\n"
                "[[ \"${1:-}\" == version ]]\n",
                encoding="utf-8",
            )
            git_lfs.chmod(0o755)
            global_config = directory / "gitconfig"

            result = subprocess.run(
                ["bash", str(ROOT / "scripts" / "configure_git_lfs.sh")],
                check=False,
                capture_output=True,
                text=True,
                env={
                    **os.environ,
                    "GIT_CONFIG_GLOBAL": str(global_config),
                    "GIT_LFS_EXECUTABLE": str(git_lfs),
                    "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                },
            )

            self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
            configured = subprocess.run(
                [
                    "/usr/bin/git",
                    "config",
                    "--file",
                    str(global_config),
                    "--get-regexp",
                    r"^filter\.lfs\.",
                ],
                check=True,
                capture_output=True,
                text=True,
            ).stdout
            self.assertIn(f"filter.lfs.process {git_lfs} filter-process", configured)
            self.assertIn(f"filter.lfs.smudge {git_lfs} smudge -- %f", configured)
            self.assertIn(f"filter.lfs.clean {git_lfs} clean -- %f", configured)
            self.assertIn("filter.lfs.required true", configured)


class PeripheryScopeContractTests(unittest.TestCase):
    def run_scanner(self, result):
        with tempfile.TemporaryDirectory() as directory:
            scratch = Path(directory)
            scanner = scratch / "periphery"
            arguments = scratch / "arguments"
            index = scratch / "index"
            index.mkdir()
            scanner.write_text(
                "#!/bin/bash\n"
                "printf '%s\\0' \"$@\" > \"$CADENCE_SCANNER_ARGUMENTS\"\n"
                "exit \"$CADENCE_SCANNER_RESULT\"\n",
                encoding="utf-8",
            )
            scanner.chmod(0o700)
            baseline = ROOT / ".periphery-baseline.json"
            completed = subprocess.run(
                ["/bin/bash", str(ROOT / "scripts" / "verify_periphery.sh")],
                cwd=ROOT,
                env={
                    **os.environ,
                    "PATH": f"{scratch}:/usr/bin:/bin",
                    "CADENCE_PERIPHERY_BASELINE": str(baseline),
                    "CADENCE_PERIPHERY_INDEX_STORE_PATH": str(index),
                    "CADENCE_SCANNER_ARGUMENTS": str(arguments),
                    "CADENCE_SCANNER_RESULT": str(result),
                },
                capture_output=True,
                text=True,
                check=False,
            )
            captured = arguments.read_bytes().decode().rstrip("\0").split("\0")
            return completed.returncode, captured, str(index), str(baseline)

    def test_scanner_keeps_every_app_and_test_index_unit_and_strict_baseline(self):
        result, arguments, index, baseline = self.run_scanner(0)
        self.assertEqual(result, 0)
        # Exact argument equality rejects broadening the external-library
        # exception to other vendor paths, app/test sources or all public APIs.
        self.assertEqual(arguments, [
            "scan", "--project", "Cadence.xcodeproj", "--schemes", "Cadence",
            "--index-store-path", index, "--skip-build", "--skip-schemes-validation",
            "--retain-swift-ui-previews", "--retain-codable-properties",
            "--retain-objc-accessible", "--retain-assign-only-properties",
            "--baseline", baseline, "--strict", "--disable-update-check",
            "--index-exclude", "**/*?.build/**/*", "**/SourcePackages/checkouts/**",
            str(ROOT / "vendor" / "design-system" / "**"),
        ])

    def test_scanner_failure_is_not_ignored(self):
        result, _, _, _ = self.run_scanner(7)
        self.assertEqual(result, 7)


class DependencyResolutionContractTests(unittest.TestCase):
    def test_sparkle_resolution_uses_security_fixed_release(self) -> None:
        project = (ROOT / "project.yml").read_text(encoding="utf-8")
        resolved = json.loads(
            (
                ROOT
                / "Cadence.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
            ).read_text(encoding="utf-8")
        )

        self.assertIn(
            "  Sparkle:\n"
            "    url: https://github.com/sparkle-project/Sparkle.git\n"
            "    exactVersion: 2.11.0\n",
            project,
        )
        sparkle = next(pin for pin in resolved["pins"] if pin["identity"] == "sparkle")
        self.assertEqual(sparkle["state"]["version"], "2.11.0")
        self.assertEqual(
            sparkle["state"]["revision"],
            "bef2743ccad93e1c04e70c44cd80252d90d2637f",
        )


class TestHostContract(unittest.TestCase):
    def test_test_bundle_loads_the_test_host_in_every_configuration(self):
        project = (ROOT / "Cadence.xcodeproj/project.pbxproj").read_text()
        hosts = [line.strip() for line in project.splitlines()
                 if line.strip().startswith("TEST_HOST = ")]
        self.assertEqual(len(hosts), 2)
        for setting in hosts:
            self.assertIn("CadenceTestHost.app/Contents/MacOS/CadenceTestHost", setting)

    def test_test_host_is_sandboxed_without_product_capabilities(self):
        from inspect_cadence_test_host import validate_profile

        with (ROOT / "Tests/TestHost/TestHost.entitlements").open("rb") as stream:
            declared = plistlib.load(stream)
        self.assertEqual(declared["com.apple.security.temporary-exception.files.absolute-path.read-only"],
                         ["$(CADENCE_TEST_XCODE_APP)/"])
        resolved = dict(declared)
        key = "com.apple.security.temporary-exception.files.absolute-path.read-only"
        xcode = Path("/Applications/Xcode.app")
        resolved[key] = [str(xcode) + "/"]
        validate_profile(resolved, xcode)
        for change in [{key: ["/"]}, {key: [str(xcode) + "/", "/Users/"]},
                       {"com.apple.security.app-sandbox": False},
                       {"com.apple.security.temporary-exception.files.absolute-path.read-write": ["/"]},
                       {"com.apple.security.assets.music.read-only": True},
                       {"com.apple.security.temporary-exception.mach-lookup.global-name": ["other"]}]:
            with self.subTest(change=change), self.assertRaises(ValueError):
                validate_profile({**resolved, **change}, xcode)

    def test_test_host_does_not_inherit_the_products_info_plist(self):
        project = (ROOT / "Cadence.xcodeproj/project.pbxproj").read_text()
        self.assertEqual(project.count("INFOPLIST_FILE = Tests/TestHost/Info.plist;"), 2)
        with (ROOT / "Tests/TestHost/Info.plist").open("rb") as stream:
            info = plistlib.load(stream)
        self.assertNotIn("CFBundleURLTypes", info)
        self.assertNotIn("CFBundleDocumentTypes", info)
        self.assertFalse(any(key.startswith("SU") for key in info))

    def test_screenshot_recording_preserves_the_host_signature(self):
        script = (ROOT / "scripts/update_screenshots.sh").read_text()
        self.assertNotIn("CODE_SIGN_ENTITLEMENTS=", script)


class ProductVerificationPlanTests(unittest.TestCase):
    def test_verification_target_matches_the_app_without_allowing_registration_or_archive(self):
        from inspect_cadence_product_build import load_plan, validate_plan, verify_inputs

        verify_inputs(ROOT)
        objects, scheme = load_plan(ROOT)
        config = scheme.find("BuildAction/BuildActionEntries/BuildActionEntry")
        config.set("buildForArchiving", "YES")
        with self.assertRaisesRegex(ValueError, "must not archive"):
            validate_plan(objects, scheme)
        config.set("buildForArchiving", "NO")
        target = next(item for item in objects.values() if item.get("name") == "CadenceProductVerification"
                      and item.get("isa") == "PBXNativeTarget")
        target["productType"] = "com.apple.product-type.application"
        with self.assertRaisesRegex(ValueError, "must remain a bundle"):
            validate_plan(objects, scheme)


    def test_local_design_products_resolve_to_one_declared_package(self):
        from inspect_cadence_product_build import (
            EMBEDDED_DESIGN_PRODUCTS, load_plan, package_names, validate_plan,
        )

        objects, scheme = load_plan(ROOT)
        local_id = next(key for key, item in objects.items()
                        if item.get("isa") == "XCLocalSwiftPackageReference")
        app = next(item for item in objects.values() if item.get("name") == "Cadence")
        mirror = next(item for item in objects.values()
                      if item.get("name") == "CadenceProductVerification")
        self.assertEqual(
            {product for package, product in package_names(objects, app)
             if package == local_id},
            EMBEDDED_DESIGN_PRODUCTS,
        )
        self.assertEqual(package_names(objects, app), package_names(objects, mirror))
        for key in mirror["packageProductDependencies"]:
            dep = objects[key]
            if dep["productName"] in EMBEDDED_DESIGN_PRODUCTS:
                # The explicit form must mean exactly the same package as
                # XcodeGen's normal implicit local product representation.
                dep["package"] = local_id
        validate_plan(objects, scheme)

    def test_implicit_local_products_fail_closed_on_wrong_name_path_or_reference(self):
        from inspect_cadence_product_build import load_plan, validate_plan

        for mutation, error in (
            ("unknown-product", "Non-design product"),
            ("external-path", "Embedded design product"),
            ("remote-reassignment", "Embedded design product"),
            ("different-product", "changed the product's dependencies"),
        ):
            with self.subTest(mutation=mutation):
                objects, scheme = load_plan(ROOT)
                mirror = next(item for item in objects.values()
                              if item.get("name") == "CadenceProductVerification")
                local = next(item for item in objects.values()
                             if item.get("isa") == "XCLocalSwiftPackageReference")
                remote_id = next(key for key, item in objects.items()
                                 if item.get("isa") == "XCRemoteSwiftPackageReference")
                dep = next(objects[key] for key in mirror["packageProductDependencies"]
                           if objects[key]["productName"] == "QenTerraFoundation")
                if mutation == "unknown-product":
                    dep["productName"] = "UnrecognizedLocalProduct"
                    dep.pop("package", None)
                elif mutation == "external-path":
                    local["relativePath"] = "../design-system"
                elif mutation == "remote-reassignment":
                    dep["package"] = remote_id
                else:
                    dep["productName"] = "QenTerraComponents"
                with self.assertRaisesRegex(ValueError, error):
                    validate_plan(objects, scheme)

    def test_rust_archive_build_is_shared_and_sandbox_exception_is_build_only(self):
        from inspect_cadence_product_build import load_plan

        objects, _ = load_plan(ROOT)
        targets = {value.get("name"): (key, value) for key, value in objects.items()
                   if value.get("isa") in {"PBXNativeTarget", "PBXAggregateTarget"}}
        self.assertIn("CadenceRustCore", targets)
        rust_id, rust_target = targets["CadenceRustCore"]
        self.assertEqual(rust_target["isa"], "PBXAggregateTarget")
        self.assertNotIn("productReference", rust_target)
        phases = [objects[key] for key in rust_target.get("buildPhases", [])]
        self.assertEqual(len(phases), 1)
        self.assertEqual(phases[0]["isa"], "PBXShellScriptBuildPhase")
        self.assertIn('scripts/build_rust.sh', phases[0]["shellScript"])
        self.assertIn("$(CADENCE_RUST_BUILD_DIR)/libcadence_core.a", phases[0]["outputPaths"])
        for name, (_, target) in targets.items():
            configurations = objects[target["buildConfigurationList"]]["buildConfigurations"]
            for key in configurations:
                settings = objects[key]["buildSettings"]
                if name == "CadenceRustCore":
                    self.assertEqual(settings["ENABLE_USER_SCRIPT_SANDBOXING"], "NO")
                else:
                    self.assertNotEqual(settings.get("ENABLE_USER_SCRIPT_SANDBOXING"), "NO", name)
                if name in {"Cadence", "CadenceProductVerification", "CadenceTestHost"}:
                    self.assertEqual(settings["SWIFT_OBJC_BRIDGING_HEADER"], "Rust/CadenceCore.h")
                    self.assertIn("$(CADENCE_RUST_BUILD_DIR)/libcadence_core.a", settings["OTHER_LDFLAGS"])
        for name in ("Cadence", "CadenceProductVerification", "CadenceTestHost"):
            _, target = targets[name]
            self.assertIn(rust_id, [objects[key].get("target") for key in target["dependencies"]])
        rust_build = (ROOT / "scripts/build_rust.sh").read_text(encoding="utf-8")
        self.assertIn("cargo build --locked --release", rust_build)
        self.assertIn("--target aarch64-apple-darwin", rust_build)

    def test_verification_rejects_an_indirect_product_dependency(self):
        from inspect_cadence_product_build import load_plan, validate_plan

        objects, scheme = load_plan(ROOT)
        rust = next(value for value in objects.values() if value.get("name") == "CadenceRustCore"
                    and value.get("isa") == "PBXAggregateTarget")
        rust["dependencies"] = ["unexpected-product-dependency"]
        with self.assertRaisesRegex(ValueError, "cannot build or register"):
            validate_plan(objects, scheme)


class ReleaseScriptContractTests(unittest.TestCase):
    def test_developer_id_mode_retains_notarization_and_validation(self) -> None:
        script = (ROOT / "scripts" / "prepare_release.sh").read_text(encoding="utf-8")

        self.assertIn('CADENCE_RELEASE_MODE', script)
        self.assertIn('notarytool submit', script)
        self.assertGreaterEqual(script.count('stapler staple'), 2)
        self.assertGreaterEqual(script.count('stapler validate'), 2)
        self.assertIn('spctl --assess', script)
        self.assertIn('ENABLE_HARDENED_RUNTIME=YES', script)

    def test_macos_27_disk_image_operations_use_diskutil(self) -> None:
        script = (ROOT / "scripts" / "create_dmg.sh").read_text(encoding="utf-8")

        self.assertIn('/usr/sbin/diskutil image info', script)
        self.assertIn('/usr/sbin/diskutil image attach', script)
        self.assertIn('/usr/sbin/diskutil image create blank', script)
        self.assertIn('/usr/sbin/diskutil image create from', script)
        self.assertIn('/usr/sbin/diskutil eject', script)
        self.assertIn('legacy_hdiutil_', script)
        modern_branch = script.split('if (( macos_major >= 27 ));', 1)[1]
        self.assertIn('"$layout_writer"', modern_branch)

    def test_screenshot_update_promotes_complete_temporary_candidates(self) -> None:
        script = (ROOT / "scripts" / "update_screenshots.sh").read_text(encoding="utf-8")

        self.assertIn('CadenceVisualRegression/update', script)
        self.assertIn('candidate_dir="$host_cache/CadenceVisualRegression/update/$capture_id"', script)
        self.assertIn('capture_id="$(/usr/bin/uuidgen)"', script)
        self.assertNotIn("CODE_SIGN_ENTITLEMENTS=", script)
        self.assertIn('documentation-screenshot-manifest.json', script)
        self.assertIn('expected_candidate_count="$(wc -l < "$expected_list"', script)
        self.assertNotIn('qa-settings-remote', script)
        self.assertIn('--only-testing AllTracksVisualAcceptanceTests', script)
        self.assertIn('candidate_count', script)
        self.assertIn('cmp -s "$expected_list" "$actual_list"', script)
        self.assertIn('cp -f "$candidate_dir/$filename"', script)

if __name__ == "__main__":
    unittest.main()
