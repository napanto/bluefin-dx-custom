# bluefin-dx-custom

A personal [bootc](https://bootc-dev.github.io/bootc/) image built on top of
**`ghcr.io/ublue-os/bluefin-dx:lts-hwe`** (Universal Blue Bluefin DX, LTS HWE
variant). It does three things:

1. **Layers a fixed set of packages** (smartcard driver, U2F PAM, wheel tools,
   a profiling suite) — see the `### PACKAGES` block in the
   [`Containerfile`](./Containerfile).
2. **Fixes a kernel/userspace version-skew bug**: upstream grafts a Fedora 43
   HWE kernel onto a CentOS Stream 10 (el10) base but leaves the
   kernel-version-coupled tools (`perf`, `kernel-tools`, …) at the el10
   `6.12.0-228` baseline. This image swaps them for the **exact `fc43` builds
   that match the installed kernel** — see the `### BUG FIX` block.
3. **Ships the `hid-tmff2` Thrustmaster T300RS force-feedback kmod** (built from
   source against the in-image `kernel-devel` on every rebuild) plus its udev
   rules — see the `### KERNEL MODULE: hid-tmff2` block.

The image is rebuilt **daily** by GitHub Actions (and on every push), so it
keeps tracking upstream. Because the kernel version is re-derived at build time,
the bug-fix follows the kernel automatically — nothing is hardcoded.

Final image ref: **`ghcr.io/napanto/bluefin-dx-custom:lts-hwe`**
(date-stamped tags like `lts-hwe.YYYYMMDD` are also published for rollback.)

---

## One-time switch (run on the host)

### Step 0 (one-time): make the GHCR package public

So the host can `bootc`-pull with **no registry auth**, set the package public
once (the CLI token used to set this up lacks `write:packages`, so do it in the
web UI — it takes ~10 seconds and the repo stays private):

> **github.com → your profile → Packages → `bluefin-dx-custom` → Package
> settings → Danger Zone → Change visibility → Public.**

(Note: GitHub has **no REST API** to change package visibility — `gh api … /visibility`
returns 404 even with a `write:packages` token. The web UI is the only way.)

If you'd rather not make the package public, use the **fully-private
alternative** at the bottom of this README (host pull token in
`/etc/ostree/auth.json`).

### Step 1: switch the host

Once the package is public, switch from the upstream image to this one with a
single command:

```bash
sudo bootc switch ghcr.io/napanto/bluefin-dx-custom:lts-hwe
```

> This is an **unverified** pull (`ostree-unverified-registry`) by default,
> matching how the host already tracks upstream. On bootc ≥1.15 the old
> `--target-no-signature-verification` is a no-op and `--enforce-container-sigpolicy`
> is its inverse — a bare boolean that *enables* signature enforcement. So do
> **not** pass `--enforce-container-sigpolicy=false` (it errors: "unexpected
> value 'false'"). The image is unsigned by default (see *Signing* below). Reboot
> after the switch completes.

To confirm the new origin after reboot:

```bash
bootc status        # Booted image should be ghcr.io/napanto/bluefin-dx-custom:lts-hwe
rpm -q perf kernel-core   # perf NEVRA should match kernel-core
```

## Daily auto-update behavior

After the switch, your existing `bootc`/`uupd` auto-update simply pulls the
**latest `:lts-hwe`** of *this* image instead of upstream. Each night:

1. GitHub Actions rebuilds against the current upstream `bluefin-dx:lts-hwe`
   (new kernel if upstream bumped it).
2. The bug-fix re-derives `KVER` and pins the matching `fc43` perf/kernel-tools.
3. The host's daily update pulls the new digest and stages it for next boot.

No further action is needed once you've switched.

To **manually** pull the latest build immediately (e.g. right after a push, without
waiting for the nightly), use `sudo bootc upgrade` — **not** `bootc switch`, which
only changes the image *ref* and is a no-op ("Image specification is unchanged")
when the ref hasn't changed, so it won't fetch a newer digest.

## Rollback

```bash
sudo bootc switch ghcr.io/napanto/bluefin-dx-custom:lts-hwe.YYYYMMDD   # pin a known-good date tag
# or simply:
sudo bootc rollback                                  # previous deployment
```

---

## Editing the image

- **Packages:** edit the clearly-labeled `### PACKAGES` block in
  `Containerfile`. `libseccomp` is present as a commented-out optional line.
  `perf` is deliberately *not* in that block — it is installed by the bug-fix so
  it matches the kernel; do not add it to the package block.
- **Bug-fix:** the `### BUG FIX` step is self-contained. Comment out the whole
  `RUN` to disable it. It **fails the build loudly** if the exact `fc43` RPMs
  cannot be fetched, rather than silently shipping a mismatched `perf`.
- **Thrustmaster kmod:** the `### KERNEL MODULE: hid-tmff2` step is
  self-contained (two `COPY`s + one `RUN`). Comment it out to drop the FFB
  driver. It builds the module from source against the in-image `kernel-devel`
  and **fails the build loudly** if `vermagic` doesn't match the kernel. See the
  dedicated section below.

Test locally before pushing:

```bash
podman build -t bluefin-dx-custom:test .
podman run --rm bluefin-dx-custom:test perf --version   # should match kernel-core
```

---

## How the bug-fix works (and its fragility)

`perf`, `python3-perf`, `kernel-tools`, `kernel-tools-libs`, `libperf` are built
from the **kernel** SRPM, so their exact NEVRA must equal the kernel's
(`6.19.14-101.fc43` at time of writing). The build:

1. Derives `KVER` from `kernel-core`.
2. Downloads those five RPMs at the **exact NEVRA from Fedora Koji**
   (`kojipkgs.fedoraproject.org`), verifying each NEVRA.
3. Also pulls **`fc43` `llvm-libs` (21.1) + `llvm-filesystem`**, because the
   `fc43` `perf` links `libLLVM.so.21.1` and needs the `LLVM_21.1` symbol set
   (including targets el10's LLVM omits, e.g. XCore). This is the only non-kernel
   pin; it does **not** trigger a glibc cascade (`fc43` `llvm-libs` only needs
   ≤ `GLIBC_2.38`; el10 ships `2.39`).
4. Installs them, taking the dep `libpfm` from el10, and `--force`-swaps the
   kernel-coupled set (their only unmet "dep" on el10 is the cosmetic virtual
   provide `filesystem(unmerged-sbin-symlinks)` — el10 is already merged-usr, so
   it is physically satisfied).
5. Bumps `kernel-headers` to the current `fc43` build for consistency.
6. Verifies every NEVRA matches `KVER` and that `perf --version` reports it.

**Fragility / things to watch:**

- The fix depends on Koji keeping the exact kernel-NEVRA RPMs. Fedora prunes old
  Koji builds eventually; if upstream pins an *old* HWE kernel whose RPMs have
  been garbage-collected from Koji, the build will **fail loudly** (by design).
  Fix: bump the upstream base, or temporarily comment out the bug-fix `RUN`.
- The `fc43` `llvm-libs` pin (`21.1`) tracks whatever the `fc43` `perf` was built
  against. If a future kernel's `perf` links a different `libLLVM` soname, you
  may need to adjust — the build will fail at the `perf --version` check, not
  ship something broken.
- `bpftool` / `libbpf` / `libtraceevent` are **left at el10** on purpose: they
  are decoupled SRPMs and el10 currently ships **newer** builds than `fc43`.
  Replacing them would be a downgrade. There are commented hooks in the
  `Containerfile` if you ever want the `fc43` ones.

---

## Thrustmaster T300RS force feedback (`hid-tmff2`)

The image ships the out-of-tree [`hid-tmff2`](https://github.com/Kimplul/hid-tmff2)
force-feedback driver for the Thrustmaster T300RS (and siblings), replacing a
previous host-side hack that self-compiled the module into `/var` and `insmod`'d
it with a `chcon` dance. See the `### KERNEL MODULE: hid-tmff2` block in the
`Containerfile`.

**How it's built.** On every rebuild the `Containerfile`:

1. Derives `KVER` from `kernel-core` (never hardcoded).
2. `git clone --recurse-submodules`s the upstream repo and runs
   `make -C . KDIR="/usr/src/kernels/$KVER"` against the in-image
   `kernel-devel` (the only build deps added are `git-core` and
   `elfutils-libelf-devel`; `gcc`/`make` are already in the base).
3. Verifies the product `hid-tmff-new.ko`'s **`vermagic` matches `$KVER`** and
   that it carries the `044f:b66e` alias — failing the build loudly otherwise.
4. Installs **only** that one module to
   `/usr/lib/modules/$KVER/extra/hid-tmff2/hid-tmff-new.ko`, runs `depmod`, and
   drops `/usr/lib/modules-load.d/hid-tmff2.conf` (one line, `hid-tmff-new`) so
   it autoloads at boot with the correct SELinux context.

> **Built from source, not via `akmods`:** the el10 base lacks the
> `akmods`/`kmodtool`/`rpmbuild` toolchain, and a prebuilt kmod would need an
> exact `vermagic` match to the grafted `fc43` HWE kernel. Compiling in-image
> against `/usr/src/kernels/$KVER` guarantees the match on every rebuild.

**Driver architecture.** The in-tree `hid_thrustmaster` driver is **kept** (it
performs the `044f:b65d → b66e` game-mode init handshake); we only **add**
`hid-tmff-new` to drive FFB on the resulting `b66e` device. Nothing is
blacklisted, and the `hid-tminit` submodule is deliberately **not** built or
installed (loading it would race the in-tree driver). `lsmod` shows the loaded
module as `hid_tmff_new`; it registers a HID driver named `tmff2`.

**udev rules** ship in `/usr/lib/udev/rules.d/` (image-owned, **not** `/etc`):

| Rule | Purpose | Source |
| --- | --- | --- |
| `99-thrustmaster.rules` | Removes the wheel deadzone via `evdev-joystick`/`jscal` (needs `linuxconsoletools`, layered in `### PACKAGES`). | copied from the upstream clone at build time |
| `99-thrustmaster-wheel-perms.rules` | Oversteer's official perms rule — `chmod 666`s the `tmff2` sysfs tuning attrs (`range`, `gain`, `spring_level`, …) so the Oversteer flatpak can write wheel settings (matches `DRIVER=="tmff2"`). | `files/udev/`, fetched from [`berarma/oversteer`](https://github.com/berarma/oversteer) |
| `99-thrustmaster-uaccess.rules` | Grants the logged-in user `uaccess` to the T300RS `hidraw` node so Proton / Steam Input and FFB tools can talk to the wheel. | `files/udev/` |

---

## Repository / package visibility

- **Repository:** private.
- **GHCR package** `ghcr.io/napanto/bluefin-dx-custom`: **public** — so the host
  can `bootc`-pull with no registry auth. The image contains only public
  packages over a public base; there are no secrets in it, so a public package
  is harmless and avoids host-side pull-token plumbing.

### Fully-private alternative (if you make the package private)

If you'd rather keep the package private, the host needs a GHCR pull token:

```bash
# Create a classic PAT with read:packages, then on the host:
sudo install -d -m700 /etc/ostree
printf '{"auths":{"ghcr.io":{"auth":"%s"}}}' \
  "$(printf 'napanto:ghp_XXXX' | base64 -w0)" \
  | sudo tee /etc/ostree/auth.json >/dev/null
sudo chmod 600 /etc/ostree/auth.json
```

`bootc` reads `/etc/ostree/auth.json` for pulls. (Public package is simpler.)

## Signing

The CI does **not** cosign-sign the image; the host pulls unverified
(`--enforce-container-sigpolicy=false`), matching the current upstream tracking.
If you later want verified pulls, add a cosign keypair (`SIGNING_SECRET` repo
secret + `cosign.pub` in the repo), sign in CI, and drop a matching
`/etc/containers/policy.json` + registry config on the host.
