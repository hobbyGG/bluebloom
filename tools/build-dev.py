#!/usr/bin/env python3
"""Build an arm64 dev bundle with Bazel and Apple's standalone Command Line Tools."""
import argparse
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SDK = Path("/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk")
MIN_OS = "14.2"
BIN = ROOT / "bazel-bin"
FLAGS = ["--lockfile_mode=off", "--macos_sdk_version=26.5"]
CLANG = ["clang", "-arch", "arm64", "-isysroot", SDK, "-mmacosx-version-min=" + MIN_OS]
ENGINE = [BIN / name for name in (
    "third_party/aptx_adaptive/libaptx_adaptive.a",
    "Engine/libEngine.a", "third_party/libfreeaptx/libfreeaptx.a", "third_party/libldac/libldac.a",
    "third_party/sbc/libsbc.a", "third_party/sbc/libsbc_encoder.a")]
FRAMEWORKS = "-framework Foundation -framework IOBluetooth -framework AVFoundation -framework CoreAudio -framework AudioToolbox -framework CoreWLAN".split()
CODEC_TESTS = ["aac_roundtrip", "ldac_roundtrip", "sbc_roundtrip", "rate_converter"]


def run(*args):
    subprocess.run(args, check=True)


def output(*args):
    return subprocess.check_output(args, text=True, stderr=subprocess.STDOUT).strip()


def revision():
    if output("git", "branch", "--show-current") != "dev":
        raise SystemExit("Switch to dev before building.")
    stamp = "dev-" + output("git", "rev-parse", "--short=10", "HEAD")
    return stamp + ("-dirty" if output("git", "status", "--porcelain") else "")


def info(source, destination, identifier, **extra):
    values = plistlib.loads(Path(source).read_bytes())
    values.update(CFBundleIdentifier=identifier, LSMinimumSystemVersion=MIN_OS, **extra)
    if "CFBundleExecutable" in values:
        values["CFBundleExecutable"] = "BlueBloom"
    destination.write_bytes(plistlib.dumps(values))
    return values


def resources(folder, languages):
    for image in Path("App/Resources").glob("*.png"):
        shutil.copyfile(image, folder / image.name)
    shutil.copyfile(BIN / "App/ThirdPartyNotices.txt", folder / "ThirdPartyNotices.txt")
    # actool and xcstringstool ship only with Xcode. Use the project's flat icon
    # and compile the plain string units in the two catalogs as binary plists.
    run("sips", "-s", "format", "icns", "docs/images/icon.png", "--out", folder / "AppIcon.icns")
    for catalog in Path("App/Resources").glob("*.xcstrings"):
        entries = json.loads(catalog.read_text())["strings"]
        for language in languages:
            directory = folder / (language + ".lproj")
            directory.mkdir(exist_ok=True)
            strings = {}
            for key, entry in entries.items():
                unit = entry.get("localizations", {}).get(language)
                strings[key] = key if unit is None else unit["stringUnit"]["value"]
            (directory / (catalog.stem + ".strings")).write_bytes(plistlib.dumps(strings, fmt=plistlib.FMT_BINARY))


def sign(target):
    run("codesign", "--force", "--sign", "-", "--timestamp=none", target)


def build(tmp, stamp):
    app = tmp / "BlueBloom.app"
    contents = app / "Contents"
    assets = contents / "Resources"
    driver = assets / "BlueBloom.driver"
    helper = contents / "Helpers/BlueBloomAWDLHelper"
    for directory in (contents / "MacOS", driver / "Contents/MacOS", helper.parent):
        directory.mkdir(parents=True)
    values = info("App/Info.plist", contents / "Info.plist", "app.bluebloom",
                  BBSourceCommit=stamp, BBBuildKind="dev", CFBundleIconFile="AppIcon.icns")
    resources(assets, values["CFBundleLocalizations"])
    info("Driver/Info.plist", driver / "Contents/Info.plist", "app.bluebloom.driver")
    run(*CLANG, "-bundle", "-Wl,-force_load,bazel-bin/Driver/libBlueBloomDeviceLib.lo",
        "-framework", "CoreAudio", "-framework", "CoreFoundation", "-o", driver / "Contents/MacOS/BlueBloom")
    run(*CLANG, "-Wl,-sectcreate,__TEXT,__info_plist,Helper/Info.plist",
        BIN / "Helper/libawdl_helper_lib.a", BIN / "Helper/libmanaged_interfaces.a", "-o", helper)

    # Match App/BUILD.bazel: pin the signed components in Swift before signing the outer bundle.
    requirements = {}
    swift = tmp / "Requirements.swift"
    with swift.open("w") as stream:
        for name, component in (("driver", driver), ("awdlHelper", helper)):
            sign(component)
            lines = output("codesign", "-d", "-r-", component).splitlines()
            requirement = next(s.split(" => ", 1)[1] for s in lines if s.startswith("# designated => "))
            requirements[component] = requirement
            print(f'let {name}DesignatedRequirement = #"{requirement}"#', file=stream)

    with (tmp / "module.modulemap").open("w") as stream:
        for module, directory in (("BlueBloomEngine", "Engine"), ("BlueBloomSupport", "App/Support")):
            print("module", module, "{", file=stream)
            for header in sorted((ROOT / directory).glob("*.h")):
                print("header", json.dumps(str(header)), file=stream)
            print("export * }", file=stream)
    run("swiftc", "-sdk", SDK, "-parse-as-library", "-swift-version", "5", "-I", tmp,
        "-Xcc", "-IEngine", "-Xcc", "-IDriver", "-module-name", "BlueBloomApp",
        "-target", "arm64-apple-macos" + MIN_OS, "-O", swift, *sorted(Path("App/Sources").rglob("*.swift")),
        BIN / "App/libSupport.a", *ENGINE, "-Xlinker", "-ObjC", *FRAMEWORKS, "-o", contents / "MacOS/BlueBloom")
    sign(app)
    run("codesign", "--verify", "--deep", "--strict", app)
    for component, requirement in requirements.items():
        run("codesign", "--verify", "--strict", "-R", "=" + requirement, component)

    cli = tmp / "bluebloom"
    info("CLI/Info.plist", tmp / "CLI.plist", "app.bluebloom.cli")
    run(*CLANG, "-ObjC", "-Wl,-sectcreate,__TEXT,__info_plist," + str(tmp / "CLI.plist"),
        BIN / "CLI/libmain.a", *ENGINE, *FRAMEWORKS, "-o", cli)
    sign(cli)
    return app, cli, helper


