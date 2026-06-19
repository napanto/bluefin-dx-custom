# bluefin-dx-custom

Personal [bootc](https://bootc-dev.github.io/bootc/) images built on top of
[Universal Blue **Bluefin DX**](https://github.com/ublue-os/bluefin). **One**
Containerfile builds **five** variants from a single, centralized set of
"additions" — the only thing that differs per variant is the base image and how
the kernel (and the kernel-coupled userspace: `perf`, `kernel-tools`, …) is
handled.

## The five variants

| Tag | Base | Kernel | Kernel-coupled userspace | ZFS |
| --- | --- | --- | --- | --- |
| **`:lts`** | `ublue-os/bluefin-dx:lts` | stock **el10** kernel (unchanged) | el10 — already matches, **no swap** | **kept** |
| **`:lts-rt`** | `ublue-os/bluefin-dx:lts` | CentOS Stream 10 **`kernel-rt`** (el10) | el10 — still matches, **no swap** | **dropped** |
| **`:lts-hwe`** | `ublue-os/bluefin-dx:lts-hwe` | **Fedora 43 HWE** kernel | swapped to exact **`fc43`** NEVRA (the *bug-fix*) | **kept** |
| **`:lts-vanilla`** | `ublue-os/bluefin-dx:lts` | latest **vanilla** COPR `kernel` (`*.vanilla.fc43`) | realigned to the **vanilla** NEVRA | **dropped** |
| **`:lts-vanilla-rt`** | `ublue-os/bluefin-dx:lts` | latest **vanilla** COPR `kernel-rt` | realigned to the **vanilla** NEVRA | **dropped** |

All five share the **same additions** (see *What every variant adds* below); the
kernel is the only axis of difference.

> **`:lts-hwe` is the daily driver** and is byte-for-behavior identical to the
> previous single-image build (same Koji bug-fix, same hid-tmff2, same rules).

Images are rebuilt **nightly** by GitHub Actions (and on every push). Kernel
versions are **never hardcoded** — they are derived at build time, so each
rebuild tracks whatever the base / Koji / the COPR currently ships.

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
# the daily driver (fc43 HWE kernel, zfs kept)
sudo bootc switch ghcr.io/napanto/bluefin-dx-custom:lts-hwe

# stock el10 kernel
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

- **ZFS is dropped on the kernel-swapped variants** (`:lts-rt`, `:lts-vanilla`,
  `:lts-vanilla-rt`). The base ships `kmod-zfs` built against *its own* kernel;
  once we replace the kernel that module can't load, so the zfs packages are
  removed and the initramfs is regenerated with **LVM/storage** support. Root is
  LVM, so this is safe — but you lose ZFS on those tags. `:lts` and `:lts-hwe`
  keep ZFS (their kernel matches the base's `kmod-zfs`).
- **`:lts-vanilla` / `:lts-vanilla-rt` float.** They track the **latest** build
  in the `@kernel-vanilla/stable` COPR, which auto-prunes to a single build —
  there is no pinned version. A nightly rebuild may jump kernel versions. The
  COPR ships matching `perf`/`kernel-tools`/`libperf`/`python3-perf`/`kernel-headers`
  at the same NEVR, so userspace stays aligned. This **replaces** the fc43
  bug-fix on these tags.
- **`:lts-rt` / `:lts-vanilla-rt` are realtime kernels.** RT trades throughput
  for determinism — they are for **low-latency** workloads (audio, control), not
  gaming, where the stock or HWE kernel will perform better.
- **`:lts-hwe` keeps the Koji bug-fix.** Upstream grafts an fc43 kernel onto the
  el10 base but leaves the kernel-coupled tools at the el10 `6.12` baseline; this
  image swaps them for the **exact fc43 NEVRA** matching the kernel (from Koji),
  failing the build loudly if it can't. See *How the hwe bug-fix works* below.

---

## What every variant adds (centralized in `build_files/`)

The additions are kernel-independent and applied to **all five** variants:

- **Packages** (`build_files/common.sh` → `### PACKAGES`):
  `pcsc-lite-acsccid` (from COPR `acshk/acsccid`, enabled only during install
  then disabled), `pam-u2f`, `linuxconsoletools`, a profiling/observability
  suite (`sysprof bpftrace bcc bcc-tools trace-cmd numactl sysstat iproute
  util-linux`), and `wireshark`. `perf` is **not** here — `kernel.sh` owns it so
  it matches the kernel.
- **Realtime tools** (`common.sh` → `### REALTIME TOOLS`): `realtime-setup`,
  `tuna`, and `tuned-profiles-realtime` are shipped in **every** tag (not just the
  RT kernels). `tuna` is in el10 baseos; `realtime-setup` +
  `tuned-profiles-realtime` come from the CentOS Stream 10 RT repo (enabled only
  for that install — it does not drag in the RT kernel).
- **Extra tools** (`common.sh` → `### EXTRA TOOLS`): `nicstat` and `tiptop`,
  pulled from Fedora 43 (not in el10/EPEL10), with deps satisfied by the el10
  base.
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
Containerfile              # ARG BASE_IMAGE + ARG KERNEL_FLAVOR; FROM ${BASE_IMAGE}
build_files/
  lib.sh                   # shared helpers (derive KVER, fc43 repo, COPR, versionlock)
  kernel.sh                # dispatch on $KERNEL_FLAVOR: stock|hwe|rt-el10|vanilla|vanilla-rt
  common.sh                # the shared additions: PACKAGES + EXTRA TOOLS + CIE assert
  hid-tmff2.sh             # build the FFB kmod against the now-final kernel
files/udev/                # udev rules COPY'd for all variants
.github/workflows/build.yml  # matrix over the 5 {tag, base, flavor}
```

**Build order matters.** The Containerfile runs `kernel.sh` **first** (it sets
the final kernel + matching `-devel` + aligns the kernel-coupled userspace),
**then** `common.sh` (the kernel-independent additions), **then** `hid-tmff2.sh`
(which builds against `/usr/src/kernels/<final kver>`), then `bootc container
lint`.

### Build a variant locally

```bash
podman build \
  --build-arg BASE_IMAGE=ghcr.io/ublue-os/bluefin-dx:lts-hwe \
  --build-arg KERNEL_FLAVOR=hwe \
  -t ghcr.io/napanto/bluefin-dx-custom:lts-hwe .
```

`BASE_IMAGE` / `KERNEL_FLAVOR` pairs per tag are in the table at the top of the
`Containerfile`.

---

## How the `hwe` bug-fix works (and its fragility)

`perf`, `python3-perf`, `kernel-tools`, `kernel-tools-libs`, `libperf` are built
from the **kernel** SRPM, so their exact NEVRA must equal the kernel's. For the
`hwe` flavor, `build_files/kernel.sh`:

1. Derives `KVER` from `kernel-core`, asserts it's `fc43`.
2. Downloads those five RPMs at the **exact NEVRA from Fedora Koji**
   (`kojipkgs.fedoraproject.org`), verifying each NEVRA.
3. Also pulls **`fc43` `llvm-libs` (21.1) + `llvm-filesystem`**, because the
   `fc43` `perf` links `libLLVM.so.21.1` (`LLVM_21.1` symbol set, including
   targets el10's LLVM omits, e.g. XCore). This is the only non-kernel pin and it
   does **not** trigger a glibc cascade (`fc43 llvm-libs` needs ≤ `GLIBC_2.38`;
   el10 has `2.39`).
4. `--force`-swaps the kernel-coupled set (their only unmet el10 "dep" is the
   cosmetic `filesystem(unmerged-sbin-symlinks)`; el10 is merged-usr) and bumps
   `kernel-headers`.
5. Verifies every NEVRA matches `KVER` and that `perf --version` reports it —
   **failing the build loudly** otherwise rather than shipping a mismatched perf.

`bpftool` / `libbpf` / `libtraceevent` are left at el10 on purpose (el10 ships
newer builds than fc43; replacing them would be a downgrade).

**Fragility:** the fix depends on Koji keeping the exact kernel-NEVRA RPMs.
Fedora eventually prunes old Koji builds; if upstream pins an *old* HWE kernel
whose RPMs are gone, the build fails loudly (by design) — bump the base, or use a
different variant.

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
