#!/bin/bash
#
# build-linux-packages.sh
#
# Builds .deb and .rpm packages of Purple Pen for Linux, writing them to the
# output/ directory.
#
# The pipeline is:
#
#   1. dotnet publish AvPurplePen (Release, net10.0, linux-x64, self-contained)
#   2. rsync the publish output into build/payload, honouring publish-exclude.txt
#   3. Normalize permissions, which the publish step cannot be trusted to set
#   4. Assemble build/tree as the filesystem the packages will install
#   5. Build the .deb with dpkg-deb, and the .rpm with rpmbuild, from that tree
#   6. Inspect both finished packages and fail on anything wrong
#
# Both packages install a self-contained build to /opt/purplepen, so no .NET
# runtime is required on the target machine.
#
# Run with --help for options. See README.md for prerequisites.
#

set -euo pipefail

# ---------------------------------------------------------------------------
# Locate ourselves and load configuration
# ---------------------------------------------------------------------------

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"

# shellcheck source=config.sh
source "$SCRIPT_DIR/config.sh"

PROJECT_FILE="$SRC_DIR/AvPurplePen/AvPurplePen.csproj"
VERSION_FILE="$SRC_DIR/PurplePenCore/VersionNumber.cs"
EXCLUDE_FILE="$SCRIPT_DIR/publish-exclude.txt"
DESKTOP_TEMPLATE="$SCRIPT_DIR/$PACKAGE_NAME.desktop.template"
MIME_TEMPLATE="$SCRIPT_DIR/$PACKAGE_NAME-mime.xml.template"
APPRUN_TEMPLATE="$SCRIPT_DIR/AppRun.template"
APPDATA_TEMPLATE="$SCRIPT_DIR/$PACKAGE_NAME.appdata.xml.template"
ICON_DIR="$SRC_DIR/AvPurplePen/Assets/AppIcon"
KEYRING_FILE="$SCRIPT_DIR/$KEYRING_SOURCE"
FONT_SOURCE_DIR="$SRC_DIR/PurplePenCore/fonts"
FONT_LICENSE_FILE="$FONT_SOURCE_DIR/LICENSE.txt"

# Name, under /usr/share/doc/$PACKAGE_NAME, of the Roboto fonts' license text.
FONT_LICENSE_DOC="roboto-fonts-LICENSE.txt"

OUTPUT_DIR="$SCRIPT_DIR/$OUTPUT_SUBDIR"

PUBLISH_DIR="$SRC_DIR/AvPurplePen/bin/$CONFIGURATION/$TARGET_FRAMEWORK/$RUNTIME_IDENTIFIER/publish"

# Icon sizes to install under /usr/share/icons/hicolor/<N>x<N>/apps/.
#
# Every one of these is a directory the hicolor theme defines and that
# AvPurplePen/Assets/AppIcon has a pre-rendered PNG for. The 1024 px file in
# that directory is deliberately not listed: hicolor has no 1024 slot, so it
# would install into a directory no icon lookup ever searches.
ICON_SIZES=(16 24 32 48 64 96 128 256 512)

# Size installed as the legacy /usr/share/pixmaps fallback, used by older
# desktop environments and some window managers that predate the icon theme
# specification. 48 px is the conventional size for that directory.
PIXMAP_SIZE=48

# ---------------------------------------------------------------------------
# Output helpers
# ---------------------------------------------------------------------------

# Terminal colours, suppressed when not writing to a terminal.
if [[ -t 1 ]]; then
    C_STEP=$'\033[1;35m'; C_INFO=$'\033[0;36m'; C_WARN=$'\033[1;33m'
    C_ERR=$'\033[1;31m';  C_OK=$'\033[1;32m';   C_OFF=$'\033[0m'
else
    C_STEP=""; C_INFO=""; C_WARN=""; C_ERR=""; C_OK=""; C_OFF=""
fi

# step: announce a major phase of the build.
step() { printf '\n%s==> %s%s\n' "$C_STEP" "$*" "$C_OFF"; }

# info: report progress within a phase.
info() { printf '%s    %s%s\n' "$C_INFO" "$*" "$C_OFF"; }

# warn: report a non-fatal problem.
warn() { printf '%s    WARNING: %s%s\n' "$C_WARN" "$*" "$C_OFF" >&2; }

# die: report a fatal problem and exit.
die() { printf '\n%sERROR: %s%s\n' "$C_ERR" "$*" "$C_OFF" >&2; exit 1; }

# ---------------------------------------------------------------------------
# Command line
# ---------------------------------------------------------------------------

SKIP_PUBLISH="${SKIP_PUBLISH:-0}"
SKIP_VERIFY="${SKIP_VERIFY:-0}"
SHOW_DEPS_ONLY=0

# usage: print command line help.
usage() {
    cat <<'EOF'
Usage: build-linux-packages.sh [options]

Builds .deb, .rpm and AppImage packages of Purple Pen for Linux into output/.

Options:
  --skip-publish    Reuse the existing dotnet publish output instead of
                    rebuilding. Useful when iterating on packaging.
  --deb-only        Build only the .deb.
  --rpm-only        Build only the .rpm.
  --appimage-only   Build only the AppImage.
  --skip-appimage   Build the .deb and .rpm but not the AppImage. Useful when
                    offline, since the AppImage needs appimagetool.
  --skip-verify     Do not inspect the finished packages. Not recommended.
  --show-deps       Report the shared libraries the payload links against and
                    which installed package provides each, then exit. Use this
                    to check DEB_DEPENDS/RPM_REQUIRES against reality. Note it
                    cannot see libraries opened with dlopen, which is how both
                    ICU/OpenSSL and X11 are loaded; the report says so. Uses
                    the existing publish if there is one.
  -h, --help        Show this message.

Configuration lives in config.sh; every setting there can also be given as an
environment variable. See README.md for prerequisites.
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --skip-publish)  SKIP_PUBLISH=1 ;;
        --deb-only)      BUILD_DEB=true;  BUILD_RPM=false; BUILD_APPIMAGE=false ;;
        --rpm-only)      BUILD_DEB=false; BUILD_RPM=true;  BUILD_APPIMAGE=false ;;
        --appimage-only) BUILD_DEB=false; BUILD_RPM=false; BUILD_APPIMAGE=true ;;
        --skip-appimage) BUILD_APPIMAGE=false ;;
        --skip-verify)   SKIP_VERIFY=1 ;;
        --show-deps)    SHOW_DEPS_ONLY=1 ;;
        -h|--help)      usage; exit 0 ;;
        *)              usage >&2; die "Unknown option: $1" ;;
    esac
    shift
done

# ---------------------------------------------------------------------------
# Choose a build directory that can actually hold a Unix filesystem
# ---------------------------------------------------------------------------

# dir_preserves_modes: succeed if a file created in directory $1 keeps the
# permission bits it is given.
#
# This is an empirical test rather than a check of the filesystem type, because
# the failure it guards against depends on mount options rather than on the
# filesystem itself. A Windows drive mounted into WSL (9p/drvfs without the
# metadata option) reports every file as mode 0777 and silently ignores chmod,
# so a package staged there would install world-writable files -- including a
# world-writable executable, which is a genuine local privilege escalation.
dir_preserves_modes() {
    local dir="$1" probe mode

    mkdir -p "$dir" 2>/dev/null || return 1
    probe="$(mktemp "$dir/.permprobe.XXXXXX" 2>/dev/null)" || return 1

    chmod 0640 "$probe" 2>/dev/null || { rm -f "$probe"; return 1; }
    mode="$(stat -c '%a' "$probe" 2>/dev/null)" || { rm -f "$probe"; return 1; }
    rm -f "$probe"

    [[ "$mode" == "640" ]]
}

# choose_build_dir: settle on BUILD_DIR, preferring the script directory but
# falling back to a temporary directory when the script lives somewhere that
# cannot store Unix permissions.
choose_build_dir() {
    if [[ -n "$BUILD_DIR" ]]; then
        mkdir -p "$BUILD_DIR" || die "Cannot create BUILD_DIR at $BUILD_DIR"
        dir_preserves_modes "$BUILD_DIR" \
            || die "BUILD_DIR ($BUILD_DIR) does not preserve file permissions.

Packages staged there would install every file as mode 0777. Point BUILD_DIR at
a native Linux filesystem."
        return
    fi

    local preferred="$SCRIPT_DIR/build"
    if dir_preserves_modes "$preferred"; then
        BUILD_DIR="$preferred"
        return
    fi

    # The script directory is on a filesystem that cannot store modes -- almost
    # always a Windows drive mounted into WSL. Stage on a native filesystem
    # instead and copy the finished packages back to output/ at the end.
    BUILD_DIR="${TMPDIR:-/tmp}/$PACKAGE_NAME-linux-build"
    mkdir -p "$BUILD_DIR" || die "Cannot create a build directory at $BUILD_DIR"
    dir_preserves_modes "$BUILD_DIR" \
        || die "Neither $preferred nor $BUILD_DIR preserves file permissions.

Set BUILD_DIR to a directory on a native Linux filesystem."

    rm -rf "${preferred:?}" 2>/dev/null || true
    warn "$preferred cannot store Unix permissions (a Windows drive under WSL?)."
    warn "Staging in $BUILD_DIR instead; the packages still land in $OUTPUT_SUBDIR/."
}

# ---------------------------------------------------------------------------
# Preflight checks
# ---------------------------------------------------------------------------

# check_prerequisites: verify the platform and the tools each requested package
# format needs, before anything slow runs.
check_prerequisites() {
    step "Checking prerequisites"

    [[ "$(uname -s)" == "Linux" ]] \
        || die "This script must be run on Linux. On Windows, run it from WSL:

    wsl bash $SCRIPT_DIR/$(basename "${BASH_SOURCE[0]}")"

    local tool
    for tool in dotnet rsync file find sed awk; do
        command -v "$tool" >/dev/null 2>&1 || die "Required tool not found: $tool"
    done

    if [[ "$BUILD_DEB" == "true" ]]; then
        command -v dpkg-deb >/dev/null 2>&1 \
            || die "dpkg-deb not found, which is needed to build the .deb.

On Debian/Ubuntu it is part of the base system. Elsewhere install the 'dpkg'
package, or build only the .rpm with --rpm-only."
    fi

    if [[ "$BUILD_RPM" == "true" ]]; then
        command -v rpmbuild >/dev/null 2>&1 \
            || die "rpmbuild not found, which is needed to build the .rpm.

Install it with one of:

    sudo apt install rpm          # Debian / Ubuntu
    sudo dnf install rpm-build    # Fedora / RHEL

or build only the .deb with --deb-only."
    fi

    if [[ "$BUILD_APPIMAGE" == "true" ]]; then
        for tool in curl sha256sum ldconfig; do
            command -v "$tool" >/dev/null 2>&1 \
                || die "$tool not found, which is needed to build the AppImage.
Use --skip-appimage to build only the .deb and .rpm."
        done
        [[ -f "$APPRUN_TEMPLATE" ]] || die "Cannot find the AppRun template at $APPRUN_TEMPLATE"
        [[ -f "$APPDATA_TEMPLATE" ]] || die "Cannot find the AppStream template at $APPDATA_TEMPLATE"
    fi

    [[ "$BUILD_DEB" == "true" || "$BUILD_RPM" == "true" || "$BUILD_APPIMAGE" == "true" ]] \
        || die "BUILD_DEB, BUILD_RPM and BUILD_APPIMAGE are all false; there is nothing to build."

    [[ -f "$PROJECT_FILE" ]] || die "Cannot find AvPurplePen project at $PROJECT_FILE"
    [[ -f "$DESKTOP_TEMPLATE" ]] || die "Cannot find the desktop entry template at $DESKTOP_TEMPLATE"
    [[ -d "$ICON_DIR" ]] || die "Cannot find the icon directory at $ICON_DIR"

    if [[ "$REGISTER_MIME_TYPE" == "true" ]]; then
        [[ -f "$MIME_TEMPLATE" ]] \
            || die "Cannot find the MIME type template at $MIME_TEMPLATE
(set REGISTER_MIME_TYPE=false to build without file associations)"
    fi

    if [[ "$SETUP_REPO" == "true" ]]; then
        [[ -f "$KEYRING_FILE" ]] \
            || die "Cannot find the repository signing key at $KEYRING_FILE

This is the PUBLIC half of the key the repositories are signed with, and it
belongs in version control beside this script. Copy it from the signing key
directory, or set SETUP_REPO=false to build a package that does not configure
the repository."

        # Needed to convert the armored key to the binary form apt wants.
        command -v gpg >/dev/null 2>&1 \
            || die "gpg not found, which is needed to prepare the repository key.

Install it with one of:

    sudo apt install gnupg     # Debian / Ubuntu
    sudo dnf install gnupg2    # Fedora / RHEL

or set SETUP_REPO=false to build a package that does not configure the
repository."
    fi

    if [[ "$INSTALL_FONTS" == "true" && ( "$BUILD_DEB" == "true" || "$BUILD_RPM" == "true" ) ]]; then
        [[ -n "$(roboto_font_files)" ]] \
            || die "No Roboto*.ttf or Roboto*.otf files found in $FONT_SOURCE_DIR
(set INSTALL_FONTS=false to build packages that do not install the fonts)"
        [[ -f "$FONT_LICENSE_FILE" ]] \
            || die "Cannot find the Roboto fonts' license at $FONT_LICENSE_FILE
The fonts may not be redistributed without it."
    fi

    if [[ ! -f "$EXCLUDE_FILE" ]]; then
        warn "No publish-exclude.txt found; nothing will be excluded from the payload."
        EXCLUDE_FILE=""
    fi

    info "dotnet SDK $(dotnet --version)"
}

