#!/usr/bin/env bash
# setup.sh — Verify, clean up mismatched versions, and install/fix the required
# NS2 / NAM / XGraph / Gawk toolchain across Ubuntu versions (18.04–26.04+).
#
# Usage:
#   bash setup.sh --check   # Audit installed tools without making changes (no sudo needed)
#   sudo bash setup.sh      # Remove wrong versions & install/fix tools system-wide
#   bash setup.sh --user    # No-sudo mode: verify tools and install NAM shim in ~/.local

set -euo pipefail

MODE="system"
case "${1:-}" in
    --check)
        MODE="check"
        ;;
    --user)
        MODE="user"
        ;;
    --help|-h)
        echo "Usage: bash $0 [--check | --user]"
        echo "  (default with sudo) Remove wrong tool versions, install right ones, fix NAM system-wide"
        echo "  --check             Audit installed versions and compatibility without changing anything"
        echo "  --user              No-sudo mode: verify tools and install NAM fix in ~/.local/bin"
        exit 0
        ;;
    "")
        MODE="system"
        ;;
    *)
        echo "Unknown option: $1 (use --help for usage)" >&2
        exit 1
        ;;
esac

if [ "$MODE" = "system" ] && [ "$(id -u)" -ne 0 ]; then
    echo "Error: System-wide setup requires root privileges." >&2
    echo "Run: sudo bash $0" >&2
    echo "Or run 'bash $0 --check' to audit without sudo, or 'bash $0 --user' for user-only NAM fix." >&2
    exit 1
fi

if [ -r /etc/os-release ]; then
    . /etc/os-release
    echo "Detected OS: ${PRETTY_NAME:-Ubuntu}"
    if [ "${ID:-}" != "ubuntu" ] && [[ "${ID_LIKE:-}" != *"ubuntu"* ]] && [[ "${ID_LIKE:-}" != *"debian"* ]]; then
        echo "Warning: This script is designed for Ubuntu/Debian systems." >&2
    fi
fi
echo "Architecture: $(uname -m)"
echo ""

APT_UPDATED=0
APT_OPTS=(-o DPkg::Lock::Timeout=60)

wait_for_apt_lock() {
    if command -v fuser >/dev/null 2>&1; then
        local waited=0
        while fuser /var/lib/dpkg/lock-frontend >/dev/null 2>&1 || fuser /var/lib/apt/lists/lock >/dev/null 2>&1; do
            if [ "$waited" -eq 0 ]; then
                echo "  -> Waiting for another apt/dpkg process to finish..."
            fi
            sleep 2
            waited=$((waited + 2))
            if [ "$waited" -ge 60 ]; then
                echo "Error: apt/dpkg lock held for >60s. Wait for background updates and retry." >&2
                exit 1
            fi
        done
    fi
}

ensure_apt_ready() {
    if [ "$APT_UPDATED" -eq 0 ]; then
        export DEBIAN_FRONTEND=noninteractive
        wait_for_apt_lock
        if command -v add-apt-repository >/dev/null 2>&1; then
            add-apt-repository -y universe >/dev/null 2>&1 || true
        fi
        if ! apt-get "${APT_OPTS[@]}" update -qq; then
            echo "Error: 'apt-get update' failed." >&2
            echo "  - Check internet / proxy settings on this lab PC." >&2
            echo "  - If this Ubuntu release is End-of-Life (e.g. 16.04/18.04/20.04), mirrors may need 'old-releases.ubuntu.com'." >&2
            exit 1
        fi
        APT_UPDATED=1
    fi
}

strip_epoch() {
    echo "${1#*:}"
}

pkg_version() {
    dpkg-query -W -f='${Status}\t${Version}\n' "$1" 2>/dev/null \
        | awk -F'\t' '$1 == "install ok installed" { print $2 }' || true
}

apt_candidate() {
    apt-cache policy "$1" 2>/dev/null | awk '/Candidate:/ { print $2; exit }' || true
}

