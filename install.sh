#!/usr/bin/env bash
# Build voipdialer and install the binary, config, icon and launcher entry.
#
#   ./install.sh                 # ReleaseSafe build into ~/.local/bin
#   ./install.sh --debug         # Debug build (faster to compile, bigger/slower)
#   ./install.sh --prefix DIR    # different bin directory
#   ./install.sh --force-config  # overwrite an existing ~/.config/voipdialer/dialer.toml
set -euo pipefail

usage() {
    sed -n '2,7p' "$0" | sed 's/^# \{0,1\}//'
}

prefix="${HOME}/.local/bin"
optimize="ReleaseSafe"
force_config=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        --prefix)
            [ "$#" -ge 2 ] || { echo "install.sh: --prefix needs a directory" >&2; exit 2; }
            prefix="$2"
            shift 2
            ;;
        --debug) optimize="Debug"; shift ;;
        --force-config) force_config=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "install.sh: unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
done

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$repo"

zig_bin="zig"
if [ -x "$repo/.toolchain/zig/zig" ]; then
    zig_bin="$repo/.toolchain/zig/zig"
fi
if ! command -v "$zig_bin" >/dev/null 2>&1; then
    echo "install.sh: zig not found (expected .toolchain/zig/zig or zig on PATH)" >&2
    exit 1
fi

echo "building ($optimize)"
"$zig_bin" build -Doptimize="$optimize"

install -d "$prefix"
install -m 0755 zig-out/bin/voipdialer "$prefix/voipdialer"
echo "binary   $prefix/voipdialer"

# The panels ship with the binary: `voipdialer gui` runs quickshell against
# shell.qml, and `voipdialer panel` serves panel.html in a browser.
gui_dir="$(dirname "$prefix")/share/voipdialer/gui"
install -d "$gui_dir"
sed "s|@BIN@|$prefix/voipdialer|g" gui/shell.qml > "$gui_dir/shell.qml"
chmod 0644 "$gui_dir/shell.qml"
install -m 0644 gui/panel.html "$gui_dir/panel.html"
echo "gui      $gui_dir/shell.qml  (voipdialer gui)"
echo "panel    $gui_dir/panel.html  (voipdialer panel, any platform)"

config_dir="${XDG_CONFIG_HOME:-$HOME/.config}/voipdialer"
config="$config_dir/dialer.toml"
if [ -f "$config" ] && [ "$force_config" -eq 0 ]; then
    echo "config   $config (kept)"
elif [ -f dialer.toml ]; then
    install -d -m 0700 "$config_dir"
    install -m 0600 dialer.toml "$config"
    echo "config   $config"
else
    echo "config   none - run 'voipdialer init' or copy dialer.toml.example" >&2
fi

data_dir="${XDG_DATA_HOME:-$HOME/.local/share}"
install -d "$data_dir/icons/hicolor/scalable/apps" "$data_dir/applications"
install -m 0644 packaging/voipdialer.svg "$data_dir/icons/hicolor/scalable/apps/voipdialer.svg"
# The launcher starts the panel; the terminal UI keeps its own entry.
sed "s|@EXEC@|$prefix/voipdialer|g" packaging/voipdialer.desktop \
    > "$data_dir/applications/voipdialer.desktop"
sed "s|@EXEC@|$prefix/voipdialer|g" packaging/voipdialer-terminal.desktop \
    > "$data_dir/applications/voipdialer-terminal.desktop"
chmod 0644 "$data_dir/applications/voipdialer.desktop" "$data_dir/applications/voipdialer-terminal.desktop"
rm -f "$data_dir/applications/voipdialer-gui.desktop"   # replaced by voipdialer.desktop
echo "icon     $data_dir/icons/hicolor/scalable/apps/voipdialer.svg"
echo "launcher $data_dir/applications/voipdialer.desktop"
echo "launcher $data_dir/applications/voipdialer-terminal.desktop"

# Also register the panel as a named quickshell config, so `qs -c voipdialer`
# works for people who start quickshell from their own compositor config.
if command -v qs >/dev/null 2>&1; then
    qs_dir="${XDG_CONFIG_HOME:-$HOME/.config}/quickshell/voipdialer"
    install -d "$qs_dir"
    sed "s|@BIN@|$prefix/voipdialer|g" gui/shell.qml > "$qs_dir/shell.qml"
    chmod 0644 "$qs_dir/shell.qml"
    echo "panel    $qs_dir/shell.qml  (qs -c voipdialer)"
else
    echo "panel    quickshell not installed; 'voipdialer gui' will say so" >&2
fi

# Refresh the caches the launcher and icon themes read.
command -v update-desktop-database >/dev/null 2>&1 &&
    update-desktop-database "$data_dir/applications" >/dev/null 2>&1 || true
command -v gtk-update-icon-cache >/dev/null 2>&1 &&
    gtk-update-icon-cache -f -t "$data_dir/icons/hicolor" >/dev/null 2>&1 || true

case ":${PATH}:" in
    *":$prefix:"*) ;;
    *) echo "warning: $prefix is not on PATH; run $prefix/voipdialer by full path" >&2 ;;
esac

echo "done - 'voipdialer gui' opens the panel, 'voipdialer shell' the terminal UI"