# ---------------------------------------------------------------------------
# Version and architecture
# ---------------------------------------------------------------------------

# read_version: extract the version from PurplePenCore/VersionNumber.cs and
# derive the upstream version string the packages use.
#
# VersionNumber.cs holds a four-part version such as "4.0.0.210" whose last
# component encodes the release stage rather than a build number (100s alpha,
# 200s beta, 300s release candidate, 500 stable), with the tens digit as the
# sequence number within that stage.
#
# Shipping that fourth component verbatim would be wrong in a way that only
# shows up later: both dpkg and rpm would sort "4.0.0.210" AFTER the eventual
# stable "4.0.0", so anyone who installed the beta would never be offered the
# release as an upgrade. Both systems spell "sorts before" with a tilde, so the
# stage is folded into the upstream version as "4.0.0~beta1" instead.
read_version() {
    [[ -f "$VERSION_FILE" ]] || die "Cannot find $VERSION_FILE"

    FULL_VERSION="$(sed -n 's/.*Current[[:space:]]*=[[:space:]]*"\([0-9.]*\)".*/\1/p' "$VERSION_FILE" | head -1)"
    [[ -n "$FULL_VERSION" ]] || die "Could not parse the version number out of $VERSION_FILE"

    local base stage seq stage_name
    base="$(echo "$FULL_VERSION" | cut -d. -f1-3)"
    stage="$(echo "$FULL_VERSION" | cut -d. -f4)"

    if [[ -n "$PACKAGE_VERSION" ]]; then
        UPSTREAM_VERSION="$PACKAGE_VERSION"
        VERSION_LABEL="from PACKAGE_VERSION"
        return
    fi

    # Missing fourth component: treat as a plain release.
    if [[ -z "$stage" ]]; then
        UPSTREAM_VERSION="$base"
        VERSION_LABEL="release"
        return
    fi

    seq=$(( (stage % 100) / 10 ))
    # A stage of exactly 200 means "beta" with no sequence number, so leave the
    # digit off rather than writing "beta0".
    [[ "$seq" -eq 0 ]] && seq=""

    if   [[ "$stage" -ge 500 ]]; then stage_name=""
    elif [[ "$stage" -ge 300 ]]; then stage_name="rc"
    elif [[ "$stage" -ge 200 ]]; then stage_name="beta"
    elif [[ "$stage" -ge 100 ]]; then stage_name="alpha"
    else                              stage_name="dev"
    fi

    if [[ -z "$stage_name" ]]; then
        UPSTREAM_VERSION="$base"
        VERSION_LABEL="stable release"
    else
        # The tilde is what makes this sort BEFORE $base in both dpkg and rpm.
        UPSTREAM_VERSION="$base~$stage_name$seq"
        VERSION_LABEL="$stage_name $seq"
    fi
}

# resolve_package_suites: decide which repository channels the installed package
# will subscribe the user to, and set PACKAGE_SUITES to that list.
#
# read_version deliberately exposes no "is this a prerelease" flag -- but it
# folds the release stage into the version with a tilde ("4.0.0~beta1"), because
# that is how both dpkg and rpm spell "sorts before the release". So the presence
# of a tilde is exactly the question, and publish-linux-repos.sh routes packages
# to channels by the same test. The two must agree: a package that subscribes to
# a channel its own build is not published to would leave the user with nothing.
resolve_package_suites() {
    if [[ "$SETUP_REPO" != "true" ]]; then
        PACKAGE_SUITES=""
        return
    fi

    local channel="$REPO_CHANNEL"
    if [[ "$channel" == "auto" ]]; then
        if [[ "$UPSTREAM_VERSION" == *"~"* ]]; then channel="$BETA_CHANNEL"
        else                                        channel="$STABLE_CHANNEL"
        fi
    fi

    case "$channel" in
        # Beta subscribes to both, so that a tester is offered the stable release
        # when it appears rather than being stranded on the last prerelease. See
        # REPO_CHANNEL in config.sh.
        "$BETA_CHANNEL")   PACKAGE_SUITES="$BETA_CHANNEL $STABLE_CHANNEL" ;;
        "$STABLE_CHANNEL") PACKAGE_SUITES="$STABLE_CHANNEL" ;;
        *) die "REPO_CHANNEL must be auto, $STABLE_CHANNEL or $BETA_CHANNEL, not '$REPO_CHANNEL'." ;;
    esac
}

# resolve_architecture: map the .NET runtime identifier onto the architecture
# names Debian and RPM use, which agree with each other on none of them.
resolve_architecture() {
    # AppImage agrees with RPM on x86_64/aarch64/i686 but not on 32-bit ARM,
    # where RPM says armv7hl and AppImage says armhf, so it needs its own name
    # rather than reusing either.
    case "$RUNTIME_IDENTIFIER" in
        linux-x64)   DEB_ARCH="amd64"; RPM_ARCH="x86_64";  APPIMAGE_ARCH="x86_64"  ;;
        linux-arm64) DEB_ARCH="arm64"; RPM_ARCH="aarch64"; APPIMAGE_ARCH="aarch64" ;;
        linux-arm)   DEB_ARCH="armhf"; RPM_ARCH="armv7hl"; APPIMAGE_ARCH="armhf"   ;;
        linux-x86)   DEB_ARCH="i386";  RPM_ARCH="i686";    APPIMAGE_ARCH="i686"    ;;
        linux-musl-*)
            die "RUNTIME_IDENTIFIER is $RUNTIME_IDENTIFIER, which targets musl (Alpine).
Alpine uses apk packages, not .deb or .rpm. Use a glibc RID such as linux-x64." ;;
        *)
            die "Unrecognized RUNTIME_IDENTIFIER: $RUNTIME_IDENTIFIER
Add its Debian and RPM architecture names to resolve_architecture." ;;
    esac
}

# ---------------------------------------------------------------------------
# Step 1: publish
# ---------------------------------------------------------------------------

# restore_projects: run an explicit NuGet restore of AvPurplePen and every
# project it references.
#
# obj/ is shared with builds run on other operating systems. A checkout on a
# Windows drive that WSL also builds from leaves an assets file naming Visual
# Studio's package folder:
#
#     error MSB4018: Unable to find fallback package folder
#     'C:\Program Files (x86)\Microsoft Visual Studio\Shared\NuGetPackages'
#
# and the publish fails deep inside ResolvePackageAssets, well after it looked
# like it was working. Restoring up front makes the build independent of who
# wrote obj/ last.
restore_projects() {
    info "Restoring NuGet packages"

    dotnet restore "$PROJECT_FILE" --runtime "$RUNTIME_IDENTIFIER" --nologo \
        || die "Failed to restore $PROJECT_FILE."
}

# publish_app: run dotnet publish for AvPurplePen into its conventional publish
# directory (bin/<Config>/<Framework>/<RID>/publish inside the project).
publish_app() {
    step "Publishing AvPurplePen ($CONFIGURATION, $TARGET_FRAMEWORK, $RUNTIME_IDENTIFIER)"

    if [[ "$SKIP_PUBLISH" == "1" ]]; then
        [[ -d "$PUBLISH_DIR" ]] || die "--skip-publish was given but $PUBLISH_DIR does not exist."
        info "Skipped; reusing $PUBLISH_DIR"
        return
    fi

    restore_projects

    # Remove stale output so files excluded and then re-included cannot linger.
    rm -rf "$PUBLISH_DIR"

    dotnet publish "$PROJECT_FILE" \
        --configuration "$CONFIGURATION" \
        --framework "$TARGET_FRAMEWORK" \
        --runtime "$RUNTIME_IDENTIFIER" \
        --self-contained "$SELF_CONTAINED" \
        -p:PublishReadyToRun="$PUBLISH_READYTORUN" \
        -p:UseAppHost=true \
        -p:DebugType=none \
        --nologo

    [[ -d "$PUBLISH_DIR" ]] || die "Publish succeeded but $PUBLISH_DIR does not exist. Check the paths in config.sh."
    [[ -f "$PUBLISH_DIR/$APP_NAME" ]] \
        || die "Publish output does not contain an executable named '$APP_NAME'. Check APP_NAME in config.sh against AvPurplePen's <AssemblyName>."

    info "Published to $PUBLISH_DIR"
}

# ---------------------------------------------------------------------------
# Step 2: stage the payload
# ---------------------------------------------------------------------------

# stage_payload: mirror the publish output into build/payload, dropping
# anything matched by publish-exclude.txt. This is the directory that becomes
# $INSTALL_PREFIX, so it is the place to inspect when tuning the exclusion list.
stage_payload() {
    step "Staging the application payload"

    mkdir -p "$PAYLOAD_DIR"

    local rsync_args=(--archive --delete --delete-excluded)
    if [[ -n "$EXCLUDE_FILE" ]]; then
        rsync_args+=(--exclude-from="$EXCLUDE_FILE")
    fi

    local rid_dir
    while IFS= read -r rid_dir; do
        rsync_args+=(--exclude="/$rid_dir/")
        info "Skipping $rid_dir/ ($(dir_size "$PUBLISH_DIR/$rid_dir") of another platform's build output)"
    done < <(foreign_rid_dirs "$PUBLISH_DIR")

    rsync "${rsync_args[@]}" "$PUBLISH_DIR/" "$PAYLOAD_DIR/"

    [[ -f "$PAYLOAD_DIR/$APP_NAME" ]] \
        || die "The main executable '$APP_NAME' was excluded from the payload. Check publish-exclude.txt."

    # PDF map templates are rasterized in-process by the PdfConverter library,
    # which needs the native pdfium library next to the app.
    [[ -f "$PAYLOAD_DIR/libpdfium.so" ]] \
        || warn "libpdfium.so is not in the payload; PDF map templates will not work."

    # Belt and braces. The exclusions above are computed from the same rule, so
    # this should be unreachable -- but shipping another platform's runtime is
    # invisible in testing (nothing loads it, so nothing breaks) and shows up
    # only as an inexplicably large package, which is exactly the kind of
    # regression worth a hard failure.
    local leftover
    leftover="$(foreign_rid_dirs "$PAYLOAD_DIR" | tr '\n' ' ')"
    [[ -z "$leftover" ]] \
        || die "Another platform's build output survived staging: $leftover
These directories hold binaries this package can never load. Check
foreign_rid_dirs and publish-exclude.txt."

    info "Staged $(count_files "$PAYLOAD_DIR") files ($(dir_size "$PAYLOAD_DIR")) in $PAYLOAD_DIR"
}

# foreign_rid_dirs: print the name of every top-level directory under $1 whose
# name is a .NET runtime identifier -- that is, another platform's build output
# that has no business in this package.
#
# These used to arrive through a recursive glob in AvPurplePen.csproj that
# copied PdfConverter's build output, including every RID-specific
# subdirectory anyone had ever built there -- so a checkout published for
# Windows put a whole self-contained Windows .NET runtime (98 MB) inside the
# Linux package, where nothing could ever load it. PdfConverter is now a plain
# library and that glob is gone, but this check stays as a safety net: shipping
# another platform's runtime is invisible in testing and shows up only as an
# inexplicably large package.
#
# Detection is by the OS token a RID always starts with. Satellite resource
# directories can look similar (pt-BR, zh-Hans, nb-NO), but no culture code
# begins with one of these words, so they are never caught by mistake.
foreign_rid_dirs() {
    local dir name
    while IFS= read -r dir; do
        name="$(basename "$dir")"
        if [[ "$name" =~ ^(win|linux|osx|freebsd|illumos|solaris|android|ios|iossimulator|tvos|tvossimulator|maccatalyst|browser|unix)(-|$) ]]; then
            printf '%s\n' "$name"
        fi
    done < <(find "$1" -mindepth 1 -maxdepth 1 -type d | sort)
}

# count_files: print the number of regular files under directory $1.
count_files() { find "$1" -type f | wc -l | tr -d ' '; }

# dir_size: print the human-readable size of directory $1.
dir_size() { du -sh "$1" | cut -f1 | tr -d ' '; }

# ---------------------------------------------------------------------------
# Step 3: normalize permissions
# ---------------------------------------------------------------------------

# is_elf: succeed if file $1 begins with the ELF magic number.
is_elf() {
    # read -N 4 on the raw bytes, with LC_ALL=C so the high bytes are not
    # interpreted as multibyte characters.
    local magic
    IFS= LC_ALL=C read -r -N 4 magic < "$1" 2>/dev/null || return 1
    [[ "$magic" == $'\x7fELF' ]]
}

# normalize_payload_permissions: give every file in the payload a deliberate
# mode instead of whatever the publish happened to leave behind.
#
# Two independent reasons this cannot be skipped:
#
#   - dotnet publish sets the executable bit on the apphost, but that bit does
#     not survive a tree that has passed through a filesystem which does not
#     store it. A package whose apphost is 0644 installs cleanly and then fails
#     to run with "Permission denied".
#   - Conversely, a Windows drive mounted into WSL reports EVERY file as 0777.
#     Packaging that as-is ships world-writable files, which is a local
#     privilege escalation on any machine that installs it.
#
# Deriving the mode from the file's actual content rather than from its name or
# its current bits is what makes the result identical no matter where the build
# ran.
normalize_payload_permissions() {
    step "Normalizing payload permissions"

    find "$PAYLOAD_DIR" -type d -exec chmod 0755 {} +
    find "$PAYLOAD_DIR" -type f -exec chmod 0644 {} +

    local file exec_count=0
    while IFS= read -r -d '' file; do
        if is_elf "$file"; then
            chmod 0755 "$file"
            exec_count=$((exec_count + 1))
        fi
    done < <(find "$PAYLOAD_DIR" -type f -print0)

    [[ -x "$PAYLOAD_DIR/$APP_NAME" ]] \
        || die "$APP_NAME is not executable after normalization, so it is not an ELF binary.
Check that the publish really produced a native apphost for $RUNTIME_IDENTIFIER."

    info "Marked $exec_count ELF binaries executable; everything else is 0644"
}

