#!/usr/bin/env bash
# Bash 3.2 compatible for the macOS system shell.
set -euo pipefail
cd "$(dirname "$0")"

usage() {
    cat <<'EOF'
Usage: ./deploy.sh user@linux-host [options]
       ./deploy.sh --local [options]
       ./deploy.sh --probe-local --json [options]
       ./deploy.sh user@linux-host --probe --json [options]

  --de plasma|icewm   Desktop to install (default plasma)
  --prefix /usr       Linux build and dependency prefix
  --no-quic           Skip aioquic installation
  --no-mac            Skip Mac app build and installation
  --dry-run           Print the plan without connecting or changing files
  --yes               Run unattended with existing verified SSH access
  --json              Emit the host probe as JSON on stdout (logs on stderr)
EOF
}

die() { echo "$*" >&2; exit 1; }
host= de=plasma prefix=/usr
local_mode=false probe=false dry=false yes=false json=false mac=true quic=true
while (($#)); do
    case "$1" in
        -h|--help) usage; exit ;;
        --local) local_mode=true ;;
        --probe-local) local_mode=true; probe=true ;;
        --probe) probe=true ;;
        --de|--prefix)
            (($# >= 2)) || die "Missing value for $1"
            if [[ $1 == --de ]]; then de=$2; else prefix=$2; fi
            shift ;;
        --no-quic) quic=false ;;
        --no-mac) mac=false ;;
        --dry-run) dry=true ;;
        --yes) yes=true ;;
        --json) json=true ;;
        -*) die "Unknown option: $1" ;;
        *) [[ -z $host ]] || die "Specify one host"; host=$1 ;;
    esac
    shift
done

# These values become part of remote shell commands.
[[ $prefix =~ ^/[a-zA-Z0-9_./+-]*$ ]] || die "Use an absolute prefix without spaces or shell characters"
if $local_mode; then
    [[ -z $host ]] || die "--local cannot take a host"
    mac=false
else
    [[ $host =~ ^([a-zA-Z0-9_][a-zA-Z0-9_.-]*@)?[a-zA-Z0-9_][a-zA-Z0-9_.-]*$ ]] || die "Expected user@linux-host or SSH alias"
fi
app=DankRelay.app
# Retain the installed client's preferences domain across the rename.
domain=local.dankrelay.plasma
case "$de" in
    plasma) folder=plasma1; flag=--plasma ;;
    icewm) folder=desktop1; flag= ;;
    *) die "Choose --de plasma or --de icewm" ;;
esac
args=(--de "$de" --prefix "$prefix")
if ! $quic; then args+=(--no-quic); fi
src=.local/share/dankrelay/src
dst="$HOME/.local/share/dankrelay/$folder"

if $dry && $json; then
    printf '{"dry_run":true,"local":%s,"host":"%s","de":"%s","prefix":"%s","quic":%s,"mac":%s,"probe":%s}\n' \
        "$local_mode" "$host" "$de" "$prefix" "$quic" "$mac" "$probe"
    exit 0
fi
if $dry; then
    if ! $local_mode; then
        echo "Verify SSH key and known_hosts for $host (StrictHostKeyChecking=yes)"
    fi
    echo "Preflight: bash ./check-deps.sh --deploy ${args[*]}"
    if $probe; then exit 0; fi
    if ! $local_mode; then echo "Sync host sources via rsync or tar over SSH to ~/$src"; fi
    echo "make PREFIX=$prefix terminal"
    echo "PREFIX=$prefix bash ./install-desktop.sh $flag -> ~/.local/share/dankrelay/$folder"
    if $quic; then echo "Install aioquic via uv or pip into $folder/quic_lib"; fi
    echo "Smoke check installed files and desktop.py syntax"
    if ! $local_mode && $mac; then echo "On macOS: sh mac/build.sh -> ~/Applications/$app (RemoteHost=$host)"; fi
    exit 0
fi

# Keep stdout machine-readable even when make, pip or SSH print diagnostics.
exec 3>&1
json_exit() {
    local code=$?
    if ((code != 0)); then
        printf '{"ready":false,"exit_code":%d,"error":"See stderr for deployment diagnostics"}\n' "$code" >&3
    fi
}
if $json; then
    exec >&2
    trap json_exit EXIT
fi
if $probe; then args+=(--json); fi