remove_rogue_binary() {
    local bin_path="$1"
    local tool="$2"
    if [ -e "$bin_path" ] || [ -L "$bin_path" ]; then
        if [ "$tool" = "nam" ] && grep -q "nam_fix.so" "$bin_path" 2>/dev/null; then
            return 0
        fi
        echo "  -> Removing conflicting non-apt binary: $bin_path"
        rm -f "$bin_path"
    fi
}

ensure_apt_package() {
    local pkg="$1"
    local expected_regex="$2"
    local label="$3"
    local bin_name="$4"
    local cur_ver cur_no_epoch
    cur_ver="$(pkg_version "$pkg")"
    cur_no_epoch="$(strip_epoch "$cur_ver")"

    local needs_install=0
    local needs_purge=0

    if [ -z "$cur_ver" ]; then
        echo "[MISSING] $label ($pkg): not installed via apt"
        needs_install=1
    elif [[ ! "$cur_no_epoch" =~ $expected_regex ]]; then
        echo "[WRONG VERSION] $label ($pkg): found '$cur_ver' (expected regex: $expected_regex)"
        needs_purge=1
        needs_install=1
    else
        echo "[OK] $label ($pkg): version $cur_ver"
    fi

    if [ -n "$bin_name" ] && [ -e "/usr/local/bin/$bin_name" ]; then
        if [ "$bin_name" = "nam" ] && grep -q "nam_fix.so" "/usr/local/bin/nam" 2>/dev/null; then
            :
        else
            echo "[CONFLICT] Found custom /usr/local/bin/$bin_name shadowing system package"
            if [ "$MODE" = "system" ]; then
                remove_rogue_binary "/usr/local/bin/$bin_name" "$bin_name"
            fi
        fi
    fi

    if [ "$MODE" != "system" ]; then
        return 0
    fi

    if [ "$needs_purge" -eq 1 ]; then
        echo "  -> Purging wrong $pkg version ($cur_ver)..."
        ensure_apt_ready
        wait_for_apt_lock
        apt-get "${APT_OPTS[@]}" purge -y "$pkg"
        apt-get "${APT_OPTS[@]}" autoremove -y -qq || true
    fi

    if [ "$needs_install" -eq 1 ]; then
        ensure_apt_ready
        local cand
        cand="$(apt_candidate "$pkg")"
        if [ -z "$cand" ] || [ "$cand" = "(none)" ]; then
            echo "Error: No apt installation candidate found for '$pkg' on this Ubuntu release (${VERSION_CODENAME:-unknown})." >&2
            echo "  Ensure the 'universe' repository is enabled in /etc/apt/sources.list or ubuntu.sources." >&2
            exit 1
        fi
        echo "  -> Installing $pkg ($cand)..."
        wait_for_apt_lock
        apt-get "${APT_OPTS[@]}" install -y "$pkg"
        echo "  -> Installed $pkg ($(pkg_version "$pkg"))"
    fi
}

# Check for legacy /opt/ns-allinone-* env overrides that break Tcl 8.6 tools
check_legacy_env() {
    local found_issue=0
    for var in TCL_LIBRARY TK_LIBRARY LD_LIBRARY_PATH; do
        local val="${!var:-}"
        if [[ "$val" == *"ns-allinone"* ]] || [[ "$val" == *"tcl8.4"* ]] || [[ "$val" == *"tcl8.5"* ]]; then
            echo "[WARNING] $var='$val' points to legacy ns-allinone/Tcl and can break ns/nam!"
            echo "  -> Check ~/.bashrc, ~/.profile, or /etc/profile and remove old ns-allinone exports."
            found_issue=1
        fi
    done
    return 0
}

check_ns_functional() {
    local ns_bin="/usr/bin/ns"
    [ -x "$ns_bin" ] || ns_bin="$(command -v ns || true)"
    [ -n "$ns_bin" ] || return 1
    local tmp_tcl
    tmp_tcl="$(mktemp /tmp/ns_check_XXXXXX.tcl)"
    cat <<'EOF' > "$tmp_tcl"
set ns [new Simulator]
set n0 [$ns node]
set n1 [$ns node]
$ns duplex-link $n0 $n1 1Mb 10ms DropTail
$ns at 0.1 "exit 0"
$ns run
EOF
    local rc=0
    env -u TCL_LIBRARY -u TK_LIBRARY "$ns_bin" "$tmp_tcl" >/dev/null 2>&1 || rc=$?
    rm -f "$tmp_tcl"
    return "$rc"
}