# ---------------------------------------------------------------------------
# Step 4: assemble the install tree
# ---------------------------------------------------------------------------

# render_template: copy template $1 to $2, substituting @TOKEN@ placeholders,
# then fail if any placeholder is left over.
#
# Values are passed through sed's replacement text, so a value containing an
# ampersand or a pipe would corrupt the output. None of the configured values
# do today, and the leftover-placeholder check below catches the case where a
# token was simply forgotten.
render_template() {
    local src="$1" dest="$2"

    sed -e "s|@PACKAGE_NAME@|$PACKAGE_NAME|g" \
        -e "s|@APP_NAME@|$APP_NAME|g" \
        -e "s|@DISPLAY_NAME@|$DISPLAY_NAME|g" \
        -e "s|@PACKAGE_SUMMARY@|$PACKAGE_SUMMARY|g" \
        -e "s|@DESKTOP_CATEGORIES@|$DESKTOP_CATEGORIES|g" \
        -e "s|@DESKTOP_KEYWORDS@|$DESKTOP_KEYWORDS|g" \
        -e "s|@MIME_TYPE@|$MIME_TYPE|g" \
        -e "s|@MIME_TYPE_LINE@|$MIME_TYPE_LINE|g" \
        -e "s|@EXTRA_DESKTOP_KEYS@|${EXTRA_DESKTOP_KEYS:-}|g" \
        -e "s|@INSTALL_PREFIX@|$INSTALL_PREFIX|g" \
        -e "s|@APPSTREAM_ID@|$APPSTREAM_ID|g" \
        -e "s|@PACKAGE_LICENSE@|$PACKAGE_LICENSE|g" \
        -e "s|@PACKAGE_URL@|$PACKAGE_URL|g" \
        -e "s|@RELEASE_DATE@|$RELEASE_DATE|g" \
        -e "s|@VERSION@|$UPSTREAM_VERSION|g" \
        "$src" > "$dest"

    if grep -q '@[A-Z_]*@' "$dest"; then
        die "$(basename "$dest") still contains unsubstituted placeholders: $(grep -o '@[A-Z_]*@' "$dest" | sort -u | tr '\n' ' ')"
    fi
}

# build_install_tree: lay out build/tree exactly as the packages will install
# it, so that both dpkg-deb and rpmbuild can package the identical filesystem.
build_install_tree() {
    step "Assembling the install tree"

    rm -rf "$TREE_DIR"

    # The payload itself, at $INSTALL_PREFIX.
    local prefix_dir="$TREE_DIR$INSTALL_PREFIX"
    mkdir -p "$(dirname "$prefix_dir")"
    cp -a "$PAYLOAD_DIR" "$prefix_dir"

    # The launcher on PATH.
    #
    # A symlink rather than a wrapper script: .NET's apphost finds its
    # assemblies by resolving /proc/self/exe, which follows symlinks all the
    # way to $INSTALL_PREFIX/$APP_NAME, so the application directory comes out
    # correct with no wrapper needed.
    mkdir -p "$TREE_DIR/usr/bin"
    ln -sf "$INSTALL_PREFIX/$APP_NAME" "$TREE_DIR/usr/bin/$PACKAGE_NAME"

    install_icons
    install_desktop_entry
    install_mime_type
    install_metainfo
    install_keyring
    install_fonts
    install_documentation

    # Directories the packages create are 0755; the files placed above are
    # already 0644 except where explicitly made executable.
    find "$TREE_DIR/usr" -type d -exec chmod 0755 {} +
    find "$TREE_DIR/usr" -type f -exec chmod 0644 {} +

    info "Install tree is $(count_files "$TREE_DIR") files ($(dir_size "$TREE_DIR"))"
}

# install_icons: copy the pre-rendered PNGs into the hicolor theme, the SVG
# into its scalable directory, and one PNG into the legacy pixmaps directory.
#
# The PNGs are installed at their native sizes rather than resampled from one
# large source, so any hand-tuning of the small sizes is preserved. Each file's
# real pixel width is checked against the size its name claims, because an icon
# installed into the wrong hicolor directory is picked up at the wrong size and
# looks broken in exactly one place.
install_icons() {
    local size source dest actual

    for size in "${ICON_SIZES[@]}"; do
        source="$ICON_DIR/$ICON_FAMILY.${size}x${size}.png"
        [[ -f "$source" ]] || die "Missing icon: $source

Check ICON_FAMILY in config.sh against the files in $ICON_DIR."

        actual="$(png_width "$source")"
        if [[ -n "$actual" && "$actual" != "$size" ]]; then
            die "Icon $source is ${actual}px wide but its name claims ${size}px."
        fi

        dest="$TREE_DIR/usr/share/icons/hicolor/${size}x${size}/apps"
        mkdir -p "$dest"
        cp "$source" "$dest/$PACKAGE_NAME.png"
    done

    # The scalable SVG, which is what a desktop rendering at an unusual size
    # (a HiDPI dock, say) prefers over any fixed-size PNG.
    source="$ICON_DIR/$ICON_FAMILY.svg"
    if [[ -f "$source" ]]; then
        mkdir -p "$TREE_DIR/usr/share/icons/hicolor/scalable/apps"
        cp "$source" "$TREE_DIR/usr/share/icons/hicolor/scalable/apps/$PACKAGE_NAME.svg"
    else
        warn "No $ICON_FAMILY.svg in $ICON_DIR; installing PNG icons only."
    fi

    # Legacy fallback for desktops that predate the icon theme specification.
    mkdir -p "$TREE_DIR/usr/share/pixmaps"
    cp "$ICON_DIR/$ICON_FAMILY.${PIXMAP_SIZE}x${PIXMAP_SIZE}.png" \
       "$TREE_DIR/usr/share/pixmaps/$PACKAGE_NAME.png"

    info "Installed ${#ICON_SIZES[@]} icon sizes from the $ICON_FAMILY family"
}

# png_width: print the pixel width recorded in the IHDR header of PNG $1, or
# nothing if it cannot be read.
#
# The width is a big-endian 32-bit integer at byte offset 16. od is used rather
# than an image tool so that the check costs no extra dependency.
png_width() {
    od -An -j16 -N4 -tu4 --endian=big "$1" 2>/dev/null | tr -d ' \n'
}

# install_desktop_entry: render the .desktop file and validate it if the
# freedesktop validator is available.
install_desktop_entry() {
    local dest_dir="$TREE_DIR/usr/share/applications"
    local dest="$dest_dir/$PACKAGE_NAME.desktop"

    mkdir -p "$dest_dir"
    render_template "$DESKTOP_TEMPLATE" "$dest"

    if command -v desktop-file-validate >/dev/null 2>&1; then
        desktop-file-validate "$dest" \
            || die "The generated desktop entry is not valid. Check $DESKTOP_TEMPLATE."
        info "Desktop entry validates"
    else
        info "Desktop entry written (desktop-file-validate not installed, so not checked)"
    fi
}

# render_appstream_metainfo: render the AppStream metainfo to $1 and check that
# what came out is XML at all.
#
# AppStream is what the graphical software managers -- GNOME Software, KDE
# Discover, Ubuntu's App Center -- read to describe an application: its name,
# summary, description and category. Without it an installed application shows
# in those tools as a bare name and icon, or not at all.
#
# The checking is done here, rather than left to the one appimagetool performs,
# for two reasons. appimagetool only checks when appstreamcli happens to be
# installed -- otherwise it prints "appstreamcli command is missing" and carries
# on -- and it checks only the AppImage's copy, never the packages'. And the
# copy it checks is the one that cannot pass: appimagetool insists the file be
# named after the desktop entry, AppStream insists it be named after the
# component id, and appstreamcli reports the resulting mismatch as a warning,
# which appimagetool then treats as fatal. See build_appimage, which turns that
# check off.
#
# So the canonical copy is validated here instead, where its name does match the
# component id and the mismatch does not arise. Failing that, well-formedness at
# least: not everything appstreamcli checks, but the part that makes the file
# worthless rather than merely imperfect -- a file that does not parse is
# silently ignored by everything that reads it, which is how an unescaped
# ampersand in a substituted value, or a double hyphen inside a comment (which
# XML forbids), reaches users.
render_appstream_metainfo() {
    local dest="$1"

    mkdir -p "$(dirname "$dest")"
    render_template "$APPDATA_TEMPLATE" "$dest"

    # appstreamcli fails on errors and warnings but not on informational
    # findings, so the two this file draws -- a hyphen in the component id,
    # which has to stay as it is, and an http home page -- do not fail a build.
    if command -v appstreamcli >/dev/null 2>&1; then
        local output
        output="$(appstreamcli validate "$dest" 2>&1)" \
            || die "The generated AppStream metainfo does not validate. Check $APPDATA_TEMPLATE.

appstreamcli said:
$output"
        info "$(basename "$dest") validates"
        return
    fi

    if command -v xmllint >/dev/null 2>&1; then
        xmllint --noout "$dest" \
            || die "The generated AppStream metainfo is not well-formed XML. Check $APPDATA_TEMPLATE."
    elif command -v python3 >/dev/null 2>&1; then
        python3 -c 'import sys, xml.etree.ElementTree as ET; ET.parse(sys.argv[1])' "$dest" \
            || die "The generated AppStream metainfo is not well-formed XML. Check $APPDATA_TEMPLATE."
    else
        info "$(basename "$dest") written (no XML parser installed, so not checked)"
        return
    fi

    info "$(basename "$dest") is well-formed (install appstreamcli for a full check)"
}

# install_metainfo: put the AppStream metainfo in the install tree, under the
# name the packages want.
#
# The .deb and the .rpm name it after the component id, which is the AppStream
# convention and what distribution tooling expects. The AppImage's copy of the
# same content is named after the desktop entry instead, because that is what
# appimagetool looks for -- it reports the metadata as missing otherwise,
# however correct the file inside is. Same file, two names, for two consumers
# that disagree about naming.
install_metainfo() {
    render_appstream_metainfo "$TREE_DIR/usr/share/metainfo/$APPSTREAM_ID.metainfo.xml"
}

# install_mime_type: register the .ppen MIME type, unless turned off.
install_mime_type() {
    if [[ "$REGISTER_MIME_TYPE" != "true" ]]; then
        info "File associations disabled (REGISTER_MIME_TYPE is not true)"
        return
    fi

    local dest_dir="$TREE_DIR/usr/share/mime/packages"
    mkdir -p "$dest_dir"
    render_template "$MIME_TEMPLATE" "$dest_dir/$PACKAGE_NAME.xml"

    validate_mime_definition "$dest_dir/$PACKAGE_NAME.xml"
    info "Registered $MIME_TYPE for *.ppen"
}

# validate_mime_definition: run the MIME definition at $1 through
# update-mime-database in a throwaway directory, and fail the build if it is
# rejected.
#
# Worth the trouble because the failure is otherwise completely silent from the
# build's point of view: a malformed definition still packages, still installs,
# and only prints its complaint from the shared-mime-info trigger partway
# through someone else's apt output -- after which the file association simply
# does not work, with nothing to connect it back to.
#
# Two details make this less obvious than it looks. update-mime-database exits
# 0 whether or not it rejected the type, so the exit code says nothing and the
# output has to be inspected. And it always emits a note about the directory
# not being in XDG_DATA_DIRS, which is expected here and must not be treated as
# a failure -- hence matching on "Error" specifically rather than on any output.
validate_mime_definition() {
    local source="$1"

    if ! command -v update-mime-database >/dev/null 2>&1; then
        info "shared-mime-info not installed, so the MIME definition was not checked"
        return
    fi

    local probe="$BUILD_DIR/mime-check" output
    rm -rf "$probe"
    mkdir -p "$probe/packages"
    cp "$source" "$probe/packages/"

    output="$(update-mime-database "$probe" 2>&1 || true)"
    rm -rf "$probe"

    if printf '%s\n' "$output" | grep -q '^Error'; then
        die "The generated MIME definition was rejected by update-mime-database:

$(printf '%s\n' "$output" | grep '^Error' | sed 's/^/    /')

The .ppen file association would not work. Check $MIME_TEMPLATE."
    fi
}

# install_keyring: put the repository signing key into the install tree.
#
# Two forms of the same key, because the two package managers want different
# ones: apt's Signed-By needs the dearmored binary form on anything older than
# apt 2.4, and rpm --import and dnf's gpgkey= want the armored text.
#
# Both go under /usr/share/keyrings rather than /etc, so that neither package has
# to treat the key as a configuration file the user might have edited.
install_keyring() {
    if [[ "$SETUP_REPO" != "true" ]]; then
        info "Repository setup disabled (SETUP_REPO is not true)"
        return
    fi

    # Check the committed key is the one the repositories are actually signed
    # with. Without this, a stale copy would produce a package that installs
    # cleanly and then fails on the user's first update, with an error naming a
    # key they have never heard of.
    local fingerprint
    fingerprint="$(gpg --show-keys --with-colons "$KEYRING_FILE" 2>/dev/null \
        | awk -F: '$1 == "fpr" { print $10; exit }')"

    [[ "$fingerprint" == "$SIGNING_KEY_FINGERPRINT" ]] \
        || die "$KEYRING_SOURCE is not the expected signing key.

    expected  $SIGNING_KEY_FINGERPRINT
    found     ${fingerprint:-nothing}

Either the committed key is out of date or SIGNING_KEY_FINGERPRINT in config.sh
is. Both must match the key publish-linux-repos.sh signs the repositories with."

    local dest_dir="$TREE_DIR$KEYRING_INSTALL_DIR"
    mkdir -p "$dest_dir"

    cp "$KEYRING_FILE" "$dest_dir/$KEYRING_BASENAME.asc"

    rm -f "$dest_dir/$KEYRING_BASENAME.gpg"
    gpg --batch --yes --dearmor -o "$dest_dir/$KEYRING_BASENAME.gpg" "$KEYRING_FILE" \
        || die "Could not dearmor $KEYRING_SOURCE."

    info "Repository key $fingerprint installed; subscribing to: $PACKAGE_SUITES"
}

