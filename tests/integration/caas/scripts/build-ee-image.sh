#!/usr/bin/env bash
# Prepare the AWX execution image from a registry artifact or a source build.
set -euo pipefail

image=$1
root=$2
tool=${CONTAINER_TOOL:-podman}
build_args=(-t "$image" -f "$root/osac-aap/Containerfile" "$root")
started=$SECONDS
cache_result=disabled
registry_image=${CAAS_EE_REGISTRY_IMAGE:-ghcr.io/osac-project/osac-aap}
# The publisher builds from these same paths. Any additional COPY input must
# be included here before the publisher can build an image containing it.
artifact_inputs=(
    .containerignore .dockerignore .gitattributes
    osac-aap/Containerfile
    osac-aap/collections osac-aap/vendor
    osac-aap/execution-environment/ansible-builder-scripts
    osac-aap/execution-environment/bindep.txt
    osac-aap/execution-environment/requirements.txt
    osac-aap/execution-environment/requirements-hashed.txt
)

report() {
    printf '%s\n' "$1"
    if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
        printf '%s\n' "$1" >> "$GITHUB_STEP_SUMMARY"
    fi
}

artifact_key() {
    git -C "$root" ls-tree -z HEAD -- "${artifact_inputs[@]}" | sha256sum | cut -d ' ' -f 1
}

artifact_digest() {
    docker buildx imagetools inspect --format '{{json .Manifest}}' "$1" | jq -er '.digest | strings'
}

if [[ "$image" == --publish ]]; then
    key=$(artifact_key)
    ref="$registry_image:ci-ee-amd64-$key"
    if [[ "${CAAS_EE_REFRESH:-}" != true ]] && artifact_digest "$ref" >/dev/null 2>&1; then
        report "AWX execution image already published at $ref"
        exit 0
    fi

    git -C "$root" archive HEAD -- "${artifact_inputs[@]}" |
        docker build --platform linux/amd64 --label "io.osac.caas.ee-inputs=$key" \
            --label "org.opencontainers.image.source=${GITHUB_SERVER_URL}/${GITHUB_REPOSITORY}" \
            -t "$ref" -f osac-aap/Containerfile -
    report "AWX execution image publisher build: $((SECONDS - started)) s"
    started=$SECONDS
    docker push "$ref"
    digest=$(artifact_digest "$ref")
    report "AWX execution image upload: $((SECONDS - started)) s ($registry_image@$digest)"
    exit 0
fi

if [[ "$tool" == docker && "${CAAS_EE_USE_ARTIFACT:-}" == true ]] && key=$(artifact_key); then
    if digest=$(artifact_digest "$registry_image:ci-ee-amd64-$key" 2>/dev/null) &&
        [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] &&
        docker pull --platform linux/amd64 "$registry_image@$digest" &&
        label=$(docker image inspect --format '{{index .Config.Labels "io.osac.caas.ee-inputs"}}' "$registry_image@$digest") &&
        [[ "$label" == "$key" ]]; then
        docker tag "$registry_image@$digest" "$image"
        report "AWX execution image pull: $((SECONDS - started)) s ($registry_image@$digest)"
        exit 0
    fi
    report "AWX execution image artifact unavailable for these inputs ($((SECONDS - started)) s), building from source"
    started=$SECONDS
fi

# The default Docker driver can export the GitHub cache with the containerd image store.
# Keep using that driver so this build can use the preloaded UBI base.
if [[ "$tool" == docker && "${EE_BUILD_CACHE:-}" == true && -n "${ACTIONS_RESULTS_URL:-}" && -n "${ACTIONS_RUNTIME_TOKEN:-}" ]] &&
    docker info --format '{{json .DriverStatus}}' | grep -F 'io.containerd.snapshotter.v1' >/dev/null; then
    scope=caas-ee-v1
    cache_args=(--cache-from "type=gha,scope=$scope,timeout=2m")
    if [[ "${EE_BUILD_CACHE_WRITE:-}" == true ]]; then
        cache_args+=(--cache-to "type=gha,scope=$scope,mode=max,timeout=3m,ignore-error=true")
    fi

    build_log=$(mktemp)
    trap 'rm -f -- "$build_log"' EXIT
    docker buildx build --progress=plain "${cache_args[@]}" "${build_args[@]}" 2>&1 | tee "$build_log"
    # The final hash-checked install is the package layer we want to reuse.
    cache_result=$(awk '
        /\[final .*\] RUN .*--force-reinstall -r requirements-hashed.txt/ { install_step = $1 }
        $2 == "CACHED" { cached[$1] = 1 }
        END { print install_step == "" ? "unknown" : (cached[install_step] ? "hit" : "miss") }
    ' "$build_log")
else
    "$tool" build "${build_args[@]}"
fi

report "AWX execution image build: $((SECONDS - started)) s (final Python package layer cache: $cache_result)"
