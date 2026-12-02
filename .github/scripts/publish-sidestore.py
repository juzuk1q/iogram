import hashlib
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
from datetime import datetime, timezone
from pathlib import Path, PurePosixPath
from zipfile import ZipFile


EXTENSION_POINTS = {
    "com.apple.share-services",
    "com.apple.usernotifications.content-extension",
    "com.apple.usernotifications.service",
    "com.apple.widgetkit-extension",
    "com.apple.intents-service",
    "com.apple.broadcast-services-upload",
}
ICON = Path("Telegram/Telegram-iOS/MaxIcon.alticon/MaxIcon@3x.png")
VARIANTS = (("source.json", "ioGram-lite.ipa", True), ("source-full.json", "ioGram.ipa", False))


def command(*args):
    return subprocess.check_output(args, text=True, encoding="utf-8").strip()


def info(bundle):
    return plistlib.loads((bundle / "Info.plist").read_bytes())


def inspect_zip(path, *, verify=False):
    with ZipFile(path) as archive:
        names = archive.namelist()
        if any(not name.startswith("Payload/") or ".." in PurePosixPath(name).parts for name in names):
            raise ValueError(f"Unexpected IPA layout in {path.name}")
        if verify and (archive.testzip() is not None or any(name.endswith(".mobileprovision") for name in names)):
            raise ValueError(f"Invalid or provisioned SideStore asset {path.name}")


def entitlements(bundle):
    args = ["codesign", "-d", "--entitlements", ":-", str(bundle)]
    result = subprocess.run(args, capture_output=True)
    try:
        if result.returncode:
            raise ValueError("codesign failed")
        return parse_entitlements(result.stdout)
    except (ValueError, plistlib.InvalidFileException) as error:
        raise ValueError(f"Cannot read entitlements: command={args!r}, returncode={result.returncode}, "
                         f"stdout[:120]={result.stdout[:120]!r}, stderr={result.stderr!r}") from error


def parse_entitlements(data):
    if not data:
        return {}
    start = data.find(b"<?xml")
    end = data.find(b"</plist>", max(start, 0))
    if start >= 0 and end >= 0:
        data = data[start:end + len(b"</plist>")]
    result = plistlib.loads(data)
    if not isinstance(result, dict):
        raise ValueError("entitlements plist is not a dictionary")
    return result


def package_variant(original, destination, lite, work):
    payload = work / "Payload"
    subprocess.run(["ditto", "-x", "-k", str(original), str(work)], check=True)
    app, = list(payload.glob("*.app"))
    plugins = app / "PlugIns"
    extensions = sorted(plugins.glob("*.appex"))
    if plugins.is_symlink() or len(extensions) != len(EXTENSION_POINTS) or {
        info(extension)["NSExtension"]["NSExtensionPointIdentifier"] for extension in extensions
    } != EXTENSION_POINTS or (app / "Watch").exists():
        raise ValueError("IPA extension inventory changed. Review the SideStore packaging rules.")
    embedded_code = sorted([*app.rglob("*.framework"), *app.rglob("*.dylib")],
                           key=lambda path: (-len(path.parts), path))
    original_entitlements = {bundle: entitlements(bundle) for bundle in [*embedded_code, *extensions, app]}
    if lite:
        shutil.rmtree(plugins)
        extensions = []

    for profile in app.rglob("*.mobileprovision"):
        profile.unlink()

    # Sign from the inside out. Preserve app and extension entitlements for SideStore to rewrite.
    embedded_code = [bundle for bundle in embedded_code if bundle.exists()]
    permission_names = set()
    privacy = {}
    for bundle in [*embedded_code, *extensions, app]:
        flags = ["codesign", "--force", "--sign", "-", "--timestamp=none"]
        bundle_entitlements = original_entitlements[bundle]
        if bundle_entitlements:
            entitlement_file = work / "entitlements.plist"
            entitlement_file.write_bytes(plistlib.dumps(bundle_entitlements))
            flags += ["--entitlements", str(entitlement_file), "--generate-entitlement-der"]
        subprocess.run([*flags, str(bundle)], check=True)
        signature = subprocess.run(["codesign", "-dv", str(bundle)], capture_output=True, check=True)
        if b"Signature=adhoc" not in signature.stderr or entitlements(bundle) != bundle_entitlements:
            raise ValueError(f"Unexpected signature on {bundle.name}")
        if bundle == app or bundle in extensions:
            permission_names.update(bundle_entitlements)
            privacy.update({key: value for key, value in info(bundle).items()
                            if "UsageDescription" in key and isinstance(value, str)})

    subprocess.run(["codesign", "--verify", "--deep", "--strict", str(app)], check=True)
    subprocess.run(["ditto", "-c", "-k", "--norsrc", "--keepParent", str(payload), str(destination)], check=True)
    inspect_zip(destination, verify=True)
    return info(app), {"entitlements": sorted(permission_names), "privacy": privacy}