# roboto_font_files: print the path of every Roboto font file in the source
# fonts directory, one per line, sorted. Prints nothing if there are none.
roboto_font_files() {
    [[ -d "$FONT_SOURCE_DIR" ]] || return 0
    find "$FONT_SOURCE_DIR" -maxdepth 1 -type f \( -name 'Roboto*.ttf' -o -name 'Roboto*.otf' \) | sort
}

# install_fonts: put the Roboto fonts into the system font directory of the
# install tree, so that fontconfig -- and so Purple Pen -- finds them for every
# user once the package is installed.
#
# Copies, not symlinks into $INSTALL_PREFIX/fonts: the fonts then stay usable
# by other programs on their own terms, and nothing breaks if the payload's
# fonts directory is ever reorganised. They cost about 3 MB.
#
# Sets FONT_COUNT, which the verification steps check the packages against.
install_fonts() {
    FONT_COUNT=0

    if [[ "$INSTALL_FONTS" != "true" ]]; then
        info "System font installation disabled (INSTALL_FONTS is not true)"
        return
    fi

    local dest_dir="$TREE_DIR$FONT_INSTALL_DIR" font
    mkdir -p "$dest_dir"

    while IFS= read -r font; do
        cp "$font" "$dest_dir/"
        FONT_COUNT=$((FONT_COUNT + 1))
    done < <(roboto_font_files)

    [[ "$FONT_COUNT" -gt 0 ]] || die "No Roboto fonts were found to install from $FONT_SOURCE_DIR."

    # The license travels with the fonts: Apache 2.0 requires it.
    mkdir -p "$TREE_DIR/usr/share/doc/$PACKAGE_NAME"
    cp "$FONT_LICENSE_FILE" "$TREE_DIR/usr/share/doc/$PACKAGE_NAME/$FONT_LICENSE_DOC"

    info "Installed $FONT_COUNT Roboto fonts into $FONT_INSTALL_DIR"
}

# install_documentation: write the copyright file both packaging systems expect
# to find under /usr/share/doc.
install_documentation() {
    local doc_dir="$TREE_DIR/usr/share/doc/$PACKAGE_NAME"
    mkdir -p "$doc_dir"

    local font_note=""
    if [[ "$INSTALL_FONTS" == "true" ]]; then
        font_note="
The Roboto and Roboto Condensed fonts included in this package are by Google
and distributed under the Apache License 2.0, whose text is in
/usr/share/doc/$PACKAGE_NAME/$FONT_LICENSE_DOC."
    fi

    cat > "$doc_dir/copyright" <<EOF
$DISPLAY_NAME
$PACKAGE_URL

$COPYRIGHT

Licensed under the $PACKAGE_LICENSE license. The full license text is in the
source distribution.

This package bundles the .NET runtime, which is distributed by Microsoft under
the MIT license, together with its native dependencies (SkiaSharp, HarfBuzz,
PDFium). Their licenses are those of the respective upstream projects.
$font_note
EOF
}

# ---------------------------------------------------------------------------
# Step 5a: the .deb
# ---------------------------------------------------------------------------

# deb_description: print PACKAGE_DESCRIPTION formatted as a Debian extended
# description -- every line indented by exactly one space, wrapped to fit.
deb_description() {
    printf '%s\n' "$PACKAGE_DESCRIPTION" | fold -s -w 76 | sed -e 's/[[:space:]]*$//' -e 's/^/ /'
}

# deb_icu_alternation: print the libicu alternation, newest name first.
#
# Debian's ICU package name carries the library soname, so it changes with
# every ICU major release and there is no unversioned name to fall back on.
# Enumerating the names is the only thing dpkg's syntax can express, so the
# enumeration is generated from DEB_ICU_MIN..DEB_ICU_MAX rather than
# hand-maintained -- see the comment on those settings in config.sh for why the
# range is deliberately much wider than the set of names that exist.
#
# Newest first, so that on a machine with no ICU installed at all apt reaches
# for the newest name its archive actually has.
deb_icu_alternation() {
    local v out=""

    for ((v = DEB_ICU_MAX; v >= DEB_ICU_MIN; v--)); do
        out+="${out:+ | }libicu$v"
    done

    printf '%s' "$out"
}

# resolve_deb_depends: print DEB_DEPENDS with the @ICU@ token replaced by the
# generated alternation.
#
# The substitution lives here rather than in config.sh because config.sh is
# sourced before any function is defined and has to stay pure assignments.
resolve_deb_depends() {
    printf '%s' "${DEB_DEPENDS/@ICU@/$(deb_icu_alternation)}"
}

# check_icu_alternation: warn if this machine's own ICU falls outside the
# declared range.
#
# ICU is dlopen'd, so it appears in no linker metadata, --show-deps can never
# see it, and nothing else in the build looks at the ICU dependency at all.
# This is the one cheap check available: the build machine will eventually be
# upgraded past DEB_ICU_MAX, and that is the last moment the range can be
# widened by someone other than a user who cannot install the package.
#
# It warns and never dies. What ICU this machine happens to have says nothing
# about what the package is allowed to declare -- a package built on a host
# with no ICU at all is perfectly valid.
check_icu_alternation() {
    local entry version

    entry="$(library_soname_and_path libicuuc)"
    [[ -z "$entry" ]] && return 0

    version="${entry%% *}"
    version="${version##*.so.}"

    if (( version < DEB_ICU_MIN || version > DEB_ICU_MAX )); then
        warn "This machine has ICU $version, which is outside DEB_ICU_MIN..DEB_ICU_MAX ($DEB_ICU_MIN..$DEB_ICU_MAX)."
        warn "The .deb being built would not install here. Widen the range in config.sh."
    fi
}

# write_deb_control: create the DEBIAN control directory inside the install
# tree -- the control file itself plus the maintainer scripts that refresh the
# desktop, MIME and icon caches.
write_deb_control() {
    local debian_dir="$TREE_DIR/DEBIAN"
    mkdir -p "$debian_dir"

    # Installed-Size is in KiB and is what apt shows as "After this operation,
    # N MB of additional disk space will be used".
    local installed_size
    installed_size="$(du -sk --exclude=DEBIAN "$TREE_DIR" | cut -f1)"

    {
        printf 'Package: %s\n'       "$PACKAGE_NAME"
        printf 'Version: %s\n'       "$DEB_VERSION"
        printf 'Section: %s\n'       "$DEB_SECTION"
        printf 'Priority: optional\n'
        printf 'Architecture: %s\n'  "$DEB_ARCH"
        printf 'Depends: %s\n'       "$DEB_DEPENDS"
        [[ -n "$DEB_RECOMMENDS" ]] && printf 'Recommends: %s\n' "$DEB_RECOMMENDS"
        printf 'Installed-Size: %s\n' "$installed_size"
        printf 'Maintainer: %s\n'    "$PACKAGE_MAINTAINER"
        printf 'Homepage: %s\n'      "$PACKAGE_URL"
        printf 'Description: %s\n'   "$PACKAGE_SUMMARY"
        deb_description
    } > "$debian_dir/control"

    write_maintainer_script "$debian_dir/postinst" postinst
    write_maintainer_script "$debian_dir/postrm"   postrm
}

# deb_sources_content: print the deb822 sources file the .deb configures.
#
# Architectures is deliberately absent: apt uses the host architecture, and
# naming one here would have to be revisited the day an arm64 package appears.
# Enabled is written out explicitly even though yes is the default, so that
# someone who wants to keep the configuration but stop following the repository
# has an obvious line to change.
deb_sources_content() {
    cat <<EOF
$REPO_MARKER
Types: deb
URIs: $PUBLISH_BASE_URL/$DEB_REPO_SUBDIR
Suites: $PACKAGE_SUITES
Components: $DEB_COMPONENT
Enabled: yes
Signed-By: $KEYRING_INSTALL_DIR/$KEYRING_BASENAME.gpg
EOF
}

# rpm_repo_content: print the .repo file the .rpm configures.
#
# \$basearch is a dnf variable expanded on the user's machine, so a repository
# that grows an aarch64 directory later needs no change to what is already
# installed. It has to reach the file literally, hence the escape.
rpm_repo_content() {
    local beta_enabled=0
    [[ "$PACKAGE_SUITES" == *"$BETA_CHANNEL"* ]] && beta_enabled=1

    cat <<EOF
$REPO_MARKER

[$PACKAGE_NAME]
name=$REPO_ORIGIN
baseurl=$PUBLISH_BASE_URL/$RPM_REPO_SUBDIR/$STABLE_CHANNEL/\$basearch/
enabled=1
gpgcheck=1
repo_gpgcheck=1
gpgkey=file://$KEYRING_INSTALL_DIR/$KEYRING_BASENAME.asc
metadata_expire=6h

[$PACKAGE_NAME-$BETA_CHANNEL]
name=$REPO_ORIGIN ($BETA_CHANNEL)
baseurl=$PUBLISH_BASE_URL/$RPM_REPO_SUBDIR/$BETA_CHANNEL/\$basearch/
enabled=$beta_enabled
gpgcheck=1
repo_gpgcheck=1
gpgkey=file://$KEYRING_INSTALL_DIR/$KEYRING_BASENAME.asc
metadata_expire=6h
EOF
}

# freedesktop_refresh_body: print the cache-refresh commands shared by the .deb
# maintainer scripts.
#
# Every command is guarded by command -v and by "|| true": these caches are a
# convenience, and a package that fails to install because an optional cache
# tool is missing on a minimal system would be far worse than a stale menu.
freedesktop_refresh_body() {
    cat <<'EOF'
    if command -v update-desktop-database >/dev/null 2>&1; then
        update-desktop-database -q /usr/share/applications || true
    fi
    if command -v update-mime-database >/dev/null 2>&1; then
        update-mime-database /usr/share/mime >/dev/null 2>&1 || true
    fi
    if command -v gtk-update-icon-cache >/dev/null 2>&1; then
        gtk-update-icon-cache -q -f /usr/share/icons/hicolor >/dev/null 2>&1 || true
    fi
EOF

    if [[ "$INSTALL_FONTS" == "true" ]]; then
        font_cache_refresh_body "true"
    fi
}

# font_cache_refresh_body: print the command that rebuilds the system fontconfig
# cache, so the Roboto fonts are visible -- or, after removal, gone -- without
# waiting for anything else to notice. $1 is the shell command that does
# nothing successfully: "true" for a dpkg script, ":" for an rpm scriptlet.
#
# -s rebuilds only the system-wide caches, never root's own per-user one. The
# whole system cache rather than just FONT_INSTALL_DIR: the new directory also
# changes its parent, and a stale parent cache would leave every program
# rescanning /usr/share/fonts at startup until something else refreshed it.
#
# Belt and braces on both families: Debian's fontconfig package has a dpkg
# trigger on /usr/share/fonts, and Fedora's has an rpm file trigger, that do the
# same thing. Not every derivative keeps them, and doing it twice costs a second.
font_cache_refresh_body() {
    cat <<EOF
    if command -v fc-cache >/dev/null 2>&1; then
        fc-cache -s >/dev/null 2>&1 || $1
    fi
EOF
}

# deb_repo_helpers: print the repository helpers for the .deb maintainer script
# of kind $1. Only the postinst needs to be able to write the file; the postrm
# only ever has to recognise it.
#
# DPKG_ROOT is set by dpkg when it installs into a directory other than /, and a
# maintainer script is expected to honour it. Respecting it here is also what
# makes these scripts testable without root: point DPKG_ROOT at a temporary
# directory and the whole thing can be driven through every case.
deb_repo_helpers() {
    cat <<EOF

REPO_FILE="\${DPKG_ROOT:-}/etc/apt/sources.list.d/$PACKAGE_NAME.sources"
REPO_MARKER='$REPO_MARKER'

# repo_is_managed: true while the marker line is still the first line of the
# file, which is what says the package still owns it.
repo_is_managed() {
    [ -f "\$REPO_FILE" ] && head -n 1 "\$REPO_FILE" | grep -qF "\$REPO_MARKER"
}
EOF

    [[ "$1" == "postinst" ]] || return 0

    cat <<EOF

write_repo_file() {
    mkdir -p "\$(dirname "\$REPO_FILE")"
    cat > "\$REPO_FILE" <<'PPREPOEOF'
$(deb_sources_content)
PPREPOEOF
    chmod 0644 "\$REPO_FILE"
}
EOF
}

# write_maintainer_script: write the Debian maintainer script of kind $2
# (postinst or postrm) at path $1.
#
# The two scripts share the cache refresh but not the repository handling, which
# is why this cannot be one body with a different case label.
write_maintainer_script() {
    local path="$1" kind="$2" actions

    case "$kind" in
        postinst) actions="configure" ;;
        postrm)   actions="remove|upgrade|purge" ;;
        *)        die "write_maintainer_script: unknown script kind '$kind'" ;;
    esac

    {
        cat <<EOF
#!/bin/sh
# Refresh the freedesktop caches so the menu entry, the icon, the .ppen file
# association and the bundled fonts appear without the user logging out, and
# keep the Purple Pen repository configured. Generated by
# build-linux-packages.sh -- do not edit.
set -e
EOF

        if [[ "$SETUP_REPO" == "true" ]]; then
            deb_repo_helpers "$kind"
        fi

        printf '\ncase "$1" in\n%s)\n' "$actions"
        freedesktop_refresh_body
        printf '    ;;\nesac\n'

        if [[ "$SETUP_REPO" == "true" ]]; then
            if [[ "$kind" == "postinst" ]]; then
                # Written when there is no file yet, or when the one there is
                # still ours. That covers a first install, an upgrade, a
                # reinstall after removal, and switching channels by installing
                # the other package -- while leaving a file alone the moment
                # someone has deleted the marker to take it over.
                cat <<'EOF'

case "$1" in
configure)
    if [ ! -f "$REPO_FILE" ] || repo_is_managed; then
        write_repo_file
    fi
    ;;
