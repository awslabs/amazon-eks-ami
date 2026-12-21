#!/usr/bin/env bash

# Bumps nodeadm to the newest patch release of its current Go minor version,
# as published in the nodeadm build image repository in public ECR. Never
# changes the minor version; do that by hand.
#
# Updates nodeadm_build_image_tag in the AL2023 and AL2027 templates and the
# go directive in nodeadm/go.mod to X.Y.Z, then re-tidies and
# re-vendors inside that image. Finishes by building nodeadm the way
# install-nodeadm.sh does: in the image, offline and with GOTOOLCHAIN=local.
#
# Prints key=value lines for $GITHUB_OUTPUT on stdout:
#   image=public.ecr.aws/eks-distro-build-tooling/golang:1.26.12
#   go_version=1.26.12

set -o errexit
set -o nounset
set -o pipefail

cd "$(dirname "$0")/.."

REGISTRY="public.ecr.aws"
REPOSITORY="eks-distro-build-tooling/golang"
TEMPLATES=(
  templates/al2023/variables-default.pkrvars.hcl
  templates/al2027/variables-default.pkrvars.hcl
)

# Prints every tag in the repository. The list is paginated through the Link
# header.
list_tags() {
  local token next headers
  token="$(curl --silent --show-error --fail --retry 3 \
    "https://${REGISTRY}/token/?scope=repository:${REPOSITORY}:pull" | jq -r .token)"
  headers="$(mktemp)"
  next="/v2/${REPOSITORY}/tags/list?n=1000"
  while [ -n "${next}" ]; do
    curl --silent --show-error --fail --retry 3 \
      --header "Authorization: Bearer ${token}" \
      --dump-header "${headers}" \
      "https://${REGISTRY}${next}" | jq -r '.tags[]'
    next="$(sed -n -E 's/^[Ll]ink: <([^>]+)>.*/\1/p' "${headers}" | tr -d '\r')"
  done
  rm -f "${headers}"
}

CURRENT="$(sed -n -E 's/^go ([0-9.]+)$/\1/p' nodeadm/go.mod)"
if [ -z "${CURRENT}" ]; then
  echo "ERROR: no go directive found in nodeadm/go.mod" >&2
  exit 1
fi
MINOR="$(echo "${CURRENT}" | cut -d. -f1,2)"

GO_VERSION="$(list_tags | grep -E "^${MINOR//./\\.}\.[0-9]+$" | sort -V | tail -n 1)"
if [ -z "${GO_VERSION}" ]; then
  echo "ERROR: no ${MINOR}.x tags found in ${REGISTRY}/${REPOSITORY}" >&2
  exit 1
fi
if [ "$(printf '%s\n%s\n' "${CURRENT}" "${GO_VERSION}" | sort -V | tail -n 1)" != "${GO_VERSION}" ]; then
  echo "ERROR: nodeadm/go.mod asks for Go ${CURRENT}, newer than the newest image tag ${GO_VERSION}" >&2
  exit 1
fi
IMAGE="${REGISTRY}/${REPOSITORY}:${GO_VERSION}"
echo "Updating nodeadm from Go ${CURRENT} to ${GO_VERSION} (${IMAGE})" >&2

sed -i -E "s|^(nodeadm_build_image_tag *= *)\"[^\"]*\"|\1\"${GO_VERSION}\"|" "${TEMPLATES[@]}"

# Run as the calling user so the updated files aren't owned by root. The
# build at the end stands in for the AMI build's network-less one: with
# GOPROXY=off and -mod=vendor it can only use the image's Go and vendor/.
docker run --rm \
  --user "$(id -u):$(id -g)" \
  --env HOME=/tmp \
  --env GOPATH=/tmp/go \
  --env GOCACHE=/tmp/go-cache \
  --env GOTOOLCHAIN=local \
  --env GOPROXY="${GOPROXY:-https://proxy.golang.org}" \
  --volume "${PWD}/nodeadm:/workdir" \
  --workdir /workdir \
  "${IMAGE}" \
  sh -c "go mod edit -go=${GO_VERSION} && go mod tidy && go mod vendor && GOPROXY=off go build -mod=vendor -o /dev/null ./..." >&2

echo "image=${IMAGE}"
echo "go_version=${GO_VERSION}"
