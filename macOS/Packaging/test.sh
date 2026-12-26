#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

if xcrun --find xctest >/dev/null 2>&1; then
    exec swift test "$@"
fi

# CLT lacks XCTest. Compile the same test sources against a lightweight
# assertion module, independently of SwiftPM and the application's build.
exec /usr/bin/python3 - "$@" <<'PY'
import argparse
import pathlib
import re
import subprocess
import tempfile

parser = argparse.ArgumentParser()
parser.add_argument("--filter", default="")
pattern = re.compile(parser.parse_args().filter)
root = pathlib.Path.cwd()
tests = sorted((root / "Tests/BridgeKitTests").glob("*.swift"))
sources = sorted((root / "Sources/BridgeKit").glob("*.swift"))
methods = []
for path in tests:
    suite = None
    for line in path.read_text().splitlines():
        klass = re.search(r"\bclass\s+(\w+)\s*:\s*XCTestCase\b", line)
        if klass:
            suite = klass[1]
        func = re.match(r"\s*func\s+(test\w*)\s*\(\s*\)", line)
        if not func:
            if re.search(r"\bfunc\s+(test\w*|setUp|tearDown)\s*\(", line):
                raise SystemExit("Unsupported CLT test declaration in " + str(path))
            continue
        if not suite:
            raise SystemExit("Missing XCTestCase for " + str(path))
        name = suite + "/" + func[1]
        if pattern.search(name):
            methods.append(f'("{name}", {suite}().{func[1]})')
if not methods:
    raise SystemExit("No matching tests")

with tempfile.TemporaryDirectory(prefix="jkbridge-tests-") as temp:
    out = pathlib.Path(temp)
    compiler = ["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library"]
    for module, files in [("XCTest", ["Packaging/CLTAssertions.swift"]), ("BridgeKit", sources)]:
        subprocess.run([*compiler, "-module-name", module, "-enable-testing", "-whole-module-optimization",
                        "-emit-module", "-emit-module-path", out / (module + ".swiftmodule"),
                        "-emit-object", "-o", out / (module + ".o"), *files], check=True)
    runner = out / "Runner.swift"
    runner.write_text("import XCTest\n@main enum Runner { static func main() async {\n"
                      "await runCLTTests([\n" + ",\n".join(methods) + "\n])\n}}\n")
    subprocess.run([*compiler, "-module-name", "BridgeKitTests", "-I", out, *tests, runner,
                    out / "BridgeKit.o", out / "XCTest.o", "-o", out / "run"], check=True)
    raise SystemExit(subprocess.run([out / "run"]).returncode)
PY