esac
EOF
            else
                # Removed on remove as well as on purge, and never on upgrade.
                #
                # The keyring is an ordinary package file, so it goes away on
                # remove. A sources file left behind would then point at a
                # missing key and make every later "apt update" fail with "the
                # following signatures couldn't be verified" -- a broken system
                # from having once installed Purple Pen. Removing it on upgrade
                # instead would delete the file between the old postrm and the
                # new postinst, for no gain.
                cat <<'EOF'

case "$1" in
remove|purge)
    if repo_is_managed; then
        rm -f "$REPO_FILE"
    fi
    ;;
esac
EOF
            fi
        fi

        printf '\nexit 0\n'
    } > "$path"

    chmod 0755 "$path"
}

# build_deb: package the install tree with dpkg-deb.
build_deb() {
    step "Building the .deb"

    if [[ "$BUILD_DEB" != "true" ]]; then
        info "Skipped."
        return
    fi

    # The ICU alternation is generated rather than stored, so expand it before
    # the control file is written, and sanity-check the range while we are here.
    DEB_DEPENDS="$(resolve_deb_depends)"
    check_icu_alternation

    write_deb_control

    DEB_FILE="$OUTPUT_DIR/${PACKAGE_NAME}_${DEB_VERSION}_${DEB_ARCH}.deb"
    rm -f "$DEB_FILE"

    # --root-owner-group records every file as owned by root:root rather than
    # by whoever ran the build. Without it the package installs files owned by
    # a uid that means nothing on the target machine, and dpkg-deb warns.
    dpkg-deb --root-owner-group --build "$TREE_DIR" "$DEB_FILE" >/dev/null \
        || die "dpkg-deb failed to build the package."

    # DEBIAN/ is a dpkg-only control directory. Remove it now so the same tree
    # can be handed to rpmbuild without it being packaged as installable files.
    rm -rf "$TREE_DIR/DEBIAN"

    info "Wrote $(basename "$DEB_FILE") ($(du -h "$DEB_FILE" | cut -f1 | tr -d ' '))"
}

# ---------------------------------------------------------------------------
# Step 5b: the .rpm
# ---------------------------------------------------------------------------

# rpm_requires_lines: print one "Requires:" line per comma-separated entry in
# $1, which is the form rpm wants.
rpm_requires_lines() {
    local keyword="$1" list="$2" entry
    [[ -n "$list" ]] || return 0
    printf '%s' "$list" | tr ',' '\n' | while IFS= read -r entry; do
        entry="$(printf '%s' "$entry" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
        [[ -n "$entry" ]] && printf '%s: %s\n' "$keyword" "$entry"
    done
}

# write_spec: generate the RPM spec file.
#
# The spec deliberately turns off most of rpm's automation, because everything
# it would do is either wrong or already done:
#
#   AutoReqProv: no       rpm would scan the ~90 bundled .so files and generate
#                         both Provides for them (polluting the global soname
#                         namespace with libSkiaSharp.so and friends) and
#                         Requires for every symbol version they reference.
#                         The dependencies are declared explicitly instead.
#   debug_package %{nil}  there are no sources to extract debuginfo from.
#   __os_install_post     the brp-* scripts would strip the bundled binaries,
#     %{nil}              which breaks the .NET runtime's own integrity, and
#                         rewrite shebangs in files that are not scripts.
#   _build_id_links none  rpm >= 4.13 otherwise wants a build-id link for every
#                         ELF file, and refuses when two of them collide.
# rpm_repo_setup_scriptlet: print the %post fragment that configures the
# repository and trusts the signing key.
#
# rpm --import rather than leaving it to dnf's own prompt: the key is already on
# disk at this point, and a user who downloaded a package from the web site has
# no reason to be quizzed about a fingerprint before their first update works.
# Guarded with "|| :" so that a failure can never turn a working install into a
# failed one -- gpgkey= still names the same file, so dnf can import it itself.
rpm_repo_setup_scriptlet() {
    cat <<EOF
REPO_FILE=/etc/yum.repos.d/$PACKAGE_NAME.repo
REPO_MARKER='$REPO_MARKER'

if [ ! -f "\$REPO_FILE" ] || head -n 1 "\$REPO_FILE" | grep -qF "\$REPO_MARKER"; then
    mkdir -p /etc/yum.repos.d
    cat > "\$REPO_FILE" <<'PPREPOEOF'
$(rpm_repo_content)
PPREPOEOF
    chmod 0644 "\$REPO_FILE"
fi

rpm --import $KEYRING_INSTALL_DIR/$KEYRING_BASENAME.asc >/dev/null 2>&1 || :
EOF
}

# rpm_repo_removal_scriptlet: print the %postun fragment that takes the
# repository configuration away again.
#
# Only when the marker line says the file is still ours, and -- because the
# caller wraps this in the existing "if [ \$1 -eq 0 ]" -- only on a real removal
# rather than on the removal half of an upgrade.
rpm_repo_removal_scriptlet() {
    cat <<EOF
    REPO_FILE=/etc/yum.repos.d/$PACKAGE_NAME.repo
    REPO_MARKER='$REPO_MARKER'
    if [ -f "\$REPO_FILE" ] && head -n 1 "\$REPO_FILE" | grep -qF "\$REPO_MARKER"; then
        rm -f "\$REPO_FILE"
    fi
EOF
}

