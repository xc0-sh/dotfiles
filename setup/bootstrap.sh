#!/bin/bash
# Support standalone invocation with sh; re-exec before Bash-only syntax is parsed.
if [ -z "${BASH_VERSION:-}" ]; then exec /bin/bash "$0" "$@"; fi
# Post-install only: run as root AFTER Debian has been installed and booted.
set -Eeuo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
REPO_DIR=${SCRIPT_DIR%/setup}
STAGED_CONFIG=/usr/local/share/xc0-desktop
DOTFILES_REPO=https://github.com/xcloud-gg/dotfiles.git
DOTFILES_REF_DEFAULT=d05d2a25d4f1307675bb0af771f79e9b09b949b8
DOTFILES_REF=''
CHEZMOI_VERSION=2.75.0
CHEZMOI_URL="https://github.com/twpayne/chezmoi/releases/download/v${CHEZMOI_VERSION}/chezmoi_${CHEZMOI_VERSION}_linux_amd64.tar.gz"
CHEZMOI_SHA256=b98d9f3b398399417924a8f999b36a3bad6f970d0758897f7299abf437e18f84
PROFILE='' TARGET_USER='' SUITE='' TARGET_HOME='' TARGET_UID='' TARGET_GID=''
DRY_RUN=0 NVIDIA_PREPARED=0 STEP=preflight POLICY_DIR='' VERIFY_DIR='' LOG_FILE=''
BACKUP_DIR='' POLICY_ACTIVE=0 POLICY_PATH=/usr/sbin/policy-rc.d
TX_OLD_SRC='' TX_NEW_SRC='' TX_PARK_ROOT='' TX_PARK_OLD='' TX_BACKUP_SRC=''
TX_ORIGINAL_EXISTS=0 TX_DONE=1
COMMON_PACKAGES=() HYPR_PACKAGES=() DUX_PACKAGES=() EXTRA_PACKAGES=() INSTALL_PACKAGES=()

log() { printf 'xc0-bootstrap: %s\n' "$*"; }
die() { log "ERROR stage=${STEP:-preflight}: $*${LOG_FILE:+ (log: $LOG_FILE)}" >&2; exit 1; }

usage() {
    cat <<'EOF'
Usage: bootstrap.sh --profile PROFILE --user USER [--ref REF] [--dry-run] [--nvidia-prepared]
       bootstrap.sh --help

Profiles: stable, testing (hostname-aware aliases), or explicit:
          loki, thor, baldr, generic, qemu (13/trixie);
          testing (forky — guarded/refused while Dux/DMS is Debian 13 only).
USER must already exist; no passwords, sudo rules or SSH keys are created.
--ref REF          xcloud-gg/dotfiles commit, tag or branch (default pinned commit).
--dry-run          Root-only preflight and operation plan; no changes or log file.
--nvidia-prepared  Thor only: acknowledge separately prepared Debian NVIDIA stack.
                   Requires nvidia-driver to be installed. Does NOT validate GPU.
No suite upgrade, driver installation, service restart, autologin or reboot.
EOF
}

validate_dotfiles_ref() {
    local ref=$1
    [[ $ref =~ ^[0-9A-Za-z._/-]{1,128}$ && $ref != -* && $ref != /* && $ref != */ &&
       $ref != .* && $ref != *. && $ref != *..* && $ref != *//* && $ref != *.lock ]] ||
        die "invalid dotfiles --ref: $ref"
}

parse_args() {
    while (($#)); do
        case $1 in
            --profile)
                [[ $# -ge 2 && -z $PROFILE ]] || die 'supply --profile once, with a value'
                PROFILE=$2; shift 2 ;;
            --user)
                [[ $# -ge 2 && -z $TARGET_USER ]] || die 'supply --user once, with a value'
                TARGET_USER=$2; shift 2 ;;
            --ref|--dotfiles-ref)
                [[ $# -ge 2 && -z $DOTFILES_REF ]] || die 'supply --ref once, with a value'
                validate_dotfiles_ref "$2"
                DOTFILES_REF=$2; shift 2 ;;
            --dry-run) DRY_RUN=1; shift ;;
            --nvidia-prepared) NVIDIA_PREPARED=1; shift ;;
            -h|--help) usage; exit 0 ;;
            *) die "unknown option: $1 (see --help)" ;;
        esac
    done
    [[ -n $DOTFILES_REF ]] || DOTFILES_REF=$DOTFILES_REF_DEFAULT
    local host_name
    case $PROFILE in
        testing)
            host_name=$(hostname); host_name=${host_name%%.*}
            case $host_name in
                loki|thor|baldr) die "$host_name requires the stable (trixie) profile" ;;
            esac
            SUITE=forky ;;
        stable)
            host_name=$(hostname); host_name=${host_name%%.*}
            case $host_name in
                loki|thor|baldr) PROFILE=$host_name ;;
                *) PROFILE=generic ;;
            esac
            SUITE=trixie ;;
        loki|thor|baldr|generic|qemu) SUITE=trixie ;;
        *) die 'explicit --profile must be testing, stable, loki, thor, baldr, generic or qemu' ;;
    esac
    [[ $TARGET_USER =~ ^[a-z_][a-z0-9_-]{0,31}$ && $TARGET_USER != root ]] || die 'invalid --user (root is not a desktop user)'
    [[ $NVIDIA_PREPARED == 0 || $PROFILE == thor ]] || die '--nvidia-prepared is only valid with --profile thor'
}

