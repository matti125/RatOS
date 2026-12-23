#!/usr/bin/env bash
# Builds a RatOS image on your own machine, in a privileged Linux container.
# Runs the same steps as .github/workflows/BuildImages.yml.
#
# Usage: ./build-local.sh [board config] [--compress] [--clean]
#   board config   a path below config/, defaults to raspberry/rpi64
#   --compress     also write an .img.xz next to the .img
#   --clean        delete the cached base image and build workspace first
#
# Needs docker (Docker Desktop, Colima, OrbStack or native). The image is built for the
# architecture of the docker host without emulation: an arm64 host (e.g. Apple Silicon)
# for the 64-bit Raspberry Pi image.
#
# The result is written to build-output/. The base image download and the workspace are
# kept in the docker volume "ratos-image-build" between runs.
set -euo pipefail

CUSTOMPIOS_REF="1.5.0"
BUILDER_IMAGE="ratos-image-builder"
BUILD_VOLUME="ratos-image-build"

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

CONFIG="raspberry/rpi64"
COMPRESS="no"
CLEAN="no"
IN_CONTAINER="no"
for arg in "$@"; do
	case "${arg}" in
		--compress) COMPRESS="yes" ;;
		--clean) CLEAN="yes" ;;
		--in-container) IN_CONTAINER="yes" ;;
		-h | --help)
			sed -n '2,15p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
			exit 0
			;;
		-*)
			echo "Unknown option: ${arg}" >&2
			exit 1
			;;
		*) CONFIG="${arg}" ;;
	esac
done

###############################################################################
# On the host: start the build container
###############################################################################
if [[ "${IN_CONTAINER}" == "no" ]]; then
	if [[ ! -f "${REPO_DIR}/config/${CONFIG}" ]]; then
		echo "Unknown board config: ${CONFIG} (expected a file below config/)" >&2
		exit 1
	fi
	if ! docker info > /dev/null 2>&1; then
		echo "docker is not available, is the docker daemon (or colima) running?" >&2
		exit 1
	fi

	docker build --quiet --tag "${BUILDER_IMAGE}" - > /dev/null << '__DOCKERFILE'
