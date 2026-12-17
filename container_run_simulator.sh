#!/usr/bin/env bash
set -e

# Default container program
CONTAINER_PROGRAM="podman"
CFG_FILE=""
IMAGE_NAME="vcml-pydrofoil:latest"

# Check if the first argument is explicitly 'docker' or 'podman'
if [[ "$1" == "docker" || "$1" == "podman" ]]; then
    CONTAINER_PROGRAM="$1"
    shift
fi

CFG_FILE="$1"
if [[ $# -gt 0 ]]; then
    shift
fi
# Everything after the config file is passed unchanged to the VP
VP_ARGS=("$@")

if [[ "$CONTAINER_PROGRAM" == "docker" ]]; then

	if command -v docker &> /dev/null; then
		CONTAINER_PROGRAM_FLAGS="--user $(id -u):$(id -g)"
		echo "Using docker"
	else
		echo "Docker was selected but it is not installed. Exiting..."
		exit 1
	fi

elif [[ "$CONTAINER_PROGRAM" == "podman" ]]; then

	# Check if root already sees the image
    if [[ $EUID -eq 0 ]]; then
        TARGET_USER="${SUDO_USER:-$USER}"

        podman image exists "$IMAGE_NAME" || \
            sudo -u "$TARGET_USER" XDG_RUNTIME_DIR=/run/user/$(id -u "$TARGET_USER") podman save "$IMAGE_NAME" | podman load

        CONTAINER_PROGRAM_FLAGS="--security-opt label=disable"
    else # Under SELinux we basically cant do anything, label=disable allows us basic operations on the mounted dirs (e.g., reading)
        CONTAINER_PROGRAM_FLAGS="--userns keep-id --security-opt label=disable"
    fi
fi

if [[ -n "$VP_HOST_CPUS" ]]; then
    CONTAINER_PROGRAM_FLAGS="$CONTAINER_PROGRAM_FLAGS --cpuset-cpus $VP_HOST_CPUS"
fi

if [[ -n "$VP_NO_NETWORK" ]]; then
    CONTAINER_PROGRAM_FLAGS="$CONTAINER_PROGRAM_FLAGS --network none"
fi

# Detects if the script is running in an interactive terminal (TTY)
# If a TTY exists, use '-it'. If not (like in CI), only use '-i'
INTERACTIVE_FLAGS="-i"
if [[ -t 0 ]]; then
    INTERACTIVE_FLAGS="-it"
fi

# If the cfg file was provided, this overwrites the one specified in the Dockerfile
if [[ -n "$CFG_FILE" ]]; then
    CFG_BASENAME=$(basename "$CFG_FILE")

    $CONTAINER_PROGRAM run \
        $CONTAINER_PROGRAM_FLAGS \
        --rm \
        $INTERACTIVE_FLAGS \
        -v "$(dirname "$(realpath "$CFG_FILE")"):/configs" \
        "$IMAGE_NAME" \
        "$CFG_BASENAME" "${VP_ARGS[@]}"
else
    $CONTAINER_PROGRAM run \
        $CONTAINER_PROGRAM_FLAGS \
        --rm \
        $INTERACTIVE_FLAGS \
        "$IMAGE_NAME"
fi