"""Check that the Debug verification build cannot schedule product registration."""

import argparse
import plistlib
import subprocess
import xml.etree.ElementTree as ET
from pathlib import Path


APPLICATION = "com.apple.product-type.application"
BUNDLE = "com.apple.product-type.bundle"
EMBEDDED_DESIGN_PATH = "vendor/design-system"
EMBEDDED_DESIGN_PRODUCTS = frozenset({
    "QenTerraFoundation", "QenTerraAudioAnalysis", "QenTerraDesignTokens",
    "QenTerraComponents", "QenTerraMediaComponents",
})


def require(condition, message):
    if not condition:
        raise ValueError(message)


def validate_plan(objects, scheme):
    natives = {item["name"]: (key, item) for key, item in objects.items()
               if item.get("isa") == "PBXNativeTarget"}
    _, app = natives["Cadence"]
    mirror_id, mirror = natives["CadenceProductVerification"]
    entries = scheme.findall("BuildAction/BuildActionEntries/BuildActionEntry")
    require(len(entries) == 1, "Verification must build only the mirror target.")
    entry = entries[0]
    reference = entry.find("BuildableReference")
    require(reference is not None and reference.get("BlueprintIdentifier") == mirror_id
            and reference.get("ReferencedContainer") == "container:Cadence.xcodeproj",
            "Verification scheme doesn't reference the local mirror target.")
    require(entry.get("buildForRunning") == "YES" and entry.get("buildForArchiving") == "NO",
            "Verification may build the mirror, but must not archive it.")
    require(app["productType"] == APPLICATION and mirror["productType"] == BUNDLE,
            "The verification target must remain a bundle.")
    require_rust_only_build_dependency(objects, app, mirror)
    require(package_names(objects, app) == package_names(objects, mirror),
            "The verification target changed the product's dependencies.")
    require(phases(objects, app) == phases(objects, mirror),
            "The verification target changed the product's build inputs.")
    actual = configs(objects, mirror)
    expected = configs(objects, app)
    require(actual.keys() == expected.keys(), "Verification product configurations differ.")
    for name in actual:
        override = dict(actual[name])
        expected_overrides = {
            "INFOPLIST_FILE": "Tests/Verification/Info.plist", "PRODUCT_MODULE_NAME": "Cadence",
            "WRAPPER_EXTENSION": "app", "MACH_O_TYPE": "mh_execute", "GENERATE_PKGINFO_FILE": "YES",
            "ENABLE_DEBUG_DYLIB": "YES", "SKIP_INSTALL": "YES",
        }
        require(all(override.pop(key, None) == value for key, value in expected_overrides.items()),
                f"Unexpected verification settings in {name}.")
        wanted = dict(expected[name])
        wanted.pop("INFOPLIST_FILE", None)
        require(override == wanted, f"The verification target changed shared {name} settings.")


def require_rust_only_build_dependency(objects, app, mirror):
    def direct_targets(target):
        return [objects[key].get("target") for key in target["dependencies"]]

    app_dependencies = direct_targets(app)
    mirror_dependencies = direct_targets(mirror)
    require(len(mirror_dependencies) == 1 and mirror_dependencies == app_dependencies,
            "The verification target may depend only on the shared, build-only Rust target.")
    rust = objects.get(mirror_dependencies[0], {})
    require(rust.get("isa") == "PBXAggregateTarget" and rust.get("name") == "CadenceRustCore"
            and not rust.get("dependencies") and "productReference" not in rust,
            "The Rust target cannot build or register another application.")
    scripts = [objects[key] for key in rust.get("buildPhases", [])]
    require(len(scripts) == 1 and scripts[0].get("isa") == "PBXShellScriptBuildPhase"
            and scripts[0].get("shellScript", "").strip() == 'bash "$SRCROOT/scripts/build_rust.sh"'
            and scripts[0].get("outputPaths") == ["$(CADENCE_RUST_BUILD_DIR)/libcadence_core.a"],
            "The Rust target may only build the locked Rust static archive.")


def package_identity(objects, dependency):
    require(dependency.get("isa") == "XCSwiftPackageProductDependency",
            "Invalid package product dependency.")
    product = dependency.get("productName")
    require(isinstance(product, str) and bool(product),
            "Package product dependency is missing its product name.")
    projects = [item for item in objects.values() if item.get("isa") == "PBXProject"]
    require(len(projects) == 1, "The project must declare package references once.")
    references = {
        key: objects[key] for key in projects[0].get("packageReferences", [])
    }
    package = dependency.get("package")
    if product in EMBEDDED_DESIGN_PRODUCTS:
        # XcodeGen omits the package field for local Swift package products.
        # Resolve only the five declared products of our one embedded package;
        # never treat arbitrary implicit or remote product names as equivalent.
        local = [key for key, item in references.items()
                 if item.get("isa") == "XCLocalSwiftPackageReference"
                 and item.get("relativePath") == EMBEDDED_DESIGN_PATH]
        require(len(local) == 1 and (package is None or package == local[0]),
                "Embedded design product must resolve to the declared local package.")
        package = local[0]
    else:
        require(package in references
                and references[package].get("isa") == "XCRemoteSwiftPackageReference",
                "Non-design product must declare its remote package reference.")
    return package, product


