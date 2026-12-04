#!/usr/bin/env python3
"""Validate package archives and independently verify published GitHub releases."""

import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import tarfile
import tempfile
import time
from pathlib import Path, PurePosixPath
from urllib.parse import quote

COMPILER_SERIES = "0.17.x"
ROOT = Path(__file__).resolve().parents[1]


def require(condition, message):
    if not condition:
        raise ValueError(message)


def supported_compiler(version):
    return (
        isinstance(version, str)
        and re.fullmatch(r"0\.17\.[0-9]+(?:[-+][0-9A-Za-z.+-]+)?", version) is not None
    )


def manifest_bytes(manifest):
    return (json.dumps(manifest, indent=2, allow_nan=False) + "\n").encode()


def validate_manifest(manifest, candidate_sha=None):
    require(
        isinstance(manifest, dict)
        and type(manifest.get("schema_version")) is int
        and manifest["schema_version"] == 1,
        "Unsupported release manifest schema",
    )
    for name in ("source_sha", "candidate_sha", "tooling_sha"):
        value = manifest.get(name)
        require(
            isinstance(value, str) and re.fullmatch(r"[0-9a-f]{40}", value),
            "Invalid " + name,
        )
    require(
        isinstance(manifest.get("version"), str)
        and re.fullmatch(
            r"[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?", manifest["version"]
        ),
        "Invalid release version",
    )
    require(
        supported_compiler(manifest.get("compiler")), "Unsupported producer compiler"
    )
    require(
        isinstance(manifest.get("validation_run"), str) and manifest["validation_run"],
        "Missing validation run identity",
    )
    require(
        isinstance(manifest.get("package_hash"), str)
        and manifest["package_hash"].startswith("zpci-" + manifest["version"] + "-"),
        "Invalid package hash",
    )
    for name in ("archive_sha256", "notes_sha256"):
        value = manifest.get(name)
        require(
            isinstance(value, str) and re.fullmatch(r"[0-9a-f]{64}", value),
            "Invalid " + name,
        )
    dependencies = manifest.get("dependencies")
    require(isinstance(dependencies, dict), "Missing dependency identities")
    dependency = dependencies.get("zstdx")
    require(isinstance(dependency, dict), "Missing zstdx identity")
    require(
        isinstance(dependency.get("url"), str)
        and dependency["url"].startswith("https://"),
        "Missing dependency URL",
    )
    require(
        isinstance(dependency.get("hash"), str)
        and dependency["hash"].startswith("zstdx-"),
        "Missing dependency hash",
    )
    if candidate_sha is not None:
        require(
            manifest["candidate_sha"] == candidate_sha,
            "Manifest candidate does not match selected commit",
        )
    return manifest


def read_manifest(path):
    return validate_manifest(json.loads(Path(path).read_bytes()))


def field(text, name):
    matches = re.findall(r"\." + re.escape(name) + r'\s*=\s*"([^"\\]*)"', text)
    require(
        len(matches) == 1, f"Expected exactly one .{name} string in package manifest"
    )
    return matches[0]


def digest(path):
    with Path(path).open("rb") as source:
        return hashlib.file_digest(source, "sha256").hexdigest()


def extract(archive, destination):
    with tarfile.open(archive, "r:*") as source:
        for member in source.getmembers():
            path = PurePosixPath(member.name)
            require(
                not path.is_absolute()
                and ".." not in path.parts
                and "\\" not in member.name,
                "Unsafe package archive path",
            )
            require(
                member.isfile() or member.isdir(), "Unsupported package archive entry"
            )
        source.extractall(destination, filter="data")
    if (destination / "build.zig.zon").is_file():
        return destination
    children = list(destination.iterdir())
    require(
        len(children) == 1 and (children[0] / "build.zig.zon").is_file(),
        "Archive must contain one package at its root or under one prefix",
    )
    return children[0]


