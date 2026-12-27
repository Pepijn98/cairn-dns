"""Measure Windows Debug line coverage across the project's Zig test binaries."""
import hashlib
import os
from pathlib import Path
import re
import subprocess
import tempfile
import xml.etree.ElementTree as ET
import zipfile


def download(url, digest, directory):
    path = directory / url.split("/")[-1]
    subprocess.run(["curl.exe", "-fsSL", "--retry", "3", url, "-o", path], check=True)
    if hashlib.sha256(path.read_bytes()).hexdigest() != digest:
        raise ValueError(f"Unexpected SHA-256 for {path.name}")
    return path


def coverage_tool(directory):
    installer = download(
        "https://github.com/OpenCppCoverage/OpenCppCoverage/releases/download/"
        "release-0.9.9.0/OpenCppCoverageSetup-x64-0.9.9.0.exe",
        "2295a733da39412c61e4f478677519dd0bb1893d88313ce56b468c9e50517888",
        directory,
    )
    unpacker = download(
        "https://github.com/dscharrer/innoextract/releases/download/1.9/innoextract-1.9-windows.zip",
        "6989342c9b026a00a72a38f23b62a8e6a22cc5de69805cf47d68ac2fec993065",
        directory,
    )
    with zipfile.ZipFile(unpacker) as archive:
        archive.extract("innoextract.exe", directory)
    subprocess.run([directory / "innoextract.exe", "-s", "-d", directory, installer], check=True)
    return directory / "app" / "OpenCppCoverage.exe"


def measure(directory):
    # A fresh local cache excludes old binaries restored by setup-zig.
    cache = directory / "cache"
    build = subprocess.run(
        ["zig", "build", "test", "-Doptimize=debug", "--cache-dir", cache, "--summary", "all"],
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
    )
    print(build.stdout.decode(errors="replace"))
    build.check_returncode()
    binaries = sorted(cache.rglob("test.exe"))
    if not binaries or len(binaries) != build.stdout.count(b"run test "):
        raise RuntimeError("Could not identify all Zig test executables")

    tool = coverage_tool(directory)
    source = Path("src").resolve()
    lines, covered = set(), set()
    for binary in binaries:
        report = directory / "coverage.xml"
        report.unlink(missing_ok=True)
        subprocess.run(
            [tool, "--sources", source, "--export_type", "cobertura:coverage.xml", "--", binary],
            cwd=directory, check=True,
        )
        # The same source line can appear in several test executables.
        classes = ET.parse(report).findall(".//class")
        if not classes:
            raise RuntimeError(f"No source coverage for {binary}")
        for cls in classes:
            path = Path(source.anchor, cls.attrib["filename"]).relative_to(source)
            for line in cls.findall("lines/line"):
                key = (path, int(line.attrib["number"]))
                lines.add(key)
                if int(line.attrib["hits"]) > 0:
                    covered.add(key)

    percent = f"{100 * len(covered) / len(lines):.1f}"
    print(f"Code coverage: {len(covered)}/{len(lines)} lines ({percent}%)")
    return percent


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as temp:
        percent = measure(Path(temp))
    if "GITHUB_OUTPUT" in os.environ:
        with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as output:
            print(f"percent={percent}", file=output)
