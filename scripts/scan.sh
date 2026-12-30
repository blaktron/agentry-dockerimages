#!/usr/bin/env bash
# Scan an image's packages with OSV-Scanner, and refuse it for any known
# vulnerability its context does not name. Every image workflow runs it on
# each architecture's image before that image is pushed.
#
# A context names what it accepts in two files, both optional:
#   build/<name>/osv-scanner.toml   an advisory that does not reach how the
#       image is used, or that no release we could take fixes, each with its
#       reason; written by hand
#   build/<name>/unfixed.tsv        an advisory whose package has no fixed
#       version, in the image's distribution or as a module:
#       <id><tab><package>[,<package>…];
#       written by --unfixed. An entry whose package has a fixed version by
#       now is refused, so the list never outlives its reason.
#
# An advisory the distribution calls unimportant is left out, as OSV-Scanner
# leaves it out of its own verdict. An image with no package database and no
# module list, one that holds only files, has nothing to scan and passes.
#
# Usage:
#   scripts/scan.sh <name> <image>            # build/<name>/'s image, local
#   scripts/scan.sh --unfixed <name> <image>  # rewrite its unfixed.tsv
#
# Needs docker, python3 and the network. OSV-Scanner is the release
# build/agentry-coder/source.env pins, held to its SHA-256.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

mode=check
if [ "${1:-}" = "--unfixed" ]; then
	mode=unfixed
	shift
fi
if [ $# -ne 2 ]; then
	echo "usage: scripts/scan.sh [--unfixed] <name> <image>" >&2
	exit 2
fi
name="$1" image="$2"
ctx="build/$name"
if [ ! -d "$ctx" ]; then
	echo "no such build context: $ctx" >&2
	exit 2
fi

# shellcheck source=/dev/null
. build/agentry-coder/source.env
case "$(uname -m)" in
x86_64) arch=amd64 sum="$OSV_SCANNER_SHA256_AMD64" ;;
aarch64) arch=arm64 sum="$OSV_SCANNER_SHA256_ARM64" ;;
*)
	echo "no OSV-Scanner is pinned for $(uname -m)" >&2
	exit 2
	;;
esac

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
.github/scripts/fetch-tool.sh "https://github.com/google/osv-scanner/releases/download/v$OSV_SCANNER_VERSION/osv-scanner_linux_$arch" "$sum" "$work/osv-scanner"
chmod +x "$work/osv-scanner"
docker save "$image" -o "$work/image.tar"

status=0
"$work/osv-scanner" scan image --format json --archive "$work/image.tar" >"$work/found.json" 2>"$work/said" || status=$?
if [ "$status" = 128 ] && grep -q '^No package sources found' "$work/said"; then
	echo "$image holds no package database and no module list: nothing to scan"
	exit 0
fi
# 0 is nothing found and 1 is something found; anything else is no answer.
if [ "$status" -gt 1 ]; then
	cat "$work/said" >&2
	echo "OSV-Scanner did not finish (exit $status)" >&2
	exit 1
fi
# A package of a distribution OSV has no advisories for (Kali's) is not
# scanned: say so, since a pass says nothing about it.
grep -E '^Filtered [0-9]+ .*unscannable' "$work/said" | sed 's/^/note /' || true

python3 - "$mode" "$ctx" "$work/found.json" <<'EOF'
import json, os, sys, tomllib

mode, ctx, found = sys.argv[1:4]
toml, tsv = os.path.join(ctx, "osv-scanner.toml"), os.path.join(ctx, "unfixed.tsv")

accepted = {}
if os.path.exists(toml):
    for e in tomllib.load(open(toml, "rb")).get("IgnoredVulns", []):
        if not e.get("reason", "").strip():
            sys.exit(f"{toml}: {e.get('id')} has no reason")
        accepted[e["id"]] = e["reason"]
unfixed = {}
if os.path.exists(tsv):
    for line in open(tsv):
        if line.strip() and not line.startswith("#"):
            i, _, packages = line.strip().partition("\t")
            unfixed[i] = set(packages.split(","))


def about(vuln, pkg):
    """The entries of vuln that are about pkg, in its own distribution's release."""
    names = {pkg["name"], pkg.get("os_package_name")}
    for a in vuln.get("affected", []):
        p = a.get("package", {})
        if p.get("name") in names and p.get("ecosystem") in (pkg["ecosystem"], pkg["ecosystem"].split(":")[0]):
            yield a


refused, listed, used = {}, {}, set()
for result in json.load(open(found)).get("results") or []:
    for entry in result["packages"]:
        pkg = entry["package"]
        vulns = {v["id"]: v for v in entry.get("vulnerabilities", [])}
        for group in entry.get("groups", []):
            ids = sorted(set(group["ids"]) | set(group.get("aliases") or []))
            entries = [a for i in group["ids"] for a in about(vulns[i], pkg)]
            urgency = {(a.get("ecosystem_specific") or {}).get("urgency") for a in entries}
            if urgency == {"unimportant"}:
                continue
            fixed = sorted({e["fixed"] for a in entries for r in a.get("ranges", []) for e in r["events"] if "fixed" in e})
            who = f"{pkg['name']} {pkg['version']}"
            hit = [i for i in ids if i in accepted]
            if hit:
                used.update(hit)
                continue
            if not fixed:
                listed.setdefault(group["ids"][0], set()).add(pkg["name"])
                hit = [i for i in ids if pkg["name"] in unfixed.get(i, ())]
                if hit:
                    used.update(hit)
                    continue
            refused[(group["ids"][0], who)] = fixed

if mode == "unfixed":
    with open(tsv, "w") as f:
        f.write("# Advisories whose package has no fixed version, in this image's distribution\n"
                "# or as a module. Written by scripts/scan.sh --unfixed; the scan refuses an\n"
                "# entry whose package has a fixed version by now.\n")
        for i in sorted(listed):
            f.write(f"{i}\t{','.join(sorted(listed[i]))}\n")
    print(f"{tsv}: {len(listed)} advisories")
    refused = {k: v for k, v in refused.items() if v}

for i in sorted((set(accepted) | set(unfixed)) - used):
    print(f"note {ctx}: names {i}, which this image does not have")
for (i, who), fixed in sorted(refused.items()):
    print(f"FAIL {i}  {who}: " + (f"fixed in {', '.join(fixed)}" if fixed else "no fixed version yet, and not in unfixed.tsv"))
if refused:
    sys.exit(f"{len(refused)} findings {ctx} does not name")
print(f"ok   {ctx}: no known vulnerability but the {len(used)} it names")
EOF