nam_needs_shim() {
    local tk_tcl="/usr/share/tcltk/tk8.6/tk.tcl"
    local tclcl_so=""
    for p in /usr/lib/x86_64-linux-gnu/libtclcl.so.1 /usr/lib/aarch64-linux-gnu/libtclcl.so.1 /usr/lib/*/libtclcl.so.1; do
        if [ -e "$p" ]; then
            tclcl_so="$p"
            break
        fi
    done
    if [ -f "$tk_tcl" ] && grep -q "source -encoding utf-8" "$tk_tcl" 2>/dev/null; then
        # Use grep -aq instead of binutils `strings` so minimal installs don't silently skip
        if [ -n "$tclcl_so" ] && grep -aq "proc source {fileName}" "$tclcl_so" 2>/dev/null; then
            return 0
        fi
    fi
    return 1
}

install_nam_shim() {
    local scope="$1" # system | user
    local bin_dir lib_dir

    if [ "$scope" = "system" ]; then
        bin_dir="/usr/local/bin"
        lib_dir="/usr/local/lib"
        if ! command -v gcc >/dev/null 2>&1; then
            echo "  -> Installing gcc & libc6-dev to compile NAM shim..."
            ensure_apt_ready
            wait_for_apt_lock
            apt-get "${APT_OPTS[@]}" install -y gcc libc6-dev
        fi
    else
        bin_dir="$HOME/.local/bin"
        if [[ "$HOME" == *" "* ]]; then
            lib_dir="/tmp/nam_fix_${UID}"
        else
            lib_dir="$HOME/.local/share/nam_fix"
        fi
        if ! command -v gcc >/dev/null 2>&1; then
            echo "Error: 'gcc' is not installed and --user mode cannot install packages." >&2
            echo "Ask an admin to run 'sudo apt install -y gcc' or 'sudo bash $0'." >&2
            exit 1
        fi
    fi

    mkdir -p "$bin_dir" "$lib_dir"
    local src_path="$lib_dir/nam_fix.c"
    local so_path="$lib_dir/nam_fix.so"
    local wrapper_path="$bin_dir/nam"

    cat <<'EOF' > "$src_path"
#define _GNU_SOURCE
#include <dlfcn.h>

typedef int (*tk_init_fn)(void *);
typedef int (*tcl_eval_fn)(void *, const char *);

int Tk_Init(void *interp) {
    tk_init_fn real_tk_init = (tk_init_fn)dlsym(RTLD_NEXT, "Tk_Init");
    tcl_eval_fn tcl_eval = (tcl_eval_fn)dlsym(RTLD_DEFAULT, "Tcl_Eval");
    if (tcl_eval) {
        tcl_eval(interp,
            "if {[llength [info commands source.orig]] && ![llength [info commands source.tclcl]]} {"
            "  rename source source.tclcl;"
            "  proc source {args} {"
            "    set fname [lindex $args end];"
            "    if {[string match */ttk/ttk.tcl $fname]} {"
            "      if {[info exists ::__ttk_loaded]} { return };"
            "      set ::__ttk_loaded 1;"
            "    };"
            "    if {[llength $args] == 1} {"
            "      uplevel 1 [list source.tclcl [lindex $args 0]]"
            "    } else {"
            "      uplevel 1 [linsert $args 0 source.orig]"
            "    }"
            "  }"
            "}"
        );
    }
    return real_tk_init(interp);
}
EOF

    gcc -shared -fPIC "$src_path" -o "$so_path" -ldl
    cat <<EOF > "$wrapper_path"
#!/usr/bin/env bash
ARGS=()
HAS_A=0
for arg in "\$@"; do
    if [ "\$arg" = "-a" ]; then
        HAS_A=1
    fi
    if [ -f "\$arg" ] && [[ "\$arg" == *" "* ]]; then
        cd "\$(dirname "\$arg")"
        ARGS+=("\$(basename "\$arg")")
    else
        ARGS+=("\$arg")
    fi
