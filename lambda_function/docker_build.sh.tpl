#!/bin/bash
# Every network step is bounded: a hung step must fail the script so OpenTofu taints
# docker_build and the next apply retries it. Killing the apply instead leaves state
# claiming a build that never pushed (AI-4727).
set -euo pipefail

# Retrieve GitHub token from SSM
GITHUB_TOKEN=$(timeout 2m aws ssm get-parameter --name "${github_token_path}" --with-decryption --query "Parameter.Value" --output text)

# Clone and checkout
CLONE_DIR=$(mktemp -d)
timeout 10m git clone "https://$${GITHUB_TOKEN}@${git_host}" "$${CLONE_DIR}"
cd "$${CLONE_DIR}"
git checkout "${git_commit_sha}"
# Fetch the Sumo extension into the Docker build context (the build dir), not the
# clone root, so a subdirectory build context (docker_build_dir set for monorepo
# lambdas) still contains the tarball for the Dockerfile's
# `ADD sumologic-extension-amd64.tar.gz*`. docker_build_dir defaults to "." (repo
# root) for single-repo lambdas, so their build context is unchanged.
timeout 5m wget --tries=3 --timeout=60 -P "$${CLONE_DIR}/${docker_build_dir}" https://github.com/SumoLogic/sumologic-lambda-extensions/releases/latest/download/sumologic-extension-amd64.tar.gz

# Authenticate to ECR for the image push below.
timeout 2m aws ecr get-login-password --region "${aws_region}" | \
  docker login --username AWS --password-stdin "${ecr_repo_url}"

# Optionally build a caller-specified base image locally first (multi-image builds).
# When base_image_dockerfile is set, the main Dockerfile can `FROM ${base_image_tag}`
# (a local tag, no registry). The module is agnostic to what the base contains.
if [ -n "${base_image_dockerfile}" ]; then
  timeout 30m docker build --platform linux/amd64 --provenance=false \
    -f "${base_image_dockerfile}" -t "${base_image_tag}" .
fi

# Build
timeout 30m docker build \
  --platform linux/amd64 \
  --provenance=false \
  -t "${ecr_repo_url}:${git_commit_sha}" \
  --build-arg "GITHUB_TOKEN=$${GITHUB_TOKEN}" \
  --build-arg "GITHUB_SHA=${git_commit_sha}" \
  ${extra_build_args} \
  "$${CLONE_DIR}/${docker_build_dir}"

# Tag latest
docker tag \
  "${ecr_repo_url}:${git_commit_sha}" \
  "${ecr_repo_url}:latest"

# Push (already authenticated to the registry before the build)
for tag in "${git_commit_sha}" latest; do
  for attempt in 1 2 3; do
    if timeout 15m docker push "${ecr_repo_url}:$${tag}"; then
      break
    fi
    if [ "$${attempt}" -eq 3 ]; then
      echo "docker push ${ecr_repo_url}:$${tag} failed after 3 attempts" >&2
      exit 1
    fi
    sleep 15
  done
done

# Fail unless the tag really landed, so a bad push taints docker_build.
timeout 2m aws ecr describe-images --region "${aws_region}" \
  --repository-name "${ecr_repo_name}" \
  --image-ids imageTag="${git_commit_sha}" > /dev/null

# Cleanup
rm -rf "$${CLONE_DIR}"
