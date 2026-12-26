#!/usr/bin/env python3
"""Run AppleSky's Swift Testing suites headlessly on an Apple silicon Mac."""
import argparse
import os
from pathlib import Path
import subprocess
import sys
from statistics import median
from time import perf_counter
import tempfile

ROOT = Path(__file__).resolve().parents[1]

# These suites exercise persistence, including removal of test credentials.
# Isolate both the file system and the Keychain from installed applications.
RUNNER = """
import Foundation
import Testing

@main struct TestRunner {
    static func main() async {
        let home = URL(fileURLWithPath: ProcessInfo.processInfo.environment["HOME"]!)
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        guard support.resolvingSymlinksInPath().path.hasPrefix(home.resolvingSymlinksInPath().path + "/") else {
            fatalError("Test files would escape the temporary home")
        }
        await Testing.__swiftPMEntryPoint() as Never
    }
}
"""


def sources(folder):
    inputs = []
    for path in sorted((ROOT / "AppleSky").rglob("*.swift")):
        if path.name == "AppleSkyApp.swift":
            continue  # No application or window in a logic test run.
        if path.name in ("SessionStore.swift", "DeepL.swift"):
            text = path.read_text()
            services = ("translation",) if path.name == "DeepL.swift" else ("accounts", "shared")
            for service in services:
                name = '"art.purplesky.applesky.' + service + '"'
                if text.count(name) != 1:
                    raise ValueError(f"Check test Keychain isolation for {path.name}")
                # Each service is a static let. Generate it once per test process
                # so even repeated runs of the same binary have separate credentials.
                text = text.replace(name, f'"AppleSkyTests." + UUID().uuidString + ".{service}"')
            path = folder / path.name
            path.write_text(text)
        inputs.append(path)
    return inputs


def main(folder, repeat, test_args):
    developer = Path(os.environ.get("DEVELOPER_DIR") or subprocess.check_output(
        ["xcode-select", "-p"], text=True
    ).strip())
    platform = developer / "Platforms/MacOSX.platform/Developer"
    sdk = Path(subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True).strip())
    ios = sdk / "System/iOSSupport"
    frameworks = platform / "Library/Frameworks"
    libraries = platform / "usr/lib"
    compiler = [
        "xcrun", "swiftc", "-sdk", sdk, "-target", "arm64-apple-ios26.0-macabi",
        "-plugin-path", developer / "Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/host/plugins/testing",
        # Match Xcode's per-file IR generation. Swift 6.3.3 can crash emitting
        # a reabstraction thunk for the whole app in one SIL module.
        "-swift-version", "6", "-parse-as-library", "-enable-batch-mode", "-j", "4",
        "-F", ios / "System/Library/Frameworks", "-I", ios / "usr/include", "-L", ios / "usr/lib",
        "-F", frameworks, "-I", libraries, "-L", libraries,
    ]
    for path in (frameworks, libraries, "@executable_path"):
        compiler.extend(["-Xlinker", "-rpath", "-Xlinker", path])

    started = perf_counter()
    subprocess.run(compiler + [
        "-enable-testing", "-emit-library", "-emit-module", "-module-name", "AppleSky",
        "-emit-module-path", "AppleSky.swiftmodule", "-o", "libAppleSky.dylib",
        "-Xlinker", "-install_name", "-Xlinker", "@rpath/libAppleSky.dylib",
        *sources(folder),
    ], cwd=folder, check=True)
    (folder / "Runner.swift").write_text(RUNNER)
    subprocess.run(compiler + [
        "-I", ".", "-L", ".", "-lAppleSky", "-module-name", "AppleSkyTests",
        "-o", "Check", "Runner.swift", *sorted((ROOT / "AppleSkyTests").rglob("*.swift")),
    ], cwd=folder, check=True)

    build_time = perf_counter() - started
    durations = []
    for run in range(1, repeat + 1):
        if repeat > 1:
            print(f"Test pass {run}/{repeat}", flush=True)
        home = folder / f"Home-{run}"
        (home / "Library/Application Support").mkdir(parents=True)
        env = dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home))
        started = perf_counter()
        result = subprocess.run(["./Check", "--no-parallel", *test_args], cwd=folder, env=env)
        if result.returncode:
            return result.returncode
        durations.append(perf_counter() - started)
    print(f"Compile and link {build_time:.2f}s, {repeat} isolated test runs, "
          f"median {median(durations):.2f}s, slowest {max(durations):.2f}s")
    return 0


if __name__ == "__main__":
    parser = argparse.ArgumentParser(add_help=False, allow_abbrev=False)
    parser.add_argument("--repeat", type=int, choices=range(1, 11), default=1)
    options, test_args = parser.parse_known_args()
    with tempfile.TemporaryDirectory(prefix="AppleSkyTests-") as temp:
        sys.exit(main(Path(temp).resolve(), options.repeat, test_args))
