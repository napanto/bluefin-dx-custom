# bluefin-dx-custom

Personal [bootc](https://bootc-dev.github.io/bootc/) images built on top of
[**Bluefin LTS**](https://github.com/projectbluefin/bluefin-lts). **One**
Containerfile builds **five** variants from a single, centralized set of
"additions" — the only thing that differs per variant is how the kernel (and
the kernel-coupled userspace: `perf`, `kernel-tools`, …) is handled.

> **projectbluefin migration (2026-07).** Upstream moved from the `ublue-os`
> GitHub org to `projectbluefin` with a new deploy pipeline. The old
> `ghcr.io/ublue-os/bluefin-dx:lts*` bases are legacy, the **`-dx` images were
> discontinued** (upstream's replacement, `ujust devmode`, is runtime-only —
> groups/brew/Lima — and does *not* bake docker/VS Code/libvirt into the
> image), and most `ghcr.io/projectbluefin/bluefin-lts` tags currently ship a
> **Fedora ("coreos-stable") kernel** on the el10 userspace instead of the el10
> kernel — a transitional tag mess: per the maintainer (2026-07-18) the 6.12
> CentOS kernel **stays** ("it's our only guaranteed ZFS") pending a tag
> reorganization. This repo therefore (a) builds every variant on the
> projectbluefin base (tag resolved at build time — see the workflow's
> *Resolve base* step: the upstream floating tags are single-arch and have
> pointed at the wrong arch), (b) replicates the dx overlay itself
> (`build_files/dx.sh`), and (c) has `stock` **enforce** the original CentOS
> el10 kernel itself, so `:lts` is 6.12 + ZFS no matter which kernel any base
> tag carries.

## The five variants

All variants build on `ghcr.io/projectbluefin/bluefin-lts` (tag `stable`,
falling back to `lts` → `10` if `stable` doesn't currently provide amd64).

| Tag | Kernel | Kernel-coupled userspace | ZFS |
| --- | --- | --- | --- |
| **`:lts`** | the **original CentOS el10 `6.12.x`** kernel, **enforced** (kept if the base ships it, installed from the CentOS repos if the base ships the Fedora kernel) | el10 — matches, **no swap** | **guaranteed** — base `kmod-zfs` kept (el10 base) or **rebuilt** against the el kernel |
| **`:lts-rt`** | CentOS Stream 10 **`kernel-rt`** (el10) | el10 — matches, **no swap** | **rebuilt** from source |
| **`:lts-hwe`** | **latest stable Fedora** kernel (detected dynamically) | swapped to the same **`fc<latest>`** NEVRA | **gated** — rebuilt when OpenZFS supports the kernel (7.1.x currently doesn't build) |
| **`:lts-vanilla`** | latest **vanilla** COPR `kernel` (`*.vanilla.fc<latest>`) | realigned to the **vanilla** NEVRA | **gated** — no OpenZFS supports `7.1.x` yet |
| **`:lts-vanilla-rt`** | latest **vanilla** COPR `kernel-rt` | realigned to the **vanilla** NEVRA | **gated** — same `7.1.x` gap |

All five share the **same additions** (see *What every variant adds* below); the
kernel is the only axis of difference.

Images are rebuilt **nightly** by GitHub Actions (and on every push). **Nothing
version-specific is hardcoded** — the el version (`rpm -E %rhel`), the latest
stable Fedora release, the kernel NEVRA, and the OpenZFS release are all derived
at build time, so each rebuild tracks whatever the base / Koji / the COPR / Fedora
/ OpenZFS currently ship (and keeps working when bluefin moves to el11, when
Fedora 45 ships, etc.).

Image refs: **`ghcr.io/napanto/bluefin-dx-custom:<tag>`** (plus date-stamped
`:<tag>.YYYYMMDD` tags for rollback).

---

## Rebase to one of these images (run on the host)

> **Prerequisite (one-time):** the GHCR package must be **public** so the host
> can pull with no auth — set it once in the web UI (GitHub → profile → Packages
> → `bluefin-dx-custom` → Package settings → Danger Zone → Change visibility →
> Public). GitHub has no REST API for this. If you'd rather keep it private, see
> *Fully-private alternative* at the bottom.

Pick a variant and switch:

```bash
# latest-stable-Fedora HWE kernel (zfs rebuilt)
sudo bootc switch ghcr.io/napanto/bluefin-dx-custom:lts-hwe

# the base's Fedora coreos-stable kernel, untouched (zfs kept)
sudo bootc switch ghcr.io/napanto/bluefin-dx-custom:lts

# CentOS Stream 10 realtime kernel (latency, not gaming; zfs dropped)
sudo bootc switch ghcr.io/napanto/bluefin-dx-custom:lts-rt

# latest vanilla mainline kernel (floats with the COPR; zfs dropped)
sudo bootc switch ghcr.io/napanto/bluefin-dx-custom:lts-vanilla

# vanilla mainline realtime kernel (zfs dropped)
sudo bootc switch ghcr.io/napanto/bluefin-dx-custom:lts-vanilla-rt
```

Then **reboot**.

> On **bootc ≥ 1.15** do **not** pass `--enforce-container-sigpolicy=false` (it
> errors: *"unexpected value 'false'"*) and the old
> `--target-no-signature-verification` is a no-op. The pull is unverified by
> default (`ostree-unverified-registry`), matching how the host already tracks
> upstream. The images are unsigned (see *Signing*).

Confirm after reboot:

```bash
bootc status                 # Booted image == the variant you switched to
rpm -q perf kernel-core      # (hwe/vanilla) perf NEVRA should match the kernel
uname -r                     # the expected kernel flavor/version
```

### Pull a newer build of the **same** tag

`bootc switch` to the *same* ref is a no-op ("Image specification is unchanged").
To fetch a newer nightly digest of the tag you're already on:

```bash
sudo bootc upgrade
```

(Your existing `bootc`/`uupd` auto-update does this for you each night.)

### Rollback

```bash
sudo bootc switch ghcr.io/napanto/bluefin-dx-custom:<tag>.YYYYMMDD   # pin a date tag
# or:
sudo bootc rollback                                                   # previous deployment
```

---

## Caveats per variant

- **ZFS is REBUILT from source on the kernel-swapped variants**, not dropped. The
  base ships `kmod-zfs` built against *its own* kernel; once we replace the kernel
  that module can't load. Instead of losing ZFS, `build_files/zfs.sh` compiles
  **OpenZFS (kmod + matching userspace) against the new kernel-devel** (mirroring
  the hid-tmff2 source-build), verifies the `zfs.ko` `vermagic` matches and that
  `modprobe zfs` resolves, and installs it. The OpenZFS release is **chosen
  dynamically** per kernel: the latest **stable** OpenZFS if its `META`
  `Linux-Maximum` covers the kernel, otherwise OpenZFS **`master`**.
  - `:lts` keeps the base `kmod-zfs` `2.3.7` (its kernel is untouched).
  - `:lts-hwe` gets a source-built OpenZFS **when one supports its kernel** —
    as of 2026-07-18 the latest Fedora kernel is `7.1.x`, above what any
    OpenZFS compiles against, so hwe is **gated / ZFS-absent** like the vanilla
    tags (`zfs_require=0`) and auto-recovers when OpenZFS catches up.
  - `:lts-rt` (el10-rt `6.12`+rt) **also** gets a source-built **OpenZFS 2.4.3** —
    PREEMPT_RT does *not* trip the GPL-only-symbol wall for this kernel (verified:
    `modpost` succeeds, `modprobe zfs` resolves).
  - `:lts-vanilla` / `:lts-vanilla-rt` (mainline `7.1.1`) are currently **gated /
    ZFS-absent**: even OpenZFS `master` (`Linux-Maximum 7.1`) fails `./configure`
    on the `7.1.1` block-device API (`bops->check_events()`). This is the honest
    feasibility gate — the build stays green and ships without ZFS rather than
    faking it, and auto-recovers when OpenZFS supports `7.1` or the COPR's kernel
    moves to a supported line.
  - The initramfs is always regenerated with **LVM/storage** support, so every
    swapped-kernel tag boots fine regardless of ZFS (root is LVM).
- **`:lts-vanilla` / `:lts-vanilla-rt` float.** They track the **latest** build
  in the `@kernel-vanilla/stable` COPR, which auto-prunes to a single build —
  there is no pinned version. A nightly rebuild may jump kernel versions. The
  COPR ships matching `perf`/`kernel-tools`/`libperf`/`python3-perf`/`kernel-headers`
  at the same NEVR, so userspace stays aligned. Because the COPR currently tracks
  mainline `7.1.x` (above stable OpenZFS's `7.0` ceiling), ZFS on these tags is
  built from OpenZFS `master` when possible.
- **`:lts-vanilla` / `:lts-vanilla-rt` bake a `kernel.modprobe` karg.** The
  vanilla COPR kernels are built for Fedora ≥ 42's merged-sbin layout
  (`CONFIG_MODPROBE_PATH="/usr/bin/modprobe"`), but the el10 userspace ships
  modprobe only at `/usr/sbin/modprobe` — so **kernel-initiated** module
  autoload (filesystems on `mount`, netfilter, crypto, …) execs a nonexistent
  path and silently fails, and the deployment can't even mount its XFS root
  (dracut emergency shell, empty journal; udev-loaded modules like `nvme` are
  unaffected because libkmod bypasses the usermode helper). `kernel.sh` detects
  the mismatch from the installed kernel's own config and bakes
  `/usr/lib/bootc/kargs.d/50-vanilla-modprobe-path.toml` with
  `sysctl.kernel.modprobe=/usr/sbin/modprobe` (applied by the kernel *before*
  the initramfs runs). Self-disabling: prints
  `WORKAROUND-INACTIVE: vanilla-modprobe-path` once kernel config and
  userspace agree.
- **`:lts-rt` / `:lts-vanilla-rt` are realtime kernels.** RT trades throughput
  for determinism — they are for **low-latency** workloads (audio, control), not
  gaming, where the stock or HWE kernel will perform better.
- **`:lts` (stock) enforces the original CentOS el10 `6.12.x` kernel.**
  Upstream's tags are mid-reorganization (most currently carry the Fedora
  coreos-stable kernel; the maintainer confirmed 6.12 stays as their
  guaranteed-ZFS line). `stock` doesn't trust the tag: if the base kernel is
  already el10 it keeps it untouched (original behavior); otherwise it erases
  the Fedora kernel and installs the latest CentOS `kernel` from the base's
  own repos (local-RPM install to sidestep the base's `installonlypkgs=''`
  filter), with the matching el10 `perf`/`kernel-tools` — no Fedora
  userspace/llvm swap either way.
- **`:lts-hwe` tracks the latest stable Fedora kernel.** Upstream pins the
  coreos-stable kernel it validated; this image **swaps it for the current
  latest-stable Fedora kernel** (detected dynamically) and aligns the
  kernel-coupled userspace to that same `fc<latest>` NEVRA from Koji, failing
  the build loudly if it can't. See *How the hwe kernel swap works* below.

---

## What every variant adds (centralized in `build_files/`)

The additions are kernel-independent and applied to **all five** variants:

- **The dx developer overlay** (`build_files/dx.sh` + `files/dx/`): replicates
  the discontinued upstream `-dx` layer, mirroring upstream's dx overrides
  verbatim — **VS Code** (Microsoft repo), the **docker-ce** stack
  (docker-ce/cli/model-plugin/containerd/buildx/compose), **libvirt/KVM**
  (`libvirt libvirt-daemon-kvm libvirt-nss virt-install` +
  `ublue-os-libvirt-workarounds` from the ublue-os/packages COPR, el10 chroot
  `epel-10`), the **cockpit** dx set, `podman.socket`/`docker.socket` enabled,
  the VS Code skel settings, and the `20-dx.sh` privileged-setup hook (creates
  the `docker` group, adds wheel users to it). All third-party repos are left
  **disabled** on the final image.
- **Packages** (`build_files/common.sh` → `### PACKAGES`):
  `pcsc-lite-acsccid` (from COPR `acshk/acsccid`, enabled only during install
  then disabled), `pam-u2f`, `linuxconsoletools`, a profiling/observability
  suite (`sysprof bpftrace bcc bcc-tools trace-cmd numactl sysstat iproute
  util-linux`), `wireshark`, and `xorg-x11-xauth`. `perf` is **not** here —
  `kernel.sh` owns it so it matches the kernel.
  `xorg-x11-xauth` is what makes **`ssh -X/-Y` into this host** work: the base
  turns `X11Forwarding` **on** in `sshd_config` but ships no `xauth`, and sshd
  does not complain about that at startup — it fails per *session*, so every
  connection prints `X11 forwarding request failed on channel 0`, `DISPLAY` is
  left unset, and remote X clients die with *cannot open display*.
- **Realtime tools** (`common.sh` → `### REALTIME TOOLS`): `realtime-setup`,
  `tuna`, and `tuned-profiles-realtime` are shipped in **every** tag (not just the
  RT kernels). `tuna` is in el10 baseos; `realtime-setup` +
  `tuned-profiles-realtime` come from the CentOS Stream 10 RT repo (enabled only
  for that install — it does not drag in the RT kernel).
- **Extra tools** (`common.sh` → `### EXTRA TOOLS`): `nicstat`, `tiptop` and
  `schedtool`, pulled from the **latest stable Fedora** (not in el10/EPEL10), with
  deps satisfied by the el10 base. Each tool falls back on its own to the previous
  Fedora when the newest build needs a library el10 lacks (since Fedora 45,
  `tiptop` does: it wants `libxml2.so.16`); the log line `EXTRA_TOOL …` says which
  build was used.
- **ntsync autoload** (`common.sh` → `### NTSYNC AUTOLOAD`): Fedora's noarch
  `ntsync-autoload` package, which ships `/usr/lib/modules-load.d/ntsync.conf`
  (one line: `ntsync`) so the in-kernel **ntsync** driver autoloads and
  `/dev/ntsync` appears for Wine/Proton. Installed in **every** tag. **Caveat:**
  the ntsync driver was mainlined in **Linux 6.14**, so it is **inert on the
  el10 `6.12.x` kernels** (`:lts`, `:lts-rt`) — they lack `CONFIG_NTSYNC`
  (verified absent, not backported), so the package installs but `/dev/ntsync`
  never appears. It **works** on `:lts-hwe` (latest-Fedora), `:lts-vanilla`
  and `:lts-vanilla-rt` (mainline ≥ 6.14).
- **HP scan plug-in** (`build_files/hplip-plugin.sh`): HP's proprietary HPLIP
  scan backends (`bb_soapht`, plus `bb_soap`/`bb_marvell`/`bb_escl`) in
  `/usr/share/hplip/scan/plugins`, `libsane-hpaio`, and a `tmpfiles.d` fragment
  that seeds `/var/lib/hp/hplip.state`. Without them `hpaio` fails on the Color
  LaserJet M181fw with a misleading *Error during device I/O* before it ever
  contacts the printer. The plug-in is version-locked to hplip, so the step
  fetches the `hplip-<ver>-plugin.run` listed for that exact version in hplip's
  `plugin.conf` index and **refuses it unless it matches the index checksum**:
  SHA-1 up to hplip 3.24, SHA-256 from 3.25 on (chosen from the digest length;
  an unknown length fails the build). The archive is only unpacked, HP's
  installer never runs. `sane-airscan` (eSCL, in the base) stays the primary
  scan path; this adds only Lineart mode and the 100 dpi step.
- **gnome-remote-desktop** (`build_files/gnome-remote-desktop.sh`): the base pulls
  `gdm`/`mutter`/`gnome-shell` from the `c10s-gnome-50` COPR but leaves
  `gnome-remote-desktop` on whatever CentOS AppStream ships (**49.3**), and RDP
  **Remote Login** dies on that skew: grd 49 hands the authenticated connection to
  GDM by calling `CreateRemoteDisplay` with the remote id as an object path `(o)`,
  gdm 50 expects an options dict `a{sv}`, so GDM refuses, grd aborts the handover,
  and the client's window closes a fraction of a second after the capabilities
  exchange (reported as `ERRINFO_LOGOFF_BY_USER`). NLA/TLS are fine and per-user
  *Desktop Sharing* is unaffected — only the GDM handover breaks. The step
  rebuilds the newest Fedora grd whose **major matches the installed gdm** (Koji
  SRPM → rebuild against el10 libraries; the Fedora spec's `%bcond` already
  turns RDP **on** and VNC **off** for `rhel >= 10`, and every BuildRequires
  exists in appstream/crb/epel) with `build_files/patches/grd-*.patch` applied,
  and installs it as `<ver>-<rel>.napanto.el<N>` so its provenance is visible in
  `rpm -q` (the build fails if the installed grd is not that build). The patches:
  - `grd-0001`: rebuild the virtual monitor when only the RDP scale changes, so a
    client that sends its DPI late still gets a 200% session.
  - `grd-0002`: re-attach existing Remote Login sessions after the `--system`
    daemon restarts. Unpatched, the session's handover daemon can lose a startup
    race and then never find its own session (`[DaemonHandover] Could not get
    session id`), and every later login is accepted on the greeter and dropped
    straight back to it. A handover abandoned mid-login also left
    `HandoverIsWaiting` stuck at true, which blocked the next login the same way.

  **When it stops:** once grd's major catches up with gdm's, the rebuild keeps
  running only to carry the patches; delete each one as upstream absorbs it, and
  the step with the last one. A base whose grd is *ahead* of gdm is never
  downgraded: the step is skipped with a loud warning that the patches are not
  applied.
- **VAAPI** (`build_files/amdgpu-vaapi.sh`): el<N> ships **no VA driver at all** --
  appstream/crb/epel, negativo17 and RPM Fusion EL10 have no `mesa-va-drivers`,
  and the distro's own `libgallium` is built without the VA state tracker (no
  `__vaDriverInit` export). So `/usr/lib64/dri` contains no `*_drv_video.so` and
  every VAAPI consumer silently falls back to software -- `gnome-remote-desktop`
  logs `Did not initialize VAAPI` and encodes RemoteFX progressive on the CPU
  while the RDP client advertises `H264 (AVC444): true`. This step installs
  AMD's own **repo.radeon.com** graphics stack, which is built *for* el<N>
  (right glibc, ships its own LLVM) and lands under `/opt/amdgpu`, leaving the
  system mesa's GL/Vulkan/gbm untouched. Its `%post` symlinks only the
  `*_drv_video.so` into `/usr/lib64/dri`, so libva finds them on the **default**
  search path -- no `LIBVA_DRIVERS_PATH` anywhere, and the win is system-wide,
  not RDP-specific. Verified on an RX 7900 XTX (navi31): `vainfo` reports
  `VAEntrypointEncSlice` for H264 ConstrainedBaseline/Main/High, HEVC
  Main/Main10 and AV1. The Fedora `freeworld` driver **cannot** be used here (it
  needs `GLIBC_2.43`; el10 has 2.39) and AlmaLinux's is a stub with no VA
  frontend. Self-disabling once the distro ships its own.
- **Rounded blur for Blur my Shell** (`build_files/gnome-rounded-blur.sh`): Blur
  my Shell (`blur-my-shell@aunetx`, shipped in the base) no longer rounds the
  corners of its *dynamic* blur itself — it resolves an external GI library at
  runtime (`await import_in_shell_only('gi://Blur')`), and without it the
  extension's preferences show the *gnome-rounded-blur not found* notice and
  dynamic blur keeps square-corner artifacts. That library
  ([kancko/gnome-rounded-blur](https://github.com/kancko/gnome-rounded-blur), a
  copy of gnome-shell's `ShellBlurEffect` with a corner mask in its own GIR
  namespace) is **not packaged for el<N>** — the COPR upstream's
  [GUIDE.md](https://github.com/aunetx/blur-my-shell/blob/master/scripts/GUIDE.md)
  points Fedora users at builds only for `fedora-44`/`rawhide` — and it links
  mutter's **private** clutter+cogl, so it is valid *only* for the exact mutter
  it was compiled against (upstream's own installer says to re-run it after
  every mutter update). This step builds it here, **after** the base's GNOME 50
  COPR packages are pinned, so every nightly image carries a library built
  against its own mutter and nothing has to be re-run on the host. It is
  packaged as an **RPM**, `gnome-rounded-blur-<ver>-1.mutter<MAJ>.napanto.el<N>`,
  so `rpm -q` shows the mutter major it was built for and rpm's automatic ELF
  dependency on `libmutter-clutter-<API>.so.0` turns a future mutter-major skew
  into a loud dependency error rather than a silent runtime failure. The mutter
  API version is **read off the installed `libmutter-<N>.pc`** (mutter 50 →
  `libmutter-18`; mutter 51 names it `libmutter-51`) and patched into
  `meson.build` for both upstream layouts. Up to v1.0.1 upstream hardcodes `18`.
  From v1.0.2 it guesses the name from `pkg-config --list-all`, which on this
  base picks **`libmutter-test-18`**, so the pin overrides that guess too. Set
  `GRB_RPM_OUTDIR` to lift the RPM out of a throwaway
  container and apply the same library to a running host with
  `rpm-ostree install -A ./gnome-rounded-blur-*.rpm`.
- **waypipe** (`build_files/waypipe.sh`, built in its **own build stage**):
  Wayland's answer to `ssh -X` — the client runs `waypipe ssh <host> <app>` and
  the remote app's surfaces come back over the ssh channel. CentOS Stream `<N>`
  appstream is stuck on **0.8.6**, which predates the **wire-protocol version
  negotiation added in 0.9**, so against a current client it does not work — and
  it does not *say* so either: the remote command simply runs with
  `WAYLAND_DISPLAY` **unset** and nothing is logged at either end. So the image
  carries a source build instead: the newest upstream tag in a **pinned
  `major.minor` series** (`WAYPIPE_SERIES`, `0.11` today), built with
  `lz4,zstd,dmabuf,gbmfallback` and **without** `video` (that one wants the
  ffmpeg dev libraries and a shader toolchain, and over a LAN the plain
  DMABUF/shm path is already fast enough). It builds in a separate
  `FROM ${BASE_IMAGE} AS waypipe-build` stage — the Rust toolchain plus
  `clang-libs` is ~1 GB of build-only packages — and the final image takes
  **only the stripped binary**, verified there with `ldd` (no unresolved
  libraries: a glibc/soname skew across a `COPY --from` is exactly what that
  catches) and `waypipe --version` (which also proves the feature selection took
  effect). **Version rule:** this binary must stay wire-compatible with the
  waypipe on the *client* — compatibility is per `major.minor`, so patch
  releases float freely but `WAYPIPE_SERIES` must be bumped when the client's
  waypipe moves to a new minor. A skew produces **no error message**, only a
  session with no `WAYLAND_DISPLAY`.
- **uupd Flatpak wrapper** (`build_files/uupd-flatpak.sh`): uupd runs with
  `--disable-module-flatpak` and `/usr/libexec/uupd-flatpak-wrapper` does the
  Flatpak half (drop-in `uupd.service.d/50-flatpak-wrapper.conf`), because the
  stock module ends nights in *Some System Updates Failed* for three reasons
  that are not broken updates:
  - **GDM's greeter.** uupd maps logind's UIDs back to names with a cgo-less Go
    `os/user` that reads only `/etc/passwd`; GDM 50's greeter is a dynamic
    systemd-userdb user, so the lookup fails and the module "fails" with empty
    output. The wrapper only addresses users `getent -s files passwd` resolves.
  - **A remote rolled back by its vendor.** NVIDIA's GeForceNOW remote has twice
    (2026-10-02..05, 10-29) moved its head back to a commit *older* than the
    installed one. flatpak rightly refuses the downgrade (`Update is older than
    current version`), but `--noninteractive` then **aborts the whole system
    transaction**, so every ref queued behind it (Inkscape, Signal, Wine, …)
    stays un-updated night after night. A run whose only error is that refusal
    is never reported as a failure. For remotes in the wrapper's
    `FOLLOW_ROLLBACKS` (today only `GeForceNOW`) the installed build **tracks the
    remote's head both ways**: the wrapper deploys exactly that head with
    `flatpak update --commit=<head> <ref>` (flatpak's own downgrade path), then
    updates the rest; when the vendor moves forward again, the next night updates
    normally. Every other remote keeps flatpak's downgrade protection (it stops a
    compromised mirror from replaying an old, vulnerable build): the ref is
    **held for that run only** with `flatpak mask`, the rest updates, and the
    mask is removed on exit (also on SIGTERM; holds are recorded in
    `/var/lib/uupd-flatpak-wrapper/holds` and released at the start of the next
    run if a run dies mid-way). The next night checks again, so a held ref
    updates as soon as its remote publishes anything newer than what is
    installed. The journal says `following the rollback of <ref>` or
    `holding <ref>`; any other error is still a failure with the usual
    notification. To follow another vendor's rollbacks, add its remote name to
    `FOLLOW_ROLLBACKS`.
  - **The per-user step touching the system installation.** uupd's
    `pkexec -u <user> flatpak update -y` has no `--user`, so it retried whatever
    the system step left behind and failed with *Deploy not allowed for user*.
    The wrapper passes `--user`.

  Always applied, whatever way uupd is linked; debug a night with
  `journalctl -u uupd.service -b | grep uupd-flatpak-wrapper`.
- **strongSwan for the FortiGate VPN** (`build_files/strongswan.sh` +
  `files/nm/` + `files/strongswan/`): EPEL's strongSwan rebuilt with
  `build_files/patches/strongswan-*.patch` and installed with `charon-nm` as
  `<ver>-<rel>.napanto.el<N>`, so NetworkManager can connect to a
  FortiGate IKEv2 VPN — see [its section](#fortigate-ikev2-vpn-strongswan--networkmanager)
  below for why stock strongSwan cannot, and how to set up the profile.
- **ZFS** (`build_files/zfs.sh`): OpenZFS rebuilt from source against the variant's
  kernel where the base `kmod-zfs` no longer matches (see *Caveats* above).
- **hid-tmff2** (`build_files/hid-tmff2.sh`): the out-of-tree Thrustmaster T300RS
  force-feedback driver (`hid-tmff-new.ko`), **built from source against the
  now-final `kernel-devel`** so its `vermagic` matches *whatever* kernel the
  variant installed. Verified loudly (`vermagic` == kernel, `044f:b66e` alias),
  installed to `/usr/lib/modules/<kver>/extra/hid-tmff2/`, `depmod`'d, with a
  `modules-load.d` autoload drop-in.
- **udev rules** (`files/udev/`, COPY'd into `/usr/lib/udev/rules.d/`):
  `99-cie-acr122u.rules` (ACR122U CIE reader), `99-thrustmaster-wheel-perms.rules`
  (Oversteer perms), `99-thrustmaster-uaccess.rules` (hidraw uaccess for
  Proton/Steam Input), plus `99-thrustmaster.rules` (deadzone, installed from the
  hid-tmff2 clone).

### Repository layout

```
Containerfile              # ARG BASE_IMAGE + KERNEL_FLAVOR + ZFS_REQUIRE; FROM ${BASE_IMAGE}
                           #   + a waypipe-build stage whose only output is /usr/bin/waypipe
build_files/
  lib.sh                   # shared helpers: derive el version + latest Fedora,
                           #   newest Fedora this glibc can run, Koji fetch, fcN repo,
                           #   COPR, versionlock, OpenZFS ref pick
  kernel.sh                # dispatch on $KERNEL_FLAVOR: stock|hwe|rt-el10|vanilla|vanilla-rt
  common.sh                # shared additions: PACKAGES + EXTRA TOOLS + ntsync + CIE assert
  dx.sh                    # replicate the discontinued upstream -dx overlay
  kernel_post.sh           # post-common per-flavor fix-up (private Fedora libLLVM for perf)
  zfs.sh                   # rebuild OpenZFS (kmod + userspace) against the final kernel
  hid-tmff2.sh             # build the FFB kmod against the now-final kernel
  hplip-plugin.sh          # HP's proprietary scan plug-in for hpaio (M181fw), checksum-verified
  gnome-remote-desktop.sh  # rebuild grd to match the base's GDM major + patches/grd-*.patch (RDP Remote Login)
  amdgpu-vaapi.sh          # AMD's el<N> mesa VA driver (el<N> ships none) -> hardware H.264/HEVC/AV1
  gnome-rounded-blur.sh    # build gi://Blur against this image's mutter (Blur my Shell rounded blur)
  waypipe.sh               # build waypipe from source (el<N> ships 0.8.6, which cannot negotiate)
  uupd-flatpak.sh          # uupd's Flatpak half in a wrapper: greeter skip, rollback hold, --user
  strongswan.sh            # rebuild EPEL strongSwan + patches/strongswan-*.patch, install charon-nm
  patches/                 # grd-*.patch, strongswan-*.patch (each header says what it fixes)
files/udev/                # udev rules COPY'd for all variants
files/dx/                  # dx system files (VS Code skel settings, docker-group hook)
files/nm/                  # NM VPN service file registering charon-nm (no NetworkManager-strongswan in EPEL)
files/strongswan/          # charon-nm settings that switch the patched behaviour on
.github/workflows/build.yml  # Resolve base (amd64 digest) + matrix over the 5
                             #   {tag, flavor, zfs_require}
```

**Build order matters.** The Containerfile runs `kernel.sh` **first** (it sets
the final kernel + matching `-devel` + aligns the kernel-coupled userspace),
**then** `common.sh` (the kernel-independent additions incl. ntsync), **then**
`kernel_post.sh` (the private Fedora `libLLVM` that makes `perf` run), **then**
`zfs.sh` (builds OpenZFS against `/usr/src/kernels/<final kver>`), **then**
`hid-tmff2.sh` (builds the FFB kmod against the same), then `bootc container
lint`.

### How versions are derived (nothing hardcoded)

- **el / RHEL version** — `rpm -E %rhel` (cross-checked against `/etc/os-release`),
  via `el_version()` in `lib.sh`. Everywhere `el10` / `10-stream` used to be
  literal (the CentOS RT repo URLs, the kernel sanity checks) now follows the
  base. *We never upgrade CentOS before bluefin does* — the build follows the
  base's el version, so it keeps working when bluefin moves to el11.
- **Latest stable Fedora** — `latest_fedora()` in `lib.sh`: max integer `version`
  in `fedoraproject.org/releases.json` (GA-only, never preempts Beta), falling
  back to the highest numeric dir under `.../releases/`, then **cross-checked**
  against Koji (a release is only used once it has an `fc<N>` kernel build). Used
  for the `nicstat`/`tiptop`/`schedtool`/`ntsync-autoload` pulls.
- **Newest usable Fedora** — `usable_fedora()` in `lib.sh`: starts from
  `latest_fedora()` and steps down (at most two releases) until that Fedora's
  userspace fits the **base's glibc**, by comparing the `GLIBC_x.y` symbols its
  `llvm-libs` needs with the ones the base provides. Used for the hwe kernel and
  the vanilla COPR chroot, because the kernel brings its own Fedora `perf`. Since
  Fedora 45 (glibc 2.44; el10 has 2.39) this picks **Fedora 44**. The kernel is not
  older for it: Fedora and the COPR ship the same version for every supported
  release. **Expires** when the last fitting Fedora goes EOL (F44: spring 2027): if
  the base still has glibc 2.39 by then the build `FATAL`s, and `perf` will have to
  be built from source.
- **OpenZFS release** — `openzfs_ref_for_kernel()` reads each release's `META`
  `Linux-Maximum` and picks the latest stable that supports the kernel, else
  `master`, else fails the variant's ZFS cleanly.
- All resolvers **`FATAL` loudly** when a version can't be resolved, rather than
  silently mis-building.

### Build a single variant in CI

A push to `main` and the daily schedule build all five variants. To build and
publish one (about an hour instead of five runner-hours):

```bash
gh workflow run build.yml -f variant=lts-vanilla-rt
```

### Build a variant locally

```bash
podman build \
  --build-arg BASE_IMAGE=ghcr.io/projectbluefin/bluefin-lts:stable \
  --build-arg KERNEL_FLAVOR=stock \
  --build-arg ZFS_REQUIRE=1 \
  -t ghcr.io/napanto/bluefin-dx-custom:lts .
```

(If `:stable` is currently the wrong arch — see the workflow's *Resolve base*
step — use `:lts` / `:10` or an explicit amd64 digest.)

`BASE_IMAGE` / `KERNEL_FLAVOR` / `ZFS_REQUIRE` triples per tag are in the table at
the top of the `Containerfile` (and the workflow matrix). `ZFS_REQUIRE=1` makes a
missing ZFS a hard failure (`:lts`); `0` feasibility-gates it
(`:lts-rt`, `:lts-hwe`, `:lts-vanilla`, `:lts-vanilla-rt`).

---

## How the `hwe` kernel swap works (and its fragility)

The `hwe` flavor replaces the *older* Fedora kernel upstream grafts onto the el10
base with the **current latest-stable Fedora kernel**, and aligns the
kernel-coupled userspace (`perf`, `python3-perf`, `kernel-tools`,
`kernel-tools-libs`, `libperf` — all built from the **kernel** SRPM, so their
exact NEVRA must equal the kernel's) to that same kernel. In `build_files/kernel.sh`:

1. Detects the **newest Fedora release whose userspace runs on the base's glibc**
   (`usable_fedora()`, called `fc<latest>` below), then resolves the highest
   `kernel` build tagged for it on **Fedora Koji**
   (`koji_latest_fedora_kernel_vr` — e.g. `7.0.12-201.fc44`). Never hardcoded.
2. Downloads the full **`fc<latest>` kernel set** (`kernel`, `-core`, `-modules`,
   `-modules-core`, `-modules-extra`, `-devel`, `-devel-matched`) **and** the five
   kernel-coupled userspace RPMs at the exact NEVRA from Koji, verifying each.
3. **Erases the inherited Fedora kernel** and installs the `fc<latest>` kernel set
   (clean deps), then `--force`-swaps the kernel-coupled userspace + pinned
   `kernel-headers` (their only unmet el10 "dep" is the cosmetic
   `filesystem(unmerged-sbin-symlinks)`; el10 is merged-usr). **versionlocks** the
   kernel so nothing drifts it within the build.
4. `kernel_post.sh` then gives `perf` a **private copy of the `fc<latest>`
   `libLLVM`** in `/usr/lib64/perf-fedora` (RUNPATH), because the Fedora `perf`
   links an LLVM symbol set el10's LLVM omits. The system `llvm-libs` stays el10:
   swapping it, as this image did until 2026-12, made dnf downgrade Mesa once the
   two LLVM versions diverged.
5. **Verifies** every userspace NEVRA matches the kernel and that `perf --version`
   reports it — **failing the build loudly** otherwise.
6. Drops the base's now-mismatched `kmod-zfs`, **regenerates the initramfs** with
   LVM/storage support for the new kernel, and lets `zfs.sh` rebuild a matching
   OpenZFS.

`bpftool` / `libbpf` / `libtraceevent` are left at el10 on purpose (el10 ships
newer builds than Fedora; replacing them would be a downgrade).

**Fragility:** the swap depends on Koji keeping the latest `fc<latest>`
kernel-NEVRA RPMs (it does, until the *next* build prunes them — and the resolver
re-derives the newest each run). If the latest-Fedora kernel races ahead of what
OpenZFS `master` supports, `:lts-hwe`'s ZFS would feasibility-gate (it does not
today: F44's `7.0.x` is within stable OpenZFS's `7.0` ceiling). Either way the
build fails loudly on a real userspace mismatch rather than shipping a broken
`perf`.

---

## ZFS in all five images (`build_files/zfs.sh`)

The base ships `kmod-zfs` built against *its own* kernel. Every variant that
swaps the kernel would otherwise lose ZFS, so `zfs.sh` **rebuilds OpenZFS from
source** against the variant's final kernel — the same approach as `hid-tmff2`:

1. Derives the kernel uname id (`kver_full`) — never hardcoded.
2. **Picks the OpenZFS release dynamically**: reads each release's `META`
   `Linux-Maximum` and uses the **latest stable** OpenZFS (`zfs-2.4.x`,
   `Linux-Maximum: 7.0`) if it covers the kernel; otherwise OpenZFS **`master`**
   (`Linux-Maximum: 7.1`); otherwise it gives up cleanly for that variant.
3. **Aligns the build toolchain** (`ensure_kernel_gcc`): the latest-Fedora /
   vanilla kernels are built with a newer GCC than the el10 base's default
   (`gcc 16` vs `gcc 14`); the kernel builds out-of-tree modules with
   `-Werror=attributes`, so the older GCC hard-fails on the `gcc-15+`
   `__counted_by()` attribute. We activate `gcc-toolset-15` (a self-contained
   newer GCC for el10, no glibc cascade) via `PATH` when the kernel needs it.
4. Installs the build deps (CRB + EPEL are already enabled on the bluefin base),
   `git clone`s the chosen ref, and `./configure --with-linux=/usr/src/kernels/
   <kver>` + `make && make install` (a **direct** source build, like `hid-tmff2`
   — not `make rpm-kmod`, whose `rpmbuild` clean-env doesn't inherit the
   `gcc-toolset` `PATH`) to install the **kmod + matching userspace** for that
   exact kernel.
5. **Verifies** the `zfs.ko` `vermagic` == the kernel and that `modprobe zfs`
   would resolve — failing loudly (or feasibility-gating).

**Per-variant outcome** (kernel + OpenZFS versions as of writing — re-derived each
build):

| Tag | Kernel | ZFS |
| --- | --- | --- |
| `:lts` | CentOS el10 `6.12.x` (enforced) | **guaranteed** — base `kmod-zfs` kept when the base kernel is el10; **rebuilt** from source against the el kernel when stock had to swap out a Fedora base kernel |
| `:lts-hwe` | latest Fedora (`7.1.x` as of 2026-07-18) | **skipped (gated)** — `7.1.x` is above what any OpenZFS compiles against (same gap as the vanilla tags); auto-recovers |
| `:lts-rt` | el10-rt `6.12.x`+rt | **built** — OpenZFS `zfs-2.4.3`; PREEMPT_RT does **not** trip the GPL-symbol wall for this kernel |
| `:lts-vanilla` | mainline `7.1.1` | **skipped (gated)** — even OpenZFS `master` fails `configure` on the `7.1.1` block-device API (`bops->check_events()`); auto-recovers when OpenZFS catches up |
| `:lts-vanilla-rt` | mainline-rt `7.1.1` | **skipped (gated)** — same `7.1.1` API gap as `:lts-vanilla` |

> The vanilla `7.1.1` ZFS gap is **honest, not a failure**: the kernel is newer
> than what any current OpenZFS (stable or master) actually compiles against. The
> variant ships green without ZFS and will pick it up automatically once OpenZFS
> adds `7.1` support or the COPR's kernel lands on a supported line.

**Feasibility gate.** For the variants where ZFS is not guaranteed (`rt`, `hwe`,
`vanilla*`), the workflow sets `ZFS_REQUIRE=0`, so if the build genuinely can't
produce a loadable `zfs.ko` (kernel above even `master`'s ceiling, or a PREEMPT_RT
GPL-only-symbol `modpost` failure) the variant ships **without** ZFS and the build
**stays green** — it is never faked. For `:lts` (the enforced el10 `6.12`
kernel — upstream's own "guaranteed ZFS" line — with the base `kmod-zfs` kept
or OpenZFS rebuilt against it) the workflow sets `ZFS_REQUIRE=1`, so a missing
ZFS there is a **hard build failure**.

---

## Thrustmaster T300RS force feedback (`hid-tmff2`)

The image ships the out-of-tree [`hid-tmff2`](https://github.com/Kimplul/hid-tmff2)
FFB driver. On every rebuild `build_files/hid-tmff2.sh`:

1. Derives `KVER` from the installed kernel (never hardcoded).
2. `git clone --recurse-submodules`s the repo and `make`s **only** the FFB
   driver against `/usr/src/kernels/$KVER` (deps: `git-core`,
   `elfutils-libelf-devel`; `gcc`/`make` are in the base).
3. Verifies the product `hid-tmff-new.ko`'s **`vermagic` == `$KVER`** and that it
   carries the `044f:b66e` alias — **failing loudly** otherwise.
4. Installs **only** that module to `/usr/lib/modules/$KVER/extra/hid-tmff2/`,
   `depmod`s, and drops `/usr/lib/modules-load.d/hid-tmff2.conf` so it autoloads.

> **Built from source, not `akmods`:** the el10 base lacks the akmods toolchain,
> and a prebuilt kmod would need an exact `vermagic` match. Compiling in-image
> against `/usr/src/kernels/$KVER` guarantees the match for **every** variant's
> kernel — stock, HWE, RT, and vanilla alike.

The in-tree `hid_thrustmaster` driver is **kept** (it does the `b65d → b66e`
game-mode handshake); we only **add** `hid-tmff-new` for FFB. Nothing is
blacklisted; the `hid-tminit` submodule is deliberately **not** built (it would
race the in-tree driver).

**udev rules** (`/usr/lib/udev/rules.d/`, image-owned, not `/etc`):

| Rule | Purpose | Source |
| --- | --- | --- |
| `99-thrustmaster.rules` | deadzone via `evdev-joystick`/`jscal` (needs `linuxconsoletools`) | the upstream clone, at build time |
| `99-thrustmaster-wheel-perms.rules` | Oversteer perms — `chmod 666` the `tmff2` sysfs tuning attrs (`DRIVER=="tmff2"`) | `files/udev/` (from `berarma/oversteer`) |
| `99-thrustmaster-uaccess.rules` | hidraw `uaccess` for Proton / Steam Input | `files/udev/` |
| `99-cie-acr122u.rules` | ACR122U CIE reader: no-autosuspend + `uaccess` (pairs with `pcsc-lite-acsccid`) | `files/udev/` |

---

## FortiGate IKEv2 VPN (strongSwan + NetworkManager)

Some FortiGate dial-up gateways authenticate themselves with a **group pre-shared
key** and then the user with **EAP-TTLS whose inner method is PAP** (FortiClient
`eap_method=2`). Stock strongSwan falls short in three places, one patch each
(`build_files/patches/`, the header of each explains it):

| Patch | What it adds | Switched on by |
| --- | --- | --- |
| `strongswan-0001` | EAP-TTLS **client** phase 2 **PAP** | `<daemon>.plugins.eap-ttls.phase2_pap = yes` |
| `strongswan-0002` | `charon-nm`: gateway authenticated by **PSK** while the client uses EAP, a forced EAP method, and the TTLS server identity to require | `server-auth=psk`, `eap-method=ttls`, `aaa-identity` in the profile's `vpn.data` |
| `strongswan-0003` | `charon-nm`: let **NM route** via the XFRM interface instead of charon-nm's own table 210 | `charon-nm.plugins.kernel-netlink.install_routes_xfrmi = no` |

`files/strongswan/charon-nm-fortigate.conf` sets both `charon-nm` switches.
`files/nm/nm-strongswan-service.name` registers `charon-nm` with NetworkManager
(EPEL has no `NetworkManager-strongswan`). The connection profile, with its secrets,
is host state and never part of the image.

---

## Repository / package visibility

- **Repository:** private.
- **GHCR package** `ghcr.io/napanto/bluefin-dx-custom`: **public** — so the host
  can `bootc`-pull with no auth. The image contains only public packages over a
  public base; there are no secrets, so a public package is harmless.

### Fully-private alternative

If you keep the package private, the host needs a GHCR pull token:

```bash
# Classic PAT with read:packages, then on the host:
sudo install -d -m700 /etc/ostree
printf '{"auths":{"ghcr.io":{"auth":"%s"}}}' \
  "$(printf 'napanto:ghp_XXXX' | base64 -w0)" \
  | sudo tee /etc/ostree/auth.json >/dev/null
sudo chmod 600 /etc/ostree/auth.json
```

`bootc` reads `/etc/ostree/auth.json` for pulls.

## Signing

CI does **not** cosign-sign the images; the host pulls unverified, matching the
current upstream tracking. To switch to verified pulls later, add a cosign
keypair (`SIGNING_SECRET` repo secret + `cosign.pub`), sign in CI, and drop a
matching `/etc/containers/policy.json` + registry config on the host.
```