install_host() {
    export PREFIX="$prefix" DEST="$dst"
    if [[ -z ${CUDA:-} && -f /opt/cuda/include/cuda.h ]]; then export CUDA=/opt/cuda; fi
    echo "Building terminal for $de"
    # The Makefile defaults to lib64. Also support lib and Debian multiarch.
    local multi
    multi=$(cc -print-multiarch 2>/dev/null || true)
    LIBRARY_PATH="$prefix/lib64:$prefix/lib:$prefix/lib/$multi${LIBRARY_PATH:+:$LIBRARY_PATH}" \
        make -B PREFIX="$prefix" terminal
    echo "Installing $de in $dst"
    bash ./install-desktop.sh ${flag:+"$flag"}
    if $quic; then
        echo "Installing aioquic"
        if command -v uv >/dev/null; then
            uv pip install --python "$(command -v python3)" --target "$dst/quic_lib" --upgrade aioquic
        else
            python3 -m pip install --upgrade --target "$dst/quic_lib" aioquic
        fi
        (cd "$dst" && python3 -B -c 'import quic_host; quic_host._import_quic()')
    fi
    echo "Checking installed files and desktop.py syntax"
    [[ -x $dst/terminal ]] || die "Missing executable terminal"
    for file in desktop.py quic_host.py gamepad_host.py lib64/libwlroots-0.20.so; do
        [[ -s $dst/$file ]] || die "Missing $dst/$file"
    done
    if [[ $de == plasma ]]; then
        [[ -x $dst/plasma-session && -s $dst/audio_host.py ]] || die "Incomplete Plasma installation"
    else
        [[ -x $dst/icewm && -x $dst/alacritty ]] || die "Incomplete IceWM installation"
    fi
    python3 -m py_compile "$dst/desktop.py"
    # install-desktop.sh copies VERSION alongside the host files.
    [[ -s $dst/VERSION ]] || die "Missing installed VERSION"
    echo "Host ready. Open $app on the Mac and connect to ${USER:-user}@$(hostname)."
}

python_help="Install Python 3.11+ first (Fedora: sudo dnf install python3, Arch: sudo pacman -S python, Debian/Ubuntu: sudo apt install python3)"
if $local_mode; then
    [[ $(uname -s) == Linux ]] || die "Local deployment requires Linux"
    command -v python3 >/dev/null || die "$python_help"
    if $probe; then bash ./check-deps.sh --deploy "${args[@]}" >&3; exit; fi
    bash ./check-deps.sh --deploy "${args[@]}"
    install_host
    if $json; then bash ./check-deps.sh --json "${args[@]}" >&3; fi
    exit 0
fi

ssh_opts=(-o BatchMode=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=8)
remote() { ssh "${ssh_opts[@]}" "$host" "$@"; }
if ! remote true; then
    echo "Verify the host fingerprint with: ssh -o StrictHostKeyChecking=ask $host" >&2
    echo "If needed, install your public key: ssh-copy-id -o StrictHostKeyChecking=yes $host" >&2
    if $yes || $probe || [[ ! -t 0 ]]; then exit 1; fi
    read -r -p "Verify host interactively and set up key access? [y/N] " reply
    [[ $reply == [Yy] ]] || exit 1
    ssh -o StrictHostKeyChecking=ask "$host" true
    if ! remote true; then
        ssh-copy-id -o StrictHostKeyChecking=yes "$host"
        remote true
    fi
fi

# Probe from stdin so even a new host needs no checkout.
probe_cmd="command -v python3 >/dev/null || { echo '$python_help' >&2; exit 1; }; python3 - ${args[*]}"
if $probe; then remote "$probe_cmd" < deploy_probe.py >&3; exit; fi
remote "$probe_cmd" < deploy_probe.py
echo "Syncing Linux sources to $host"
remote "mkdir -p $src"
# Only send files needed by the host. Never include local secrets or binaries.
files=()
while IFS= read -r file; do files+=("$file"); done < deploy-files.txt
if command -v rsync >/dev/null && remote 'command -v rsync >/dev/null'; then
    rsync -a --exclude .git --exclude __pycache__ --exclude 'mac/*.app' \
        -e "ssh ${ssh_opts[*]}" "${files[@]}" "$host:$src/"
else
    COPYFILE_DISABLE=1 tar -cf - "${files[@]}" | remote "tar -xf - -C $src"
fi
remote "cd $src && bash ./deploy.sh --local --yes ${args[*]}"
if $mac && [[ $(uname -s) == Darwin ]]; then
    echo "Building $app"
    sh mac/build.sh
    mkdir -p "$HOME/Applications"
    ditto "mac/$app" "$HOME/Applications/$app"
    defaults write "$domain" RemoteHost -string "$host"
    defaults write "$domain" RemoteDesktop -string "$de"
    echo "Open ~/Applications/$app and select $host in Machines."
fi
if $json; then remote "$probe_cmd --json" < deploy_probe.py >&3; fi