def test(tmp, cli, helper):
    tests = ["//tools/codectest:" + name for name in ("aptx_packets", "avrcp_frames", "session_checks", "streamer_pacing")]
    run("bazel", "test", *FLAGS, "--test_output=errors", *tests)
    run(*CLANG, "-O2", "-I.", "Helper/awdl_helper_test.c", BIN / "Helper/libmanaged_interfaces.a", "-o", tmp / "helper_test")
    run(tmp / "helper_test", helper)
    run(cli, "selftest")
    run(cli, "codectest")
    for name in CODEC_TESTS:
        run(BIN / "tools/codectest" / name)


def publish(app, dest):
    if dest.is_symlink():
        raise SystemExit(f"Refusing to replace a symlink at {dest}")
    if dest.exists():
        current = plistlib.loads((dest / "Contents/Info.plist").read_bytes())
        if current.get("CFBundleIdentifier") != "app.bluebloom" or current.get("BBBuildKind") != "dev":
            raise SystemExit(f"Refusing to replace a non-dev application at {dest}")
        if subprocess.run(["pgrep", "-xq", "BlueBloom"]).returncode == 0:
            raise SystemExit("Quit Blue Bloom before updating it.")
    # Stage on the destination volume. A failed copy or signature check leaves the old app in place.
    with tempfile.TemporaryDirectory(dir=dest.parent, prefix=".bluebloom-") as staging:
        staged = Path(staging) / app.name
        run("ditto", app, staged)
        run("codesign", "--verify", "--deep", "--strict", staged)
        backup = Path(staging) / "previous.app"
        if dest.exists():
            dest.rename(backup)
        try:
            staged.rename(dest)
        except BaseException:
            if backup.exists():
                backup.rename(dest)
            raise


def main():
    os.chdir(ROOT)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--install", action="store_true", help="install in /Applications instead of dist/dev")
    parser.add_argument("--test", action="store_true", help="run offline tests before publishing")
    args = parser.parse_args()
    stamp = revision()
    if not SDK.is_dir():
        raise SystemExit(f"Missing SDK at {SDK}")
    targets = ["//Engine", "//App:Support", "//Driver:BlueBloomDeviceLib", "//Helper:awdl_helper_lib",
               "//Helper:managed_interfaces", "//CLI:main", "//App:third_party_notices",
               "//third_party/libfreeaptx:freeaptx", "//third_party/libldac:ldac",
               "//third_party/sbc:sbc", "//third_party/sbc:sbc_encoder",
               "//third_party/aptx_adaptive:encoder_archive"]
    if args.test:
        targets.extend("//tools/codectest:" + name for name in CODEC_TESTS)
    run("bazel", "build", *FLAGS, *targets)
    directory = ROOT / "dist/dev"
    directory.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=directory) as work:
        app, cli, helper = build(Path(work), stamp)
        if args.test:
            test(Path(work), cli, helper)
        if revision() != stamp:
            raise SystemExit("Source revision changed during build. Rebuild before installing.")
        dest = (Path("/Applications") if args.install else directory) / app.name
        publish(app, dest)
        cli.replace(directory / cli.name)
        print(f"{stamp}  {dest}")


if __name__ == "__main__":
    main()
