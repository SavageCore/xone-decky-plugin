#!/bin/bash
# Xone Driver Installation Script for Steam Deck
# Adapted from https://github.com/SavageCore/xone-steam-deck-installer
# This script runs as root via Decky Loader

set -e

# Configuration
XONE_LOCAL_REPO="/home/deck/repos/xone"
XPAD_NOONE_LOCAL_REPO="/home/deck/repos/xpad-noone"
XONE_REMOTE_REPO="https://github.com/dlundqvist/xone"
XPAD_NOONE_VERSION="1.0"

REQUIRED_PACKAGES=("curl" "wget" "git" "gcc" "cabextract" "dkms" "libisl" "libmpc" "plymouth")
DISTRO_PACKAGES=("xone-dkms" "xone-dongle-firmware")

# ============================================================================
# Helper Functions
# ============================================================================

log_info() {
    echo "[INFO] $1"
}

log_error() {
    echo "[ERROR] $1" >&2
}

# Get the package providing the currently running kernel (not just the latest
# installed linux-neptune-N - SteamOS preview/beta kernels like -drm-exec are
# excluded by that pattern, which pointed installs at the wrong headers package)
running_kernel_pkg() {
    cat "/usr/lib/modules/$(uname -r)/pkgbase" 2>/dev/null ||
        pacman -Qsq linux-neptune 2>/dev/null | grep -E "^linux-neptune-[0-9]+$" | tail -n 1
}

# True if xone is built and installed for the *running* kernel. A plain
# "dkms status xone" also matches builds for other (older) kernels.
xone_installed() {
    dkms status -m xone -k "$(uname -r)" 2>/dev/null | grep -q "installed"
}

# Some distros (e.g. CachyOS) package xone. Prefer that: pacman then updates
# the driver source together with the kernel, so it keeps building.
distro_package_available() {
    pacman -Si "${DISTRO_PACKAGES[@]}" >/dev/null 2>&1
}

# Check for kernel header mismatch and attempt auto-fix
# Returns: 0 if fixed (reboot needed), 1 if no mismatch, 2 if fix failed
check_kernel_header_mismatch() {
    local dkms_output="$1"
    
    # Check if the error message indicates missing kernel headers
    if echo "$dkms_output" | grep -q "Your kernel headers for kernel .* cannot be found"; then
        log_error "Kernel headers mismatch detected!"
        log_info "Your running kernel does not match the installed kernel headers."
        log_info "This is a known issue on SteamOS after system updates."
        
        # Get the package providing the currently running kernel
        local linux_pkg
        linux_pkg=$(running_kernel_pkg)

        if [ -n "$linux_pkg" ]; then
            # If the running kernel's own package has no update available,
            # reinstalling and rebooting changes nothing - that's the loop
            # issue #1 reporters hit. Fail without rebooting instead.
            if ! pacman -Qu "$linux_pkg" >/dev/null 2>&1; then
                log_error "No update available for $linux_pkg; a reboot will not fix this."
                echo "KERNEL_HEADERS_UNAVAILABLE"
                return 2
            fi

            log_info "Attempting to upgrade kernel package: $linux_pkg"

            if pacman -S "$linux_pkg" --noconfirm >/dev/null 2>&1; then
                log_info "Kernel package upgraded successfully!"
                echo "KERNEL_UPGRADED"
                return 0  # Fixed, reboot needed
            else
                log_error "Failed to upgrade kernel package"
                echo "KERNEL_UPGRADE_FAILED"
                return 2  # Fix failed
            fi
        else
            log_error "Could not determine kernel package name"
            echo "KERNEL_PACKAGE_UNKNOWN"
            return 2  # Fix failed
        fi
    fi
    
    return 1  # No mismatch detected
}

# Check and save steamos-readonly state
ORIGINAL_READONLY_STATE="unknown"
check_readonly_state() {
    ORIGINAL_READONLY_STATE=$(steamos-readonly status 2>/dev/null || echo "unknown")
    log_info "Original steamos-readonly state: $ORIGINAL_READONLY_STATE"
}

# Disable steamos-readonly if enabled
disable_readonly() {
    if [ "$ORIGINAL_READONLY_STATE" = "enabled" ]; then
        log_info "Disabling steamos-readonly..."
        steamos-readonly disable
    fi
}

# Restore steamos-readonly to original state
restore_readonly() {
    if [ "$ORIGINAL_READONLY_STATE" = "enabled" ]; then
        log_info "Re-enabling steamos-readonly..."
        steamos-readonly enable
    else
        log_info "Leaving steamos-readonly in current state (was: $ORIGINAL_READONLY_STATE)"
    fi
}

# Initialize pacman keyring if needed
init_pacman() {
    if ! pacman-key --list-keys >/dev/null 2>&1; then
        log_info "Initializing pacman keyring..."
        pacman-key --init
    fi
    
    log_info "Refreshing pacman keys..."
    pacman-key --populate archlinux holo >/dev/null 2>&1 || true
}