write_spec() {
    local spec="$1"

    # Precomputed rather than inlined as a conditional inside the heredoc, so
    # that the %files list stays a plain substitution with no command whose
    # exit status could interact with set -e.
    local mime_files_line=""
    if [[ "$REGISTER_MIME_TYPE" == "true" ]]; then
        mime_files_line="/usr/share/mime/packages/$PACKAGE_NAME.xml"
    fi

    # Both key forms in one glob, the same way the icons are listed.
    #
    # The /usr/share/keyrings directory itself is deliberately NOT claimed with
    # %dir. Owning a directory another package might also own risks a file
    # conflict on install; the cost of not owning it is an empty directory left
    # behind after removal, which nothing minds.
    local keyring_files_line=""
    local repo_setup_block=""
    local repo_removal_block=""
    if [[ "$SETUP_REPO" == "true" ]]; then
        keyring_files_line="$KEYRING_INSTALL_DIR/$KEYRING_BASENAME.*"
        repo_setup_block="$(rpm_repo_setup_scriptlet)"
        repo_removal_block="$(rpm_repo_removal_scriptlet)"
    fi

    # The font directory is the package's own, so it is listed as a whole: rpm
    # then owns the directory and every font in it, and removes both. Its parent
    # is shared with other packages and is not claimed, for the reason above.
    #
    # The cache refresh goes in %posttrans rather than %post. On an upgrade, %post
    # runs before the old package's files are erased, so a font dropped from the
    # new version would still be on disk; %posttrans runs once the whole
    # transaction is done, on a fresh install and an upgrade alike.
    local font_files_lines=""
    local font_posttrans_block=""
    local font_removal_block=""
    if [[ "$INSTALL_FONTS" == "true" ]]; then
        font_files_lines="$FONT_INSTALL_DIR
%license /usr/share/doc/$PACKAGE_NAME/$FONT_LICENSE_DOC"
        font_posttrans_block="%posttrans
$(font_cache_refresh_body ":")"
        font_removal_block="$(font_cache_refresh_body ":")"
    fi

    cat > "$spec" <<EOF
# $PACKAGE_NAME.spec -- generated by build-linux-packages.sh. Do not edit.
#
# The package contents are not built here; %install copies the tree that the
# build script has already assembled and verified.

%global debug_package %{nil}
%global __os_install_post %{nil}
%global _build_id_links none

Name:           $PACKAGE_NAME
Version:        $RPM_VERSION
Release:        $PACKAGE_RELEASE
Summary:        $PACKAGE_SUMMARY
License:        $PACKAGE_LICENSE
URL:            $PACKAGE_URL
Vendor:         $PACKAGE_VENDOR
Group:          $RPM_GROUP
AutoReqProv:    no
$(rpm_requires_lines "Requires" "$RPM_REQUIRES")
$(rpm_requires_lines "Recommends" "$RPM_RECOMMENDS")

%description
$(printf '%s\n' "$PACKAGE_DESCRIPTION" | fold -s -w 76 | sed 's/[[:space:]]*$//')

%install
rm -rf %{buildroot}
mkdir -p %{buildroot}
cp -a %{_stagetree}/. %{buildroot}/
# Belt and braces: DEBIAN/ is dpkg's control directory and must never be
# installed. build_deb removes it, but a partial run could leave it behind.
rm -rf %{buildroot}/DEBIAN

%files
%defattr(-,root,root,-)
$INSTALL_PREFIX
/usr/bin/$PACKAGE_NAME
/usr/share/applications/$PACKAGE_NAME.desktop
/usr/share/metainfo/$APPSTREAM_ID.metainfo.xml
/usr/share/icons/hicolor/*/apps/$PACKAGE_NAME.*
/usr/share/pixmaps/$PACKAGE_NAME.png
$mime_files_line
$keyring_files_line
$font_files_lines
%dir /usr/share/doc/$PACKAGE_NAME
%license /usr/share/doc/$PACKAGE_NAME/copyright

%post
# Refresh the freedesktop caches. Guarded so a minimal system without them
# still installs cleanly.
if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database -q /usr/share/applications || :
fi
if command -v update-mime-database >/dev/null 2>&1; then
    update-mime-database /usr/share/mime >/dev/null 2>&1 || :
fi
if command -v gtk-update-icon-cache >/dev/null 2>&1; then
    gtk-update-icon-cache -q -f /usr/share/icons/hicolor >/dev/null 2>&1 || :
fi
$repo_setup_block

$font_posttrans_block

%postun
if [ \$1 -eq 0 ]; then
$font_removal_block
    if command -v update-desktop-database >/dev/null 2>&1; then
        update-desktop-database -q /usr/share/applications || :
    fi
    if command -v update-mime-database >/dev/null 2>&1; then
        update-mime-database /usr/share/mime >/dev/null 2>&1 || :
    fi
    if command -v gtk-update-icon-cache >/dev/null 2>&1; then
        gtk-update-icon-cache -q -f /usr/share/icons/hicolor >/dev/null 2>&1 || :
    fi
$repo_removal_block
fi

%changelog
* $(LC_ALL=C date '+%a %b %d %Y') $PACKAGE_MAINTAINER - $RPM_VERSION-$PACKAGE_RELEASE
- Purple Pen $FULL_VERSION
EOF
}

# build_rpm: package the install tree with rpmbuild.
build_rpm() {
    step "Building the .rpm"

    if [[ "$BUILD_RPM" != "true" ]]; then
        info "Skipped."
        return
    fi

    local rpm_top="$BUILD_DIR/rpmbuild"
    local spec="$rpm_top/SPECS/$PACKAGE_NAME.spec"

    rm -rf "$rpm_top"
    mkdir -p "$rpm_top"/{BUILD,BUILDROOT,RPMS,SOURCES,SPECS,SRPMS}

    write_spec "$spec"

    # --target sets the architecture recorded in the package, which matters
    # when cross-building (linux-arm64 on an x86-64 machine). _binary_payload
    # pins xz compression: rpm 4.14+ defaults to zstd, which rpm on older
    # distributions such as RHEL 7/8 cannot read.
    rpmbuild -bb "$spec" \
        --define "_topdir $rpm_top" \
        --define "_stagetree $TREE_DIR" \
        --define "_binary_payload w7.xzdio" \
        --target "$RPM_ARCH" \
        --quiet \
        || die "rpmbuild failed to build the package."

    local built
    built="$(find "$rpm_top/RPMS" -name '*.rpm' -type f | head -1)"
    [[ -n "$built" ]] || die "rpmbuild reported success but produced no .rpm."

    RPM_FILE="$OUTPUT_DIR/$(basename "$built")"
    rm -f "$RPM_FILE"
    cp "$built" "$RPM_FILE"

    info "Wrote $(basename "$RPM_FILE") ($(du -h "$RPM_FILE" | cut -f1 | tr -d ' '))"
}

# ---------------------------------------------------------------------------
# Step 5c: the AppImage
# ---------------------------------------------------------------------------

# ensure_appimagetool: settle on the appimagetool binary to use, downloading and
# verifying it if necessary. Sets APPIMAGETOOL to an executable path.
#
# Preference order is an explicitly configured path, then one already on PATH,
# then a pinned download cached under APPIMAGE_CACHE_DIR. The download is
# checked against a SHA-256 recorded in config.sh rather than merely fetched
# over TLS: a git tag can be moved and a release asset can be replaced, so the
# hash is the only thing that actually pins what gets executed.
ensure_appimagetool() {
    if [[ -n "$APPIMAGETOOL" ]]; then
        [[ -x "$APPIMAGETOOL" ]] \
            || die "APPIMAGETOOL is set to '$APPIMAGETOOL', which is not an executable file."
        info "Using appimagetool from APPIMAGETOOL: $APPIMAGETOOL"
        return
    fi

    if command -v appimagetool >/dev/null 2>&1; then
        APPIMAGETOOL="$(command -v appimagetool)"
        info "Using appimagetool from PATH: $APPIMAGETOOL"
        return
    fi

    # Indirect lookup: the hash is recorded per architecture because each
    # asset is a different binary.
    local hash_var="APPIMAGETOOL_SHA256_${APPIMAGE_ARCH}"
    local expected="${!hash_var:-}"

    [[ -n "$expected" ]] || die "No appimagetool SHA-256 is recorded for $APPIMAGE_ARCH.

Rather than download and execute an unverified binary, the build stops here.
Fetch the asset, check it, and record its hash in config.sh as
${hash_var}:

    curl -sSL $APPIMAGETOOL_URL_BASE/$APPIMAGETOOL_VERSION/appimagetool-$APPIMAGE_ARCH.AppImage | sha256sum

Or install appimagetool yourself and point APPIMAGETOOL at it."

    local cached="$APPIMAGE_CACHE_DIR/appimagetool-$APPIMAGETOOL_VERSION-$APPIMAGE_ARCH.AppImage"

    if [[ -f "$cached" ]] && sha256_matches "$cached" "$expected"; then
        APPIMAGETOOL="$cached"
        info "Using cached appimagetool $APPIMAGETOOL_VERSION"
        return
    fi

    local url="$APPIMAGETOOL_URL_BASE/$APPIMAGETOOL_VERSION/appimagetool-$APPIMAGE_ARCH.AppImage"
    local tmp="$cached.partial"

    mkdir -p "$APPIMAGE_CACHE_DIR"
    rm -f "$tmp"

    info "Downloading appimagetool $APPIMAGETOOL_VERSION for $APPIMAGE_ARCH"
    curl -fsSL --retry 3 --retry-delay 2 -o "$tmp" "$url" \
        || { rm -f "$tmp"; die "Failed to download appimagetool from $url"; }

    # Downloaded to a .partial name and only renamed after the hash checks out,
    # so an interrupted or tampered download can never be picked up as a valid
    # cache entry by a later run.
    if ! sha256_matches "$tmp" "$expected"; then
        local actual
        actual="$(sha256sum "$tmp" | awk '{print $1}')"
        rm -f "$tmp"
        die "appimagetool failed its checksum, so it has NOT been run.

    expected  $expected
    actual    $actual
    from      $url

Either the release asset was replaced upstream, or the download was tampered
with. Verify the asset by hand before updating ${hash_var} in config.sh."
    fi

    chmod +x "$tmp"
    mv "$tmp" "$cached"
    APPIMAGETOOL="$cached"
    info "Verified and cached appimagetool $APPIMAGETOOL_VERSION"
}

# sha256_matches: succeed if file $1 has SHA-256 $2.
sha256_matches() {
    local actual
    actual="$(sha256sum "$1" 2>/dev/null | awk '{print $1}')" || return 1
    [[ "$actual" == "$2" ]]
}

# appimagetool_runner: work out how appimagetool has to be invoked, and set
# APPIMAGETOOL_ENV to any environment it needs.
#
# appimagetool is itself an AppImage, so it normally mounts itself with FUSE.
# That fails on machines with no /dev/fuse or no libfuse -- containers, CI
# runners and some WSL setups -- with an error about libfuse.so.2 that looks
# like a problem with the build rather than with the tool. Setting
# APPIMAGE_EXTRACT_AND_RUN makes the runtime unpack itself to a temporary
# directory instead, which always works and costs a second.
#
# Probed with --version rather than guessed from whether /dev/fuse exists,
# because the device node being present says nothing about whether the
# right libfuse is installed.
appimagetool_runner() {
    APPIMAGETOOL_ENV=()

    if "$APPIMAGETOOL" --version >/dev/null 2>&1; then
        return
    fi

    if APPIMAGE_EXTRACT_AND_RUN=1 "$APPIMAGETOOL" --version >/dev/null 2>&1; then
        APPIMAGETOOL_ENV=(APPIMAGE_EXTRACT_AND_RUN=1)
        info "FUSE is unavailable; running appimagetool in extract-and-run mode"
        return
    fi

    die "appimagetool cannot run on this machine, with or without FUSE.

    $APPIMAGETOOL --version

failed both directly and with APPIMAGE_EXTRACT_AND_RUN=1. Run that by hand to
see the underlying error."
}

# library_soname_and_path: print "<soname> <path>" for the highest-versioned
# installed library whose name starts with $1, or nothing if there is none.
#
# ldconfig's cache is used rather than globbing a guessed directory, because
# the multiarch layout differs between distributions (/usr/lib/x86_64-linux-gnu
# on Debian, /usr/lib64 on Fedora) and the cache is authoritative on all of
# them.
library_soname_and_path() {
    ldconfig -p 2>/dev/null \
        | awk -v n="$1" '$1 ~ "^"n"\\.so\\.[0-9]+$" { print $1, $NF }' \
        | sort -V | tail -1
}

# bundle_libraries: copy the libraries named in $2 into the AppDir's usr/lib at
# the version $1 resolves to. $1 is the library whose version governs the set,
# $2 the space-separated list to copy. $3 is a label for messages.
#
# Copying is done with cp -L and the file is named after its SONAME, not after
# whatever the file on disk is called. Distributions ship the real library as
# libicuuc.so.70.1 with libicuuc.so.70 a symlink to it, and .NET dlopens the
# SONAME -- so a naive copy of the resolved file would land as a name nothing
# ever looks for.
bundle_libraries() {
    local governing="$1" libraries="$2" label="$3"
    local libdir="$APPDIR_PATH/usr/lib"
    local entry soname path version lib copied=0

    entry="$(library_soname_and_path "$governing")"
    if [[ -z "$entry" ]]; then
        warn "$governing is not installed on this machine, so no $label was bundled."
        warn "The AppImage will then depend on the host providing it."
        return
    fi

    soname="${entry%% *}"
    version="${soname##*.so.}"

    mkdir -p "$libdir"

    for lib in $libraries; do
        soname="$lib.so.$version"
        path="$(ldconfig -p 2>/dev/null | awk -v s="$soname" '$1 == s { print $NF; exit }')"

        if [[ -z "$path" || ! -f "$path" ]]; then
            die "Cannot bundle $label: $soname is missing from this machine.

$governing resolved to version $version, so every library in the set is
expected at that same version. Install the matching development or runtime
package, or set the corresponding BUNDLE_* option to false."
        fi

        cp -L "$path" "$libdir/$soname"
        chmod 0644 "$libdir/$soname"
        copied=$((copied + 1))
    done

    info "Bundled $copied $label libraries (version $version, $(dir_size "$libdir") total)"
}

# build_appdir: assemble the AppDir that appimagetool turns into the AppImage.
#
# It starts as a copy of the very same install tree the .deb and .rpm are built
# from, so all three ship byte-identical application content and a bug cannot
# appear in one format but not the others. Everything below is what an AppImage
# needs on top of that.
build_appdir() {
    APPDIR_PATH="$BUILD_DIR/$APP_NAME.AppDir"

    rm -rf "$APPDIR_PATH"
    cp -a "$TREE_DIR" "$APPDIR_PATH"

    # /usr/bin/purplepen is an ABSOLUTE symlink into /opt, which is right for a
    # package that really installs there and meaningless inside an AppImage --
    # it would resolve against the host's filesystem, not the mounted image.
    # AppRun invokes the executable by its real path instead.
    rm -f "$APPDIR_PATH/usr/bin/$PACKAGE_NAME"
    rmdir "$APPDIR_PATH/usr/bin" 2>/dev/null || true

    # The repository signing key goes the same way. An AppImage has no
    # maintainer script and configures no package manager, so the key inside one
    # would never be used by anything -- it would only invite the question of
    # what it is doing there.
    rm -f "$APPDIR_PATH$KEYRING_INSTALL_DIR/$KEYRING_BASENAME".*
    rmdir "$APPDIR_PATH$KEYRING_INSTALL_DIR" 2>/dev/null || true

    # And the system copy of the Roboto fonts, for the same reason: nothing
    # inside an AppImage is ever installed, and fontconfig does not look inside
    # a mounted image. The application still has its own copy in its fonts
    # directory under $INSTALL_PREFIX.
    # The fonts' license stays, since that copy still ships.
    rm -rf "${APPDIR_PATH:?}$FONT_INSTALL_DIR"
    rmdir -p "$(dirname "$APPDIR_PATH$FONT_INSTALL_DIR")" 2>/dev/null || true

    # AppRun is the entry point the runtime executes.
    render_template "$APPRUN_TEMPLATE" "$APPDIR_PATH/AppRun"
    chmod 0755 "$APPDIR_PATH/AppRun"

    # The desktop entry is re-rendered rather than reused, to add the
    # X-AppImage-* keys that integration tools read. It is written to BOTH the
    # AppDir root, where the AppImage specification requires it and where
    # appimagetool looks, and usr/share/applications, which is where a daemon
    # like appimaged copies it from when integrating.
    local desktop="$APPDIR_PATH/usr/share/applications/$PACKAGE_NAME.desktop"
    EXTRA_DESKTOP_KEYS="X-AppImage-Version=$UPSTREAM_VERSION"
    render_template "$DESKTOP_TEMPLATE" "$desktop"
    EXTRA_DESKTOP_KEYS=""
    cp "$desktop" "$APPDIR_PATH/$PACKAGE_NAME.desktop"

    if command -v desktop-file-validate >/dev/null 2>&1; then
        desktop-file-validate "$APPDIR_PATH/$PACKAGE_NAME.desktop" \
            || die "The AppImage desktop entry is not valid."
    fi

    # The icon has to exist at the AppDir root under exactly the name the
    # desktop entry's Icon= key gives, in addition to the hicolor copies
    # already present from the install tree.
    cp "$ICON_DIR/$ICON_FAMILY.256x256.png" "$APPDIR_PATH/$PACKAGE_NAME.png"

    # .DirIcon is what file managers show for the AppImage itself. A relative
    # symlink, never absolute: the AppDir is mounted at an unpredictable path.
    ln -sf "$PACKAGE_NAME.png" "$APPDIR_PATH/.DirIcon"

    # The AppStream metainfo arrived with the tree, under the name the packages
    # use. It is renamed rather than rendered again, because the AppDir must
    # carry exactly ONE of them: two files declaring the same component id is a
    # duplicate component as far as AppStream is concerned, and the copy that
    # came from the tree has already been checked.
    #
    # The name appimagetool looks for is the desktop entry's, not the component
    # id's -- it reports the metadata as missing otherwise, however correct the
    # file inside is. The id inside stays reverse-DNS either way, matching the
    # macOS bundle identifier, and <launchable> ties it back to the desktop
    # entry.
    mv "$APPDIR_PATH/usr/share/metainfo/$APPSTREAM_ID.metainfo.xml" \
       "$APPDIR_PATH/usr/share/metainfo/$PACKAGE_NAME.appdata.xml"

    if [[ "$BUNDLE_ICU" == "true" ]]; then
        bundle_libraries libicuuc "$ICU_LIBRARIES" "ICU"
    else
        warn "ICU is not bundled. The AppImage will fail to start on a host with"
        warn "no ICU installed -- .NET treats that as fatal, not as degraded."
    fi

    if [[ "$BUNDLE_OPENSSL" == "true" ]]; then
        bundle_libraries libssl "$OPENSSL_LIBRARIES" "OpenSSL"
    fi

    info "AppDir is $(count_files "$APPDIR_PATH") files ($(dir_size "$APPDIR_PATH"))"
}

# build_appimage: produce the .AppImage from the AppDir.
build_appimage() {
    step "Building the AppImage"

    if [[ "$BUILD_APPIMAGE" != "true" ]]; then
        info "Skipped."
        return
    fi

    ensure_appimagetool
    appimagetool_runner
    build_appdir

    # Built inside BUILD_DIR and copied out, for the same reason the .rpm is:
    # the output directory may be a Windows drive that cannot store the
    # executable bit, and an AppImage that is not executable is useless.
    local staged="$BUILD_DIR/$APPIMAGE_BASENAME"
    rm -f "$staged"

    # ARCH is how appimagetool decides which runtime to embed; it refuses to
    # guess when the AppDir contains binaries for more than one architecture,
    # which ours does not, but setting it explicitly also makes cross-building
    # work.
    # --no-appstream, because appimagetool's copy of this check cannot pass and
    # is redundant.
    #
    # appimagetool looks for the metainfo under the DESKTOP ENTRY's name and
    # reports the metadata as missing under any other, while AppStream requires
    # it be named after the COMPONENT ID and reports
    # "metainfo-filename-cid-mismatch" otherwise. Both cannot hold at once, and
    # appimagetool treats appstreamcli's warning as fatal, so with appstreamcli
    # installed the build fails on a file that is perfectly correct. The naming
    # is settled in appimagetool's favour here, since it is the tool that has to
    # find the file, and the validation is done in render_appstream_metainfo
    # instead, on the identical copy whose name AppStream is happy with.
    local tool_args=(--no-appstream "$APPDIR_PATH" "$staged")

    # Without this, appimagetool downloads the runtime from the type2-runtime
    # "continuous" release on every build -- so a cached appimagetool is still
    # not enough to build offline, and the embedded runtime is whatever was
    # published that day.
    if [[ -n "$APPIMAGE_RUNTIME_FILE" ]]; then
        [[ -f "$APPIMAGE_RUNTIME_FILE" ]] \
            || die "APPIMAGE_RUNTIME_FILE is set to '$APPIMAGE_RUNTIME_FILE', which does not exist."
        tool_args=(--runtime-file "$APPIMAGE_RUNTIME_FILE" "${tool_args[@]}")
        info "Embedding the runtime from $APPIMAGE_RUNTIME_FILE"
    fi

    env "${APPIMAGETOOL_ENV[@]}" ARCH="$APPIMAGE_ARCH" \
        "$APPIMAGETOOL" "${tool_args[@]}" \
        || die "appimagetool failed to build the AppImage.

If it failed downloading the runtime, this build needs network access even
though appimagetool itself is cached. Set APPIMAGE_RUNTIME_FILE to a
pre-fetched runtime to build offline (see config.sh)."

    [[ -f "$staged" ]] || die "appimagetool reported success but produced no AppImage."
    chmod 0755 "$staged"

    APPIMAGE_FILE="$OUTPUT_DIR/$APPIMAGE_BASENAME"
    rm -f "$APPIMAGE_FILE"
    cp -a "$staged" "$APPIMAGE_FILE"
    APPIMAGE_STAGED="$staged"

    info "Wrote $APPIMAGE_BASENAME ($(du -h "$staged" | cut -f1 | tr -d ' '))"
}

# ---------------------------------------------------------------------------
# Step 6: verify the finished packages
# ---------------------------------------------------------------------------

# verify_deb: inspect the built .deb and fail on anything that would not work
# on a user's machine.
#
# Checking the finished archive rather than the staging tree is the point: it
# is the only way to catch something that dpkg-deb itself changed or dropped.
verify_deb() {
    [[ "$BUILD_DEB" == "true" ]] || return 0

    local contents
    contents="$(dpkg-deb --contents "$DEB_FILE")" \
        || die "dpkg-deb could not read back the package it just built."

    # The executable must be executable, or the package installs and then fails
    # to launch with "Permission denied".
    printf '%s\n' "$contents" | grep -qE "^-rwxr-xr-x .*\.$INSTALL_PREFIX/$APP_NAME\$" \
        || die "$INSTALL_PREFIX/$APP_NAME is missing or not mode 0755 in the .deb."

    # A group- or world-writable file in a package installed as root is a local
    # privilege escalation. This is what catches a build staged on a filesystem
    # that cannot store permissions.
    #
    # In the ls-style mode string, character 5 is the group write bit and
    # character 8 is the other write bit (counting the type character as 0).
    # The leading [-d] excludes symlinks, whose mode is always lrwxrwxrwx and
    # carries no meaning of its own.
    local writable
    writable="$(printf '%s\n' "$contents" | grep -cE '^[-d](.{4}w|.{7}w)' || true)"
    [[ "$writable" -eq 0 ]] \
        || die "$writable file(s) in the .deb are group- or world-writable.
This usually means the build was staged on a filesystem that does not store
Unix permissions. Set BUILD_DIR to a native Linux filesystem."

    # The launcher must be a symlink pointing into the payload.
    printf '%s\n' "$contents" | grep -q "usr/bin/$PACKAGE_NAME -> $INSTALL_PREFIX/$APP_NAME\$" \
        || die "/usr/bin/$PACKAGE_NAME is not a symlink to $INSTALL_PREFIX/$APP_NAME in the .deb."

    printf '%s\n' "$contents" | grep -q "usr/share/applications/$PACKAGE_NAME.desktop\$" \
        || die "The desktop entry is missing from the .deb."

    printf '%s\n' "$contents" | grep -q "usr/share/metainfo/$APPSTREAM_ID.metainfo.xml\$" \
        || die "The AppStream metainfo is missing from the .deb."

    if [[ "$INSTALL_FONTS" == "true" ]]; then
        local deb_fonts
        deb_fonts="$(printf '%s\n' "$contents" | grep -cE "^-rw-r--r-- .*\.$FONT_INSTALL_DIR/Roboto[^/]*\.[ot]tf\$" || true)"
        [[ "$deb_fonts" -eq "$FONT_COUNT" ]] \
            || die "The .deb has $deb_fonts Roboto fonts (mode 0644) in $FONT_INSTALL_DIR; expected $FONT_COUNT."

        local deb_scripts
        deb_scripts="$(dpkg-deb --info "$DEB_FILE" postinst 2>/dev/null || true; dpkg-deb --info "$DEB_FILE" postrm 2>/dev/null || true)"
        [[ "$(printf '%s\n' "$deb_scripts" | grep -c 'fc-cache -s' || true)" -ge 2 ]] \
            || die "The .deb postinst and postrm do not both refresh the font cache."

        info "Fonts: $deb_fonts Roboto fonts in $FONT_INSTALL_DIR, font cache refreshed by postinst/postrm"
    fi

    # Every file must be owned by root:root, not by the account that ran the
    # build. --root-owner-group is what ensures this.
    local nonroot
    nonroot="$(printf '%s\n' "$contents" | awk '{print $2}' | grep -cv '^root/root$' || true)"
    [[ "$nonroot" -eq 0 ]] || die "$nonroot entries in the .deb are not owned by root:root."

    # The control fields dpkg parsed back out, which proves the control file is
    # syntactically valid rather than merely present.
    local field
    for field in Package Version Architecture Depends Description; do
        dpkg-deb --field "$DEB_FILE" "$field" | grep -q . \
            || die "The .deb control file has no $field field."
    done

    local parsed_version
    parsed_version="$(dpkg-deb --field "$DEB_FILE" Version)"
    [[ "$parsed_version" == "$DEB_VERSION" ]] \
        || die "The .deb reports version '$parsed_version', expected '$DEB_VERSION'."

    if [[ "$SETUP_REPO" == "true" ]]; then
        local form
        for form in gpg asc; do
            printf '%s\n' "$contents" | grep -q "$KEYRING_INSTALL_DIR/$KEYRING_BASENAME.$form\$" \
                || die "The repository key ($KEYRING_BASENAME.$form) is missing from the .deb."
        done

        # Nothing under /etc: the sources file is written by the postinst, and
        # shipping it instead would make it a conffile that prompts the user
        # during an upgrade.
        if printf '%s\n' "$contents" | grep -qE '\./etc/'; then
            die "The .deb ships a file under /etc; the repository configuration must be written by the postinst instead."
        fi

        # The maintainer scripts as dpkg will actually run them. A wrong or
        # unsubstituted URL here would only show up on a user's machine, on
        # their first update, weeks later.
        local postinst postrm
        postinst="$(dpkg-deb --info "$DEB_FILE" postinst 2>/dev/null)" \
            || die "The .deb has no postinst."
        postrm="$(dpkg-deb --info "$DEB_FILE" postrm 2>/dev/null)" \
            || die "The .deb has no postrm."

        printf '%s' "$postinst" | grep -qF "$PUBLISH_BASE_URL/$DEB_REPO_SUBDIR" \
            || die "The .deb postinst does not carry the repository URL."
        printf '%s' "$postinst" | grep -qF "Suites: $PACKAGE_SUITES" \
            || die "The .deb postinst does not subscribe to '$PACKAGE_SUITES'."
        printf '%s' "$postrm" | grep -qF 'rm -f "$REPO_FILE"' \
            || die "The .deb postrm does not remove the sources file."

        info "Repository setup: $PACKAGE_SUITES, key $KEYRING_BASENAME, sources written by postinst"
    fi

    info "$(basename "$DEB_FILE"): $(printf '%s\n' "$contents" | wc -l | tr -d ' ') entries, root-owned, apphost executable"

    if command -v lintian >/dev/null 2>&1; then
        # Informational only. A self-contained bundle in /opt trips a number of
        # Debian policy tags by design, so lintian's verdict is not a gate.
        local lintian_out
        lintian_out="$(lintian --no-tag-display-limit --fail-on none "$DEB_FILE" 2>&1 | head -20 || true)"
        if [[ -n "$lintian_out" ]]; then
            info "lintian notes (informational):"
            printf '%s\n' "$lintian_out" | sed 's/^/        /'
        fi
    fi
}

# verify_rpm: inspect the built .rpm the same way.
verify_rpm() {
    [[ "$BUILD_RPM" == "true" ]] || return 0
    command -v rpm >/dev/null 2>&1 || { warn "rpm not available; skipping .rpm verification."; return 0; }

    # -v gives an ls-style long listing, so the same mode string checks used for
    # the .deb apply here rather than having to decode rpm's octal mode field.
    local listing
    listing="$(rpm -qpvl "$RPM_FILE" 2>/dev/null)" \
        || die "rpm could not read back the package it just built."

    printf '%s\n' "$listing" | grep -qE "^-rwxr-xr-x .* $INSTALL_PREFIX/$APP_NAME\$" \
        || die "$INSTALL_PREFIX/$APP_NAME is missing or not mode 0755 in the .rpm."

    # Group- or world-writable files, same reasoning and same character
    # positions as in verify_deb.
    local writable
    writable="$(printf '%s\n' "$listing" | grep -cE '^[-d](.{4}w|.{7}w)' || true)"
    [[ "$writable" -eq 0 ]] \
        || die "$writable file(s) in the .rpm are group- or world-writable."

    # The launcher must have survived as a symlink; rpm records link targets
    # separately from file contents, and a spec that listed it wrongly would
    # produce a regular file holding the target path as text.
    printf '%s\n' "$listing" | grep -q "^lrwxrwxrwx .* /usr/bin/$PACKAGE_NAME -> $INSTALL_PREFIX/$APP_NAME\$" \
        || die "/usr/bin/$PACKAGE_NAME is not a symlink to $INSTALL_PREFIX/$APP_NAME in the .rpm."

    local files
    files="$(rpm -qp --list "$RPM_FILE" 2>/dev/null)"
    printf '%s\n' "$files" | grep -qx "/usr/share/applications/$PACKAGE_NAME.desktop" \
        || die "The desktop entry is missing from the .rpm."

    printf '%s\n' "$files" | grep -qx "/usr/share/metainfo/$APPSTREAM_ID.metainfo.xml" \
        || die "The AppStream metainfo is missing from the .rpm."

    if [[ "$INSTALL_FONTS" == "true" ]]; then
        local rpm_fonts
        rpm_fonts="$(printf '%s\n' "$listing" | grep -cE "^-rw-r--r-- .* $FONT_INSTALL_DIR/Roboto[^/]*\.[ot]tf\$" || true)"
        [[ "$rpm_fonts" -eq "$FONT_COUNT" ]] \
            || die "The .rpm has $rpm_fonts Roboto fonts (mode 0644) in $FONT_INSTALL_DIR; expected $FONT_COUNT.
Check the %files list in write_spec."

        # The directory itself must belong to the package, or removal would
        # leave it behind.
        printf '%s\n' "$listing" | grep -qE "^d.* $FONT_INSTALL_DIR\$" \
            || die "The .rpm does not own $FONT_INSTALL_DIR."

        local font_scripts
        font_scripts="$(rpm -qp --scripts "$RPM_FILE" 2>/dev/null)"
        printf '%s\n' "$font_scripts" | grep -q '^posttrans scriptlet' \
            || die "The .rpm has no %posttrans to refresh the font cache."
        [[ "$(printf '%s\n' "$font_scripts" | grep -c 'fc-cache -s' || true)" -ge 2 ]] \
            || die "The .rpm %posttrans and %postun do not both refresh the font cache."

        info "Fonts: $rpm_fonts Roboto fonts in $FONT_INSTALL_DIR, font cache refreshed by %posttrans/%postun"
    fi

    local parsed_version
    parsed_version="$(rpm -qp --queryformat '%{VERSION}-%{RELEASE}' "$RPM_FILE" 2>/dev/null)"
    [[ "$parsed_version" == "$RPM_VERSION-$PACKAGE_RELEASE" ]] \
        || die "The .rpm reports version '$parsed_version', expected '$RPM_VERSION-$PACKAGE_RELEASE'."

    # AutoReqProv: no should have kept the bundled .so files out of Provides.
    # If that ever regresses, the package would claim to provide libSkiaSharp.so
    # system-wide and could be dragged in to satisfy an unrelated dependency.
    local provides
    provides="$(rpm -qp --provides "$RPM_FILE" 2>/dev/null | grep -c '\.so' || true)"
    [[ "$provides" -eq 0 ]] \
        || die "The .rpm advertises $provides bundled shared libraries in its Provides.
AutoReqProv must be off; check write_spec."

    if [[ "$SETUP_REPO" == "true" ]]; then
        local form
        for form in gpg asc; do
            printf '%s\n' "$files" | grep -qx "$KEYRING_INSTALL_DIR/$KEYRING_BASENAME.$form" \
                || die "The repository key ($KEYRING_BASENAME.$form) is missing from the .rpm.
Check the %files list in write_spec."
        done

        # The scriptlets as rpm will run them, for the same reason the .deb's
        # maintainer scripts are checked: a wrong URL here surfaces only on a
        # user's machine, on their first update.
        local scripts
        scripts="$(rpm -qp --scripts "$RPM_FILE" 2>/dev/null)"

        printf '%s' "$scripts" | grep -qF "$PUBLISH_BASE_URL/$RPM_REPO_SUBDIR" \
            || die "The .rpm %post does not carry the repository URL."
        printf '%s' "$scripts" | grep -qF "rpm --import $KEYRING_INSTALL_DIR/$KEYRING_BASENAME.asc" \
            || die "The .rpm %post does not import the signing key."

        # The beta section must be enabled exactly when this build is a
        # prerelease. Getting this backwards would either strand testers on the
        # stable channel or push prereleases at everyone.
        local want_beta=0
        [[ "$PACKAGE_SUITES" == *"$BETA_CHANNEL"* ]] && want_beta=1
        printf '%s' "$scripts" | grep -qF "enabled=$want_beta" \
            || die "The .rpm %post does not set the $BETA_CHANNEL section to enabled=$want_beta."

        info "Repository setup: $PACKAGE_SUITES, key imported by %post, .repo written by %post"
    fi

    info "$(basename "$RPM_FILE"): $(printf '%s\n' "$files" | wc -l | tr -d ' ') files, apphost 0755, no bundled Provides"
}

# verify_appimage: unpack the finished AppImage and confirm it contains a
# working application rather than merely being a well-formed archive.
#
# The staged copy in BUILD_DIR is inspected rather than the one in output/,
# because output/ may be on a filesystem that cannot store the executable bit
# and would report every file as 0777.
verify_appimage() {
    [[ "$BUILD_APPIMAGE" == "true" ]] || return 0

    [[ -x "$APPIMAGE_STAGED" ]] || die "The AppImage is not executable."

    # An AppImage is an ELF runtime with a filesystem image appended. Bytes 8
    # to 10 are the "AI" magic plus the type; type 2 is the squashfs format
    # every current AppImage uses. Checking this proves the file really is an
    # AppImage and not, say, a truncated download or an error page.
    local magic
    magic="$(od -An -j8 -N3 -tx1 "$APPIMAGE_STAGED" | tr -d ' \n')"
    [[ "$magic" == "414902" ]] \
        || die "The AppImage does not carry the expected type-2 magic (got '$magic', wanted '414902')."

    # Unpack it. --appimage-extract is handled by the embedded runtime and
    # needs no FUSE, so this works everywhere the build does.
    local extract_root="$BUILD_DIR/appimage-verify"
    rm -rf "$extract_root"
    mkdir -p "$extract_root"

    ( cd "$extract_root" && "$APPIMAGE_STAGED" --appimage-extract >/dev/null 2>&1 ) \
        || die "The finished AppImage could not extract itself."

    local root="$extract_root/squashfs-root"
    [[ -d "$root" ]] || die "Extracting the AppImage produced no squashfs-root directory."

    # Entry point and application.
    [[ -x "$root/AppRun" ]] || die "AppRun is missing or not executable inside the AppImage."
    [[ -x "$root$INSTALL_PREFIX/$APP_NAME" ]] \
        || die "$INSTALL_PREFIX/$APP_NAME is missing or not executable inside the AppImage."

    # An AppImage configures nothing: it has no maintainer scripts and no
    # package manager behind it, so a repository key inside one would be inert
    # and confusing. build_appdir strips it; this is the check that it did.
    [[ ! -e "$root$KEYRING_INSTALL_DIR/$KEYRING_BASENAME.gpg" \
       && ! -e "$root$KEYRING_INSTALL_DIR/$KEYRING_BASENAME.asc" ]] \
        || die "The AppImage carries the repository signing key, which it has no use for.
build_appdir should have removed it."

    # Likewise the system copy of the fonts, which nothing would ever install.
    [[ ! -e "$root$FONT_INSTALL_DIR" ]] \
        || die "The AppImage carries $FONT_INSTALL_DIR, which it has no use for.
build_appdir should have removed it."

    # Desktop integration payload. These are what an AppImage manager reads to
    # install a menu entry, an icon and the .ppen file association, so a
    # missing one silently costs the integration the user asked for.
    [[ -f "$root/$PACKAGE_NAME.desktop" ]] \
        || die "The AppDir root desktop entry is missing from the AppImage."
    [[ -f "$root/usr/share/applications/$PACKAGE_NAME.desktop" ]] \
        || die "usr/share/applications/$PACKAGE_NAME.desktop is missing from the AppImage."
    [[ -f "$root/$PACKAGE_NAME.png" ]] \
        || die "The AppDir root icon is missing from the AppImage."
    [[ -e "$root/.DirIcon" ]] \
        || die ".DirIcon is missing from the AppImage."
    [[ -f "$root/usr/share/metainfo/$PACKAGE_NAME.appdata.xml" ]] \
        || die "The AppStream metainfo is missing from the AppImage."

    # And only one of them. The install tree contributes this file under the
    # component id's name, which build_appdir renames; both present at once
    # would declare the same component twice.
    [[ ! -e "$root/usr/share/metainfo/$APPSTREAM_ID.metainfo.xml" ]] \
        || die "The AppImage carries the AppStream metainfo under both names, which
declares the same component id twice. build_appdir should have renamed the copy
that came from the install tree."
    grep -q "<id>$APPSTREAM_ID</id>" "$root/usr/share/metainfo/$PACKAGE_NAME.appdata.xml" \
        || die "The AppStream metainfo does not declare the expected component id $APPSTREAM_ID."

    local icon_count
    icon_count="$(find "$root/usr/share/icons/hicolor" -name "$PACKAGE_NAME.*" -type f 2>/dev/null | wc -l | tr -d ' ')"
    [[ "$icon_count" -ge "${#ICON_SIZES[@]}" ]] \
        || die "Only $icon_count hicolor icons are inside the AppImage; expected at least ${#ICON_SIZES[@]}."

    if [[ "$REGISTER_MIME_TYPE" == "true" ]]; then
        [[ -f "$root/usr/share/mime/packages/$PACKAGE_NAME.xml" ]] \
            || die "The MIME definition is missing from the AppImage, so .ppen files would not associate."
        grep -q "^MimeType=$MIME_TYPE;" "$root/$PACKAGE_NAME.desktop" \
            || die "The AppImage desktop entry does not declare MimeType=$MIME_TYPE."
    fi

    # Bundled libraries. Checked by asking the dynamic loader what the payload
    # resolves against with AppRun's environment applied, rather than by
    # listing the directory -- that proves the bundle is actually reachable,
    # which is the part that silently fails.
    if [[ "$BUNDLE_ICU" == "true" ]]; then
        local icu_lib
        icu_lib="$(find "$root/usr/lib" -name 'libicuuc.so.*' -type f 2>/dev/null | head -1)"
        [[ -n "$icu_lib" ]] || die "ICU was meant to be bundled but no libicuuc is inside the AppImage.

Without it the AppImage will not start on a host that has no ICU, which is the
whole reason for bundling it."

        LD_LIBRARY_PATH="$root/usr/lib" ldd "$icu_lib" 2>/dev/null | grep -q 'not found' \
            && die "The bundled ICU has unresolved dependencies of its own."

        info "Bundled ICU: $(basename "$icu_lib")"
    fi

    local file_count
    file_count="$(count_files "$root")"
    info "$APPIMAGE_BASENAME: $file_count files, AppRun + desktop + icons + MIME present"

    rm -rf "$extract_root"
}

# ---------------------------------------------------------------------------
# --show-deps
# ---------------------------------------------------------------------------

# show_deps: report the external shared libraries the payload links against,
# and which installed package provides each.
#
# The point is to check the hand-maintained DEB_DEPENDS / RPM_REQUIRES lists
# against reality. Three things to understand when reading the output:
#
#   - It reports each binary's DIRECT dependencies (the DT_NEEDED entries),
#     not ldd's full transitive closure. That is what a dependency list should
#     declare: ldd on this payload also names expat, freetype, png, brotli and
#     uuid, but every one of those arrives through libfontconfig1, which
#     already depends on them. Declaring the closure adds noise that then has
#     to be maintained.
#   - Libraries the payload bundles itself are filtered out.
#   - Anything loaded with dlopen is invisible to both DT_NEEDED and ldd, and
#     that covers most of what actually matters here: .NET opens ICU and
#     OpenSSL that way, and Avalonia opens libX11, libICE and libSM that way.
#     None of the five will ever appear in this report, and all five must stay
#     in the dependency lists by hand -- with the single exception of ICU on
#     the Debian side, whose package name moves too often for a hand-written
#     entry to survive and which is generated instead. See DEB_ICU_MIN.
show_deps() {
    step "Shared libraries the payload links against"

    [[ -d "$PAYLOAD_DIR" ]] || die "No staged payload at $PAYLOAD_DIR. Run a build first."

    local reader=""
    if command -v readelf >/dev/null 2>&1; then
        reader="readelf"
    elif command -v objdump >/dev/null 2>&1; then
        reader="objdump"
    else
        warn "Neither readelf nor objdump is installed (both are in binutils),"
        warn "so this falls back to ldd, which reports transitive dependencies too."
    fi

    local bundled needed file
    bundled="$(find "$PAYLOAD_DIR" -name '*.so*' -type f -printf '%f\n' | sort -u)"

    needed=""
    while IFS= read -r -d '' file; do
        is_elf "$file" || continue
        # Every branch ends in "|| true" deliberately. All three tools exit
        # non-zero on a static or otherwise non-dynamic ELF, and because this
        # script runs with pipefail that status propagates through the pipe to
        # the assignment, where set -e would abort the whole report.
        case "$reader" in
            readelf)
                needed+="$(readelf -d "$file" 2>/dev/null | sed -n 's/.*NEEDED.*\[\(.*\)\]/\1/p' || true)"$'\n' ;;
            objdump)
                needed+="$(objdump -p "$file" 2>/dev/null | sed -n 's/^[[:space:]]*NEEDED[[:space:]]*\(.*\)$/\1/p' || true)"$'\n' ;;
            *)
                needed+="$(ldd "$file" 2>/dev/null | sed -n 's/^[[:space:]]*\([^ ]*\.so[^ ]*\).*/\1/p' || true)"$'\n' ;;
        esac
    done < <(find "$PAYLOAD_DIR" -type f -print0)

    local lib provider missing=0
    while IFS= read -r lib; do
        [[ -n "$lib" ]] || continue
        # Skip anything the payload ships itself.
        if printf '%s\n' "$bundled" | grep -qx "$lib"; then
            continue
        fi

        # Same pipefail reasoning as above: both queries exit non-zero when
        # nothing provides the library, which is exactly the case worth
        # reporting rather than aborting on.
        provider=""
        if command -v dpkg-query >/dev/null 2>&1; then
            provider="$(dpkg-query -S "*/$lib" 2>/dev/null | head -1 | cut -d: -f1 || true)"
        elif command -v rpm >/dev/null 2>&1; then
            provider="$(rpm -q --whatprovides "$lib" 2>/dev/null | head -1 || true)"
        fi

        if [[ -z "$provider" ]]; then
            provider="(no installed package provides it)"
            missing=$((missing + 1))
        fi
        printf '    %-42s %s\n' "$lib" "$provider"
    done < <(printf '%s' "$needed" | sort -u)

    printf '\n'
    info "Loaded with dlopen, so absent above and hand-maintained in config.sh:"
    info "  ICU + OpenSSL (.NET globalization and TLS)"
    info "  libX11, libICE, libSM (Avalonia's X11 backend)"
    printf '\n'
    info "Also absent by design: libraries reached only through one already"
    info "listed above. libfontconfig1 pulls in expat, freetype, png, brotli"
    info "and uuid on its own, so none of those need declaring."

    if [[ "$missing" -gt 0 ]]; then
        printf '\n'
        warn "$missing entries have no providing package. Expected ones are the dynamic"
        warn "loader and linux-vdso (kernel-supplied, not files), and liblttng-ust"
        warn "(optional .NET tracing; the runtime works without it)."
    fi
}

