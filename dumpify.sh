#!/usr/bin/env bash
set -uo pipefail

LOGI() { echo -e "[\033[32mINFO\033[0m]: ${1}"; }
LOGW() { echo -e "[\033[33mWARNING\033[0m]: ${1}"; }
LOGE() { echo -e "[\033[31mERROR\033[0m]: ${1}" >&2; }
LOGF() { echo -e "[\033[41mFATAL\033[0m]: ${1}" >&2; exit 1; }

has() { command -v "$1" >/dev/null 2>&1; }
need() { has "$1" || LOGF "Missing required command: $1"; }

[[ $# -eq 0 ]] && LOGF "No input provided. Usage: dumpify.sh <url|file|dir> [token]"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
WORK_ROOT="${SCRIPT_DIR}/working"
mkdir -p "$WORK_ROOT" "${SCRIPT_DIR}/external"

# GitHub token (arg > .githubtoken > env)
GIT_OAUTH_TOKEN=""
if [[ -n "${2:-}" ]]; then
    GIT_OAUTH_TOKEN="$2"
elif [[ -f "${SCRIPT_DIR}/.githubtoken" ]]; then
    GIT_OAUTH_TOKEN="$(< "${SCRIPT_DIR}/.githubtoken")"
elif [[ -n "${GITHUB_TOKEN:-}" ]]; then
    GIT_OAUTH_TOKEN="$GITHUB_TOKEN"
else
    LOGW "GitHub token not found. Dumping locally only."
fi
GIT_OAUTH_TOKEN="${GIT_OAUTH_TOKEN//$'\r'/}"
GIT_OAUTH_TOKEN="${GIT_OAUTH_TOKEN//$'\n'/}"

# deps used in this script (best effort checks)
for cmd in curl git find sort sed grep awk strings file; do
    need "$cmd"
done
# rg preferred; grep fallback exists
has rg || LOGW "rg not found; using grep fallback (slower)" 
# extract/compress tools may be needed depending on input
has aria2c || has wget || LOGF "Need aria2c or wget"
has 7z || has 7zz || LOGW "7z/7zz not found; some extractions may fail"
has zstd || has zstdmt || LOGW "zstd not found; large-file compression will be skipped"

SEVEN_ZIP=""
if has 7z; then SEVEN_ZIP="7z"; elif has 7zz; then SEVEN_ZIP="7zz"; fi

DETOX_CMD=""
if has detox; then
    DETOX_CMD="detox"
elif has inline-detox; then
    DETOX_CMD="inline-detox"
else
    DETOX_CMD=""
fi

safe_name() {
    local name="$1"
    name="$(printf '%s' "$name" | sed 's/%[0-9A-Fa-f][0-9A-Fa-f]/_/g')"
    if [[ -n "$DETOX_CMD" ]]; then
        printf '%s' "$name" | "$DETOX_CMD"
    else
        # fallback sanitizer
        printf '%s' "$name" | tr -cs 'A-Za-z0-9._-' '_' | sed 's/^_//;s/_$//'
    fi
}

# Input: URL or local path
INPUT=""
if printf '%s' "$1" | grep -Eq '^(https?|ftp)://'; then
    URL="$1"
    case "$URL" in
        *"d.miui.com"*)
            if ! printf '%s' "$URL" | rg -q 'cdnorg|bkt-sgp-miui-ota-update-alisgp'; then
                URL_ORIGINAL=$(printf '%s' "$URL" | sed -E 's|(https://[^/]+).*|\1|')
                FILE_PATH=$(printf '%s' "${URL#*d.miui.com/}" | sed 's/?.*//')
                MIRRORS=(
                    "https://cdnorg.d.miui.com"
                    "https://bkt-sgp-miui-ota-update-alisgp.oss-ap-southeast-1.aliyuncs.com"
                    "https://bn.d.miui.com"
                    "$URL_ORIGINAL"
                )
                for base in "${MIRRORS[@]}"; do
                    cand="${base}/${FILE_PATH}"
                    code=$(curl -sS -I -o /dev/null -w '%{http_code}' --max-time 15 "$cand" || echo 000)
                    if [[ "$code" == "404" || "$code" == "000" ]]; then
                        LOGW "${base} unavailable ($code), trying next..."
                    else
                        URL="$cand"
                        LOGI "Using mirror: $base"
                        break
                    fi
                done
            fi
            ;;
        *"pixeldrain.com/u/"*)
            LOGI "Using pixeldrain direct mirror."
            URL="https://pd.cybar.xyz/${URL##*/}"
            ;;
        *"pixeldrain.com/d/"*)
            LOGI "Using pixeldrain API link."
            URL="https://pixeldrain.com/api/filesystem/${URL##*/}"
            ;;
    esac

    FILENAME="$(basename "$URL")"
    SAFE_FILENAME="$(safe_name "$FILENAME")"
    [[ -n "$SAFE_FILENAME" ]] || SAFE_FILENAME="downloaded_firmware"
    DEST_PATH="${WORK_ROOT}/${SAFE_FILENAME}"

    LOGI "Downloading: $URL"
    downloaded=0
    if has aria2c; then
        if aria2c -q -s16 -x16 --check-certificate=false -d "$WORK_ROOT" -o "$SAFE_FILENAME" "$URL"; then
            downloaded=1
        else
            rm -f "$DEST_PATH"
        fi
    fi
    if [[ "$downloaded" -ne 1 ]]; then
        has wget || LOGF "Download failed and wget not available."
        wget -q --no-check-certificate -O "$DEST_PATH" "$URL" || LOGF "Failed to download file."
    fi
    INPUT="$DEST_PATH"