check_suite_support() {
    [[ $SUITE == trixie ]] || die "Dux/DMS desktop packages are published for Debian 13 (trixie) only; profile $PROFILE (suite $SUITE) is unsupported until upstream publishes a $SUITE target"
}

check_os_release() {
    local key value os_id='' codename='' version=''
    [[ -r $1 ]] || die 'cannot read os-release'
    # Do not source shell code, even from test fixtures.
    while IFS='=' read -r key value; do
        value=${value#\"}; value=${value%\"}
        case $key in ID) os_id=$value ;; VERSION_CODENAME) codename=$value ;; VERSION_ID) version=$value ;; esac
    done < "$1"
    [[ $os_id == debian && $codename == "$SUITE" ]] || die "profile $PROFILE requires Debian $SUITE, found ${os_id:-unknown}/${codename:-unknown}; no suite upgrade is performed"
    [[ $SUITE != trixie || $version == 13 || $version == 13.* ]] || die 'stable profiles require Debian 13'
}

check_user() {
    local account name _password _gecos shell
    account=$(getent passwd "$TARGET_USER") || die "user does not exist: $TARGET_USER"
    IFS=: read -r name _password TARGET_UID TARGET_GID _gecos TARGET_HOME shell <<< "$account"
    [[ $name == "$TARGET_USER" && $TARGET_UID =~ ^[0-9]+$ && $TARGET_UID -ge 1000 && $TARGET_UID -lt 65534 ]] || die 'desktop user must have a normal login UID (1000..65533)'
    [[ $TARGET_HOME == /* && $TARGET_HOME != / && -d $TARGET_HOME && ! -L $TARGET_HOME ]] || die 'user needs a real, absolute home directory'
    [[ $(stat -c %u -- "$TARGET_HOME") == "$TARGET_UID" ]] || die 'home directory must be owned by the login user'
    [[ -x $shell && $shell != */nologin && $shell != */false ]] || die 'user needs a usable login shell'
}

check_ifupdown() {
    # Only the vanilla d-i DHCP/IPv6-auto/WPA-PSK subset is auto-handed-off.
    # Never print any line: interfaces may contain Wi-Fi secrets. Static IPs,
    # bridges, hook commands and external source files require manual conversion.
    [[ -e $1 ]] || return 0
    awk '
        /^[ \t]*#/ || /^[ \t]*$/ { next }
        $1 == "source" && NF == 2 && $2 == "/etc/network/interfaces.d/*" { next }
        $1 == "auto" || $1 == "allow-hotplug" { next }
        $1 == "iface" && NF == 4 {
            if ($2 == "lo" && ($3 == "inet" || $3 == "inet6") && $4 == "loopback") { iface = "lo"; next }
            if ($2 ~ /^[a-zA-Z0-9_-]+$/ && (($3 == "inet" && $4 == "dhcp") || ($3 == "inet6" && $4 == "auto"))) { iface = $2; next }
            exit 1
        }
        iface != "" && iface != "lo" && ($1 == "wpa-ssid" || $1 == "wpa-psk" || ($1 == "wpa-key-mgmt" && $2 == "WPA-PSK")) && NF >= 2 { next }
        { exit 1 }
    ' "$1" || die 'custom ifupdown config: convert to NetworkManager profiles before bootstrap (original left untouched)'
}

check_nvidia_preparation() {
    if [[ $PROFILE == thor ]]; then
        [[ $NVIDIA_PREPARED == 1 ]] || die 'thor blocked: separately prepare the supported NVIDIA driver/kernel pair, then acknowledge with --nvidia-prepared'
        [[ $(dpkg-query -W -f='${db:Status-Status}' nvidia-driver 2>/dev/null) == installed ]] || die 'thor requires a separately installed Debian nvidia-driver package'
    fi
}