# ---------------------------------------------------------------------------
# Run
# ---------------------------------------------------------------------------

check_prerequisites
choose_build_dir
read_version
resolve_package_suites
resolve_architecture

PAYLOAD_DIR="$BUILD_DIR/payload"
TREE_DIR="$BUILD_DIR/tree"

DEB_VERSION="$UPSTREAM_VERSION-$PACKAGE_RELEASE"
RPM_VERSION="$UPSTREAM_VERSION"

# An AppImage is a single file with no package manager behind it, so its name
# is the only place the version and architecture are visible to a user.
APPIMAGE_BASENAME="$APP_NAME-$UPSTREAM_VERSION-$APPIMAGE_ARCH.AppImage"

# Release date for the AppStream metadata, which wants ISO 8601. Honours
# SOURCE_DATE_EPOCH so a reproducible build can pin it.
if [[ -n "${SOURCE_DATE_EPOCH:-}" ]]; then
    RELEASE_DATE="$(date -u -d "@$SOURCE_DATE_EPOCH" +%F 2>/dev/null || date +%F)"
else
    RELEASE_DATE="$(date +%F)"
fi

# Extra desktop-entry keys. Empty for the .deb and .rpm, whose desktop entry
# must not claim to be an AppImage; build_appdir sets it while it re-renders
# its own copy.
EXTRA_DESKTOP_KEYS=""