done
if [ "\$HAS_A" -eq 0 ]; then
    ARGS=("-a" "\${ARGS[@]}")
fi
exec env -u TCL_LIBRARY -u TK_LIBRARY LD_PRELOAD="$so_path" /usr/bin/nam "\${ARGS[@]}" \\
    > >(grep -v -F "Another nam instance is running...") \\
    2> >(grep -v -F "Fontconfig warning: using without calling FcInit()" >&2)
EOF
    chmod +x "$wrapper_path"

    if [ "$scope" = "user" ]; then
        local path_line='export PATH="$HOME/.local/bin:$PATH"'
        for rc in "$HOME/.bashrc" "$HOME/.profile"; do
            if [ -f "$rc" ] && ! grep -Fq '$HOME/.local/bin' "$rc"; then
                printf '\n# Added by setup.sh so fixed nam wrapper runs first\n%s\n' "$path_line" >> "$rc"
                echo "  -> Updated $rc"
            fi
        done
        export PATH="$HOME/.local/bin:$PATH"
    fi

    echo "  -> Installed NAM shim ($so_path) and wrapper ($wrapper_path)"
}

check_nam_gui_launch() {
    local nam_bin
    nam_bin="$(command -v nam || true)"
    [ -n "$nam_bin" ] || return 1

    local prefix=()
    if [ -z "${DISPLAY:-}" ]; then
        if command -v xvfb-run >/dev/null 2>&1; then
            prefix=(xvfb-run -a)
        else
            echo "[INFO] Skipping live NAM GUI launch check (no DISPLAY set)"
            return 0
        fi
    fi

    local tmp_nam
    tmp_nam="$(mktemp /tmp/nam_check_XXXXXX.nam)"
    printf 'V -t * -v 1.0a5 -a 0\n' > "$tmp_nam"
    local rc=0
    "${prefix[@]}" timeout 1.5s "$nam_bin" "$tmp_nam" >/dev/null 2>&1 || rc=$?
    rm -f "$tmp_nam"

    # timeout returns 124 when nam stays running cleanly as a GUI window
    if [ "$rc" -eq 124 ]; then
        echo "[OK] nam GUI startup check passed ($nam_bin)"
        return 0
    elif [ "$rc" -eq 139 ]; then
        echo "[FAIL] nam crashed with segmentation fault (exit 139) — known bug on older 18.04/20.04 nam builds"
        return 1
    else
        echo "[FAIL] nam exited early with status $rc"
        return 1
    fi
}

echo "=== Checking Required CN Lab Tools ==="

check_legacy_env

# Remove/flag NS-3 if it provides/shadows `ns` in /usr/local/bin
if [ -L /usr/local/bin/ns ] || [ -x /usr/local/bin/ns ]; then
    if /usr/local/bin/ns --version 2>&1 | grep -qi "ns-3"; then
        echo "[WRONG VERSION] /usr/local/bin/ns appears to be NS-3 instead of NS-2"
        [ "$MODE" = "system" ] && remove_rogue_binary /usr/local/bin/ns ns
    fi
fi

# Required package versions:
#   ns2    -> 2.34 / 2.35
#   nam    -> 1.15
#   xgraph -> 12.1
#   gawk   -> GNU Awk >= 4.0
ensure_apt_package "ns2"    "^2\.3[45]"              "NS2 Simulator (ns)"     "ns"
ensure_apt_package "nam"    "^1\.15"                 "Network Animator (nam)" "nam"
ensure_apt_package "xgraph" "^12\.1"                 "XGraph Plotter (xgraph)" "xgraph"
ensure_apt_package "gawk"   "^([4-9]|[1-9][0-9]+)\." "GNU Awk (gawk)"         ""

