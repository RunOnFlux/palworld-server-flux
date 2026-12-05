#!/bin/bash
# Is the image just built a different image from the one published as :latest?
#
#   .github/ci/publish-gate.sh <image> <candidate config digest>
#
# Writes publish=true|false to $GITHUB_OUTPUT.
#
# A build whose every step came from the cache produces the very image that is already
# published (same config, so the same image id on a node), but pushing it again still
# gives :latest a NEW digest: the index is rebuilt with a fresh provenance attestation.
# FluxOS's image update service compares that digest every six hours and soft-redeploys
# every server on a change, so an identical push restarts every server for nothing, and
# a node that pulled both indexes keeps two digests for one image id. Before FluxOS
# compared against all of them, that second digest looped the redeploy every six hours
# (palworld, 2026-11-30 to 2026-12-05). So an image whose config is the published one
# is never pushed.
#
# The config digest is the content of the image (its layers, env, labels, created time);
# it is what docker on a node reports as the image id. Compared for linux/amd64, the only
# platform these images are built for.
set -euo pipefail

image="${1:?image}"
candidate="${2:?candidate config digest}"
out="${GITHUB_OUTPUT:-/dev/stdout}"

# The registry's answer for a reference, in $raw: the raw manifest, or empty when the
# reference does not exist (a new tag or repository). Any other failure stops the run:
# publishing blind is what this is here to prevent. (Not called in $(...), so its exit
# ends the script and not a subshell.)
raw=""
read_manifest() {
  local err
  err="$(mktemp)"
  if raw="$(docker buildx imagetools inspect --raw "$1" 2>"${err}")"; then
    rm -f "${err}"
    return 0
  fi
  raw=""
  if grep -qiE ': not found$|manifest unknown|repository does not exist' "${err}"; then
    rm -f "${err}"
    return 0
  fi
  echo "::error::could not read $1 from the registry: $(tr '\n' ' ' <"${err}")"
  rm -f "${err}"
  exit 1
}

published=""
read_manifest "${image}:latest"
if [ -n "${raw}" ]; then
  # OCI only says SHOULD for mediaType: without it, an index is told by its manifests list.
  case "$(jq -r '.mediaType // (if (.manifests | type) == "array" then "application/vnd.oci.image.index.v1+json" else empty end)' <<<"${raw}")" in
    application/vnd.oci.image.index.v1+json|application/vnd.docker.distribution.manifest.list.v2+json)
      platform="$(jq -r '[.manifests[] | select(.platform.architecture == "amd64" and .platform.os == "linux")][0].digest // empty' <<<"${raw}")"
      if [ -n "${platform}" ]; then read_manifest "${image}@${platform}"; else raw=""; fi
      ;;
  esac
  [ -z "${raw}" ] || published="$(jq -r '.config.digest // empty' <<<"${raw}")"
fi

echo "candidate config: ${candidate}"
echo "published config: ${published:-<none>}"

if [ -n "${published}" ] && [ "${published}" = "${candidate}" ]; then
  echo "::notice::the build is the image already published as ${image}:latest; not pushing it again"
  echo "publish=false" >>"${out}"
else
  echo "publish=true" >>"${out}"
fi
