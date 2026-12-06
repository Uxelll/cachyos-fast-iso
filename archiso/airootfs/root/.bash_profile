# Auto-launch CachyOS Fast Offline Installer on tty1
CURRENT_TTY="$(tty 2>/dev/null || true)"
if [[ "$CURRENT_TTY" == "/dev/tty1" ]]; then
    if [[ -x /usr/local/bin/cachyos-fast-install ]]; then
        /usr/local/bin/cachyos-fast-install
        echo ""
        echo "Installer exited. Run 'cachyos-fast-install' anytime to restart, or 'nmtui' for Wi-Fi."
    fi
elif [[ "$CURRENT_TTY" == /dev/ttyS* ]]; then
    echo "CachyOS Fast Offline Installer live shell (${CURRENT_TTY})."
    echo "Run 'cachyos-fast-install' to launch the installer."
fi