def validate_source(source, bundle_id, base_url, asset):
    if source["version"] != 2 or len(source["apps"]) != 1:
        raise ValueError("Invalid SideStore source")
    app, = source["apps"]
    if app["bundleIdentifier"] != bundle_id or not 1 <= len(app["versions"]) <= 8:
        raise ValueError("Invalid SideStore app or version history")
    previous_build = None
    for item in app["versions"]:
        build = item["buildVersion"]
        if not re.fullmatch(r"[1-9][0-9]*", build) or (previous_build is not None and int(build) >= previous_build):
            raise ValueError("SideStore builds must be unique and newest first")
        previous_build = int(build)
        if not re.fullmatch(r"[0-9]+(?:\.[0-9]+){0,2}", item["version"]):
            raise ValueError("Invalid CFBundleShortVersionString")
        datetime.fromisoformat(item["date"].replace("Z", "+00:00"))
        if (item["downloadURL"] != f"{base_url}/releases/download/build-{build}/{asset}"
                or not isinstance(item["size"], int) or item["size"] <= 0
                or not re.fullmatch(r"[a-f0-9]{64}", item["sha256"])):
            raise ValueError("Invalid SideStore asset metadata")


def write_source(path, previous, metadata, permissions, base_url, tag, asset, lite, notes):
    bundle_id = metadata["CFBundleIdentifier"]
    suffix = "lite" if lite else "full"
    app_name = "iOGram Lite" if lite else "iOGram"
    description = "iOGram without iOS app extensions." if lite else "iOGram with iOS app extensions."
    ipa = path.parent / asset
    digest = hashlib.sha256()
    with ipa.open("rb") as file:
        for chunk in iter(lambda: file.read(1024 * 1024), b""):
            digest.update(chunk)
    current = {
        "version": metadata["CFBundleShortVersionString"],
        "buildVersion": metadata["CFBundleVersion"],
        "date": datetime.now(timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z"),
        "downloadURL": f"{base_url}/releases/download/{tag}/{asset}",
        "size": ipa.stat().st_size,
        "sha256": digest.hexdigest(),
        "minOSVersion": metadata["MinimumOSVersion"],
        "localizedDescription": notes,
    }
    versions = [current]
    if previous.is_file():
        old_source = json.loads(previous.read_text(encoding="utf-8"))
        validate_source(old_source, bundle_id, base_url, asset)
        old_app, = old_source["apps"]
        versions += old_app["versions"][:7]
        old_permissions = old_app["appPermissions"]
        permissions["entitlements"] = sorted(set(permissions["entitlements"]) | set(old_permissions["entitlements"]))
        permissions["privacy"] = {**old_permissions["privacy"], **permissions["privacy"]}
    icon_url = f"{base_url}/releases/download/{tag}/icon.png"
    source = {
        "name": app_name,
        "identifier": f"{bundle_id}.source.{suffix}",
        "version": 2,
        "sourceURL": f"{base_url}/releases/latest/download/{path.name}",
        "iconURL": icon_url,
        "apps": [{
            "name": app_name,
            "developerName": "iOGram",
            "bundleIdentifier": bundle_id,
            "localizedDescription": description,
            "iconURL": icon_url,
            "versions": versions,
            "appPermissions": permissions,
        }],
    }
    path.write_text(json.dumps(source, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    validate_source(json.loads(path.read_text(encoding="utf-8")), bundle_id, base_url, asset)


def record_release(version, url, notes):
    with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as output:
        print(f"version={version}", file=output)
        print(f"url={url}", file=output)
        print("changes=" + json.dumps([line for line in notes.splitlines() if line.startswith("- ")][:5]), file=output)


def publish(original, work):
    repo = os.environ["GITHUB_REPOSITORY"]
    sha = os.environ.get("SOURCE_COMMIT_SHA", os.environ["GITHUB_SHA"])
    branch_sha = os.environ["GITHUB_SHA"]
    build = int(os.environ["BUILD_NUMBER"])
    tag = f"build-{build}"
    base_url = f"{os.environ['GITHUB_SERVER_URL']}/{repo}"
    head_api = f"repos/{repo}/git/ref/heads/extera-ayu-ios"
    if command("gh", "api", head_api, "--jq", ".object.sha") != branch_sha:
        print("::notice::A newer commit is on the build branch. Skipping publication.")
        return

    releases = json.loads(command("gh", "release", "list", "--limit", "100", "--json", "tagName,isDraft,isPrerelease"))
    existing = next((release for release in releases if release["tagName"] == tag), None)
    asset_names = {variant[0] for variant in VARIANTS} | {variant[1] for variant in VARIANTS} | {"icon.png"}
    tag_ref = subprocess.run(["git", "rev-list", "-n", "1", f"refs/tags/{tag}"], capture_output=True, text=True)
    if tag_ref.returncode == 0 and tag_ref.stdout.strip() != sha:
        raise ValueError(f"{tag} points to a different commit")
    if existing:
        details = json.loads(command("gh", "release", "view", tag, "--json", "name,url,body,targetCommitish,assets"))
        if tag_ref.returncode != 0 and details["targetCommitish"] != sha:
            raise ValueError(f"{tag} targets a different commit")
        if not existing["isDraft"]:
            if not asset_names.issubset({asset["name"] for asset in details["assets"]}):
                raise ValueError(f"Published {tag} is missing SideStore assets")
            record_release(details["name"].removeprefix("iOGram "), details["url"], details["body"] or "")
            return

    previous_numbers = [int(release["tagName"][6:]) for release in releases
                        if not release["isDraft"] and not release["isPrerelease"]
                        and re.fullmatch(r"build-[1-9][0-9]*", release["tagName"])]
    if previous_numbers and max(previous_numbers) >= build:
        raise ValueError("A newer build is already published")
    history = work / "history"
    if previous_numbers:
        previous_tag = f"build-{max(previous_numbers)}"
        subprocess.run(["gh", "release", "download", previous_tag, "--pattern", "source*.json", "--dir", str(history)], check=True)
        if not all((history / source_name).is_file() for source_name, _, _ in VARIANTS):
            raise ValueError("Previous release is missing a source manifest")
        commit_range = (f"{previous_tag}..{sha}",)
    else:
        commit_range = ("-20", sha)
    notes = command("git", "log", "--format=- %h %s", *commit_range) or "No changes since the previous release."
    notes_file = work / "notes.md"
    notes_file.write_text(notes + "\n", encoding="utf-8")
    inspect_zip(original)
    versions = set()
    for source_name, asset, lite in VARIANTS:
        extraction = work / ("lite" if lite else "full")
        extraction.mkdir()
        metadata, permissions = package_variant(original, work / asset, lite, extraction)
        if metadata["CFBundleVersion"] != str(build):
            raise ValueError("Bazel build number differs from CFBundleVersion")
        versions.add((metadata["CFBundleShortVersionString"], metadata["CFBundleIdentifier"]))
        write_source(work / source_name, history / source_name, metadata, permissions, base_url, tag, asset, lite, notes)
    (version, _), = versions
    version_title = f"{version} ({build})"
    shutil.copyfile(ICON, work / "icon.png")

    if not existing:
        subprocess.run(["gh", "release", "create", tag, "--draft", "--target", sha,
                        "--title", f"iOGram {version_title}", "--notes-file", str(notes_file)], check=True)
    subprocess.run(["gh", "release", "upload", tag, "--clobber", *(str(work / name) for name in sorted(asset_names))], check=True)
    release = json.loads(command("gh", "release", "view", tag, "--json", "assets"))
    uploaded_sizes = {asset["name"]: asset["size"] for asset in release["assets"]}
    if any(uploaded_sizes.get(name) != (work / name).stat().st_size for name in asset_names):
        raise ValueError(f"One or more assets failed to upload to {tag}")
    if command("gh", "api", head_api, "--jq", ".object.sha") != branch_sha:
        print("::notice::The branch advanced during publication. The release remains a draft.")
        return
    subprocess.run(["gh", "release", "edit", tag, "--draft=false", "--latest", "--title",
                    f"iOGram {version_title}", "--notes-file", str(notes_file)], check=True)
    record_release(version_title, f"{base_url}/releases/tag/{tag}", notes)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="iogram-release-") as temporary:
        publish(Path(sys.argv[1]).resolve(), Path(temporary))