else
    [[ -e "$1" ]] || LOGF "Input not found: $1"
    INPUT="$1"
fi

ORG="${GITHUB_REPOSITORY_OWNER:-}"
EXTENSION="${INPUT##*.}"
UNZIP_DIR="$(safe_name "$(basename "${INPUT%.$EXTENSION}")")"
[[ -n "$UNZIP_DIR" ]] || UNZIP_DIR="dump"
WORKING="${WORK_ROOT}/${UNZIP_DIR}_"
rm -rf "$WORKING"

if [[ -d "$INPUT" ]]; then
    LOGI "Directory detected. Copying..."
    cp -a "$INPUT" "$WORKING"
fi

# clone/update extractor
if [[ -d "${SCRIPT_DIR}/external/Firmware_extractor/.git" ]]; then
    git -C "${SCRIPT_DIR}/external/Firmware_extractor" pull --recurse-submodules --ff-only || LOGW "Firmware_extractor update failed; using existing copy."
else
    LOGI "Cloning Firmware_extractor..."
    git clone -q --recurse-submodules https://github.com/AndroidDumps/Firmware_extractor "${SCRIPT_DIR}/external/Firmware_extractor" || LOGF "Failed to clone Firmware_extractor."
fi

if [[ ! -d "$INPUT" ]]; then
    bash "${SCRIPT_DIR}/external/Firmware_extractor/extractor.sh" "$INPUT" "$WORKING" || LOGF "Extraction failed."
else
    # directory mode: extractor not needed, files already copied
    :
fi

# extract-ikconfig
if [[ ! -f "${SCRIPT_DIR}/external/extract-ikconfig" ]]; then
    curl -fsSL -o "${SCRIPT_DIR}/external/extract-ikconfig" https://raw.githubusercontent.com/torvalds/linux/master/scripts/extract-ikconfig || LOGW "Failed to download extract-ikconfig"
    chmod +x "${SCRIPT_DIR}/external/extract-ikconfig" 2>/dev/null || true
fi

# ensure uvx in PATH for this session
for p in "$HOME/.local/bin" "$HOME/.cargo/bin"; do
    [[ -d "$p" ]] && export PATH="$p:$PATH"
