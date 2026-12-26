# What is in the images

## Server

The minimal Fedora bootc system, changed in these ways:

- It boots with systemd-boot and a composefs root. GRUB and bootupd are left out. It can use [Secure Boot](signing.md#secure-boot).
- systemd does the work: networkd, resolved & timesyncd, with nftables. There is no NetworkManager, firewalld or chrony.
- networkd runs DHCP on every wired port. Any `.network` file that sorts before `89-` replaces that for its port.
- `run0` replaces sudo, and asks members of `wheel` for their password. To drop that for accounts with only an SSH key, add a
  polkit rule, knowing that any program they run can then become root. A small SELinux rule lets `run0 CMD > FILE` work, which
  [Fedora blocks](https://github.com/fedora-selinux/selinux-policy/issues/3572).
- **Extensions:** confexts & sysexts in `/var/lib/confexts` & `/var/lib/extensions` are merged in the initramfs, so the units,
  users and hostname in a confext count from the start of the boot. `/etc` stays writable, and changes are kept in
  `/var/lib/extensions.mutable/etc`. While a sysext is merged, `/usr` takes writes into memory, so
  `dnf install --transient` works; they are gone when the sysexts are next merged again, or at the next boot. [stowah](https://github.com/defrostediceman/stowah) fetches them, and does nothing
  until there is an `/etc/stowah/config.toml`. If a merge fails, the machine boots with its plain `/etc`, so keep a way in that
  does not depend on a confext. Only [signed extensions](signing.md#signed-extensions) merge.
- It adds Podman, skopeo, jq, OpenSSH, smartmontools, the QEMU guest agent and `systemd-container`.
- **Registry login:** a machine's login, sealed as the credential `stowah.registry` in `/etc/credstore.encrypted` (or
  plain in `/etc/credstore`), is what stowah uses, & also Podman's: `registry-login.service` opens it at boot, into
  root's default `/run/containers/0/auth.json`. As root or a member of `wheel` logs in, that is copied to
  `$XDG_RUNTIME_DIR/containers/auth.json`, where Podman looks in a session, `run0`'s too (wheel can open it through
  `run0` anyway). So the plain login is only ever in memory, & one from `podman login` is kept. Anyone
  it reaches can read every private package the token can. A session keeps the copy it has. So after sealing another
  login, hand it out again, which replaces one from `podman login` too:

  ```sh
  run0 sh -c 'rm -f /run/user/*/containers/auth.json; systemctl restart registry-login'
  ```

- **Hardening**, each overridable from `/etc`, so a machine's confext has the last word:
  - a firewall (`novatron-firewall.service`, nftables) that drops what comes in, but for
    [a short list](../README.md#open-or-close-a-port). Anything else that listens on the machine needs a rule in
    `/etc/novatron/firewall.d`, the published ports of rootless Podman too. The stowah item for a machine's confext loads
    a changed rule with `check = "systemctl reload-or-restart novatron-firewall"`. Forwarded & outbound traffic are left
    alone, for containers, VMs & routers;
  - sysctls (`/usr/lib/sysctl.d/60-novatron-hardening.conf`): kernel pointers & `dmesg` hidden, no unprivileged BPF or
    perf, no SysRq or kexec, stricter `ptrace` & FIFO/file protections, io_uring for root only, more mmap randomness (where the kernel allows it),
    no ICMP redirects or source routing, martians logged. A router overrides the redirect lines in `/etc/sysctl.d`;
  - rare network protocols, FireWire, rare filesystems & test drivers never load
    (`/usr/lib/modprobe.d/60-novatron-blacklist.conf`; a machine replaces it with its own of that name);
  - no core dumps kept;
  - SSH by key only, root's too;
  - no `su`, `chsh`, `chfn`, `newgrp` or `pam_timestamp_check`: run0 does their work, with no setuid program (`pkexec`
    stays, for Cockpit's administrative access);
  - no LLMNR in resolved (`/usr/lib/systemd/resolved.conf.d/50-novatron.conf`);
  - zram swap, half the RAM up to 16 GiB (`/usr/lib/systemd/zram-generator.conf`);
  - kernel arguments sealed into the UKI (`/usr/lib/bootc/kargs.d/10-hardening.toml`): memory zeroed when allocated,
    slab caches kept apart, a random kernel stack offset per syscall, no legacy vsyscall page, a shuffled page
    allocator & `/proc/PID/mem` writes only by a process that may ptrace it. Signed UKI add-ons a machine turns on add
    more: `sig-enforce` (only signed modules, also with Secure Boot off: enrol the MOK first, for the NVIDIA sysext) &
    `early-dma-off` (no PCI DMA before the IOMMU is up: boot it once by hand, as it hangs some hardware).
- `novatron-growroot.service` grows the root partition & its file system (ext4 or XFS) to the end of the disk at
  boot, so a disk from `novatron-provision disk` can be copied onto a bigger one. Only the last partition grows.
- `bootc-fetch-apply-updates.timer` works on composefs, where the stock one is always skipped. It is not enabled: turned on as it is, it updates and reboots an hour after boot and every eight
  hours. Give it your own schedule first.
- An update that [does not start](#an-update-that-does-not-start) is undone by itself.
- `fstrim.timer` trims weekly what `/proc/self/mountinfo` lists, so the root partition beneath composefs (through its `/etc` or `/var` mount)
  & the boot partition. Stock `fstrim.service` reads only `/etc/fstab` once there is one, which would miss them.
- Updates & sysexts from `ghcr.io/defrostediceman/novatron` must carry novatron's sigstore signature
  (`/usr/share/pki/sigstore/novatron.pub`, the same key as `cosign.pub`): `/usr/share/containers/policy.json` says so,
  & bootc, podman & stowah all refuse an unsigned one. Other images are as Fedora has them. A machine's own
  `/etc/containers/policy.json` replaces that file whole, so one must keep the novatron rule.
- **`run0 novatron-audit`** reports a machine's security & drift, a line per check (`ok`, `WARN` or `FAIL`), & exits 1
  on any `FAIL`; `--json` prints them as a JSON array. It checks Secure Boot, systemd-boot & a UKI, shim, kernel
  lockdown, a TPM 2.0, the kargs.d arguments on the command line, the hardening sysctls (or the later sysctl.d file
  that overrides each, with the value in force), the firewall & its machine rules (or firewalld, where Cockpit needs it), SSH's effective settings, SELinux & this boot's denials, the
  container signature policy for the booted image, bootc's booted, staged & rollback images & the update timer, that
  every merged sysext & confext has a verity signature (the kernel checked the key when it merged), failed units, time sync, free space on `/sysroot` & `/var`, SMART health (sleeping disks are left asleep),
  `wheel`, passwords & root's lock. What a VM or a machine lacks, such as a TPM or Secure
  Boot, is a `WARN`, not a `FAIL`, & so is anything it cannot check. It changes nothing.
  - `/etc` drift: bootc's composefs keeps the image's `/etc` under the writable one it binds over it, so a bind of `/`
    alone onto `/mnt`, in a private mount namespace, shows the image's, to compare with the deployment's own
    (`/sysroot/state/deploy/<digest>/etc`). Files the machine writes for itself (`machine-id`, SSH host keys, the
    `passwd`-style backups) are left out, & what was written while a confext was merged, in
    `/var/lib/extensions.mutable/etc`, is compared too, so it can list files a merged confext wrote there. Only content counts, not modes or owners. On ostree it is `ostree admin config-diff`.
- Login shells also read `/usr/lib/profile.d/*.sh`, so a sysext, which cannot reach `/etc/profile.d`, can add to them.
- Home directories under `/var/home` get the right SELinux labels.

It has no users, passwords, SSH keys or registry logins: those are [the machine's own](install.md). An image of your own can
start from it, or from the workstation. Take the UKI out, as it starts the unchanged image alone:

```dockerfile
FROM ghcr.io/defrostediceman/novatron/fedora/server:45
RUN rm -rf /boot/EFI
COPY system-files/ /
RUN bootc container lint
```

## An update that does not start

The machine goes back to the image before it by itself, after three tries, which take a few minutes. A kernel panic, a crash of
systemd, a boot that would stop at the emergency prompt and a UKI that shim refuses all restart it. If it hangs instead, turn it off
and on. A start that is cut short, such as by a power cut, uses up a try too.

**When an update is kept:** at its first boot where D-Bus, logins, the network service, SSH, the login screen and the machine's
confext have not failed. If one has, the machine stays up, but goes back after three such boots:
`systemctl status systemd-bless-boot` says which one failed. Your own broken SSH setting counts too. A black screen where the login
screen should be is not noticed: [go back by hand](../README.md#go-back-to-an-older-image).

**Until then, don't update** by hand or from Cockpit: bootc keeps two images, and would drop the good one. The timer's updates wait by
themselves.

| To | |
|---|---|
| see if it went back | `journalctl -u novatron-fallback -g Finished`. `run0 novatron-audit` warns too |
| see why | `journalctl -m -t novatron-boot-check -p err`, & then `journalctl -m -u` with the name it gives. Nothing from that day means the update failed too early to write a log, or was restarted within two minutes |
| have it fixed | wait for the next update: bootc does not take the bad one again. `run0 bootc rollback` would start it again, with no limit |
| stop one that keeps restarting, or stops at a prompt | turn it off and on, hold space as it starts and pick the other image. Once it is up, `run0 bootc rollback`, or the next start is the bad one again. It must say `Next boot: current deployment`: if not, run it once more |
| keep any update that gets as far as starting its services | put the empty file `/etc/novatron/no-boot-check` in the machine's confext |

The update that brings this to a machine is not counted, nor is an image from before it. A bad shim, systemd-boot or microcode add-on
is not undone either: both images start through them.

## Workstation

The server image with a minimal GNOME, built on it & published with it. It has no applications: no terminal, browser or
Files. They come from Flatpak or sysexts.

- GDM starts GNOME Shell, & the machine boots to `graphical.target`. GNOME Settings is there for displays, Wi-Fi & sound.
- NetworkManager replaces networkd, which is masked with its sockets, as GNOME's network settings need it. resolved
  still resolves, with the DNS servers NetworkManager gives it. Connections made on the machine, such as Wi-Fi, are kept
  in `/var/lib/NetworkManager/system-connections`, not in `/etc`, where a confext's mutable layer would take them. A
  confext can still ship connections in `/etc/NetworkManager/system-connections`: `nm-etc-connections` copies them to
  `/run` at boot, root-only as NetworkManager wants, unless one was changed on the machine & saved to `/var`.
- UPower & power-profiles-daemon for the battery & power modes, BlueZ for Bluetooth, thermald for Intel CPUs' thermal
  controls (on Intel hardware only) & bolt to approve Thunderbolt devices.
- mDNS through the firewall, for finding printers, casting & `.local` names.
- fprintd, with authselect's `with-fingerprint`: where there is a reader, enrol a finger in Settings → Users, & GDM, the
  lock screen & `run0` take it as well as the password.
- authselect's `with-faillock`: three wrong passwords lock an account for ten minutes (root is never locked).
- systemd-oomd ends the session's heaviest cgroup under sustained memory pressure, before the kernel's OOM killer.
- Disks & Nautilus do not show the loop devices of extensions & composefs; wheel may use smart cards through pcscd
  (a YubiKey's OpenPGP card); Wi-Fi uses a random MAC per network that stays the same there.
- `novatron-authselect.service` enables the authselect features of `/usr/lib/novatron/authselect-features` (or a
  machine's own `/etc/novatron/authselect-features`) at boot where they are missing: bootc keeps a machine's own PAM
  files over a new image's, so a feature the image adds would otherwise never reach a machine already installed.
- `novatron-dconf.service` compiles every dconf database from its keyfiles at boot, after the confext & authselect,
  & on `systemctl reload novatron-dconf` (a confext's stowah `check`): authselect's own `dconf update` leaves copies in
  the writable layer over `/etc` that would hide a later confext's settings.
- YubiKeys & other FIDO keys: `pam-u2f` with authselect's `with-pam-u2f`, so a key registered with
  `pamu2fcfg > ~/.config/Yubico/u2f_keys` logs in & unlocks `run0` too; `pcscd` (socket-activated), OpenSC & `ykman`
  for smart-card use. `bash-completion` for the shell.
- PipeWire & WirePlumber, with PipeWire's PulseAudio server, which GNOME's sound settings use.
- Flatpak, with Flathub & FlatPark (vendor releases as extra-data, signed by its own key) as system remotes, from
  `/usr/share/flatpak/remotes.d`.
  FlatPark's key is pinned at build, & its filter (`/usr/share/flatpak/flatpark.filter`, made at each build) hides the
  apps Flathub also has, so Flathub's build wins; an app installed from FlatPark that later reaches Flathub stops
  updating there, so reinstall it from Flathub. `novatron-flatpark` gives the filter & keys to sandboxed stores (Bazaar).
- **Preinstalled Flatpaks:** none by default. A machine's confext names them in `/etc/flatpak/preinstall.d/*.preinstall`
  (or an image built on this one in `/usr/share/flatpak/preinstall.d`), such as `[Flatpak Preinstall org.gnome.Loupe]`
  with `Branch=stable` & `CollectionID=org.flathub.Stable`; see `man flatpak-preinstall`. `novatron-flatpak-preinstall`
  runs `flatpak preinstall` once the network is up, without holding up the boot, & again every 15 minutes if it fails,
  up to eight times a day. Each is installed once:
  an app a user uninstalls stays gone, updates are `flatpak update`'s, & with no file left at all nothing is removed.
  stowah's `flatpak` items are the other way: a machine's managed list, installed & updated at each sync. Use preinstall
  for what an image or confext declares, stowah for what a machine keeps current.
- **Firmware updates:** fwupd, with `fwupd-refresh.timer` fetching LVFS metadata; no GNOME Software, so it is
  `fwupdmgr get-updates` & `fwupdmgr update`. Device firmware (docks, keyboards, SSDs...) is written straight away. UEFI
  firmware is a capsule applied at the next boot: fwupd sets `BootNext` to shim, which it copies beside systemd-boot as
  `EFI/systemd/shim*.efi` from the image's, & shim starts Fedora's signed `fwupd*.efi`, trusted through Fedora's
  certificate, so it works with Secure Boot on & no MOK. UDisks finds the boot partition for it. fwupd keeps its own
  defaults (shim for Secure Boot), so there is no `/etc/fwupd` change: fwupd reads config from `/etc` only.
  fwupd copies shim only when it differs, so after an OS rollback it may put the older image's shim there; the worst
  case is a capsule update that fails.
- **GNOME defaults**, from `/usr/share/glib-2.0/schemas/zz0-novatron.gschema.override`, none locked: tap to click &
  no touchpad while typing, Night Light on its automatic schedule, new windows centred, minimise & maximise buttons, the
  battery percentage, Adwaita Sans, no window opened for inserted media, & old temporary & trash files removed. A
  user's own settings, & a confext's dconf profile, still win.
- Adwaita Sans, GNOME's interface font, & Noto Sans.
- Packages are installed without their weak dependencies, & none of the server's is changed, which the build checks. Fedora's GNOME still needs WebKitGTK (for online accounts &
  the shell's portal login), Evolution Data Server & Samba's client libraries.
- Its kernel, modules, `os-release` & extension policy are the server's, which the build & the tests check, so the
  server's sysexts, such as [nvidia](sysexts.md#nvidia), merge on it too. `os-release` adds only `VARIANT_ID=workstation` &
  `ID_LIKE=novatron-workstation`, for the sysexts of the workstation only, such as [workstation](sysexts.md#workstation). Its initramfs is rebuilt: it holds all the server's does,
  & Intel's graphics drivers (i915 & xe) with their GuC, HuC & DMC firmware, as they start there.
- Firmware for laptops, from Fedora's split packages: Intel graphics, Wi-Fi (`iwlwifi`, both firmware APIs), Bluetooth,
  audio (SOF, AVS, Cirrus amplifiers & ALSA's UCM profiles), camera (IVSC) & NPU, Realtek, the rest of `linux-firmware`,
  the Wi-Fi regulatory database & CPU microcode (early, in the initramfs). NVIDIA's GSP firmware
  comes with the [nvidia](sysexts.md#nvidia) sysext. AMD, Qualcomm, MediaTek, Broadcom & Atheros firmware is left out.
- Intel's VA-API driver (`libva-intel-media-driver`, x86-64): video decode & encode on Intel graphics for host apps;
  Flatpaks bring their own from their runtime.
- Cameras through libcamera & its PipeWire plugin, for the MIPI cameras of recent laptops (Intel IPU6): libcamera's
  software ISP makes the picture on the GPU, through Mesa's EGL (with NVIDIA's first it gets no context: a black
  picture), & WirePlumber hides the raw `ipu6` nodes. Apps reach it through PipeWire & the camera
  portal (Snapshot, browsers, Flatpaks).