FROM ubuntu:24.04
ENV DEBIAN_FRONTEND=noninteractive
# The package list of src/build_dist, plus what this script uses itself.
RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates sudo build-essential curl git wget p7zip-full python3 python3-dev \
        python3-git binfmt-support file fdisk btrfs-progs jq zip xz-utils lsof f2fs-tools \
        aria2 rsync kmod e2fsprogs dosfstools parted udev psmisc qemu-user-static \
    && (apt-get install -y --no-install-recommends python3-distutils || true) \
    && rm -rf /var/lib/apt/lists/*
__DOCKERFILE

	mkdir -p "${REPO_DIR}/build-output"
	# /dev is shared so that loop devices created during the build are visible in the container.
	exec docker run --rm --privileged \
		--volume /dev:/dev \
		--volume "${REPO_DIR}:/repo:ro" \
		--volume "${REPO_DIR}/build-output:/out" \
		--volume "${BUILD_VOLUME}:/build" \
		--env COMPRESS="${COMPRESS}" \
		--env CLEAN="${CLEAN}" \
		"${BUILDER_IMAGE}" \
		bash /repo/build-local.sh "${CONFIG}" --in-container
fi

###############################################################################
# In the container: the build itself
###############################################################################
IFS='/' read -r TYPE SBC <<< "${CONFIG}"
START=$(date +%s)

if [[ "${CLEAN}" == "yes" ]]; then
	echo "Removing cached base image and workspace ..."
	rm -rf /build/repository /build/image-cache
fi
mkdir -p /build/image-cache

if [[ ! -d /build/CustomPiOS/.git ]] || [[ "$(cat /build/CustomPiOS/.ratos-ref 2> /dev/null)" != "${CUSTOMPIOS_REF}" ]]; then
	rm -rf /build/CustomPiOS
	git clone --quiet --depth 1 --branch "${CUSTOMPIOS_REF}" https://github.com/guysoft/CustomPiOS.git /build/CustomPiOS
	echo "${CUSTOMPIOS_REF}" > /build/CustomPiOS/.ratos-ref
fi

# Work on a copy inside the volume, loop mounts and the build are slow or
# unreliable on a folder shared from the host.
mkdir -p /build/repository
rsync -a --delete \
	--exclude '/.git' --exclude '/build-output' --exclude '/src/image/*' \
	--exclude '/src/workspace*' --exclude '/src/config' --exclude '/src/custompios_path' \
	/repo/ /build/repository/
cd /build/repository
rm -rf src/workspace* src/config
mkdir -p src/image

for file in "config/default" "config/${TYPE}/default" "config/${TYPE}/${SBC}"; do
	if [[ -f "${file}" ]]; then
		cat "${file}" >> src/config
	fi
done
# The board configs read variables that may be unset.
set +u
# shellcheck disable=SC1091
source src/config
echo "Base image: ${DOWNLOAD_URL_IMAGE}"
echo "Modules: ${MODULES}"

if [[ "${BASE_ARCH:-armhf}" == "arm64" && "$(uname -m)" != "aarch64" ]] \
	|| [[ "${BASE_ARCH:-armhf}" != "arm64" ]]; then
	echo "WARNING: ${CONFIG} needs emulation on this host ($(uname -m)), which this script does not set up." >&2
fi

CHECKSUM=$(curl -fsSL "${DOWNLOAD_URL_CHECKSUM}" | head -n 1 | cut -d' ' -f1)
if [[ ! "${CHECKSUM}" =~ ^[0-9a-f]{64}$ ]]; then
	echo "Could not read a sha256 checksum for the base image" >&2
	exit 1
fi

CACHE_DIR="/build/image-cache/${CHECKSUM}"
if [[ ! -d "${CACHE_DIR}" ]]; then
	echo "Downloading base image ..."
	rm -rf "${CACHE_DIR}.partial"
	mkdir -p "${CACHE_DIR}.partial"
	if [[ "${DOWNLOAD_URL_IMAGE}" == *.torrent ]]; then
		aria2c --console-log-level=warn --summary-interval=30 -d "${CACHE_DIR}.partial" --seed-time=0 "${DOWNLOAD_URL_IMAGE}"
		rm -f "${CACHE_DIR}.partial"/*.torrent
	else
		wget --no-verbose -P "${CACHE_DIR}.partial" "${DOWNLOAD_URL_IMAGE}"
	fi
	mv "${CACHE_DIR}.partial" "${CACHE_DIR}"
fi
find src/image -type f -not -name '.gitkeep' -delete
cp --reflink=auto "${CACHE_DIR}"/* src/image/

IMAGE_FILE=$(find src/image -maxdepth 1 -type f \( -name '*.img.xz' -o -name '*.7z' -o -name '*.zip' \) | head -n 1)
if ! echo "${CHECKSUM}  ${IMAGE_FILE}" | sha256sum -c -; then
	echo "Base image is corrupt, removing it from the cache. Run the build again." >&2
	rm -rf "${CACHE_DIR}"
	exit 1
fi

(cd src && /build/CustomPiOS/src/update-custompios-paths)

modprobe loop 2> /dev/null || true
apt-get update > /dev/null
echo "Building, the full log is written to build-output/build.log ..."
if ! (cd src && bash -x ./build_dist) > /out/build.log 2>&1; then
	echo "Build FAILED after $((($(date +%s) - START) / 60)) minutes, last lines of build-output/build.log:" >&2
	tail -n 40 /out/build.log >&2
	exit 1
fi

IMAGE="$(date +"%Y-%m-%d")-${DIST_NAME}-${DIST_VERSION}-${TYPE}-${SBC}"
mv src/workspace/*.img "/out/${IMAGE}.img"
(cd /out && sha256sum "${IMAGE}.img" > "${IMAGE}.img.sha256")
if [[ "${COMPRESS}" == "yes" ]]; then
	echo "Compressing ..."
	(cd /out && xz -fkz6T0 "${IMAGE}.img" && sha256sum "${IMAGE}.img.xz" > "${IMAGE}.img.xz.sha256")
fi
rm -rf src/workspace*

echo "Done in $((($(date +%s) - START) / 60)) minutes: build-output/${IMAGE}.img"