done
VMLINUX_TO_ELF=(uvx -q --from git+https://github.com/marin-m/vmlinux-to-elf@master vmlinux-to-elf)
VMLINUX_KALLSYMS=(uvx -q --from git+https://github.com/marin-m/vmlinux-to-elf@master kallsyms-finder)
EXTRACT_DTB=(uvx -q extract-dtb)
UNPACKBOOTIMG="${SCRIPT_DIR}/external/Firmware_extractor/tools/unpackbootimg"
EXTRACT_IKCONFIG="${SCRIPT_DIR}/external/extract-ikconfig"
FSCK_EROFS="${SCRIPT_DIR}/external/Firmware_extractor/tools/fsck.erofs"

cd "$WORKING" || LOGF "Working dir missing: $WORKING"

PARTITIONS=(system systemex system_ext system_other vendor cust odm odm_ext oem factory \
    product modem xrom oppo_product opproduct reserve india my_preload my_odm my_stock \
    my_operator my_country my_product my_company my_engineering my_heytap my_custom my_manifest my_carrier my_region \
    my_bigball my_version special_preload vendor_dlkm odm_dlkm system_dlkm mi_ext radio \
    product_h preas preavs preload)

LOGI "Extracting partitions..."
for partition in "${PARTITIONS[@]}"; do
    [[ -f "${partition}.img" ]] || continue
    extracted=0
    if [[ -x "$FSCK_EROFS" ]]; then
        if "$FSCK_EROFS" --extract="${partition}" "${partition}.img" >/dev/null 2>&1; then
            extracted=1
        fi
    fi
    if [[ "$extracted" -ne 1 && -n "$SEVEN_ZIP" ]]; then
        if "$SEVEN_ZIP" x -snld "${partition}.img" -y -o"${partition}/" >/dev/null 2>&1; then
            extracted=1
        else
            LOGE "Failed to extract ${partition}.img"
        fi
    fi
    if [[ "$extracted" -eq 1 ]]; then
        rm -f "${partition}.img"
    else
        if [[ "$partition" == "system" ]]; then
            LOGF "Failed to extract crucial partition: system"
        fi
        LOGW "Keeping ${partition}.img (extraction failed)"
    fi
done

# fsg.mbn
if [[ -f "fsg.mbn" ]]; then
    LOGI "Extracting fsg.mbn..."
    mkdir -p radio/fsg
    if [[ -n "$SEVEN_ZIP" ]] && "$SEVEN_ZIP" x -snld "fsg.mbn" -o"radio/fsg" >/dev/null 2>&1; then
        rm -f fsg.mbn
    else
        LOGE "Failed to extract fsg.mbn"
    fi
fi

for image in boot vendor_boot vendor_kernel_boot; do
    [[ -f "${image}.img" ]] || continue
    mkdir -p "${image}/dtb" "${image}/dts"
    LOGI "Extracting ${image}.img..."
    if [[ -x "$UNPACKBOOTIMG" ]]; then
        "$UNPACKBOOTIMG" -i "${image}.img" -o "${image}/" >/dev/null 2>&1 || LOGE "unpackbootimg failed for ${image}"
    else
        LOGW "unpackbootimg not found"
    fi

    # ramdisk (best effort)
    ramdisk=$(find "${image}" -maxdepth 1 -type f -name "${image}.img-*ramdisk*" | head -n 1 || true)
    if [[ -n "$ramdisk" ]]; then
        mkdir -p "${image}/ramdisk"
        if has unlz4 && unlz4 -q "$ramdisk" "${image}/ramdisk.lz4" >/dev/null 2>&1; then
            "$SEVEN_ZIP" x -snld "${image}/ramdisk.lz4" -o"${image}/ramdisk" >/dev/null 2>&1 || true
            rm -f "${image}/ramdisk.lz4"
        elif [[ -n "$SEVEN_ZIP" ]]; then
            "$SEVEN_ZIP" x -snld "$ramdisk" -o"${image}/ramdisk" >/dev/null 2>&1 || true
        fi
        rm -f "$ramdisk"
    fi

    if has uvx; then
        LOGI "Extracting dtb from ${image}..."
        "${EXTRACT_DTB[@]}" "${image}.img" -o "${image}/dtb" >/dev/null 2>&1 || LOGW "dtb extract failed for ${image}"
    fi
    rm -rf "${image}/dtb/00_kernel"
    if has dtc && [[ -d "${image}/dtb" ]]; then
        while IFS= read -r -d '' dtb; do
            dtc -q -I dtb -O dts "$dtb" > "${image}/dts/$(basename "${dtb%.dtb}").dts" 2>/dev/null || LOGW "dtc failed: $dtb"
        done < <(find "${image}/dtb" -type f -name '*.dtb' -print0)
    fi
    [[ -d "${image}/dtb" ]] && [[ -z "$(ls -A "${image}/dtb" 2>/dev/null)" ]] && rm -rf "${image}/dtb" "${image}/dts"
done

if [[ -f boot.img ]]; then
    if [[ -x "$EXTRACT_IKCONFIG" ]]; then
        LOGI "Extracting ikconfig..."
        "$EXTRACT_IKCONFIG" boot.img > ikconfig 2>/dev/null || LOGW "ikconfig extraction failed"
    fi
    if has uvx; then
        LOGI "Generating boot.img-kallsyms..."
        mkdir -p boot
        "${VMLINUX_KALLSYMS[@]}" boot.img > boot/boot.img-kallsyms 2>/dev/null || LOGW "kallsyms generation failed"
        LOGI "Generating boot.img-elf..."
        "${VMLINUX_TO_ELF[@]}" boot.img boot/boot.img-elf >/dev/null 2>&1 || LOGW "ELF generation failed"
    fi
fi

if [[ -f dtbo.img ]]; then
    mkdir -p dtbo/dts
    if has uvx; then
        LOGI "Extracting dtbo dtb..."
        "${EXTRACT_DTB[@]}" dtbo.img -o dtbo/ >/dev/null 2>&1 || LOGW "dtbo dtb extract failed"
    fi
    rm -rf dtbo/00_kernel
    if has dtc; then
        while IFS= read -r -d '' dtb; do
            dtc -q -I dtb -O dts "$dtb" > "dtbo/dts/$(basename "${dtb%.dtb}").dts" 2>/dev/null || LOGW "dtc failed: $dtb"
        done < <(find dtbo -maxdepth 1 -type f -name '*.dtb' -print0)
    fi
fi

# board-info
LOGI "Generating board-info.txt..."
if [[ -f vendor/build.prop ]]; then
    strings ./vendor/build.prop | grep "ro.vendor.build.date.utc" | sed "s|ro.vendor.build.date.utc|require version-vendor|g" >> ./board-info.txt || true
fi
if [[ -d modem ]] && find . -maxdepth 2 -type f -name 'tz*' | grep -q .; then
    find ./modem -type f -exec strings {} \; | rg "QC_IMAGE_VERSION_STRING=MPSS." | sed "s|QC_IMAGE_VERSION_STRING=MPSS.||g" | cut -c 4- | sed -e 's/^/require version-baseband=/' >> board-info.txt || true
    find . -maxdepth 2 -type f -name 'tz*' -exec strings {} \; | rg "QC_IMAGE_VERSION_STRING" | sed "s|QC_IMAGE_VERSION_STRING|require version-trustzone|g" >> board-info.txt || true
fi
[[ -f board-info.txt ]] && sort -u -o board-info.txt board-info.txt

LOGI "Generating all_files.txt..."
find . -type f ! -name all_files.txt -printf '%P\n' | sort | grep -v ".git/" > ./all_files.txt

prop() { # prop name [paths/globs...]
    local name="$1"; shift
    local pattern f v=""
    if has rg; then
        for pattern in "$@"; do
            v=$(rg -m1 -INoP --no-messages --glob "$pattern" "(?<=^${name}=).*" . 2>/dev/null | head -n 1 || true)
            [[ -n "$v" ]] && { printf '%s\n' "$v"; return 0; }
        done
        v=$(rg -m1 -INoP --no-messages --glob '**/build*.prop' --glob '**/default.prop' "(?<=^${name}=).*" . 2>/dev/null | head -n 1 || true)
        [[ -n "$v" ]] && { printf '%s\n' "$v"; return 0; }
        return 1
    fi
    # grep fallback
    for pattern in "$@"; do
        while IFS= read -r f; do
            [[ -f "$f" ]] || continue
            v=$(grep -m1 -E "^${name}=" "$f" 2>/dev/null | sed 's/^[^=]*=//' | head -n 1 || true)
            [[ -n "$v" ]] && { printf '%s\n' "$v"; return 0; }
        done < <(compgen -G "$pattern" 2>/dev/null || true)
    done
    while IFS= read -r -d '' f; do
        v=$(grep -m1 -E "^${name}=" "$f" 2>/dev/null | sed 's/^[^=]*=//' | head -n 1 || true)
        [[ -n "$v" ]] && { printf '%s\n' "$v"; return 0; }
    done < <(find . -type f \( -name 'build*.prop' -o -name 'default.prop' \) -print0 2>/dev/null)
    return 1
}

# props (broad globs so it works across vendor layouts)
flavor=$(prop ro.build.flavor 'vendor/build*.prop' 'system/build*.prop' 'system/system/build*.prop' 'product/build*.prop' || true)
[[ -z ${flavor:-} ]] && flavor=$(prop ro.vendor.build.flavor 'vendor/build*.prop' || true)
[[ -z ${flavor:-} ]] && flavor=$(prop ro.system.build.flavor 'system/build*.prop' 'system/system/build*.prop' || true)
[[ -z ${flavor:-} ]] && flavor=$(prop ro.build.type 'system/build*.prop' 'system/system/build*.prop' || true)

release=$(prop ro.build.version.release 'my_manifest/build*.prop' 'vendor/build*.prop' 'system/build*.prop' 'system/system/build*.prop' || true)
[[ -z ${release:-} ]] && release=$(prop ro.vendor.build.version.release 'vendor/build*.prop' || true)
[[ -z ${release:-} ]] && release=$(prop ro.system.build.version.release 'system/build*.prop' 'system/system/build*.prop' || true)

id=$(prop ro.build.id 'my_manifest/build*.prop' 'system/system/build_default.prop' 'vendor/build*.prop' 'system/build*.prop' 'system/system/build*.prop' || true)
[[ -z ${id:-} ]] && id=$(prop ro.vendor.build.id 'vendor/build*.prop' || true)
[[ -z ${id:-} ]] && id=$(prop ro.system.build.id 'system/build*.prop' 'system/system/build*.prop' || true)

incremental=$(prop ro.build.version.incremental 'my_manifest/build*.prop' 'system/system/build_default.prop' 'vendor/build*.prop' 'system/build*.prop' 'system/system/build*.prop' 'my_product/build*.prop' || true)
[[ -z ${incremental:-} ]] && incremental=$(prop ro.vendor.build.version.incremental 'vendor/build*.prop' 'my_manifest/build*.prop' || true)
[[ -z ${incremental:-} ]] && incremental=$(prop ro.system.build.version.incremental 'system/build*.prop' 'system/system/build*.prop' 'my_product/build*.prop' || true)

tags=$(prop ro.build.tags 'vendor/build*.prop' 'system/build*.prop' 'system/system/build*.prop' || true)
[[ -z ${tags:-} ]] && tags=$(prop ro.vendor.build.tags 'vendor/build*.prop' || true)
[[ -z ${tags:-} ]] && tags=$(prop ro.system.build.tags 'system/build*.prop' 'system/system/build*.prop' || true)

platform=$(prop ro.board.platform 'vendor/build*.prop' 'system/build*.prop' 'system/system/build*.prop' || true)
[[ -z ${platform:-} ]] && platform=$(prop ro.vendor.board.platform 'vendor/build*.prop' || true)
[[ -z ${platform:-} ]] && platform=$(prop ro.system.board.platform 'system/build*.prop' 'system/system/build*.prop' || true)

manufacturer=$(prop ro.product.manufacturer 'odm/etc/build*.prop' 'odm/etc/fingerprint/build.default.prop' 'my_product/build*.prop' 'my_manifest/build*.prop' 'system/system/build_default.prop' 'vendor/build*.prop' 'system/build*.prop' 'system/system/build*.prop' || true)
[[ -z ${manufacturer:-} ]] && manufacturer=$(prop ro.product.vendor.manufacturer 'vendor/build*.prop' 'my_manifest/build*.prop' || true)
[[ -z ${manufacturer:-} ]] && manufacturer=$(prop ro.product.system.manufacturer 'system/build*.prop' 'system/system/build*.prop' || true)
[[ -z ${manufacturer:-} ]] && manufacturer=$(prop ro.product.odm.manufacturer 'odm/etc/build*.prop' 'vendor/odm/etc/build*.prop' || true)
[[ -z ${manufacturer:-} ]] && manufacturer=$(prop ro.product.brand.sub 'my_product/build*.prop' || true)
manufacturer=$(printf '%s' "${manufacturer:-}" | head -n 1)

fingerprint=$(prop ro.vendor.build.fingerprint 'vendor/build*.prop' 'odm/etc/fingerprint/build.default.prop' 'my_manifest/build*.prop' || true)
[[ -z ${fingerprint:-} ]] && fingerprint=$(prop ro.build.fingerprint 'system/build*.prop' 'system/system/build*.prop' 'product/build*.prop' 'my_product/build*.prop' || true)
[[ -z ${fingerprint:-} ]] && fingerprint=$(prop ro.system.build.fingerprint 'system/build*.prop' 'system/system/build*.prop' 'my_product/build*.prop' || true)
[[ -z ${fingerprint:-} ]] && fingerprint=$(prop ro.product.build.fingerprint 'product/build*.prop' || true)
fingerprint=$(printf '%s' "${fingerprint:-}" | head -n 1)

codename=$(prop ro.product.device 'odm/etc/build*.prop' 'odm/etc/fingerprint/build.default.prop' 'vendor/build*.prop' 'system/build*.prop' 'system/system/build*.prop' 'my_product/build*.prop' 'product/build*.prop' || true)
[[ -z ${codename:-} ]] && codename=$(prop ro.product.vendor.device 'vendor/build*.prop' 'my_manifest/build*.prop' || true)
[[ -z ${codename:-} ]] && codename=$(prop ro.vendor.product.device 'vendor/build*.prop' 'odm/build*.prop' || true)
[[ -z ${codename:-} ]] && codename=$(prop ro.product.system.device 'system/build*.prop' 'system/system/build*.prop' 'my_product/build*.prop' || true)
[[ -z ${codename:-} ]] && codename=$(prop ro.build.product 'vendor/build*.prop' 'system/build*.prop' 'system/system/build*.prop' || true)
if [[ -z ${codename:-} && -n ${fingerprint:-} ]]; then
    codename=$(printf '%s' "$fingerprint" | cut -d / -f3 | cut -d : -f1)
fi
codename=$(printf '%s' "${codename:-}" | head -n 1)

brand=$(prop ro.product.brand 'my_product/build*.prop' 'vendor/build*.prop' 'system/build*.prop' 'system/system/build*.prop' 'odm/etc/build*.prop' || true)
[[ -z ${brand:-} ]] && brand=$(prop ro.product.vendor.brand 'vendor/build*.prop' || true)
[[ -z ${brand:-} ]] && brand=$(prop ro.product.system.brand 'system/build*.prop' 'system/system/build*.prop' || true)
[[ -z ${brand:-} && -n ${fingerprint:-} ]] && brand=$(printf '%s' "$fingerprint" | cut -d / -f1)
[[ -z ${brand:-} ]] && brand="${manufacturer:-unknown}"
brand=$(printf '%s' "${brand}" | head -n 1)

description=$(prop ro.build.description 'system/build*.prop' 'system/system/build*.prop' 'vendor/build*.prop' 'product/build*.prop' 'my_product/build*.prop' || true)
[[ -z ${description:-} ]] && description="${flavor:-} ${release:-} ${id:-} ${incremental:-} ${tags:-}"
description=$(printf '%s' "${description}" | xargs)

is_ab=$(prop ro.build.ab_update system/build.prop system/system/build.prop vendor/build.prop || true)
[[ -z ${is_ab:-} ]] && is_ab="false"

# sanitize for git ref / names
sanitize_ref() {
    printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9._-]/-/g; s/--*/-/g; s/^-//; s/-$//' | cut -c 1-120
}

# fallback values from input name so branch is never generic "dump"
_input_base=$(basename "${INPUT:-firmware}")
_input_base="${_input_base%.*}"
_fallback_name=$(sanitize_ref "$_input_base")
[[ -z ${codename:-} ]] && codename="$_fallback_name"
[[ -z ${description:-} || "${description// }" == "" ]] && description="${codename:-$_input_base}"
description=$(printf '%s' "${description}" | xargs)

branch=$(sanitize_ref "${description:-$_input_base}")
if [[ -z "$branch" || "$branch" == "dump" || "$branch" == "unknown" ]]; then
    branch="dump-${_fallback_name}-$(date +%Y%m%d-%H%M%S)"
fi
platform=$(sanitize_ref "${platform:-unknown}")
top_codename=$(sanitize_ref "${codename:-unknown}")
manufacturer=$(sanitize_ref "${manufacturer:-unknown}")
[[ -n "$top_codename" ]] && : # keep for compatibility/clarity

# sanity: fail if extraction looks empty
_has_part=0
for _d in system system/system vendor product odm system_ext my_product my_bigball; do
    [[ -d "$_d" ]] && _has_part=1 && break
done
_prop_count=$(find . -type f \( -name 'build*.prop' -o -name 'default.prop' \) 2>/dev/null | wc -l | tr -d ' ')
_file_count=$(wc -l < ./all_files.txt 2>/dev/null | tr -d ' ')
if [[ "$_has_part" -eq 0 && "${_prop_count:-0}" -eq 0 && "${_file_count:-0}" -lt 20 ]]; then
    LOGF "Extraction looks empty (no partitions/props found). Check input URL/firmware."
fi
if [[ "$_has_part" -eq 0 ]]; then
    LOGW "No standard partition dirs found; dump may be incomplete."
fi

if [[ -s skipped_files.txt ]]; then
    :
fi

README_CONTENT="# ${description:-Dump}
- manufacturer: ${manufacturer}
- platform: ${platform}
- codename: ${codename:-unknown}
- flavor: ${flavor:-}
- release: ${release:-}
- id: ${id:-}
- incremental: ${incremental:-}
- tags: ${tags:-}
- fingerprint: ${fingerprint:-}
- is_ab: ${is_ab}
- brand: ${brand}
- branch: ${branch}
"

printf '%s\n' "$README_CONTENT" > README.md
cat README.md

printf 'Brand: %s | Codename: %s | Version: %s\nFingerprint: %s\nBranch: %s\n---\n' \
  "${manufacturer}" "${codename:-unknown}" "${release:-}" "${fingerprint:-}" "${branch}" > fingerprint_entry.txt

if [[ -n "$GIT_OAUTH_TOKEN" ]]; then
    need git
    REPO_NAME=$(basename "${GITHUB_REPOSITORY:-Dumpify}")
    [[ -n "$ORG" ]] || LOGF "GITHUB_REPOSITORY_OWNER missing (needed for push)."
    rm -f .git/index.lock
    git init -q
    git checkout -q -B "$branch"
    git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
    git config user.name "github-actions[bot]"
    git remote remove origin 2>/dev/null || true
    # use auth header via extraheader to avoid token in remote URL
    git remote add origin "https://github.com/${ORG}/${REPO_NAME}.git"
    git config http.https://github.com/.extraheader "AUTHORIZATION: basic $(printf 'x-access-token:%s' "$GIT_OAUTH_TOKEN" | base64 | tr -d '\n')"

    # check remote branch exists
    REMOTE_BRANCH_EXISTS=0
    if [[ "$branch" != dump-* ]]; then
        if git ls-remote --exit-code --heads origin "$branch" >/dev/null 2>&1; then
            REMOTE_BRANCH_EXISTS=1
            if [[ "${FORCE:-0}" == "1" ]]; then
                LOGW "Same build branch exists: $branch (force enabled, will update)."
            else
                LOGI "Same build already dumped: $branch"
                echo "DUMP_BRANCH=${branch}"
                echo "DUMP_URL=https://github.com/${ORG}/${REPO_NAME}/tree/${branch}"
                LOGI "Skipped (same build). Set FORCE=1 to re-dump."
                exit 0
            fi
        fi
    else
        LOGW "Generic dump branch name; skipping same-build auto-skip check."
    fi

    # ignore/compress oversized or sensitive files
    find . -type f \( -size +97M -o -name '*sensetime*' -o -name '*.lic' \) -printf '%P\n' > .gitignore || true
    # compress large files (keep original on failure)
    if has zstd || has zstdmt; then
        while IFS= read -r f; do
            [[ -f "$f" ]] || continue
            out="${f}.zst"
            if has zstd && zstd --ultra -22 --long -T0 -f "$f" -o "$out" >/dev/null 2>&1; then
                :
            elif has zstdmt && zstdmt --ultra -22 --long -f "$f" -o "$out" >/dev/null 2>&1; then
                :
            else
                rm -f "$out"
                echo "${f#./}" >> skipped_files.txt
                continue
            fi
            if [[ $(stat -c%s "$out") -le $((99*1024*1024)) ]]; then
                rm -f "$f"
                echo "${out#./}" >> compressed_files.txt
            else
                rm -f "$out"
                echo "${f#./}" >> skipped_files.txt
            fi
        done < <(find . -type f -size +97M -not -name '*.zst' -print)
        # remove compressed files from ignore list
        if [[ -f compressed_files.txt ]]; then
            tmp_ignore=$(mktemp)
            grep -vxFf compressed_files.txt .gitignore > "$tmp_ignore" 2>/dev/null || true
            mv "$tmp_ignore" .gitignore
        fi
    else
        find . -type f -size +97M -printf '%P\n' >> skipped_files.txt || true
    fi
    # always ignore local token
    printf '\n.githubtoken\n' >> .gitignore

    if [[ -s skipped_files.txt ]]; then
        sort -u -o skipped_files.txt skipped_files.txt
    else
        rm -f skipped_files.txt
    fi

    # rebuild README with skipped files section if any
    if [[ -s skipped_files.txt ]]; then
        {
            printf '%s\n' "$README_CONTENT"
            echo "## Skipped Files"
            echo "These files were not pushed:"
            echo '```'
            while IFS= read -r f; do [[ -f "$f" ]] && du -h "$f" | awk -v p="$f" '{print $1"  "p}'; done < skipped_files.txt
            echo '```'
        } > README.md
    fi

    # extract script if compressed files exist
    if [[ -s compressed_files.txt ]]; then
        cat > extract_files.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
while IFS= read -r file; do
  [ -f "$file" ] || continue
  zstd -d --rm "$file"
done < compressed_files.txt
EOF
        chmod +x extract_files.sh
    fi

    # stage extras first (all except big partition dirs), then push partitions in chunks
    git add -A
    if git rev-parse --verify HEAD >/dev/null 2>&1; then
        git reset -q HEAD -- system/ system_ext/ vendor/ product/ odm/ my_*/ 2>/dev/null || true
    else
        git rm --cached -r -q --ignore-unmatch system system_ext vendor product odm my_* 2>/dev/null || true
    fi
    if ! git diff --cached --quiet; then
        git commit -q -m "dump: extras for ${description:-dump}" || LOGF "Commit failed (extras)"
        git push -u origin "$branch" || LOGF "Push failed (extras)"
    fi

    commit_and_push() {
        local msg="$1"; shift
        local paths=()
        local p
        for p in "$@"; do [[ -e "$p" ]] && paths+=("$p"); done
        [[ ${#paths[@]} -gt 0 ]] || return 0
        git add -- "${paths[@]}" 2>/dev/null || true
        if git diff --cached --quiet; then return 0; fi
        git commit -q -m "$msg" || return 1
        git push -u origin "$branch" || return 1
    }

    commit_and_push "dump: system app for ${description:-dump}" system/system/app system/app || LOGF "Failed to push system app"
    commit_and_push "dump: system priv-app for ${description:-dump}" system/system/priv-app system/priv-app || LOGF "Failed to push system priv-app"
    commit_and_push "dump: system vendor for ${description:-dump}" system/vendor || LOGF "Failed to push system/vendor"
    commit_and_push "dump: system for ${description:-dump}" system || LOGF "Failed to push system"
    commit_and_push "dump: system_ext app for ${description:-dump}" system_ext/app || LOGF "Failed to push system_ext app"
    commit_and_push "dump: system_ext priv-app for ${description:-dump}" system_ext/priv-app || LOGF "Failed to push system_ext priv-app"
    commit_and_push "dump: system_ext for ${description:-dump}" system_ext || LOGF "Failed to push system_ext"
    commit_and_push "dump: product app for ${description:-dump}" product/app || LOGF "Failed to push product app"
    commit_and_push "dump: product priv-app for ${description:-dump}" product/priv-app || LOGF "Failed to push product priv-app"
    commit_and_push "dump: product for ${description:-dump}" product || LOGF "Failed to push product"
    commit_and_push "dump: vendor for ${description:-dump}" vendor || LOGF "Failed to push vendor"
    commit_and_push "dump: odm for ${description:-dump}" odm || LOGF "Failed to push odm"
    for d in my_*; do
        [[ -d "$d" ]] || continue
        commit_and_push "dump: ${d} for ${description:-dump}" "$d" || LOGF "Failed to push ${d}"
    done

    # push branch ref explicitly (ensure)
    if [[ "${REMOTE_BRANCH_EXISTS:-0}" -eq 1 ]]; then
        git push -u --force-with-lease origin "$branch" || LOGF "Final push failed"
    else
        git push -u origin "$branch" || LOGF "Final push failed"
    fi
    echo "DUMP_BRANCH=${branch}"
    echo "DUMP_URL=https://github.com/${ORG}/${REPO_NAME}/tree/${branch}"
    LOGI "Pushed: https://github.com/${ORG}/${REPO_NAME}/tree/${branch}"
else
    LOGI "Dump done locally."
fi
