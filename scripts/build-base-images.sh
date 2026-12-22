#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IMAGE_DIR="$ROOT_DIR/deploy/base-images"

PG_MAJOR=${PG_MAJOR:-17}
case "${PG_MAJOR}" in
  17) DEFAULT_PG_VERSION="17.12"; DEFAULT_INSTALL_PG_JIEBA="true" ;;
  18) DEFAULT_PG_VERSION="18.7"; DEFAULT_INSTALL_PG_JIEBA="true" ;;
  19) DEFAULT_PG_VERSION="19.0"; DEFAULT_INSTALL_PG_JIEBA="false" ;;
  *)
    echo "❌ Unsupported PG_MAJOR='${PG_MAJOR}'. Supported values: 17, 18, 19." >&2
    exit 1
    ;;
esac
PG_VERSION=${PG_VERSION:-$DEFAULT_PG_VERSION}
PG_JIEBA_VERSION=${PG_JIEBA_VERSION:-v2.0.1}
PG_VECTOR_VERSION=${PG_VECTOR_VERSION:-v1.0.0}
PGMQ_VERSION=${PGMQ_VERSION:-v1.13.2}
INSTALL_PG_JIEBA=${INSTALL_PG_JIEBA:-$DEFAULT_INSTALL_PG_JIEBA}

OPENRESTY_IMAGE=${OPENRESTY_IMAGE:-xcontrol/openresty-geoip:latest}
POSTGRES_EXT_IMAGE=${POSTGRES_EXT_IMAGE:-xcontrol/postgresql-svc-plus:${PG_MAJOR}}
NODE_BUILDER_IMAGE=${NODE_BUILDER_IMAGE:-xcontrol/node-builder:22}
NODE_RUNTIME_IMAGE=${NODE_RUNTIME_IMAGE:-xcontrol/node-runtime:22}
GO_BUILDER_IMAGE=${GO_BUILDER_IMAGE:-xcontrol/go-builder:1.23}
GO_RUNTIME_IMAGE=${GO_RUNTIME_IMAGE:-xcontrol/go-runtime:1.23}

build_image() {
  local dockerfile=$1
  local tag=$2
  shift 2
  echo "\n🚧 Building ${tag} from ${dockerfile}"
  docker build -f "${IMAGE_DIR}/${dockerfile}" "$@" -t "${tag}" "${IMAGE_DIR}"
}

build_image "openresty-geoip.Dockerfile" "${OPENRESTY_IMAGE}"
build_image "postgres-runtime-wth-extensions.Dockerfile" "${POSTGRES_EXT_IMAGE}" \
  --build-arg "PG_MAJOR=${PG_MAJOR}" \
  --build-arg "PG_VERSION=${PG_VERSION}" \
  --build-arg "PG_JIEBA_VERSION=${PG_JIEBA_VERSION}" \
  --build-arg "PG_VECTOR_VERSION=${PG_VECTOR_VERSION}" \
  --build-arg "PGMQ_VERSION=${PGMQ_VERSION}" \
  --build-arg "INSTALL_PG_JIEBA=${INSTALL_PG_JIEBA}"
build_image "node-builder.Dockerfile" "${NODE_BUILDER_IMAGE}"
build_image "node-runtime.Dockerfile" "${NODE_RUNTIME_IMAGE}"
build_image "go-builder.Dockerfile" "${GO_BUILDER_IMAGE}"
build_image "go-runtime.Dockerfile" "${GO_RUNTIME_IMAGE}"

echo "\n✅ Base images built successfully:"
echo " - ${OPENRESTY_IMAGE}"
echo " - ${POSTGRES_EXT_IMAGE}"
echo " - ${NODE_BUILDER_IMAGE}"
echo " - ${NODE_RUNTIME_IMAGE}"
echo " - ${GO_BUILDER_IMAGE}"
echo " - ${GO_RUNTIME_IMAGE}"