def run(arguments, *, cwd, env):
    result = subprocess.run(
        arguments,
        cwd=cwd,
        env=env,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    if result.stdout:
        print(result.stdout, end="", flush=True)
    result.check_returncode()
    return result.stdout.strip()


def check_package_identity(report, expected_hash=None, manifest=None):
    package_hash = report["package_hash"]
    require(
        package_hash.startswith("zpci-" + report["version"] + "-"),
        "Unexpected package hash",
    )
    if expected_hash is not None:
        require(
            package_hash == expected_hash,
            f"README installation hash mismatch: expected {package_hash}, got {expected_hash}",
        )
    if manifest is not None:
        require(
            manifest["version"] == report["version"]
            and manifest["package_hash"] == package_hash,
            "Published package differs from release evidence",
        )
        require(
            manifest["dependencies"]["zstdx"]
            == {"url": report["dependency_url"], "hash": report["dependency_hash"]},
            "Published dependency differs from release evidence",
        )


def validate_archive(archive, version, expected_hash=None, manifest=None):
    archive = Path(archive).resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="zpci-verify-") as tmp:
        work = Path(tmp)
        package = work / "package"
        package.mkdir()
        package = extract(archive, package)
        package_manifest = (package / "build.zig.zon").read_text()
        actual_version = field(package_manifest, "version")
        require(
            actual_version == version,
            f"Expected package version {version}, found {actual_version}",
        )

        # Isolate dependency resolution from the developer's caches and checkout.
        env = dict(
            os.environ,
            HOME=str(work / "home"),
            ZIG_GLOBAL_CACHE_DIR=str(work / "global"),
            ZIG_LOCAL_CACHE_DIR=str(work / "local"),
        )
        env.pop("ZIG_LIB_DIR", None)
        Path(env["HOME"]).mkdir()
        compiler = run(["zig", "version"], cwd=package, env=env)
        require(
            supported_compiler(compiler),
            f"Expected Zig {COMPILER_SERIES}, found {compiler}",
        )
        package_hash = run(
            ["zig", "fetch", str(archive)], cwd=package, env=env
        ).splitlines()[-1]
        report = {
            "version": version,
            "compiler": compiler,
            "package_hash": package_hash,
            "archive_sha256": digest(archive),
            "dependency_url": field(package_manifest, "url"),
            "dependency_hash": field(package_manifest, "hash"),
        }
        check_package_identity(report, expected_hash, manifest)

        run(["zig", "build", "test"], cwd=package, env=env)

        consumer = work / "consumer"
        consumer.mkdir()
        for name in ("build.zig", "build.zig.zon", "main.zig"):
            shutil.copyfile(ROOT / "test/consumer" / name, consumer / name)
        run(
            ["zig", "fetch", "--save-exact=zpci", archive.as_uri()],
            cwd=consumer,
            env=env,
        )
        run(["zig", "build"], cwd=consumer, env=env)
        return report


