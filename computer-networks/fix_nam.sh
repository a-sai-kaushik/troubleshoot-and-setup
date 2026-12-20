#!/usr/bin/env bash
# Portable fix for the NS2 NAM ("nam: " / Tk_Init / ttk duplicate) startup bug
# on modern Ubuntu/Debian systems across varying architectures and setups.
# Usage:
#   bash fix_nam.sh            # Installs wrapper for current user (~/.local/bin/nam)
#   sudo bash fix_nam.sh --system   # Installs system-wide (/usr/local/bin/nam)

set -euo pipefail

MODE="user"
if [ "${1:-}" = "--system" ]; then
    MODE="system"
fi

# 1. Locate the real nam binary (ignoring any existing wrapper)
REAL_NAM=""
IFS=':' read -ra PATH_DIRS <<< "$PATH"
for d in "${PATH_DIRS[@]}"; do
    [ -z "$d" ] && continue
    cand="$d/nam"
    if [ -x "$cand" ] && ! grep -q "nam_fix.so" "$cand" 2>/dev/null; then
        REAL_NAM="$cand"
        break
    fi
done

if [ -z "$REAL_NAM" ]; then
    echo "Error: 'nam' executable not found in PATH. Install it first (e.g., sudo apt install nam)." >&2
    exit 1
fi
echo "Found real nam binary: $REAL_NAM ($(uname -m))"

# 2. Check compiler availability
if ! command -v gcc >/dev/null 2>&1; then
    echo "Error: 'gcc' is required to build the compatibility shim for $(uname -m)." >&2
    echo "Install it with: sudo apt update && sudo apt install -y gcc" >&2
    exit 1
fi

# 3. Choose install locations (ensuring SO_PATH has no spaces because ld.so splits LD_PRELOAD on spaces)
if [ "$MODE" = "system" ]; then
    if [ "$(id -u)" -ne 0 ]; then
        echo "Error: --system requires root. Run: sudo bash $0 --system" >&2
        exit 1
    fi
    BIN_DIR="/usr/local/bin"
    LIB_DIR="/usr/local/lib"
else
    BIN_DIR="$HOME/.local/bin"
    if [[ "$HOME" == *" "* ]]; then
        LIB_DIR="/tmp/nam_fix_${UID}"
    else
        LIB_DIR="$HOME/.local/share/nam_fix"
    fi
fi

mkdir -p "$BIN_DIR" "$LIB_DIR"
SRC_PATH="$LIB_DIR/nam_fix.c"
SO_PATH="$LIB_DIR/nam_fix.so"
WRAPPER_PATH="$BIN_DIR/nam"

# 4. Write and compile the architecture-independent C shim
cat <<'EOF' > "$SRC_PATH"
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

gcc -shared -fPIC "$SRC_PATH" -o "$SO_PATH" -ldl
echo "Compiled shim: $SO_PATH"

# 5. Create wrapper (passes -a to avoid ~/.nam-port space bug & handles paths with spaces)
cat <<EOF > "$WRAPPER_PATH"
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
exec env LD_PRELOAD="$SO_PATH" "$REAL_NAM" "\${ARGS[@]}" \
    > >(grep -v -F "Another nam instance is running..." ) \
    2> >(grep -v -F "Fontconfig warning: using without calling FcInit()" >&2)
EOF
chmod +x "$WRAPPER_PATH"
echo "Installed wrapper: $WRAPPER_PATH"

# 6. Ensure user bin directory precedes /usr/bin in PATH
if [ "$MODE" = "user" ]; then
    PATH_LINE='export PATH="$HOME/.local/bin:$PATH"'
    for rc in "$HOME/.bashrc" "$HOME/.profile"; do
        if [ -f "$rc" ]; then
            if ! grep -Fq '$HOME/.local/bin' "$rc"; then
                printf '\n# Added by fix_nam.sh so fixed nam wrapper runs first\n%s\n' "$PATH_LINE" >> "$rc"
                echo "Updated $rc"
            fi
        fi
    done
    export PATH="$HOME/.local/bin:$PATH"
fi

echo ""
echo "Setup complete! Active nam: $(command -v nam)"
if [ "$MODE" = "user" ]; then
    echo "Run 'source ~/.bashrc' (or open a new terminal), then run 'ns lab1.tcl' or 'nam lab1.nam'."
else
    echo "All users can now run 'ns lab1.tcl' or 'nam lab1.nam' directly."
fi
