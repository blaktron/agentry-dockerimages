#!/usr/bin/env bash
# Build an image in build/, from pinned upstream source or from the context
# itself.
#
# Refuses to build when a base the context needs is not mirrored into our
# registry: a base resolved from a mutable public tag would make the build
# unreproducible even with the source commit pinned. Each base is passed as
# our mirror's tag and the pinned digest together, so a moved tag in our
# registry cannot change it either.
#
# The base an image ends on (its Dockerfile's last FROM) is taken with its
# packages at the ones its Alpine release serves now: a base image is rebuilt
# less often than its packages are. A Debian or Kali image takes its packages
# in its own Dockerfile, from the archive or the snapshot it names.
#
# A context's source.env says what it builds:
#   UPSTREAM_REPO, UPSTREAM_COMMIT, UPSTREAM_TAG   an upstream repository to
#       clone at a pinned commit (build/docker-agent/, build/typst/,
#       build/ripgrep/), with the
#       context directory passed as the named build context `agentry`;
#       without them the context directory itself is the build context
#       (build/agentry-unsafe-kali/)
#   IMAGE_NAME, IMAGE_TAG   the image; IMAGE_TAG from the environment wins
#   PLATFORMS               the architectures a multi-platform image is built
#       for, each natively, one per run with PLATFORM set; --merge then joins
#       the per-architecture tags into IMAGE_TAG
#
# Usage:
#   scripts/build.sh <name>                         # build build/<name>/, do not push
#   PUSH=1 scripts/build.sh <name>                  # build and push to $REGISTRY
#   PLATFORM=linux/arm64 IMAGE_TAG=… PUSH=1 scripts/build.sh <name>
#                                                   # one architecture, tagged <tag>-arm64
#   IMAGE_TAG=… scripts/build.sh --merge <name>     # join <tag>-<arch> for each of
#                                                   # PLATFORMS into <tag>; prints its digest
#   PART_DIGESTS='amd64=sha256:… arm64=sha256:…' IMAGE_TAG=… scripts/build.sh --merge <name>
#                                                   # join those digests, not whatever the
#                                                   # <tag>-<arch> tags point at now, refuse
#                                                   # an IMAGE_TAG that exists, and check the
#                                                   # joined index lists exactly them
#
# Needs docker, and for an upstream context git and network access to it; for
# PUSH=1 and --merge a `docker login ghcr.io` with write access. Reads no
# credential itself.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

REGISTRY="${REGISTRY:-ghcr.io/blaktron}"
MANIFEST="${MANIFEST:-images.tsv}"
PUSH="${PUSH:-0}"

merge=0
if [ "${1:-}" = "--merge" ]; then
	merge=1
	shift
