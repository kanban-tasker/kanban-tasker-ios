"""Produce dependency inventories from this checkout's independent release inputs."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
from urllib.parse import quote
import uuid

REPOSITORY = "kanban-tasker/kanban-tasker-ios"
TARGETS = {
    'kanban-tasker-ios': ('apple', 'KanbanTasker.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved'),
}


def check(ok, reason):
    if not ok:
        raise ValueError(reason)


def component(kind, group, name, version, *, license_name=None):
    for field in [name, version] + ([group] if group else []):
        check(re.fullmatch(r"[\w@+./~-]+", field) and ".." not in field,
              "Invalid dependency coordinate")
    path = (quote(group) + "/" if group else "") + quote(name, safe="")
    purl = f"pkg:{kind}/{path}@{quote(version, safe='')}"
    result = {"type": "library", "bom-ref": purl, "name": name, "version": version, "purl": purl}
    if group:
        result["group"] = group
    if license_name:
        check(re.fullmatch(r"[A-Za-z0-9 .+()/,:_-]{1,160}", license_name), "Review license label")
        result["licenses"] = [{"license": {"name": license_name}}]
    return result


def read(path):
    for pin in json.loads(path.read_bytes())["pins"]:
        check(pin["kind"] == "remoteSourceControl", "Review non-Git Swift dependency")
        match = re.fullmatch(r"https://github\.com/([\w.-]+)/([\w.-]+)", pin["location"].removesuffix(".git"))
        check(match, "Unexpected Swift package source")
        org, name = match.groups()
        revision = pin["state"]["revision"]
        check(re.fullmatch(r"[a-f0-9]{40}", revision), "Invalid Swift package revision")
        result = component("swift", "github.com/" + org, name, pin["state"].get("version", revision))
        url = f"https://github.com/{org}/{name}/commit/{revision}"
        result["externalReferences"] = [{"type": "vcs", "url": url}]
        yield result


def inventory(name, version, tag, commit, rows):
    packages = {}
    for item in rows:
        key = item["purl"]
        check(packages.setdefault(key, item) == item, "Conflicting metadata for " + key)
    check(packages, "No resolved dependencies")
    identity = f"{REPOSITORY}/{name}/{tag}/{commit}"
    root = {"type": "application", "name": name, "version": version, "bom-ref": identity,
            "externalReferences": [{"type": "vcs", "url": f"https://github.com/{REPOSITORY}/commit/{commit}"}],
            "properties": [{"name": "release:tag", "value": tag},
                           {"name": "release:commit", "value": commit},
                           {"name": "release:coverage", "value": "Resolved Swift packages for the shared Apple project"}]}
    return {"bomFormat": "CycloneDX", "specVersion": "1.6", "version": 1,
            "serialNumber": uuid.uuid5(uuid.NAMESPACE_URL, identity).urn,
            "metadata": {"component": root},
            "components": [packages[k] for k in sorted(packages)]}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("tag")
    parser.add_argument("commit")
    args = parser.parse_args()
    check(re.fullmatch(r"v\d+\.\d+\.\d+", args.tag), "Expected a stable release tag")
    check(re.fullmatch(r"[a-f0-9]{40}", args.commit), "Expected the full merge SHA")
    check(subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip() == args.commit,
          "Check out the exact release commit")
    subprocess.run(["git", "diff", "--quiet", "HEAD", "--"], check=True)
    versions = json.loads(Path("release-versions.json").read_bytes())
    results = {}
    for name, (key, source) in TARGETS.items():
        data = inventory(name, versions[key], args.tag, args.commit, read(Path(source)))
        results[name + ".cdx.json"] = (json.dumps(data, sort_keys=True, indent=2) + "\n").encode()
    output = Path("release-inventory")
    output.mkdir(exist_ok=False)
    for filename, payload in results.items():
        (output / filename).write_bytes(payload)
        print(f"{hashlib.sha256(payload).hexdigest()}  {filename}")


if __name__ == "__main__":
    main()
