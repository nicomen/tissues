#!/usr/bin/env sh
set -e

SCRIPT_URL="https://raw.githubusercontent.com/nicomen/tissues/main/tissues"
INSTALL_DIR=""

# Find a writable directory in PATH
for dir in "$HOME/.local/bin" "$HOME/bin" /usr/local/bin; do
    if [ -d "$dir" ] && [ -w "$dir" ]; then
        INSTALL_DIR="$dir"
        break
    fi
done

# Create ~/.local/bin if nothing else found
if [ -z "$INSTALL_DIR" ]; then
    INSTALL_DIR="$HOME/.local/bin"
    mkdir -p "$INSTALL_DIR"
    echo "Created $INSTALL_DIR — make sure it is in your PATH."
    echo "  Add this to your ~/.bashrc or ~/.zshrc:"
    echo '  export PATH="$HOME/.local/bin:$PATH"'
fi

if ! command -v perl >/dev/null 2>&1; then
    echo "Error: Perl is not installed."
    echo ""
    echo "Install it with your package manager:"
    echo "  Debian/Ubuntu:  sudo apt install perl"
    echo "  Fedora/RHEL:    sudo dnf install perl"
    echo "  macOS:          brew install perl   (or use the system Perl)"
    echo "  Arch:           sudo pacman -S perl"
    exit 1
fi

# Curses and Term::ReadKey are compiled, so they can't be inside the script.
missing=""
for m in Curses Term::ReadKey; do
    perl -M"$m" -e 1 2>/dev/null || missing="$missing $m"
done

DEST="$INSTALL_DIR/tissues"
echo "Installing tissues to $DEST ..."
curl -fsSL "$SCRIPT_URL" -o "$DEST"
chmod +x "$DEST"

if [ -n "$missing" ]; then
    echo ""
    echo "tissues also needs these Perl modules:$missing"
    echo "  Debian/Ubuntu:  sudo apt install libcurses-perl libterm-readkey-perl"
    echo "  Fedora/RHEL:    sudo dnf install perl-Curses perl-TermReadKey"
    echo "  Others:         cpanm Curses Term::ReadKey   (needs the ncurses headers)"
    exit 1
fi

echo "Done. Run: tissues"
