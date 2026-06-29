# vim: set ft=make :
#
# 60-custom.just -- image-local ujust recipes for napanto/bluefin-dx-custom.
#
# This is the ublue-blessed custom hook: /usr/share/ublue-os/just/00-entry.just
# already carries `import? "/usr/share/ublue-os/just/60-custom.just"`, so any
# recipe dropped here is auto-imported into `ujust` with no edit to base files.
# (A NN-name.just is NOT auto-discovered -- only the names entry imports are.)

# Activate the user-space HP Reverb G2 / Monado VR runtime (Homebrew XR pieces +
# Steam/Proton flatpaks + Envision<->Flatpak-Steam overrides). Idempotent; safe
# to re-run. The host image only carries the graphics/device/input plumbing --
# the fast-moving runtime lives in user space, so this is the per-user step.
[group('Apps')]
vr-setup:
    #!/usr/bin/bash
    set -euo pipefail

    # --- XR runtime via Homebrew ------------------------------------------
    # Envision (the Monado build/orchestrator), Monado, WayVR and motoc come from
    # the matrixfurry.com/xr tap, which is hosted on tangled.org -- NOT GitHub.
    #
    # We install `envision` + `monado`, NOT the `envision-oci` cask: -oci is a
    # dev-only build that, per its own caveat, lacks realtime reprojection (the
    # headset-comfort feature we actually need).
    #
    # Idempotency: a non-GitHub tap is untrusted by default, so `brew trust` is
    # required before install will proceed non-interactively. Re-tapping is
    # guarded, and `brew trust` / `brew install` are no-ops once already done.
    if ! brew tap | grep -qx 'matrixfurry.com/xr'; then
        brew tap matrixfurry.com/xr https://tangled.org/matrixfurry.com/homebrew-xr
    fi
    brew trust matrixfurry.com/xr || true
    brew install envision monado wayvr motoc

    # --- Steam + Proton tooling (Flatpak) ---------------------------------
    flatpak install -y flathub \
        com.valvesoftware.Steam \
        net.davidotek.pupgui2 \
        com.github.Matoking.protontricks \
        io.github.lawstorant.boxflat

    # --- Let Flatpak Steam see the Envision/Monado runtime ----------------
    flatpak override --user \
        --filesystem="xdg-data/envision:ro" \
        --filesystem="xdg-run/monado_comp_ipc" \
        --filesystem="xdg-config/openxr:ro" \
        --filesystem="xdg-config/openvr:ro" \
        com.valvesoftware.Steam

    echo "VR user setup complete."