# The desktop entry's MimeType line is either present or absent entirely; an
# empty MimeType= would make some validators complain.
if [[ "$REGISTER_MIME_TYPE" == "true" ]]; then
    MIME_TYPE_LINE="MimeType=$MIME_TYPE;"
else
    MIME_TYPE_LINE=""
fi

info "Purple Pen $FULL_VERSION ($VERSION_LABEL) -> $UPSTREAM_VERSION"
info "Target $RUNTIME_IDENTIFIER: Debian $DEB_ARCH, RPM $RPM_ARCH"
info "Build directory $BUILD_DIR"
if [[ "$SETUP_REPO" == "true" ]]; then
    info "Packages will subscribe the user to: $PACKAGE_SUITES"
else
    info "Packages will not configure a repository (SETUP_REPO is not true)"
fi

mkdir -p "$OUTPUT_DIR"

if [[ "$SHOW_DEPS_ONLY" == "1" ]]; then
    if [[ ! -d "$PAYLOAD_DIR" ]]; then
        publish_app
        stage_payload
        normalize_payload_permissions
    fi
    show_deps
    exit 0
fi

publish_app
stage_payload
normalize_payload_permissions
build_install_tree
build_deb
build_rpm
build_appimage

if [[ "$SKIP_VERIFY" == "0" ]]; then
    step "Verifying the packages"
    verify_deb
    verify_rpm
    verify_appimage
else
    warn "Package verification skipped."
fi

step "Done"
printf '%s' "$C_OK"
ls -1 "$OUTPUT_DIR" 2>/dev/null | sed "s|^|    $OUTPUT_SUBDIR/|"
printf '%s\n' "$C_OFF"
