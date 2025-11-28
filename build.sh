#!/bin/bash

cd "$(dirname "$0")"

FW_URL="$1"
FW_VERSION="${2:-latest}"

set -e

if [[ -z "$FW_URL" ]]; then
    echo "usage: [FW_GIT_URL] [GIT_TAG_OR_COMMIT]"
    echo "Example: ./build.sh https://github.com/Next-Flip/Momentum-Firmware 6c6f7ac8"
    exit 1;
fi

# Handle "latest" keyword by querying GitHub API
if [[ "$FW_VERSION" == "latest" ]]; then
    repo="$(echo "$FW_URL" | sed -E 's,https?://[github.com/](https://github.com/)([^/]+/[^/]+),\1,')"
    echo "Fetching latest tag for $repo..."
    FW_VERSION="$(curl --silent "https://api.github.com/repos/$repo/releases/latest" | \
        grep '"tag_name":' | \
        sed -E 's/.*"([^"]+)".*/\1/')"

    if [[ -z "$FW_VERSION" || -z "$repo" ]]; then
        echo "Unable to get latest github release tag"
        exit 1
    fi
    echo "Resolved latest to: $FW_VERSION"
fi

if [[ -z "$RUNS_IN_DOCKER" ]]; then
    # is set in the Dockerfile
    # Using jobs 8 for local submodule update too, just in case
    git submodule update --init --recursive --jobs 8

    docker build -t flipper_hidtransfer_build:latest \
        --build-arg UID=$(id -u ${USER}) \
        --build-arg GID=$(id -g ${USER}) \
        - < Dockerfile

    docker run --rm  \
        -v "$(pwd):/build" \
        flipper_hidtransfer_build:latest \
        /build/build.sh "$FW_URL" "$FW_VERSION"
    exit 0;
fi

# --- EVERYTHING BELOW RUNS INSIDE DOCKER ---

rm -rf dist || true
mkdir dist || true

FW_DIR="firmware_${FW_VERSION}"

if [[ ! -d "$FW_DIR" ]]; then
    echo "Creating directory $FW_DIR..."
    mkdir "$FW_DIR"
    cd "$FW_DIR"

    echo "Cloning $FW_URL (blobless clone for speed)..."
    # --filter=blob:none speeds up clone by not downloading file contents until checkout
    git clone --filter=blob:none "$FW_URL" .

    echo "Checking out version/commit: $FW_VERSION"
    git checkout "$FW_VERSION"

    echo "Initializing submodules (recursive, 8 parallel jobs)..."
    # This is the speed optimization for large dependency trees
    git submodule update --init --recursive --jobs 8

    cd ..
fi

cd "$FW_DIR"
# pwd = /build/firmware_VERSION

echo "Linking FlipperApp..."
ln -sf ../../flipperApp applications_user/

# --- ROBUST PATCH BLOCK ---
echo "Applying compatibility patches to FlipperApp..."

# 1. Reset and Fix filelogger.h (The Header File)
LOG_H="applications_user/flipperApp/filelogger.h"
if [ -f "$LOG_H" ]; then
    echo "Patching filelogger.h..."
    # Clean previous patches to prevent duplicates
    grep -v "typedef.*FuriLog" "$LOG_H" | grep -v "#include <stdint.h>" > log_h_clean.tmp
    # Rebuild with correct order for C compiler
    echo "#include <stdint.h>" > "$LOG_H"
    echo "typedef void (*FuriLogPuts)(const char*);" >> "$LOG_H"
    echo "typedef uint32_t (*FuriLogTimestamp)(void);" >> "$LOG_H"
    cat log_h_clean.tmp >> "$LOG_H"
    rm log_h_clean.tmp
fi

# 2. Reset and Fix filelogger.c (The Implementation File)
LOG_C="applications_user/flipperApp/filelogger.c"
if [ -f "$LOG_C" ]; then
    echo "Patching filelogger.c..."
    # Clean previous patches
    grep -v "void furi_hal_console_puts" "$LOG_C" > log_c_clean.tmp
    # Re-add definition
    echo "void furi_hal_console_puts(const char*);" > "$LOG_C"
    cat log_c_clean.tmp >> "$LOG_C"
    rm log_c_clean.tmp
    # Comment out broken assignments
    sed -i 's/^.*furi_log.puts =/\/\/ furi_log.puts =/g' "$LOG_C"
    sed -i 's/^.*furi_log.timestamp =/\/\/ furi_log.timestamp =/g' "$LOG_C"
fi

# 3. Fix main.c (REMOVE THE DEAD FUNCTION)
MAIN_C="applications_user/flipperApp/main.c"
if [ -f "$MAIN_C" ]; then
    echo "Patching main.c..."
    # Check if the function is active (start of line + whitespace + function name)
    if grep -q "^[[:space:]]*furi_hal_console_enable" "$MAIN_C"; then
        echo "Found active furi_hal_console_enable, commenting it out..."
        # Use temp file strategy for robustness and preserve indentation
        # We use cat to overwrite the file to respect potential bind mounts/symlinks behavior
        sed 's/^\([[:space:]]*\)furi_hal_console_enable/\1\/\/ furi_hal_console_enable/' "$MAIN_C" > "${MAIN_C}.tmp"
        cat "${MAIN_C}.tmp" > "$MAIN_C"
        rm "${MAIN_C}.tmp"
    else
        echo "furi_hal_console_enable already commented out or missing."
    fi
fi
# --- END PATCH BLOCK ---

# Patch to remove Werror (treat warnings as errors) which often breaks builds on new environments
if [ -f "site_scons/cc.scons" ]; then
    sed -i 's/"-Werror",//' site_scons/cc.scons
fi

echo "Compiling fap_hidtransfer..."
# Clean build to avoid stale objects
./fbt -c fap_hidtransfer
# Build
./fbt fap_hidtransfer

mkdir -p ../dist/apps/Tools

# Robust file finding (Momentum structure might differ slightly from official)
if [ -f "build/f7-firmware-D/.extapps/hidtransfer.fap" ]; then
    cp build/f7-firmware-D/.extapps/hidtransfer.fap ../dist/apps/Tools
elif [ -f "dist/f7-D/apps/Tools/hidtransfer.fap" ]; then
    cp dist/f7-D/apps/Tools/hidtransfer.fap ../dist/apps/Tools
else
    # Fallback: Find the file wherever it was built
    echo "Searching for built .fap file..."
    find build -name "hidtransfer.fap" -exec cp {} ../dist/apps/Tools \;
fi

echo "Compiling Clients..."

cd ../full-client
# pwd = /build/full-client
mkdir -p ../dist/HIDTransfer
./compile.sh main2.go
cp dist/main2 ../dist/HIDTransfer/HIDFullClient
cp dist/main2.exe ../dist/HIDTransfer/HIDFullClient.exe

cd ../dist/HIDTransfer
# pwd = /build/dist/HIDTransfer
zip -9 HIDFullClient.exe.zip HIDFullClient.exe
zip -9 HIDFullClient.zip HIDFullClient

cd ../../minimal-client
# pwd = /build/minimal-client
make all

mkdir ../dist/badusb
python3 ../CreateBadUSBPayload.py -out ../dist/badusb/HIDMinimalClient.exe.txt -in build/windows/HIDMinimalClient.exe --format powershell
python3 ../CreateBadUSBPayload.py -out ../dist/badusb/HIDMinimalClient.txt -in build/linux/HIDMinimalClient --format bash

echo "Build process finished successfully."