fi
if [ $# -ne 1 ]; then
	echo "usage: scripts/build.sh [--merge] <name>" >&2
	exit 2
fi
name="$1"
ctx="build/$name"
if [ ! -d "$ctx" ]; then
	echo "no such build context: $ctx" >&2
	exit 2
fi

tagFromEnv="${IMAGE_TAG:-}"
UPSTREAM_REPO="" UPSTREAM_COMMIT="" UPSTREAM_TAG="" PLATFORMS=""
# shellcheck source=/dev/null
. "$ctx/source.env"
IMAGE_TAG="${tagFromEnv:-${IMAGE_TAG:-}}"
if [ -z "${IMAGE_NAME:-}" ]; then
	echo "$ctx/source.env names no IMAGE_NAME" >&2
	exit 2
fi
if [ -z "$IMAGE_TAG" ]; then
	echo "no IMAGE_TAG: $ctx/source.env sets none, so pass one" >&2
	exit 2
fi
dst="$REGISTRY/$IMAGE_NAME:$IMAGE_TAG"

# imageManifests <ref> prints the digest of each image manifest <ref> names:
# its own digest for a single image, its platform entries for an index.
imageManifests() {
	local ref="$1"
	docker buildx imagetools inspect "$ref" --raw | python3 -c '
import json, sys
ref = sys.argv[1]
doc = json.load(sys.stdin)
if "manifests" not in doc:
    print(ref.rsplit("@", 1)[1])
for m in doc.get("manifests", []):
    if m.get("platform", {}).get("os", "unknown") != "unknown":
        print(m["digest"])
' "$ref"
}

if [ "$merge" = 1 ]; then
	[ -n "$PLATFORMS" ] || {
		echo "$ctx builds one platform; there is nothing to merge" >&2
		exit 2
	}
	parts=()
	if [ -n "${PART_DIGESTS:-}" ]; then
		# By digest: a tag can be re-pointed between the push that was checked
		# and this merge, a digest cannot.
		for p in ${PLATFORMS//,/ }; do
			d=$(tr ' ' '\n' <<<"$PART_DIGESTS" | sed -n "s/^${p##*/}=//p")
			[[ "$d" =~ ^sha256:[0-9a-f]{64}$ ]] || {
				echo "PART_DIGESTS has no digest for ${p##*/}" >&2
				exit 2
			}
			parts+=("$REGISTRY/$IMAGE_NAME@$d")
		done
		if docker buildx imagetools inspect "$dst" >/dev/null 2>&1; then
			echo "$dst exists; a rebuild is a new tag" >&2
			exit 1
		fi
	else
		for p in ${PLATFORMS//,/ }; do
			parts+=("$dst-${p##*/}")
		done
	fi
	echo "merge ${parts[*]} → $dst"
	docker buildx imagetools create -t "$dst" "${parts[@]}"
	digest=$(docker buildx imagetools inspect "$dst" --format '{{.Manifest.Digest}}')
	if [ -n "${PART_DIGESTS:-}" ]; then
		# Hold the digest about to be reported, read by itself, to listing
		# exactly the images of the parts that were checked. A part pushed
		# as an index (an image and its build attestation) contributes its
		# image manifests; attestation entries (platform unknown) are not
		# images and are left out on both sides.
		want=$(for part in "${parts[@]}"; do imageManifests "$part"; done | sort)
		got=$(imageManifests "$REGISTRY/$IMAGE_NAME@$digest" | sort)
		if [ -z "$want" ] || [ "$got" != "$want" ]; then
			echo "the joined index $digest does not list exactly the checked parts" >&2
			echo "want: $want" >&2
			echo "got:  $got" >&2
			exit 1
		fi
	fi
	echo "merged; digest: $digest"
	exit 0
fi

platformArgs=()
if [ -n "$PLATFORMS" ]; then
	if [ -z "${PLATFORM:-}" ]; then
		echo "$ctx is built per architecture: set PLATFORM to one of $PLATFORMS, then --merge" >&2
		exit 2
	fi
	case ",$PLATFORMS," in
	*",$PLATFORM,"*) ;;
	*)
		echo "PLATFORM $PLATFORM is not one of $PLATFORMS" >&2
		exit 2
		;;
	esac
	platformArgs=(--platform "$PLATFORM")
	dst="$dst-${PLATFORM##*/}"
fi

# ourRef <upstream ref> prints the ref in our registry, with its pinned
# digest, from images.tsv.
ourRef() {
	local mirrored digest
	read -r mirrored digest < <(awk -F'\t' -v u="$1" '!/^[[:space:]]*#/ && $2 == u { print $1, $3; exit }' "$MANIFEST")
	[ -n "${mirrored:-}" ] || return 1
	echo "$REGISTRY/$mirrored:${1##*:}@$digest"
}

# current <ref> <key> builds the base <ref> with its Alpine packages upgraded,
# as a local image, and prints its name. A base without apk is left as it is.
current() {
	local tag="agentry-current/$name:$2${platformArgs[1]:+-${platformArgs[1]##*/}}"
	tag="$(tr '[:upper:]' '[:lower:]' <<<"$tag")"
	docker build --no-cache "${platformArgs[@]}" --build-arg "BASE=$1" --tag "$tag" - >&2 <<'DOCKERFILE'
ARG BASE
FROM ${BASE}
RUN if [ -x /sbin/apk ]; then apk upgrade --no-cache; fi
DOCKERFILE
	echo "$tag"
}

# The bases.env key of the base the image ends on; none for one that ends on
# scratch and holds only files.
# shellcheck disable=SC2016 # the $ is the Dockerfile's own
last=$(sed -nE 's/^FROM[[:space:]]+(.*[[:space:]])?(\$\{[A-Z_]+\}|scratch)([[:space:]].*)?$/\2/p' "$ctx/Dockerfile" | tail -n 1 | tr -d '${}')

missing=""
buildargs=()
while IFS='=' read -r key upstream; do
	case "$key" in
	'' | \#*) continue ;;
	esac
	upstream="${upstream%%#*}"
	upstream="$(echo "$upstream" | tr -d '[:space:]')"
	if ref=$(ourRef "$upstream"); then
		echo "base  $key = $ref"
		if [ "$key" = "$last" ]; then
			ref=$(current "$ref" "$key")
			echo "base  $key taken with its current packages, as $ref"
		fi
		buildargs+=(--build-arg "$key=$ref")
	else
		missing="${missing}        $key = $upstream
"
	fi
done <"$ctx/bases.env"

if [ -n "$missing" ]; then
	echo "REFUSING to build $name." >&2
	echo "These bases are not mirrored, so the build would resolve a mutable" >&2
	echo "tag from a public registry:" >&2
	printf '%s' "$missing" >&2
	echo "Pin them in images.tsv and run scripts/mirror.sh, then retry." >&2
	exit 1
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

if [ -n "$UPSTREAM_REPO" ]; then
	echo "clone $UPSTREAM_REPO @ $UPSTREAM_COMMIT"
	git init -q "$work/src"
	git -C "$work/src" remote add origin "$UPSTREAM_REPO"
	git -C "$work/src" fetch -q --depth 1 origin "$UPSTREAM_COMMIT"
	git -C "$work/src" checkout -q FETCH_HEAD
	cp "$ctx/Dockerfile" "$work/src/Dockerfile"
	# BuildKit reads <Dockerfile>.dockerignore in place of the tree's own
	# .dockerignore, so a context that needs files upstream's leaves out
	# brings its own (build/docker-agent/).
	if [ -f "$ctx/Dockerfile.dockerignore" ]; then
		cp "$ctx/Dockerfile.dockerignore" "$work/src/Dockerfile.dockerignore"
	fi
	buildargs+=(--build-arg GIT_TAG="$UPSTREAM_TAG" --build-arg GIT_COMMIT="$UPSTREAM_COMMIT")
	# The context's own files (a patch, a fetch list) reach the build as the
	# named context `agentry`, kept apart from the upstream tree
	# (build/typst/); a Dockerfile that does not name it ignores it.
	buildargs+=(--build-context "agentry=$PWD/$ctx")
else
	echo "context $ctx"
	cp -R "$ctx" "$work/src"
fi

echo "build $dst${platformArgs[1]:+ (${platformArgs[1]})}"
docker build \
	--file "$work/src/Dockerfile" \
	"${platformArgs[@]}" \
	"${buildargs[@]}" \
	--tag "$dst" \
	"$work/src"

echo "built $dst ($(docker image inspect "$dst" --format '{{.Id}}'))"

if [ "$PUSH" = "1" ]; then
	docker push "$dst"
	echo "pushed; digest: $(docker buildx imagetools inspect "$dst" --format '{{.Manifest.Digest}}')"
else
	echo "not pushed (PUSH=1 to push)"
fi
