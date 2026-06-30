# vim: set ft=make :
#
# 60-custom.just -- image-local ujust recipes for napanto/bluefin-dx-custom.
#
# This is the ublue-blessed custom hook: /usr/share/ublue-os/just/00-entry.just
# already carries `import? "/usr/share/ublue-os/just/60-custom.just"`, so any
# recipe dropped here is auto-imported into `ujust` with no edit to base files.
# (A NN-name.just is NOT auto-discovered -- only the named entry imports are.)

# Set up the HP Reverb G2 / Monado VR runtime. Idempotent; safe to re-run.
#
# Bluefin LTS is el10 (glibc 2.39); the FOSS VR stack (Monado/basalt/opencomposite)
# targets Fedora-current (glibc 2.43), so the runtime lives in a Fedora `vr`
# distrobox that shares this host's GPU, the headset USB, Wayland and
# $XDG_RUNTIME_DIR. The host image carries only the plumbing: RADV/Vulkan
# diagnostics, the 70-vr-reverb-g2.rules udev access rule, and the
# vr-run/vr-start/vr-stop helpers. This recipe builds the box + installs the
# pre-built Fedora VR packages (all three paths -- see ~/Documents/hp-reverb-g2-vr.md).
[group('Apps')]
vr-setup:
    #!/usr/bin/bash
    set -euo pipefail

    # --- Fedora 'vr' distrobox --------------------------------------------
    echo ":: Creating the Fedora 'vr' distrobox (Monado runtime lives here)"
    # Realtime: Monado wants RT scheduling for smooth frametimes + reprojection.
    # realtime-setup ships the @realtime rtprio limits on the host (the image also
    # creates the 'realtime' group via sysusers); ensure you're in the group, then
    # pass --ulimit rtprio into the box. The --ulimit only succeeds once your
    # session actually has the raised hard limit, i.e. AFTER a re-login.
    getent group realtime >/dev/null || sudo groupadd -r realtime
    id -nG | grep -qw realtime || { sudo usermod -aG realtime "$USER"; \
        echo "!! Added $USER to 'realtime' -- LOG OUT and back in, then re-run 'ujust vr-setup'."; }
    # Box base = Fedora (latest - 1). Its glibc MUST be <= the Flatpak runtime's
    # glibc, so Monado's OpenXR lib (built in this box) loads inside Flatpak
    # Steam's Proton sandbox when launching VR games. The freedesktop Flatpak
    # runtime runs ~one Fedora release behind (runtime 25.08 = glibc 2.42 =
    # Fedora 43), so latest-1 matches. Bump toward latest once the Flatpak
    # runtime catches up (check: the box glibc must be <= `flatpak run
    # --command=ldd com.valvesoftware.Steam --version`).
    FED_LATEST=$(skopeo inspect docker://registry.fedoraproject.org/fedora:latest 2>/dev/null | jq -r .Labels.version | grep -oE '^[0-9]+')
    FED_VER=$(( ${FED_LATEST:-44} - 1 ))
    echo ":: Using Fedora ${FED_VER} for the box (latest-1, to match the Flatpak runtime glibc)"
    RT_FLAGS=""; [ "$(ulimit -Hr 2>/dev/null || echo 0)" -gt 0 ] && \
        RT_FLAGS="--cap-add SYS_NICE --ulimit rtprio=99 --ulimit memlock=-1"
    distrobox create --name vr --image registry.fedoraproject.org/fedora:${FED_VER} --yes \
        ${RT_FLAGS:+--additional-flags "$RT_FLAGS"} || true
    distrobox enter vr -- true   # first-run init

    # --- VR runtime: all pre-built, stock Fedora --------------------------
    # monado + basalt-monado(-devel)  -> runtime + 6DOF SLAM (Path A, the default)
    # opencomposite                   -> OpenVR layer for games (sim-racing)
    # envision + envision-monado/xrizer -> optional GUI orchestrator (Path C); the
    #   -monado/-xrizer subpackages pull the BUILD deps so Envision compiles them.
    # git + git-lfs                   -> Envision clones the Monado/xrizer sources
    #   it builds (Envision flags "Missing dependencies: git" without them).
    echo ":: Installing the Fedora VR stack inside the box"
    distrobox enter vr -- sudo dnf install -y \
        monado basalt-monado basalt-monado-devel opencomposite \
        envision envision-monado envision-xrizer git git-lfs \
        mesa-vulkan-drivers mesa-dri-drivers vulkan-tools vulkan-loader

    # Path C (Envision) build deps -- Envision COMPILES Monado + xrizer from
    # source, and git-main Monado needs more than the envision-* metapackages
    # pull. This is the tested set from the upstream envision-oci Containerfile.
    echo ":: Installing Envision build dependencies (Path C source builds)"
    distrobox enter vr -- sudo dnf install -y \
        @development-tools \
        openxr-libs openvr-api libuvc openhmd opencv onnxruntime librealsense opencv-video eigen3-devel \
        bc boost-devel bzip2-devel libepoxy-devel libxkbcommon-devel yaml-cpp-devel ccache mold sqlite-devel \
        onnxruntime-devel fmt-devel glew-devel gtest-devel jq lz4-devel tbb-devel

    # --- Steam + Proton tooling (Flatpak, on the host) --------------------
    echo ":: Installing Steam + Proton tooling (Flatpak)"
    flatpak install -y flathub \
        com.valvesoftware.Steam \
        net.davidotek.pupgui2 \
        com.github.Matoking.protontricks \
        io.github.lawstorant.boxflat

    # --- Let Flatpak Steam reach Monado's IPC socket + OpenXR/OpenVR ------
    echo ":: Wiring Flatpak Steam to the Monado runtime"
    # xdg-data/envision:ro is the load-bearing one: when you run VR through
    # Envision (Path C), active_runtime.json points at the Monado OpenXR .so
    # under ~/.local/share/envision/prefixes/.../lib64/, so Flatpak Steam's
    # Proton sandbox must be able to READ that dir or the game falls back to
    # flat. The :ro openxr/openvr configs only carry the *pointer*; this carries
    # the actual library it points to.
    flatpak override --user \
        --filesystem="xdg-run/monado_comp_ipc" \
        --filesystem="xdg-data/envision:ro" \
        --filesystem="xdg-config/openxr:ro" \
        --filesystem="xdg-config/openvr:ro" \
        com.valvesoftware.Steam

    echo ""
    echo "VR setup complete. Start the runtime with 'vr-start', then put the headset on."
    echo "See ~/Documents/hp-reverb-g2-vr.md for usage, the three runtime paths, and tracking notes."