def package_names(objects, target):
    return sorted(package_identity(objects, objects[key])
                  for key in target["packageProductDependencies"])


def phases(objects, target):
    result = []
    for key in target["buildPhases"]:
        phase = objects[key]
        entries = []
        for file in phase.get("files", []):
            item = dict(objects[file])
            if "productRef" in item:
                dependency = objects[item.pop("productRef")]
                item["packageProduct"] = package_identity(objects, dependency)
            entries.append(item)
        shape = {name: value for name, value in phase.items() if name != "files"}
        result.append((shape, entries))
    return result


def configs(objects, target):
    list_key = target["buildConfigurationList"]
    return {objects[key]["name"]: objects[key]["buildSettings"]
            for key in objects[list_key]["buildConfigurations"]}


def load_plan(root):
    project = root / "Cadence.xcodeproj"
    objects = plistlib.loads(subprocess.check_output([
        "/usr/bin/plutil", "-convert", "xml1", "-o", "-", str(project / "project.pbxproj"),
    ]))["objects"]
    scheme = ET.parse(project / "xcshareddata/xcschemes/CadenceProduct.xcscheme")
    return objects, scheme


def verify_inputs(root):
    validate_plan(*load_plan(root))
    product = plistlib.loads((root / "Sources/Cadence/Resources/Info.plist").read_bytes())
    mirror = plistlib.loads((root / "Tests/Verification/Info.plist").read_bytes())
    require(mirror == {**product, "CFBundleExecutable": "$(EXECUTABLE_NAME)", "CFBundlePackageType": "APPL"},
            "Verification metadata is not the normal product template.")


def verify_product(root, app):
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    source = plistlib.loads((root / "Sources/Cadence/Resources/Info.plist").read_bytes())
    require(info.get("CFBundleIdentifier") == "com.qenterra.cadence"
            and info.get("CFBundleExecutable") == "Cadence"
            and info.get("CFBundlePackageType") == "APPL"
            and (app / "Contents/PkgInfo").read_bytes() == b"APPL????",
            "The verification product is not an executable Cadence application package.")
    for key in ("CFBundleDocumentTypes", "CFBundleURLTypes", "CFBundleIconFile", "CFBundleIconName", "SUFeedURL"):
        require(info.get(key) == source.get(key), f"Built product metadata differs: {key}.")
    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(app)], check=True)
    expected = plistlib.loads((root / "Sources/Cadence/Resources/CadenceDebug.entitlements").read_bytes())
    mach = "com.apple.security.temporary-exception.mach-lookup.global-name"
    expected[mach] = [value.replace("$(PRODUCT_BUNDLE_IDENTIFIER)", info["CFBundleIdentifier"])
                      for value in expected[mach]]
    signature = subprocess.run(["/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", str(app)],
                               capture_output=True, check=True)
    effective = plistlib.loads(signature.stdout)
    require(effective == {**expected, "com.apple.security.get-task-allow": True},
            "The signed Debug product changed its declared entitlements.")
    sparkle = app / "Contents/Frameworks/Sparkle.framework/Versions/B"
    for payload in ("Sparkle", "Updater.app/Contents/MacOS/Updater", "XPCServices/Installer.xpc", "XPCServices/Downloader.xpc"):
        require((sparkle / payload).exists(), f"Missing Sparkle payload: {payload}.")
    debug_dylib = app / "Contents/MacOS/Cadence.debug.dylib"
    libraries = subprocess.check_output(["/usr/bin/xcrun", "otool", "-L", str(debug_dylib)], text=True)
    load_commands = subprocess.check_output(["/usr/bin/xcrun", "otool", "-l", str(debug_dylib)], text=True)
    require("@rpath/Sparkle.framework/Versions/B/Sparkle" in libraries
            and "path @executable_path/../Frameworks " in load_commands,
            "The executable cannot resolve its embedded Sparkle framework.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("--app", type=Path, help="Also verify the generated, signed Debug product.")
    options = parser.parse_args()
    try:
        verify_inputs(options.root)
        if options.app:
            verify_product(options.root, options.app)
    except (OSError, KeyError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"Invalid product verification plan: {error}\n")