def gh_json(*arguments):
    result = subprocess.run(
        ["gh", *arguments],
        check=True,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    return json.loads(result.stdout)


def resolve(repository, tag, event_sha=None):
    prefix = f"repos/{repository}/git/"
    if event_sha:
        require(
            re.fullmatch(r"[0-9a-f]{40}", event_sha),
            "Event SHA must be a full commit or tag SHA",
        )
        try:
            target = gh_json("api", prefix + "tags/" + event_sha)["object"]
        except subprocess.CalledProcessError as error:
            if "HTTP 404" not in error.stderr:
                raise
            target = gh_json("api", prefix + "commits/" + event_sha)
            target = {"type": "commit", "sha": target["sha"]}
    else:
        target = gh_json("api", prefix + "ref/tags/" + quote(tag, safe=""))["object"]
    while target["type"] == "tag":
        target = gh_json("api", prefix + "tags/" + target["sha"])["object"]
    require(target["type"] == "commit", "Release must identify a commit")
    return target["sha"]


def verify_release(repository, tag, output, event_sha=None, readiness_seconds=60):
    require(
        re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repository),
        "Repository must be OWNER/REPO",
    )
    require(
        re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?", tag),
        "Invalid release tag",
    )

    commit = resolve(repository, tag, event_sha)
    deadline = time.monotonic() + readiness_seconds
    while True:
        try:
            release = gh_json(
                "api", f"repos/{repository}/releases/tags/{quote(tag, safe='')}"
            )
            if not release["draft"]:
                break
        except subprocess.CalledProcessError as error:
            if "HTTP 404" not in error.stderr:
                raise
        require(time.monotonic() < deadline, "Release evidence is not published")
        time.sleep(min(2, max(0, deadline - time.monotonic())))

    require(release.get("immutable"), "GitHub Release must be immutable")
    subprocess.run(["gh", "release", "verify", tag, "--repo", repository], check=True)

    output = Path(output).resolve()
    require(not output.exists(), "Verification output already exists")
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output.parent) as tmp:
        work = Path(tmp) / "release"
        work.mkdir()
        subprocess.run(
            [
                "gh",
                "release",
                "download",
                tag,
                "--repo",
                repository,
                "--pattern",
                "release-manifest.json",
                "--dir",
                str(work),
            ],
            check=True,
        )

        path = work / "release-manifest.json"
        assets = [asset for asset in release["assets"] if asset["name"] == path.name]
        require(
            len(assets) == 1 and assets[0].get("digest") == "sha256:" + digest(path),
            "Release manifest asset digest mismatch",
        )
        manifest = read_manifest(path)
        require(
            manifest["candidate_sha"] == commit,
            "Manifest candidate does not match selected commit",
        )
        require(
            manifest["version"] == tag[1:], "Manifest version differs from release tag"
        )

        archive = work / "release.tar.gz"
        with archive.open("wb") as destination:
            subprocess.run(
                ["gh", "api", f"repos/{repository}/tarball/{commit}"],
                stdout=destination,
                check=True,
            )

        report = validate_archive(archive, tag[1:], manifest["package_hash"], manifest)
        report.update(release_tag=tag, release_commit=commit)
        (work / "release-report.json").write_text(json.dumps(report, indent=2) + "\n")
        (work / "release-summary.md").write_text(report_summary(report))
        work.rename(output)
    return report


def report_summary(report):
    return (
        "## Release validation\n\n"
        + "\n".join(
            f"- {key.replace('_', ' ').capitalize()}: `{value}`"
            for key, value in report.items()
        )
        + "\n"
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    archive = commands.add_parser("archive")
    archive.add_argument("archive", type=Path)
    archive.add_argument("--version", required=True)
    archive.add_argument("--expected-hash")
    archive.add_argument("--manifest", type=Path)
    archive.add_argument("--report", type=Path)
    archive.add_argument("--summary", type=Path)
    release = commands.add_parser("release")
    release.add_argument("--repository", required=True)
    release.add_argument("--tag", required=True)
    release.add_argument("--event-sha")
    release.add_argument("--output", type=Path, required=True)
    release.add_argument("--readiness-seconds", type=float, default=60)
    args = parser.parse_args()
    try:
        if args.command == "archive":
            manifest = read_manifest(args.manifest) if args.manifest else None
            report = validate_archive(
                args.archive, args.version, args.expected_hash, manifest
            )
            if args.report:
                args.report.write_text(json.dumps(report, indent=2) + "\n")
            if args.summary:
                args.summary.write_text(report_summary(report))
        else:
            report = verify_release(
                args.repository,
                args.tag,
                args.output,
                args.event_sha,
                args.readiness_seconds,
            )
        print(report_summary(report), end="")
    except (
        OSError,
        ValueError,
        KeyError,
        TypeError,
        tarfile.TarError,
        subprocess.SubprocessError,
    ) as error:
        parser.exit(1, f"Verification failed: {error}\n")


if __name__ == "__main__":
    main()