# Install linux headers for current kernel
install_linux_headers() {
    log_info "Checking for linux headers..."
    
    local linux_pkg
    linux_pkg=$(running_kernel_pkg)

    if [ -z "$linux_pkg" ]; then
        log_error "Could not determine linux-neptune package"
        return 1
    fi

    local kernel_headers="${linux_pkg}-headers"
    log_info "Using kernel headers package: $kernel_headers"

    # Check if already installed and up to date
    if pacman -Qs "$kernel_headers" >/dev/null 2>&1 && ! pacman -Qu "$kernel_headers" >/dev/null 2>&1; then
        log_info "Kernel headers already installed and up to date"
        return 0
    fi

    log_info "Installing kernel headers..."
    pacman -Sy "$kernel_headers" --noconfirm >/dev/null

    # A reboot can't fix a headers package that doesn't exist for this kernel
    # (e.g. a SteamOS preview/beta kernel with no matching -headers package yet).
    # Fail fast here instead of letting DKMS fail and loop on the reboot workaround.
    if [ ! -d "/usr/lib/modules/$(uname -r)/build" ]; then
        log_error "No headers package available for running kernel $(uname -r)"
        return 1
    fi
}

# Install required packages
install_packages() {
    log_info "Checking required packages..."
    
    local packages_to_install=()
    
    for package in "${REQUIRED_PACKAGES[@]}"; do
        if ! pacman -Qs "^${package}$" >/dev/null 2>&1; then
            packages_to_install+=("$package")
        fi
    done
    
    # Check base-devel group
    local base_devel_packages
    base_devel_packages=$(pacman -Sg base-devel 2>/dev/null | cut -d ' ' -f 2)
    for package in $base_devel_packages; do
        if ! pacman -Qs "^${package}$" >/dev/null 2>&1; then
            packages_to_install+=("$package")
        fi
    done
    
    if [ ${#packages_to_install[@]} -gt 0 ]; then
        log_info "Installing packages: ${packages_to_install[*]}"
        pacman -S "${packages_to_install[@]}" --noconfirm >/dev/null
    else
        log_info "All required packages already installed"
    fi
}

# Rename fakeroot.conf to avoid build errors
fix_fakeroot_conf() {
    if [ -f /etc/ld.so.conf.d/fakeroot.conf ]; then
        log_info "Renaming fakeroot.conf..."
        mv /etc/ld.so.conf.d/fakeroot.conf /etc/ld.so.conf.d/fakeroot.conf.bck
    fi
}

# Clone or update xone repo
setup_xone_repo() {
    log_info "Setting up xone repository..."
    
    if [ -d "$XONE_LOCAL_REPO" ]; then
        cd "$XONE_LOCAL_REPO"
        
        # Check if using correct remote
        local current_remote
        current_remote=$(git remote get-url origin 2>/dev/null || echo "")
        
        if [ "$current_remote" != "$XONE_REMOTE_REPO" ]; then
            log_info "Switching to correct xone fork..."
            cd /home/deck/repos
            rm -rf "$XONE_LOCAL_REPO"
            git clone "$XONE_REMOTE_REPO" "$XONE_LOCAL_REPO"
        else
            # Update existing repo
            log_info "Updating xone repository..."
            git reset --hard >/dev/null 2>&1
            git pull >/dev/null 2>&1 || true
        fi
    else
        # Clone new
        log_info "Cloning xone repository..."
        mkdir -p /home/deck/repos
        git clone "$XONE_REMOTE_REPO" "$XONE_LOCAL_REPO"
    fi
}

# Remove xpad-noone. It is discontinued: xone now coexists with the in-tree
# xpad driver, which handles Xbox 360 controllers.
remove_xpad_noone() {
    if [ -n "$(dkms status xpad-noone 2>/dev/null)" ]; then
        log_info "Removing discontinued xpad-noone driver..."
        modprobe -r xpad-noone 2>/dev/null || true
        dkms remove -m xpad-noone -v "$XPAD_NOONE_VERSION" --all >/dev/null 2>&1 || true
    fi
    rm -rf "/usr/src/xpad-noone-$XPAD_NOONE_VERSION" "$XPAD_NOONE_LOCAL_REPO"
    rm -f /etc/modules-load.d/xpad-noone.conf
}

# Remove a xone install that was not made by pacman (its files would conflict
# with the distro packages)
remove_manual_xone() {
    if pacman -Qq xone-dkms >/dev/null 2>&1; then
        return 0
    fi

    log_info "Removing previous manual xone installation..."
    local modules version file
    modules=$(lsmod | grep '^xone_' | cut -d ' ' -f 1 | tr '\n' ' ' || true)
    if [ -n "$modules" ]; then
        # shellcheck disable=SC2086
        modprobe -r -a $modules 2>/dev/null || true
    fi

    for file in /usr/src/xone-*; do
        [ -d "$file" ] || continue
        version=${file#/usr/src/xone-}
        dkms remove -m xone -v "$version" --all >/dev/null 2>&1 || true
        rm -rf "$file" "/var/lib/dkms/xone/$version"
    done
    rm -f /etc/modprobe.d/xone-blacklist.conf

    for file in /usr/lib/firmware/xone_dongle_*.bin; do
        [ -e "$file" ] || continue
        pacman -Qqo "$file" >/dev/null 2>&1 || rm -f "$file"
    done
}

# Install xone from the distro's repositories
install_distro_package() {
    log_info "Installing xone from the distro repositories..."

    if [ ! -d "/usr/lib/modules/$(uname -r)/build" ]; then
        log_error "No kernel headers for running kernel $(uname -r). Reboot if the kernel was just updated, otherwise install its headers package."
        return 1
    fi

    # Download first, so a failure here leaves the existing driver alone.
    # No -y: refreshing without a full upgrade is a partial upgrade.
    if ! pacman -Sw --noconfirm "${DISTRO_PACKAGES[@]}"; then
        log_error "Failed to download xone. Update the system, then try again."
        return 1
    fi

    remove_manual_xone

    # Not --needed: reinstalling makes the DKMS hook rebuild the driver
    if ! pacman -S --noconfirm "${DISTRO_PACKAGES[@]}"; then
        log_error "pacman failed to install xone"
        return 1
    fi

    # pacman succeeds even if the DKMS build in its hook fails
    if ! xone_installed; then
        log_error "xone failed to build for kernel $(uname -r)"
        cat /var/lib/dkms/xone/*/build/make.log 2>/dev/null || true
        return 1
    fi
}

# Install xone driver
install_xone() {
    if xone_installed; then
        log_info "xone driver already installed"
        return 0
    fi
    
    log_info "Installing xone driver..."
    cd "$XONE_LOCAL_REPO"
    
    # Run the install script and capture output to check for errors
    local install_output install_exit_code=0
    install_output=$(./install.sh 2>&1) || install_exit_code=$?

    # Check for kernel header mismatch error
    if echo "$install_output" | grep -q "Your kernel headers for kernel .* cannot be found"; then
        local mismatch_result=0
        check_kernel_header_mismatch "$install_output" || mismatch_result=$?
        if [ $mismatch_result -eq 0 ]; then
            echo "REBOOT_REQUIRED"
            return 100  # Special code for reboot needed
        elif [ $mismatch_result -eq 2 ]; then
            log_error "xone installation failed - kernel header mismatch could not be fixed"
            echo "$install_output"
            return 1
        fi
    fi
    
    # Check if installation failed for other reasons
    if [ $install_exit_code -ne 0 ]; then
        log_error "xone installation failed with exit code $install_exit_code"
        echo "$install_output"
        return 1
    fi
    
    log_info "Downloading xone firmware..."
    ./install/firmware.sh --skip-disclaimer
}

# Load kernel modules
load_modules() {
    log_info "Loading kernel modules..."
    
    # Load xone_dongle
    if ! lsmod | grep -q xone_dongle; then
        modprobe xone_dongle || log_error "Failed to load xone_dongle module"
        
        # Set up autoload
        echo "xone-dongle" > /etc/modules-load.d/xone-dongle.conf
    fi
    
    # Remove conflicting xpad.conf if exists
    if [ -f /etc/modules-load.d/xpad.conf ]; then
        rm /etc/modules-load.d/xpad.conf
    fi
}

# ============================================================================
# Main Installation
# ============================================================================

main() {
    log_info "Starting xone driver installation..."

    if distro_package_available; then
        install_distro_package
        remove_xpad_noone
        load_modules
        log_info "Installation completed successfully!"
        return 0
    fi

    # Save and disable readonly filesystem
    check_readonly_state
    disable_readonly
    
    # Set up trap to restore readonly on exit
    trap restore_readonly EXIT
    
    # Initialize pacman
    init_pacman
    
    # Fix fakeroot issue
    fix_fakeroot_conf
    
    # Install dependencies
    install_linux_headers
    install_packages
    
    # Set up repositories
    setup_xone_repo
    
    # Install drivers
    install_xone
    local xone_result=$?
    if [ $xone_result -eq 100 ]; then
        log_info "Kernel upgraded, reboot required"
        echo "REBOOT_REQUIRED"
        exit 100
    elif [ $xone_result -ne 0 ]; then
        log_error "xone installation failed"
        exit 1
    fi
    
    remove_xpad_noone

    # Load modules
    load_modules
    
    log_info "Installation completed successfully!"
}

main "$@"