if [ "$MODE" = "system" ] && command -v gawk >/dev/null 2>&1; then
    if ! awk --version 2>&1 | grep -q "GNU Awk"; then
        echo "  -> Setting default 'awk' alternative to gawk..."
        update-alternatives --set awk /usr/bin/gawk >/dev/null 2>&1 || true
    fi
fi

echo ""
echo "=== Functional & Compatibility Checks ==="

if check_ns_functional; then
    echo "[OK] ns functional simulation test passed"
else
    echo "[FAIL] ns failed functional simulation test"
    if [ "$MODE" = "system" ]; then
        echo "  -> Reinstalling ns2..."
        ensure_apt_ready
        wait_for_apt_lock
        apt-get "${APT_OPTS[@]}" install --reinstall -y ns2
        check_ns_functional && echo "[OK] ns recovered after reinstall" || { echo "[ERROR] ns still failing"; exit 1; }
    fi
fi

if [ -x /usr/bin/xgraph ] && ldd /usr/bin/xgraph 2>/dev/null | grep -q "not found"; then
    echo "[FAIL] xgraph has missing shared libraries"
    if [ "$MODE" = "system" ]; then
        ensure_apt_ready
        wait_for_apt_lock
        apt-get "${APT_OPTS[@]}" install --reinstall -y xgraph
    fi
elif command -v xgraph >/dev/null 2>&1; then
    echo "[OK] xgraph binary libraries verified"
fi

if nam_needs_shim; then
    if [ -x /usr/local/bin/nam ] && [ -f /usr/local/lib/nam_fix.so ] && grep -q "nam_fix.so" /usr/local/bin/nam 2>/dev/null; then
        echo "[OK] System-wide NAM compatibility shim is installed (/usr/local/bin/nam)"
    elif [ "$MODE" = "user" ] && [ -x "$HOME/.local/bin/nam" ] && grep -q "nam_fix.so" "$HOME/.local/bin/nam" 2>/dev/null; then
        echo "[OK] User NAM compatibility shim is installed ($HOME/.local/bin/nam)"
    else
        echo "[FIX NEEDED] Detected libtclcl1 + Tk 8.6 'source -encoding utf-8' incompatibility"
        if [ "$MODE" = "system" ] || [ "$MODE" = "user" ]; then
            install_nam_shim "$MODE"
        else
            echo "  -> Run 'sudo bash $0' (or 'bash $0 --user') to install the NAM compatibility shim"
        fi
    fi
else
    if [ "$MODE" = "system" ] && [ -f /usr/local/bin/nam ] && grep -q "nam_fix.so" /usr/local/bin/nam 2>/dev/null; then
        rm -f /usr/local/bin/nam /usr/local/lib/nam_fix.so /usr/local/lib/nam_fix.c
    fi
    echo "[OK] nam does not hit the Tk 8.6 source incompatibility on this Ubuntu version"
fi

# Live GUI test for nam when DISPLAY or xvfb-run is present (only after fix or during check)
if [ "$MODE" != "check" ] || { [ -x /usr/local/bin/nam ] || [ -x "$HOME/.local/bin/nam" ] || ! nam_needs_shim; }; then
    check_nam_gui_launch || true
fi

# Warn if any active tool in PATH is shadowed outside /usr/bin (e.g. /opt/ns-allinone-*)
for t in ns nam xgraph; do
    active_path="$(command -v "$t" 2>/dev/null || true)"
    if [ -n "$active_path" ] && [ "$active_path" != "/usr/bin/$t" ]; then
        if [ "$t" = "nam" ] && grep -q "nam_fix.so" "$active_path" 2>/dev/null; then
            continue
        fi
        echo "[WARNING] '$t' resolves to '$active_path' instead of '/usr/bin/$t' (check PATH)"
    fi
done

echo ""
echo "=== Summary ==="
echo "ns     : $(command -v ns || echo 'missing') ($(pkg_version ns2))"
echo "nam    : $(command -v nam || echo 'missing') ($(pkg_version nam))"
echo "xgraph : $(command -v xgraph || echo 'missing') ($(pkg_version xgraph))"
echo "awk    : $(command -v awk || echo 'missing') ($(awk --version 2>&1 | head -n 1))"
