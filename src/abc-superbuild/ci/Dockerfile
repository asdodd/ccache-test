# Build image for abc-superbuild CI. Build it where you have internet access
# (or from your mirrored base image) and push it to the internal registry
# named in .gitlab-ci.yml (ABC_CI_IMAGE).
#
#   docker build -t registry.example.internal/abc/build:cuda12-gcc13 -f ci/Dockerfile .
#   docker push registry.example.internal/abc/build:cuda12-gcc13
#
# CUDA code only needs nvcc to *compile*, so the runners don't need GPUs.
FROM nvidia/cuda:12.4.1-devel-ubuntu22.04

ARG DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
      build-essential ccache cmake ninja-build git zstd ca-certificates curl unzip \
    && rm -rf /var/lib/apt/lists/*

# Ubuntu 22.04 ships CMake 3.22; the repos need >= 3.21, so the package is fine.
# AWS CLI v2 for the S3 artifact cache.
RUN curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" -o /tmp/awscli.zip \
    && unzip -q /tmp/awscli.zip -d /tmp && /tmp/aws/install && rm -rf /tmp/aws /tmp/awscli.zip

ENV PATH=/usr/local/cuda/bin:${PATH}
