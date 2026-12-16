#!/usr/bin/env bash
# Build the LocalVQE echo-cancellation library from the pinned submodule at third_party/LocalVQE.
# Produces third_party/LocalVQE/ggml/build/liblocalvqe.dylib (arm64). Requires cmake.
# Metal and BLAS are off: the models stream on CPU, and Metal would compete with the canvas renderer
# for the GPU.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD

if [ ! -f third_party/LocalVQE/ggml/vendor/ggml/include/ggml.h ]; then
    echo "==> initialising submodules"
    git submodule update --init --recursive --depth 1
fi

echo "==> configuring"
cmake -S third_party/LocalVQE/ggml -B third_party/LocalVQE/ggml/build \
    -DCMAKE_BUILD_TYPE=Release \
    -DLOCALVQE_BUILD_SHARED=ON \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DGGML_METAL=OFF \
    -DGGML_BLAS=OFF

echo "==> building"
# Only the dylib: the `localvqe` CLI target exists only when libsndfile is
# installed (absent on the CI runner), and nothing in the app uses it.
cmake --build third_party/LocalVQE/ggml/build -j"$(sysctl -n hw.ncpu)" --target localvqe_shared

# The header Swift compiles against is a copy (see Sources/CLocalVQE/module.modulemap).
# Drift between it and the submodule's own header would be a silent ABI
# mismatch, so it is refreshed here and the change is visible in `git status`.
cp third_party/LocalVQE/ggml/localvqe_api.h Sources/CLocalVQE/include/localvqe_api.h

echo "==> built:"
ls -la third_party/LocalVQE/ggml/build/liblocalvqe.dylib
otool -L third_party/LocalVQE/ggml/build/liblocalvqe.dylib

# The weights: v1.4-AEC removes only the far end; v1.2 also suppresses noise and reverb. v1.3 is too
# slow on an 8 GB M1 (12-37 ms per 16 ms hop).
# Models/ is gitignored and copied into Canvas.app by bundle.sh.
mkdir -p Models
for MODEL in \
    localvqe-v1.4-aec-200K-f32.gguf \
    localvqe-v1.2-1.3M-f32.gguf
do
    TARGET="Models/$MODEL"
    if [ ! -f "$TARGET" ]; then
        echo "==> downloading $TARGET"
        curl -sSL -o "$TARGET" \
            "https://huggingface.co/LocalAI-io/LocalVQE/resolve/main/$MODEL"
    fi
    ls -la "$TARGET"
done
