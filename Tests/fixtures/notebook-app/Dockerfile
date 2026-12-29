# A Python application with its own environment and a GPU workload: llama-cpp-python built for Vulkan, served by
# its own OpenAI-compatible server. The environment is /opt/app; nothing of Jupyter is in it.
FROM ubuntu:26.04
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      python3 python3-venv python3-dev build-essential cmake ninja-build git ca-certificates \
      libvulkan-dev glslc spirv-headers mesa-vulkan-drivers vulkan-tools libgomp1 \
    && rm -rf /var/lib/apt/lists/*
RUN python3 -m venv /opt/app \
    && CMAKE_ARGS="-DGGML_VULKAN=on" /opt/app/bin/pip install --no-cache-dir "llama-cpp-python[server]==0.3.38"
ENV PATH=/opt/app/bin:$PATH
WORKDIR /srv/app
CMD ["sh", "-c", "exec python -m llama_cpp.server --model /models/$MODEL_FILE --n_gpu_layers -1 --n_ctx $CONTEXT_SIZE --host 0.0.0.0 --port 8080"]