preflight() {
    [[ $(id -u) == 0 ]] || die 'run as root in the installed Debian target (also for --dry-run)'
    check_suite_support
    check_os_release /etc/os-release
    check_user
    check_nvidia_preparation
    local manager
    if [[ -e /etc/systemd/system/display-manager.service || -L /etc/systemd/system/display-manager.service ]]; then
        manager=$(readlink -f /etc/systemd/system/display-manager.service)
        case $manager in */greetd.service) ;; *) die 'another display manager is configured; switch it explicitly before bootstrap' ;; esac
    fi
    check_ifupdown /etc/network/interfaces
    if [[ -d /etc/network/interfaces.d ]] && [[ -n $(find /etc/network/interfaces.d -mindepth 1 -print -quit) ]]; then
        die 'nonempty interfaces.d (including symlinks) requires manual NetworkManager preparation first'
    fi
    local command
    for command in apt-get apt-cache dpkg dpkg-query runuser systemctl flock install tee; do
        command -v "$command" >/dev/null || die "required base command missing: $command"
    done
}

load_packages() {
    local file=$1 name=$2 line
    local -n packages=$name
    packages=()
    [[ -r $file ]] || die "missing package list: $file"
    while IFS= read -r line || [[ -n $line ]]; do
        line=${line%%#*}
        local -a words=()
        read -r -a words <<< "$line"
        ((${#words[@]})) || continue
        [[ ${#words[@]} == 1 && ${words[0]} =~ ^[a-z0-9][a-z0-9+.-]+$ ]] || die "invalid package entry in $file"
        packages+=("${words[0]}")
    done < "$file"
    ((${#packages[@]})) || die "empty package list: $file"
}

plan_packages() {
    EXTRA_PACKAGES=()
    load_packages "$SCRIPT_DIR/packages/common.txt" COMMON_PACKAGES
    load_packages "$SCRIPT_DIR/packages/hyprland.txt" HYPR_PACKAGES
    load_packages "$SCRIPT_DIR/packages/dux.txt" DUX_PACKAGES
    if [[ $PROFILE == loki ]]; then load_packages "$SCRIPT_DIR/packages/loki.txt" EXTRA_PACKAGES; fi
    INSTALL_PACKAGES=("${COMMON_PACKAGES[@]}" "${EXTRA_PACKAGES[@]}")
    local package
    for package in "${HYPR_PACKAGES[@]}"; do
        if [[ $SUITE == trixie ]]; then INSTALL_PACKAGES+=("$package/trixie-backports")
        else INSTALL_PACKAGES+=("$package"); fi
    done
    INSTALL_PACKAGES+=("${DUX_PACKAGES[@]}")
}

run() {
    printf 'xc0-bootstrap: +'; printf ' %q' "$@"; printf '\n'
    if [[ $DRY_RUN == 0 ]]; then "$@"; fi
}

system_file() {
    local source=$1 destination=$2 mode=${3:-0644} parent
    [[ -f $source && ! -L $source ]] || die "not a regular source file: $source"
    if [[ $DRY_RUN == 1 ]]; then log "stage $source -> $destination ($mode; preserve previous contents)"; return; fi
    parent=${destination%/*}
    [[ ! -L $destination && (! -e $destination || -f $destination) ]] || die "refusing non-regular system destination: $destination"
    local component='' part
    local -a parts
    IFS=/ read -r -a parts <<< "$parent"
    for part in "${parts[@]}"; do
        [[ -n $part ]] || continue
        component+=/$part
        [[ ! -L $component ]] || die "refusing symlinked system directory: $component"
    done
    install -d -m 0755 -- "$parent"
    if [[ -f $destination ]] && cmp -s -- "$source" "$destination"; then
        chmod "$mode" -- "$destination"
        return
    fi
    if [[ -e $destination ]]; then
        install -d -m 0700 -- "$BACKUP_DIR$parent"
        cp -a -- "$destination" "$BACKUP_DIR$destination"
        log "preserved $destination in $BACKUP_DIR"
    fi
    local temporary
    temporary=$(mktemp "$parent/.xc0-stage.XXXXXXXX")
    install -m "$mode" -- "$source" "$temporary"
    mv -T -- "$temporary" "$destination"
}

block_service_starts() {
    # Maintainer scripts must not grab the current network or start a greeter.
    # Keep/restore a pre-existing policy exactly, including symlinks and its mode.
    local temporary_parent=${1:-/var/tmp}
    [[ ! -d $POLICY_PATH ]] || die 'policy-rc.d must not be a directory'
    POLICY_DIR=$(mktemp -d "$temporary_parent/xc0-policy.XXXXXXXX")
    if [[ -e $POLICY_PATH || -L $POLICY_PATH ]]; then
        cp -a -- "$POLICY_PATH" "$POLICY_DIR/original"
    fi
    printf '#!/bin/sh\nexit 101\n' > "$POLICY_DIR/blocked"
    chmod 0755 -- "$POLICY_DIR/blocked"
    POLICY_ACTIVE=1
    # Atomic replacement, so a pre-existing symlink's TARGET is never overwritten.
    mv -T -- "$POLICY_DIR/blocked" "$POLICY_PATH"
}

restore_service_policy() {
    [[ -n $POLICY_DIR ]] || return 0
    if [[ $POLICY_ACTIVE == 1 ]]; then
        if [[ -e $POLICY_DIR/original || -L $POLICY_DIR/original ]]; then
            mv -T -- "$POLICY_DIR/original" "$POLICY_PATH" || return 1
        else rm -f -- "$POLICY_PATH" || return 1; fi
    fi
    rm -f -- "$POLICY_DIR/blocked" "$POLICY_DIR/original" || return 1
    rmdir -- "$POLICY_DIR" || return 1
    POLICY_DIR='' POLICY_ACTIVE=0
}

cleanup() {
    local result=$?
    trap - EXIT
    restore_service_policy || { log "ERROR restoring package service-start policy; backup retained at $POLICY_DIR" >&2; result=1; }
    if [[ -n $VERIFY_DIR ]]; then
        # The check runs as the user; never recursively remove user-controlled data.
        rmdir -- "$VERIFY_DIR" 2>/dev/null || log "config-check runtime retained: $VERIFY_DIR"
    fi
    exit "$result"
}

archive_keyring() {
    local key=/usr/share/keyrings/debian-archive-keyring.gpg
    # Newer Debian archive-keyring packages use .pgp; both are signed archive keys.
    if [[ ! -r $key && -r ${key%.gpg}.pgp ]]; then key=${key%.gpg}.pgp; fi
    [[ -r $key ]] || die 'Debian archive keyring is missing'
    printf '%s\n' "$key"
}

configure_apt() {
    check_suite_support
    local key source
    key=$(archive_keyring)
    if [[ $DRY_RUN == 1 ]]; then
        log "add signed trixie-backports source using $key"
    else
        source=$(mktemp /var/tmp/xc0-source.XXXXXXXX)
        sed "s|/usr/share/keyrings/debian-archive-keyring.gpg|$key|" "$SCRIPT_DIR/system/trixie-backports.sources" > "$source"
        system_file "$source" /etc/apt/sources.list.d/xc0-backports.sources
        rm -f -- "$source"
    fi
    system_file "$SCRIPT_DIR/system/backports.pref" /etc/apt/preferences.d/xc0-backports
    # Dux/DMS desktop (home:duxlabs-dev OBS) — the operator's Hyprland desktop,
    # signed by the pinned duxlabs.gpg key. Debian_13 (trixie) target only.
    if [[ $DRY_RUN == 1 ]]; then
        log "install Dux signing key + signed duxlabs source"
    else
        system_file "$SCRIPT_DIR/system/duxlabs.gpg" /etc/apt/keyrings/duxlabs.gpg 0644
        system_file "$SCRIPT_DIR/system/duxlabs.sources" /etc/apt/sources.list.d/duxlabs.sources
    fi
    system_file "$SCRIPT_DIR/system/dux-pin.pref" /etc/apt/preferences.d/xc0-dux
}

check_apt_suites() {
    local line trimmed field origin codename host base_found=0 expect_dux_host=0
    local -a fields
    while IFS= read -r line; do
        trimmed=${line#"${line%%[![:space:]]*}"}
        if [[ $trimmed == 'origin '* ]]; then
            host=${trimmed#origin }
            host=${host%%[[:space:]]*}
            if (( expect_dux_host == 1 )); then
                case $host in
                    download.opensuse.org|build.opensuse.org) ;;
                    *) die "unsupported host for Dux APT origin: $host" ;;
                esac
                expect_dux_host=0
            else
                case $host in
                    *nvidia.com*|*opensuse.org*)
                        die "unsupported third-party apt host: $host" ;;
                esac
            fi
            continue
        fi
        [[ $trimmed == 'release '* ]] || continue
        expect_dux_host=0
        [[ $trimmed == 'release a=now' ]] && continue # installed dpkg/status
        origin='' codename=''
        IFS=, read -r -a fields <<< "${trimmed#release }"
        for field in "${fields[@]}"; do
            case $field in o=*) origin=${field#o=} ;; n=*) codename=${field#n=} ;; esac
        done
        if [[ $origin == Debian && $codename == "$SUITE" ]]; then base_found=1; fi
        case "$origin/$codename" in
            "Debian/$SUITE"|"Debian/$SUITE-updates"|"Debian/$SUITE-security") ;;
            'Debian Backports/trixie-backports')
                [[ $SUITE == trixie ]] || die 'backports configured on testing' ;;
            'obs://build.opensuse.org/home:duxlabs-dev:'*'/Debian_13/Debian_13'|\
            'obs://build.opensuse.org/home:duxlabs-dev/'*'Debian_13'|\
            'download.opensuse.org/'*'duxlabs'*'/Debian_13'|\
            'home:duxlabs-dev'*'/Debian_13')
                [[ $SUITE == trixie ]] || die 'Dux OBS repository requires Debian 13 (trixie)'
                expect_dux_host=1 ;;
            *) die "unsupported apt origin/suite: $origin/$codename; prepare only signed Debian $SUITE and pinned Dux OBS sources" ;;
        esac
    done
    [[ $base_found == 1 ]] || die "apt has no Debian $SUITE base index"
}

install_packages() {
    run apt-get -o APT::Update::Error-Mode=any -o Acquire::AllowInsecureRepositories=false update
    if [[ $DRY_RUN == 0 ]]; then
        local policy
        policy=$(apt-cache policy)
        check_apt_suites <<< "$policy"
        block_service_starts /var/tmp
    fi
    DEBIAN_FRONTEND=noninteractive run apt-get --assume-yes --no-install-recommends --no-remove \
        -o APT::Get::AllowUnauthenticated=false \
        -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
        install "${INSTALL_PACKAGES[@]}"
    if [[ $DRY_RUN == 0 ]]; then restore_service_policy; fi
}

require_real_dir_or_absent() {
    local path=$1
    if [[ -e $path || -L $path ]]; then
        [[ -d $path && ! -L $path ]] || die "existing $path is not a real directory; refusing to modify it"
    fi
}

ensure_user_chezmoi() {
    local home=$1 url=$2 expected_sha=$3 chezmoi_bin='' tmp_dir='' staged_bin=''
    PATH="$home/.local/bin:$PATH"
    export PATH
    chezmoi_bin=$(command -v chezmoi 2>/dev/null || true)
    if [[ -n $chezmoi_bin && -x $chezmoi_bin ]]; then
        printf '%s\n' "$chezmoi_bin"
        return 0
    fi
    [[ $(uname -m) == x86_64 ]] || die 'chezmoi is not preinstalled and pinned binary archive is linux/amd64 only'
    tmp_dir=$(mktemp -d "$home/.local/share/chezmoi-bin.XXXXXXXX")
    chmod 0700 -- "$tmp_dir"
    if ! python3 - "$url" "$expected_sha" "$tmp_dir/chezmoi.tar.gz" "$tmp_dir/chezmoi" >&2 <<'PY'; then
import hashlib, os, sys, tarfile, urllib.request
url, expected, archive_path, out_path = sys.argv[1:5]
with urllib.request.urlopen(url, timeout=120) as resp, open(archive_path, "wb") as out:
    while True:
        chunk = resp.read(65536)
        if not chunk:
            break
        out.write(chunk)
with open(archive_path, "rb") as fh:
    actual = hashlib.sha256(fh.read()).hexdigest()
if actual != expected:
    raise SystemExit(f"chezmoi SHA256 mismatch: expected {expected}, got {actual}")
with tarfile.open(archive_path, "r:gz") as tf:
    member = tf.getmember("chezmoi")
    if not member.isfile():
        raise SystemExit("chezmoi archive member is not a regular file")
    src = tf.extractfile(member)
    if src is None:
        raise SystemExit("cannot read chezmoi binary from archive")
    with src, open(out_path, "wb") as dst:
        dst.write(src.read())
os.chmod(out_path, 0o755)
PY
        rm -rf -- "$tmp_dir"
        die 'could not download and verify pinned chezmoi archive'
    fi
    staged_bin=$(mktemp "$home/.local/bin/.chezmoi.XXXXXXXX")
    install -m 0755 -- "$tmp_dir/chezmoi" "$staged_bin"
    mv -T -- "$staged_bin" "$home/.local/bin/chezmoi"
    rm -rf -- "$tmp_dir"
    printf '%s\n' "$home/.local/bin/chezmoi"
}

stage_verified_dotfiles() {
    local repo=$1 ref=$2 target=$3 want='' local_head='' remote_sha=''
    export GIT_NO_REPLACE_OBJECTS=1
    git clone --quiet --no-checkout -- "$repo" "$target" || return 1
    if [[ $ref =~ ^[0-9a-f]{40}$ ]]; then
        want=$ref
        git -C "$target" cat-file -e "$want^{commit}" 2>/dev/null || return 1
    else
        git -C "$target" fetch --quiet origin "$ref" || return 1
        want=$(git -C "$target" rev-parse --verify "FETCH_HEAD^{commit}" 2>/dev/null) || return 1
        remote_sha=$(git ls-remote "$repo" "refs/heads/$ref" "refs/tags/$ref" "refs/tags/$ref^{}" | awk '
            $2 ~ /^refs\/heads\// { head = $1 }
            $2 ~ /\^\{\}$/ { deref = $1 }
            $2 ~ /^refs\/tags\// && $2 !~ /\^\{\}$/ { tag = $1 }
            END {
                if (head != "") print head
                else if (deref != "") print deref
                else if (tag != "") print tag
            }
        ')
        [[ -n $remote_sha && $remote_sha == "$want" ]] || {
            log "staged fetch $want != remote $ref ${remote_sha:-missing}" >&2
            return 1
        }
    fi
    if git -C "$target" show-ref --verify --quiet refs/remotes/origin/main &&
       git -C "$target" merge-base --is-ancestor "$want" refs/remotes/origin/main 2>/dev/null; then
        git -C "$target" checkout --quiet -B main "$want" || return 1
    else
        git -C "$target" checkout --quiet --detach "$want" || return 1
    fi
    local_head=$(git -C "$target" rev-parse HEAD 2>/dev/null) || return 1
    [[ $local_head == "$want" ]] || {
        log "staged checkout $local_head != expected $want" >&2
        return 1
    }
    [[ -d $target/.git && -x $target/dot_local/bin/executable_xcloud-dots ]] || {
        log "staged dotfiles missing .git or executable xcloud-dots helper" >&2
        return 1
    }
    log "staged verified dotfiles $local_head"
}

restore_dotfiles_source() {
    local ok=1
    if [[ -d $TX_PARK_OLD ]]; then
        rm -rf -- "$TX_OLD_SRC" || ok=0
        mv -- "$TX_PARK_OLD" "$TX_OLD_SRC" || ok=0
    elif [[ $TX_ORIGINAL_EXISTS == 0 ]]; then
        rm -rf -- "$TX_OLD_SRC" || ok=0
    elif [[ ! -e $TX_OLD_SRC && ! -L $TX_OLD_SRC ]]; then
        if [[ -d $TX_BACKUP_SRC ]]; then
            cp -a -- "$TX_BACKUP_SRC" "$TX_OLD_SRC" || ok=0
        else
            ok=0
        fi
    fi
    if [[ -n $TX_NEW_SRC && $TX_NEW_SRC != "$TX_OLD_SRC" ]]; then
        rm -rf -- "$TX_NEW_SRC" 2>/dev/null || true
    fi
    if [[ $ok == 1 ]]; then
        rm -rf -- "$TX_PARK_ROOT" 2>/dev/null || true
        return 0
    fi
    log "ERROR: chezmoi source restoration failed; backup retained at $TX_BACKUP_SRC and parked source at $TX_PARK_OLD" >&2
    return 1
}

cleanup_dotfiles_transaction() {
    if [[ $TX_DONE == 0 ]]; then
        restore_dotfiles_source || log "MANUAL RECOVERY REQUIRED: restore chezmoi source from $TX_BACKUP_SRC" >&2
        TX_DONE=1
    fi
}

rollback_dotfiles_and_die() {
    TX_DONE=1
    trap - EXIT INT TERM
    if restore_dotfiles_source; then
        die "$1; previous chezmoi source restored"
    else
        die "$1; RESTORATION FAILED — manual recovery from $TX_BACKUP_SRC or $TX_PARK_OLD"
    fi
}

apply_user_dotfiles() {
    local home=$1 repo=$2 ref=$3 chezmoi_url=${4:-$CHEZMOI_URL} chezmoi_sha=${5:-$CHEZMOI_SHA256}
    local chezmoi_bin='' staged_new='' old_src='' park_root=''
    [[ $(id -u) -ne 0 ]] || die 'apply_user_dotfiles must run as the target login user, never root'
    [[ -d $home && ! -L $home && $home == /* && $home != / ]] || die "invalid target home: $home"
    require_real_dir_or_absent "$home/.config"
    require_real_dir_or_absent "$home/.local"
    require_real_dir_or_absent "$home/.local/bin"
    require_real_dir_or_absent "$home/.local/share"
    old_src=$home/.local/share/chezmoi
    require_real_dir_or_absent "$old_src"
    mkdir -p -m 0700 -- "$home/.local" "$home/.local/bin" "$home/.local/share"
    chezmoi_bin=$(ensure_user_chezmoi "$home" "$chezmoi_url" "$chezmoi_sha")
    [[ -n $chezmoi_bin && -x $chezmoi_bin ]] || die "chezmoi not executable: ${chezmoi_bin:-missing}"
    staged_new=$(mktemp -d "$home/.local/share/chezmoi.new.XXXXXXXX")
    chmod 0700 -- "$staged_new"
    if ! stage_verified_dotfiles "$repo" "$ref" "$staged_new"; then
        rm -rf -- "$staged_new"
        die 'could not stage verified dotfiles; existing chezmoi source untouched'
    fi
    # Chezmoi source transaction: restore $HOME/.local/share/chezmoi on any
    # replacement, apply, or theme failure, and on INT/TERM/EXIT mid-transaction.
    park_root=$(mktemp -d "$home/.local/share/chezmoi.park.XXXXXXXX")
    chmod 0700 -- "$park_root"
    require_real_dir_or_absent "$old_src"
    TX_OLD_SRC=$old_src
    TX_NEW_SRC=$staged_new
    TX_PARK_ROOT=$park_root
    TX_PARK_OLD=$park_root/old
    TX_BACKUP_SRC=$park_root/backup
    TX_ORIGINAL_EXISTS=0
    if [[ -d $old_src && ! -L $old_src ]]; then TX_ORIGINAL_EXISTS=1; fi
    TX_DONE=0
    trap 'cleanup_dotfiles_transaction' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    if [[ $TX_ORIGINAL_EXISTS == 1 ]]; then
        cp -a -- "$TX_OLD_SRC" "$TX_BACKUP_SRC" || rollback_dotfiles_and_die 'could not back up existing chezmoi source'
        mv -- "$TX_OLD_SRC" "$TX_PARK_OLD" || rollback_dotfiles_and_die 'could not park existing chezmoi source'
    fi
    mv -- "$TX_NEW_SRC" "$TX_OLD_SRC" || rollback_dotfiles_and_die 'could not install staged dotfiles'
    if ! HOME="$home" PATH="$home/.local/bin:$PATH" "$chezmoi_bin" \
        --source "$TX_OLD_SRC" --destination "$home" apply --force --no-tty; then
        rollback_dotfiles_and_die 'chezmoi apply failed; live files partially changed by apply are NOT rolled back automatically'
    fi
    if ! HOME="$home" PATH="$home/.local/bin:$PATH" \
        "$TX_OLD_SRC/dot_local/bin/executable_xcloud-dots" theme green; then
        rollback_dotfiles_and_die 'xcloud-dots theme green failed'
    fi
    TX_DONE=1
    trap - EXIT INT TERM
    rm -rf -- "$TX_PARK_ROOT"
}

run_apply_user_dotfiles() {
    log "+ runuser -u $TARGET_USER -- apply_user_dotfiles $TARGET_HOME $DOTFILES_REPO $DOTFILES_REF"
    [[ $DRY_RUN == 0 ]] || return 0
    runuser -u "$TARGET_USER" -- env -i HOME="$TARGET_HOME" USER="$TARGET_USER" LOGNAME="$TARGET_USER" PATH="$PATH" STEP="$STEP" \
        /bin/bash -s -- "$TARGET_HOME" "$DOTFILES_REPO" "$DOTFILES_REF" "$CHEZMOI_URL" "$CHEZMOI_SHA256" <<EOF
set -Eeuo pipefail
LOG_FILE=''
TX_OLD_SRC='' TX_NEW_SRC='' TX_PARK_ROOT='' TX_PARK_OLD='' TX_BACKUP_SRC=''
TX_ORIGINAL_EXISTS=0 TX_DONE=1
$(declare -f log die require_real_dir_or_absent ensure_user_chezmoi stage_verified_dotfiles \
    restore_dotfiles_source cleanup_dotfiles_transaction rollback_dotfiles_and_die apply_user_dotfiles)
apply_user_dotfiles "\$@" < /dev/null
EOF
}

stage_config() {
    local relative
    system_file "$REPO_DIR/config/manifest.txt" "$STAGED_CONFIG/manifest.txt"
    while IFS= read -r relative || [[ -n $relative ]]; do
        [[ -z $relative || $relative == \#* ]] && continue
        [[ $relative != /* && $relative != *..* && $relative != *[[:space:]]* ]] || die 'unsafe config manifest entry'
        system_file "$REPO_DIR/config/desktop/$relative" "$STAGED_CONFIG/desktop/$relative"
    done < "$REPO_DIR/config/manifest.txt"
    system_file "$SCRIPT_DIR/link-config.sh" /usr/local/libexec/xc0-link-config 0755
    system_file "$SCRIPT_DIR/session.sh" /usr/local/bin/xc0-hyprland-session 0755
    system_file "$SCRIPT_DIR/system/greetd-config.toml" /etc/greetd/config.toml
    # dms-greeter runs as the dedicated 'greeter' account with a private cache dir.
    if ! id greeter >/dev/null 2>&1; then
        getent group greeter >/dev/null 2>&1 || run groupadd -r greeter
        run useradd -r -g greeter -d /var/lib/greeter -s /bin/bash -c 'System Greeter' greeter
    fi
    local g
    for g in video render input; do
        if getent group "$g" >/dev/null 2>&1; then run usermod -aG "$g" greeter; fi
    done
    run install -d -o greeter -g greeter -m 0750 /var/lib/greeter
    run install -d -o greeter -g greeter -m 2770 /var/cache/dms-greeter
    system_file "$SCRIPT_DIR/system/hyprland.desktop" "$STAGED_CONFIG/wayland-sessions/xc0-hyprland.desktop"
    system_file "$SCRIPT_DIR/system/hyprland.desktop" /usr/share/wayland-sessions/xc0-hyprland.desktop
    system_file "$SCRIPT_DIR/system/NetworkManager.conf" /etc/NetworkManager/conf.d/20-xc0-ifupdown.conf
    if [[ $DRY_RUN == 1 ]]; then
        log "generate DMS Hyprland/Kitty base, apply $DOTFILES_REPO@$DOTFILES_REF (chezmoi + xcloud-dots theme green), verify Hyprland Lua, and link configs as login user (conflicts backed up)"
        return
    fi
    local version
    version=$(dpkg-query -W -f='${Version}' hyprland)
    dpkg --compare-versions "$version" ge 0.55.2 || die 'Hyprland config needs version >= 0.55.2'
    VERIFY_DIR=$(mktemp -d /var/tmp/xc0-verify.XXXXXXXX)
    chown "$TARGET_UID:$TARGET_GID" -- "$VERIFY_DIR"
    # Run DMS headless setup first so DMS generates dms/*.lua and palette targets,
    # then apply xcloud-gg/dotfiles via chezmoi and pin the #00FF00 green theme.
    run runuser -u "$TARGET_USER" -- env -i HOME="$TARGET_HOME" PATH="$PATH" XDG_RUNTIME_DIR="$VERIFY_DIR" \
        dms setup headless --compositor hyprland --terminal kitty --skip-existing
    run_apply_user_dotfiles
    run runuser -u "$TARGET_USER" -- env -i HOME="$TARGET_HOME" PATH="$PATH" XDG_RUNTIME_DIR="$VERIFY_DIR" \
        Hyprland --verify-config -c "$TARGET_HOME/.config/hypr/hyprland.lua"
    run runuser -u "$TARGET_USER" -- env -i HOME="$TARGET_HOME" PATH="$PATH" \
        /usr/local/libexec/xc0-link-config "$STAGED_CONFIG" "$TARGET_HOME"
    run runuser -u "$TARGET_USER" -- env -i HOME="$TARGET_HOME" PATH="$PATH" xdg-user-dirs-update
}

configure_services() {
    # Offline symlink operations only: no --now, reload, restart, ifdown or nmcli.
    # ifup@.service is udev's hotplug path; disabling networking alone is not enough.
    run systemctl --root=/ mask networking.service ifup@.service
    run systemctl --root=/ enable NetworkManager.service bluetooth.service greetd.service
    if [[ $PROFILE == loki ]]; then run systemctl --root=/ enable power-profiles-daemon.service; fi
    run systemctl --root=/ set-default graphical.target
}

main() {
    parse_args "$@"
    preflight
    plan_packages
    if [[ $DRY_RUN == 0 ]]; then
        # Apt maintainer scripts expect the normal root umask. Private logs and
        # backups use mktemp plus explicit directory modes instead of inheritance.
        umask 022
        [[ ! -L /run/xc0-bootstrap ]] || die 'refusing symlinked lock directory'
        install -d -m 0700 /run/xc0-bootstrap
        [[ $(stat -c %u /run/xc0-bootstrap) == 0 ]] || die 'lock directory must be root-owned'
        exec 9>/run/xc0-bootstrap/lock
        flock -n 9 || die 'another bootstrap is running'
        install -d -m 0750 /var/log/xc0-bootstrap
        LOG_FILE=$(mktemp /var/log/xc0-bootstrap/run-XXXXXXXX.log)
        exec > >(tee -a "$LOG_FILE") 2>&1
        BACKUP_DIR=$(mktemp -d /var/backups/xc0-bootstrap-XXXXXXXX)
        trap cleanup EXIT
        trap 'result=$?; log "ERROR stage=$STEP line=$LINENO exit=$result; see $LOG_FILE" >&2; exit "$result"' ERR
    fi
    log "profile=$PROFILE suite=$SUITE user=$TARGET_USER dry-run=$DRY_RUN"
    STEP=apt-configuration; configure_apt
    STEP=packages; install_packages
    STEP=desktop-configuration; stage_config
    STEP=next-boot-services; configure_services
    if [[ $DRY_RUN == 0 ]]; then
        install -d -m 0750 /var/lib/xc0-bootstrap
        dpkg-query -W -f='${binary:Package}\t${Version}\n' > /var/lib/xc0-bootstrap/packages.tsv
        apt-cache policy "${COMMON_PACKAGES[@]}" "${HYPR_PACKAGES[@]}" "${DUX_PACKAGES[@]}" "${EXTRA_PACKAGES[@]}" > /var/lib/xc0-bootstrap/apt-policy.txt
        printf 'profile=%s\nsuite=%s\nuser=%s\ncompleted=%s\n' "$PROFILE" "$SUITE" "$TARGET_USER" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > /var/lib/xc0-bootstrap/last-success
        log "complete; reboot when ready. Log: $LOG_FILE; preserved system files: $BACKUP_DIR"
    else log 'dry-run complete; nothing changed (package availability/config parsing need a real target run)'; fi
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
