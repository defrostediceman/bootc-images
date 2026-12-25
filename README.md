# novatron

Small [bootc](https://bootc-dev.github.io/bootc/) base images to build machines from, and system extensions for them.

How a machine fits together, from boot to updates: [how a novatron machine works](docs/how-a-novatron-machine-works.md).

| Image | Architectures |
|---|---|
| `ghcr.io/defrostediceman/novatron/fedora/server:45`, [sealed](#sealed-images) | amd64, arm64 |
| `ghcr.io/defrostediceman/novatron/fedora/workstation:45`, [sealed](#sealed-images) | amd64, arm64 |
| `ghcr.io/defrostediceman/novatron/fedora/sysext/nvidia:<kernel>` | amd64 |
| `ghcr.io/defrostediceman/novatron/fedora/sysext/NAME:45-<arch>`, for each of the other [sysexts](#sysexts) | x86-64, arm64 |

## Fedora

The minimal Fedora bootc system, changed in these ways:

- It boots with systemd-boot and a composefs root. GRUB and bootupd are left out. It can use [Secure Boot](#secure-boot).
- systemd does the work: networkd, resolved & timesyncd, with nftables. There is no NetworkManager, firewalld or chrony.
- networkd runs DHCP on every wired port. Any `.network` file that sorts before `89-` replaces that for its port.
- `run0` replaces sudo, and asks members of `wheel` for their password. To drop that for accounts with only an SSH key, add a
  polkit rule, knowing that any program they run can then become root. A small SELinux rule lets `run0 CMD > FILE` work, which
  [Fedora blocks](https://github.com/fedora-selinux/selinux-policy/issues/3572).
- For `bootc`, use `run0 --via-shell bootc upgrade`: SELinux [stops](https://github.com/fedora-selinux/selinux-policy/issues/2564)
  `run0` from starting it directly.
- **Extensions:** confexts & sysexts in `/var/lib/confexts` & `/var/lib/extensions` are merged in the initramfs, so the units,
  users and hostname in a confext count from the start of the boot. `/etc` stays writable, and changes are kept in
  `/var/lib/extensions.mutable/etc`. While a sysext is merged, `/usr` takes writes into memory, so
  `dnf install --transient` works; they are gone when the sysexts are next merged again, or at the next boot. [stowah](https://github.com/defrostediceman/stowah) fetches them, and does nothing
  until there is an `/etc/stowah/config.toml`. If a merge fails, the machine boots with its plain `/etc`, so keep a way in that
  does not depend on a confext. Only [signed extensions](#signed-extensions) merge.
- It adds Podman, skopeo, jq, OpenSSH, smartmontools, the QEMU guest agent and `systemd-container`.
- **Registry login:** a machine's login, sealed as the credential `stowah.registry` in `/etc/credstore.encrypted` (or
  plain in `/etc/credstore`), is what stowah uses, & also Podman's: `registry-login.service` opens it at boot, into
  root's default `/run/containers/0/auth.json`. As root or a member of `wheel` logs in, that is copied to
  `$XDG_RUNTIME_DIR/containers/auth.json`, where Podman looks in a session, `run0`'s too (wheel can open it through
  `run0` anyway). So the plain login is only ever in memory, & one from `podman login` is kept. Anyone
  it reaches can read every private package the token can. After sealing another, hand it out again, as a session keeps
  the copy it has, one from `podman login` too:
  `run0 sh -c 'rm -f /run/user/*/containers/auth.json; systemctl restart registry-login'`
- **Hardening**, each overridable from `/etc`, so a machine's confext has the last word:
  - a firewall (`novatron-firewall.service`, nftables) that drops inbound traffic but replies, loopback, ICMP & IGMP,
    DHCP, SSH & what Podman's, libvirt's & nspawn's links send their host. A machine opens more with a file in
    `/etc/novatron/firewall.d/*.nft`, such as `add rule inet novatron machine tcp dport 8123 accept`: published ports of
    rootless Podman, Home Assistant's, WireGuard's listen port & anything else that listens on the host. A rule that
    ends in `drop` shuts a port instead, SSH's too. The first rule that fits decides, & the files are read in alphabetical
    order, so a file with a `drop` needs a name before that of one that opens the same port. After a change:
    `run0 systemctl reload-or-restart novatron-firewall`, which a machine's stowah item for its confext does by itself with
    `check = "systemctl reload-or-restart novatron-firewall"`. With a mistake in such a file, a reload keeps the rules
    there were, a boot has only the default ones, & `systemctl status novatron-firewall` says where the mistake is.
    Forwarded & outbound traffic are left alone, for containers, VMs & routers;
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
  - zram swap, half the RAM up to 16 GiB (`/usr/lib/systemd/zram-generator.conf`).
  - kernel arguments sealed into the UKI (`/usr/lib/bootc/kargs.d/10-hardening.toml`): memory zeroed when allocated,
    slab caches kept apart, a random kernel stack offset per syscall, no legacy vsyscall page, a shuffled page
    allocator & `/proc/PID/mem` writes only by a process that may ptrace it. Signed UKI add-ons a machine turns on add
    more: `sig-enforce` (only signed modules, also with Secure Boot off: enrol the MOK first, for the NVIDIA sysext) &
    `early-dma-off` (no PCI DMA before the IOMMU is up: boot it once by hand, as it hangs some hardware).
- `novatron-growroot.service` grows the root partition & its file system (ext4 or XFS) to the end of the disk at
  boot, so a disk from `novatron-provision disk` can be copied onto a bigger one. Only the last partition grows.
- `bootc-fetch-apply-updates.timer` works on composefs, where the stock one is always skipped. It is not enabled: turned on as it is, it updates and reboots an hour after boot and every eight
  hours. Give it your own schedule first.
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

It has no users, passwords, SSH keys or registry logins. Add your own:

```dockerfile
FROM ghcr.io/defrostediceman/novatron/fedora/server:45
COPY system-files/ /
RUN bootc container lint
```

Install it with the composefs backend:

```sh
bootc install to-disk --composefs-backend --generic-image /dev/DISK
```

## Workstation

The Fedora image with a minimal GNOME, built on it & published with it. It has no applications: no terminal, browser or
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
- Packages are installed without their weak dependencies, & none of the base's is changed, which the build checks. Fedora's GNOME still needs WebKitGTK (for online accounts &
  the shell's portal login), Evolution Data Server & Samba's client libraries.
- Its kernel, modules, `os-release` & extension policy are the base's, which the build & the tests check, so the
  base's sysexts, such as [nvidia](#nvidia), merge on it too. `os-release` adds only `VARIANT_ID=workstation` &
  `ID_LIKE=novatron-workstation`, for the sysexts of the workstation only, such as [workstation](#workstation-1). Its initramfs is rebuilt: it holds all the base's does,
  & Intel's graphics drivers (i915 & xe) with their GuC, HuC & DMC firmware, as they start there.
- Firmware for laptops, from Fedora's split packages: Intel graphics, Wi-Fi (`iwlwifi`, both firmware APIs), Bluetooth,
  audio (SOF, AVS, Cirrus amplifiers & ALSA's UCM profiles), camera (IVSC) & NPU, Realtek, the rest of `linux-firmware`,
  the Wi-Fi regulatory database & CPU microcode (early, in the initramfs). NVIDIA's GSP firmware
  comes with the [nvidia](#nvidia) sysext. AMD, Qualcomm, MediaTek, Broadcom & Atheros firmware is left out.
- Intel's VA-API driver (`libva-intel-media-driver`, x86-64): video decode & encode on Intel graphics for host apps;
  Flatpaks bring their own from their runtime.
- Cameras through libcamera & its PipeWire plugin, for the MIPI cameras of recent laptops (Intel IPU6): libcamera's
  software ISP makes the picture on the GPU, through Mesa's EGL (with NVIDIA's first it gets no context: a black
  picture), & WirePlumber hides the raw `ipu6` nodes. Apps reach it through PipeWire & the camera
  portal (Snapshot, browsers, Flatpaks).

```dockerfile
FROM ghcr.io/defrostediceman/novatron/fedora/workstation:45
```

## Sealed images

`novatron/fedora/server:45` & `novatron/fedora/workstation:45` are the base & the workstation sealed for Secure Boot with a
UKI, to install & boot as they are; only the sealed images are published:
Microsoft's shim, then systemd-boot & one UKI, both signed with the MOK, the `publish` environment's
`MOK_PRIVATE_KEY`, whose certificate is [nvidia/mok.crt](nvidia/mok.crt): the key that signs the [nvidia](#nvidia) modules too. The UKI holds the kernel, the
initramfs & a command line with the composefs digest of the image, so the kernel, initramfs, arguments & every file in
`/usr` are what was signed.

- shim also trusts Fedora's own certificate, so someone who can write the ESP can still boot a Fedora-signed kernel
  with their own initramfs & command line. The seal covers what novatron publishes, not that; secrets sealed to the
  signed PCR 11 (below) do: they unlock only under a UKI novatron signed.
- **Measured boot:** the UKI carries a signature of the PCR 11 values it measures to, made with the `publish`
  environment's `PCR_PRIVATE_KEY` (unset, the UKI is not signed for PCR 11, & a test build signs it with a test key).
  Its public half is `/usr/lib/systemd/tpm2-pcr-public-key.pem`, where `systemd-creds` & `systemd-cryptenroll` look for
  it, so a secret sealed with `systemd-creds encrypt --with-key=tpm2 --tpm2-pcrs=7` binds to Secure Boot's state & to
  any UKI that key signed: it keeps unlocking across updates, & not under anything else. Re-seal secrets sealed to
  PCR 7 alone once a machine runs a UKI signed for PCR 11. `novatron-provision --seal` binds to it too, as the image
  it runs from carries the key: a new `PCR_PRIVATE_KEY` means re-sealing every secret, so keep it backed up.
- Enrol the MOK's certificate once, as [nvidia](#on-a-machine) says.
- Install it with `bootc install to-disk --composefs-backend`, then put shim in front of systemd-boot with the image's
  `/usr/libexec/shim-update ESP`, ESP being the new disk's boot partition, mounted: bootc installs systemd-boot alone
  ([bootc#2512](https://github.com/bootc-dev/bootc/pull/2512)), which firmware refuses with Secure Boot on. From then on
  `shim-update.service` keeps both current, & machines follow their `45`, so each `bootc upgrade` brings a new signed UKI.
- The command line holds `rw`, the digest & the hardening arguments of `/usr/lib/bootc/kargs.d`: the root partition is
  found by its type.
- **UKI add-ons:** each image carries signed add-ons, listed in `fedora/uki-addons.conf`, in `/usr/lib/novatron/uki-addons`:
  `nosmt`, `init-on-free`, `iommu-strict`, `debugfs-off`, `no-nouveau`, `lockdown`, `sig-enforce` & `early-dma-off`. A machine turns them on by
  naming them, one a line, in `/etc/novatron/uki-addons` (its confext); `novatron-uki-addons.service` puts them on the
  ESP, in `/loader/addons`, & takes away the ones no longer named, for the next boot. systemd-stub adds an add-on's
  arguments only if the MOK signed it, so the command line stays one novatron signed. A machine's stowah confext item
  can set `check = "systemctl reload novatron-uki-addons"`. A new argument, such as a machine's `pci=realloc=on`, is a
  new line in `fedora/uki-addons.conf`.
  `microcode`, in the server image for amd64, holds Intel's & AMD's CPU microcode instead of arguments, for a machine on
  real hardware: a sysext merges too late for it. The workstation has it in its UKI. An add-on reaches the ESP once its image
  has booted, so new microcode loads one boot after the update that brings it. NVIDIA's driver settings, such as
  keeping nouveau away, belong to the [nvidia](#nvidia) sysext: nouveau is not in the initramfs, & the sysext's
  `modprobe.d` is merged before the root's udev loads drivers, so they apply only where its driver does.
- arm64 is built & its UKI checked, but only amd64 is booted in the tests: the arm64 runners have no KVM. There,
  shim is signed only by Microsoft's 2023 certificate (see [Secure Boot](#secure-boot)).
- It is built in two passes: a first install of the image learns its digest, then the UKI is built, signed & copied
  into `/boot/EFI/Linux`, which the digest leaves out. A UKI a test key signed is never published. Anything else added
  after the first pass changes the digest & the image refuses to install, so the MOK-signed systemd-boot goes into
  `/usr/lib/shim` before it.

### A disk for one machine

The image is its own builder: `novatron-provision`, in every image, installs it to a disk image with a machine's
hostname, user, password, SSH keys & files, to `dd` to a disk or boot in a VM. Nothing to install but Podman:

```
openssl passwd -6 > hash
cp ~/.ssh/id_ed25519.pub keys
truncate -s 32G mirage.raw
podman run --rm --privileged --pid=host --security-opt label=type:unconfined_t -v /dev:/dev \
    -v /var/lib/containers:/var/lib/containers -v "$PWD:/work" -w /work \
    ghcr.io/defrostediceman/novatron/fedora/workstation:45 \
    novatron-provision disk mirage.raw --hostname mirage --user lewis:1000:wheel \
    --password-hash-file hash --ssh-key-file keys --file /etc/example.conf=example.conf:0644
```

- It runs `bootc install to-disk --composefs-backend`, puts shim in front of systemd-boot, & anything after `--` goes to
  bootc. Mount the folder with the files it reads; truncating the disk first keeps it yours, not root's.
- The container is privileged, so any path given is read, the host's too through `/proc/1/root`: the options & a
  machine file are as trusted as each other & the command line. Paths with `..` or in `/proc` are refused, as mistakes.
- The machine's details go into the install's `/etc` as the drop-ins systemd reads at boot, labelled as the image's
  policy labels them: `/etc/hostname`; `sysusers.d` & `credstore/passwd.hashed-password.<user>` for
  `systemd-sysusers`; `tmpfiles.d` for the home (from `/etc/skel`), `authorized_keys` & the files, which are made at the
  first boot if they are not there. Credentials on the boot partition would not do: systemd takes only encrypted ones
  from there, as anyone can edit it, & the target's TPM is not there to encrypt them for.
- The password goes in only as a hash. A secret, such as a registry login, is sealed on the machine after its first
  boot, with its own TPM.
- `--confext FILE.raw` puts a signed confext in place, ready to merge at the first boot (see below), & `--var-tree DIR`
  copies a folder into `/var`, labelled, such as what stowah fetched on a machine's previous install.
- On the machine itself, from a live USB, `novatron-provision install /dev/DISK ... -- --wipe` installs straight onto
  its disk, & `--seal NAME=FILE` also seals a secret with its TPM into `/etc/credstore.encrypted`, such as stowah's
  `stowah.registry` login. It is sealed without PCRs, which differ between the live system & the install; reseal it on
  the machine to bind it to its Secure Boot state.

### A machine file

Instead of the options, `--machine FILE` describes the machine in one TOML file, kept with its confext:

```
hostname = "teletraan"
confext = "teletraan.raw"
var_tree = "var"

[user]
name = "lewis"
uid = 1000
groups = ["wheel"]
password_hash_file = "lewis.hash"
ssh_key_files = ["lewis.pub"]

[[file]]
path = "/etc/credstore/foo"
source = "foo"
mode = "0600"

[seal]
"stowah.registry" = "/run/secret/registry"

[bootc]
args = ["--wipe"]
```

```
podman run --rm --privileged --pid=host --security-opt label=type:unconfined_t -v /dev:/dev \
    -v /var/lib/containers:/var/lib/containers -v ./machines/teletraan:/machine:ro \
    ghcr.io/defrostediceman/novatron/fedora/server:45 \
    novatron-provision install /dev/nvme0n1 --machine /machine/machine.toml
```

- The keys are the options': `hostname`, `size` (a number is GiB), `confext` & `var_tree` (a string or a list), & in `[user]` `name`, `uid`,
  `groups`, `password_hash_file` or `password_hash`, `ssh_keys` & `ssh_key_files`; each `[[file]]` has a `path`, a
  `source` & maybe a `mode`; `[seal]` maps credential names to files, for install only; `[bootc]` `args` go to bootc.
  Only `[seal]`'s keys may be quoted, & `[user]` needs a `name`.
- Relative paths are the machine file's folder's, so mount that folder in the container, read-only, & name the file
  by its path there.
- Options on the command line win: `--hostname`, `--size` & `--password-hash-file` replace the file's, `--user` replaces
  its name, UID & groups, a `--file` replaces the file's at the same path, & the rest add to its lists, with the
  options after `--` after its bootc `args`. A file the command line overrides is not read.
- Both are checked the same way, once. An unknown key or table, a key or a `[[file]]` path twice or anything outside the subset (strings,
  whole numbers & lists of strings, which may span lines, with `#` comments) is an error, which names the line but
  never a value, as a password hash may be one. It is parsed in bash, as the image has no TOML parser.

### Installing a machine with a confext

A machine's confext carries its users, so it has to merge before `systemd-sysusers` & `sshd` start, which means in the
initramfs. That merge runs only if `/var/lib/extensions.mutable/etc` exists: SELinux is not loaded in the initramfs to
label a folder made there. A fresh install has no such folder until its first boot's tmpfiles, so after
`bootc install to-disk`, also:

- put the machine's signed confext in `/var/lib/confexts` of the new install's `/var` (`state/os/default/var` on the
  root partition), with stowah's records if stowah fetched it, so stowah owns it from the start;
- make `var/lib/extensions.mutable/etc` there, labelled `etc_t` (its parent `var_lib_t`).

Users get their passwords from credentials named `passwd.hashed-password.<user>`; import them all with a
`systemd-sysusers.service` drop-in, `ImportCredential=passwd.hashed-password.*`, as Fedora's unit imports root's only.
The hash must not end in a newline: `systemd-sysusers` then refuses the user & exits 1, & the reason is printed only at
debug level. Users from sysusers get no subordinate IDs, so the base ships `/etc/subuid` & `/etc/subgid` keyed by UID
(1000-1099) for rootless Podman.

## Signed extensions

sysexts & confexts merge only if they are disk images whose dm-verity root hash is signed for a certificate the machine
trusts: the image policy is `root=signed+absent:usr=signed+absent` for sysexts and `root=signed+absent` for confexts
(`/usr/lib/systemd/{sysext,confext}.conf.d/60-signed.conf`), in the initramfs too. A plain file system, an image with
unsigned verity or one signed for another certificate is refused, and a refused image never merges.
[extendah](https://github.com/defrostediceman/extendah) builds & signs them. Directories in `/var/lib/extensions` are not
disk images, & no policy covers them.

One refused image can stop the others of its kind, as the VM test shows:

- **At boot**, one refused image in `/var/lib/extensions` (or `/var/lib/confexts`) fails the whole merge of its kind:
  no sysext (or no confext) merges, and `systemd-sysext-sysroot` & `systemd-sysext` (or the confext ones) fail. The
  other kind still merges, and the machine boots, with its plain `/etc` if the confexts failed.
- **At runtime**, `systemd-sysext refresh` leaves a refused sysext out & merges the rest, and exits 0;
  `systemd-confext refresh` fails, & keeps what was merged before.

So a refused image must never reach those directories: stowah mounts each under this machine's image policy before it is
tried, whether it fetched it or systemd-sysupdate installed it, and removes one it refuses.

What the machine trusts: the certificates in `/usr/lib/verity.d`, `/usr/local/lib/verity.d`, `/etc/verity.d` &
`/run/verity.d` (the last two only after the boot's first merge), and whatever the kernel trusts, as systemd asks the
kernel first: Fedora's kernel is built with `CONFIG_DM_VERITY_VERIFY_ROOTHASH_SIG_SECONDARY_KEYRING` &
`_PLATFORM_KEYRING`, so it takes signatures by its built-in key, the secondary & machine keyrings (every enrolled MOK)
and the platform keyring (the firmware's `db`). A MOK key, such as the one for NVIDIA's modules, can therefore sign
extensions too: keep it apart from the extension key, & as safe. An image signed for the arm64 partition types merges
on x86-64 too.

**A build needs a certificate.** With none, every extension would be refused, so the build fails. The extension signing certificate goes in
`fedora/system-files/usr/lib/verity.d/` as a PEM `.crt` (the public half only: the build refuses a key), where the build
checks it and puts it in the initramfs. Before the first image with it is published, sign again every extension the
machines merge, or they are refused. An image built on this one can add its own in `/usr/lib/verity.d`, then must
rebuild the initramfs, as the test does:

```dockerfile
COPY extensions.crt /usr/lib/verity.d/
RUN kver=$(ls /usr/lib/modules) && dracut --force --no-hostonly --kver "$kver" "/usr/lib/modules/$kver/initramfs.img"
```

`/usr/lib/os-release` has `SYSEXT_LEVEL` & `CONFEXT_LEVEL` set to the kernel's version, so an extension with that level
(and an `ID`), such as a sysext of kernel modules, merges only on that kernel; one with `VERSION_ID` merges as before.

## Secure Boot

The published `server:45` & `workstation:45` are the [sealed images](#sealed-images): they boot only where novatron's MOK
is enrolled. What follows is for an image built here unsealed (`just build`), which needs no key of your own.
Microsoft signed Fedora's shim, and Fedora signed systemd-boot and the kernel. But Fedora 45's shim does
not know the certificate that systemd-boot is signed with, so each machine has to approve it once. Fedora
[plans to fix that](https://fedoraproject.org/wiki/Changes/OfficiallySignedSystemdBoot).

1. Install with Secure Boot off, and boot. `shim-update.service` then puts shim in front of systemd-boot, which
   [bootc does not do yet](https://github.com/bootc-dev/bootc/pull/2512), and keeps both current from then on.
2. Run `run0 shim-enrol`, choose a one-time password and reboot.
3. On the machine's screen, press a key within 10 seconds, then choose *Enroll MOK*, *Continue*, *Yes*, and type that password
   ([Fedora's guide](https://docs.fedoraproject.org/en-US/quick-docs/mok-enrollment/)).
4. Turn Secure Boot on in the firmware.

Run `shim-enrol` again if you missed the 10 seconds, or to see whether the machine is approved. If you forgot the password, first run
`run0 mokutil --revoke-import`, which drops every waiting approval.

On arm64, shim is signed only by Microsoft's 2023 certificate, so check that `mokutil --db` lists `UEFI CA 2023` before step 4. The tests
boot amd64 only.

Turned on before step 3, the machine does not boot until it is off again. The certificate is Fedora's `fedora-signer-20250530`, SHA-256
`3aa150b943bb3311fdae126376a1592ea98e8922e0f98fe539a30f418a90ce6e`.

It covers shim, systemd-boot, the kernel and its modules, but not the initramfs or the kernel's arguments. Modules from elsewhere, such as NVIDIA's,
need a key of your own.

## Sysexts

A sysext adds programs to `/usr` without a new image. [extendah.toml](extendah.toml) says which there are and what each one is
made of, and [extendah](https://github.com/defrostediceman/extendah) builds, tests, signs and publishes them. [nvidia](#nvidia)
has a folder and an extendah.toml of its own, as it fits one kernel and is built with the image that has it.

| Sysext | What it is for |
|---|---|
| [`workstation`](#workstation-1) | Files, Disks, Ghostty, Firefox Beta and GNOME extensions, for the workstation image alone |
| [`nvidia`](#nvidia) | NVIDIA's driver, for one kernel of the image |
| [`homebrew`](#homebrew) | Homebrew: command line tools that Fedora lacks |
| [`cockpit`](#cockpit) | looking after a machine from a browser, with pages for virtual machines and the firewall, and QEMU |
| `crampon` | [containers from OCI images](https://github.com/defrostediceman/crampon), with systemd-nspawn |
| `spawnah` | [virtual machines and containers](https://github.com/defrostediceman/spawnah). For machines it needs the `cockpit` sysext too, which has QEMU: `spawnah check` says what is missing |
| [`network`](#network-firmware-bench--hardware) | a router, a WireGuard tunnel, a Wi-Fi client or access point |
| [`firmware`](#network-firmware-bench--hardware) | a machine on real hardware: the server image has no firmware |
| [`hardware`](#network-firmware-bench--hardware) | a machine on real hardware: its network cards, PCI devices, board and interrupts |
| [`bench`](#network-firmware-bench--hardware) | a hardware bench: phones and boards over USB, SD cards through a USB-SD-Mux |

A machine names the ones it wants in its [stowah](https://github.com/defrostediceman/stowah) configuration, and stowah keeps
them up to date:

```toml
[sysext.network]
image = "ghcr.io/defrostediceman/novatron/fedora/sysext/network:45-x86-64"
key = "/usr/share/pki/sigstore/novatron.pub"
```

**The tag.** `tag` at the top of extendah.toml says where they are published. Machines read `45`, as `45-x86-64` or `45-arm64`.
Under any other tag, such as `next`, they are built and published in the same way, but no machine takes them unless its
configuration names that tag. That is how to try a big change on one machine first. For now it is `next`: crampon and spawnah
have no `45` yet, and the other sysexts on machines stay as they are.

### Add one

If Fedora has it as a package, two lines in extendah.toml and a test are enough:

```toml
[sysext.scan]
packages = ["nmap"]
```

The test is `extensions/scan/test`, a bash script that runs where the sysext is merged, and fails if any command in it does. Here
`nmap --version` would do. `just lint` refuses a sysext that has none.

Only what the packages add to `/usr` goes in. The build lists what it leaves out, such as files in `/etc`: if the program needs
one, a machine gives it in its confext. Files of your own, or a `Containerfile`, go in the same folder as the test.
[extendah's README](https://github.com/defrostediceman/extendah) explains every setting and file.

### Build and test one by hand

You need `podman` and `just`. These are the commands that CI runs:

```sh
just ext build network      # leaves it in output/network-x86-64
just ext test network       # merges it in a container of the published image, and runs its test. It asks for your password
just ext show network       # lists what is in it
just ext each build test    # builds and tests all of them, but nvidia
```

`just ext` fetches extendah at the commit that [sysexts.yaml](.github/workflows/sysexts.yaml) names, so both are always the same
version. For a newer one, change the commit there, in both places. The test's note about signing is expected: CI signs them when it
publishes.

`cockpit`, `homebrew` and `workstation` can also be booted in a virtual machine, which shows whether SELinux and the services
agree. That needs KVM, QEMU and OVMF:

```sh
just ext build cockpit
just boot cockpit                                 # on the published image
just build                                        # or on one built here, to try a change to it
just image=localhost/fedora-bootc boot cockpit
```

For workstation, the last two are `just build && just build-workstation` and
`just workstation=localhost/fedora-bootc-workstation boot workstation`.

### How a change reaches the machines

A pull request that touches extendah.toml or `extensions/` starts the workflow
[Sysexts](.github/workflows/sysexts.yaml). It builds and tests every sysext on both architectures, and boots those three on
x86-64. On `main` it then signs and publishes them. It also runs every night, for Fedora's updates. One that comes out the same
isn't published again, so machines download only what changed. If one fails, none is published until it is fixed.

- **Look at its checks before you merge.** GitHub doesn't wait for them. The two that `main` requires, `lint` and `ci`, belong to the
  images, and the sysexts' can't be required, as most pull requests don't start them.
- A change to the images or the justfile doesn't start it. To try one with the sysexts, boot them on an image built here, as above.

### A new release of crampon, spawnah or cockpit-machined

extendah.toml has the version of each, with its project in a comment behind it:

```toml
version = "0.19.22" # defrostediceman/spawnah
```

Renovate looks for releases every few hours. It opens a pull request with the new version, and merges it itself once every check
is green, the sysexts' too. If one is red, the pull request stays open and is assigned to you, and the machines keep what they have. You
can also change the version yourself. The build only takes RPMs of that version, signed with
[our key](extensions/RPM-GPG-KEY-defrostediceman).

### Hold a version, or go back

- **To hold one of the three:** delete the comment behind its version. Renovate no longer sees it.
- **To go back on one machine, at once:** `run0 stowah rollback sysext.NAME`. It keeps the previous version until a newer one
  is published.
- **To go back on every machine:** put the older version in extendah.toml, delete its comment, and merge. For a Fedora
  package, name its version: `"dnsmasq-2.93-2.fc45"`. `dnf list --showduplicates dnsmasq` shows which there are.

### When the published image is behind

Sysexts are built on the published images. If a build stops with `they replace packages the OS has`, a package needs something
newer than the image holds. Each new Cockpit does this, about every two weeks: it needs `cockpit-ws-selinux` of its own version,
and that is in the image. Nothing is broken, as machines keep what they have. But no sysext is published until the image has caught
up, and new releases of the three projects wait too.

1. Make a new image: run the workflow Build on `main` by hand. It also runs every Friday.
2. Once Build has published the image, run Sysexts on `main` by hand, or wait for the night.
3. If a pull request is waiting, run its failed checks again.

### nvidia

NVIDIA's driver. A driver fits one kernel only, so each kernel of the image has a sysext of its own, and its tag is the kernel, as
`uname -r` prints it. It is for x86-64 only. A machine names it like this, and stowah puts its kernel in place of `{kernel}`:

```toml
[sysext.nvidia]
image = "ghcr.io/defrostediceman/novatron/fedora/sysext/nvidia:{kernel}"
key = "/usr/share/pki/sigstore/novatron.pub"
kernel = true
```

| What is in it | Version |
|---|---|
| [nvdriver](https://github.com/nvdriver/nvdriver), the default driver | 0.4.0 |
| NVIDIA's open kernel modules, the fallback | 620.85.02 |
| NVIDIA's userspace and GSP firmware, as its `.run` installs them, but for `libnvidia-gtk2` and `libnvidia-pkcs11`, which need libraries that Fedora hasn't got | 620.85.02 |
| Ada boot firmware, from the kernel object of NVIDIA's open modules (MIT or GPL-2.0) | 580.178.04 |

#### On a machine

- **Secure Boot.** Its modules are signed with novatron's MOK, whose certificate is [nvidia/mok.crt](nvidia/mok.crt). A machine
  that boots a [sealed image](#sealed-images) with Secure Boot has it enrolled already. On any other, run these once, reboot, and
  approve it in MokManager, which starts first:

  ```sh
  openssl x509 -in mok.crt -outform DER -out mok.der
  run0 mokutil --import mok.der
  ```

- **Kernel updates.** A machine can hold the sysexts of several kernels, and systemd merges only the one for the kernel that runs.
  **Nothing fetches the next one before the reboot, unless the machine is told to:** `run0 stowah fetch --kernel KERNEL`. Without
  that, the first boot into a new kernel has no NVIDIA driver, and nouveau may take the card. stowah fetches the sysext during that
  boot, and the driver loads at the next one.
- **Which driver.** nvdriver is the default. For NVIDIA's open modules, link `/etc/modprobe.d/nvidia-driver.conf` to
  `/usr/share/nvidia-sysext/nvidia-open.conf`, and reboot.
- **As it boots,** udev loads the driver when it finds an NVIDIA display controller. `nvidia-driver-wait` holds the display
  manager until then, `nvdriver-devnodes` gives nvdriver's devices NVIDIA's names, and `nvidia-cdi` writes `/etc/cdi/nvidia.yaml`
  for containers if the machine has `nvidia-ctk` (for nvdriver it also needs Python with PyYAML).
- **Suspend and hibernate** keep video memory. Don't set `NVreg_TemporaryFilePath`: `systemd-sleep` opens that file, and SELinux
  denies it (`nvidia_suspend returned 0x59`). For s2idle with the GPU powered off, where the firmware supports it, a machine can
  add `NVreg_EnableS0ixPowerManagement=1`.
- **OpenCL** reads `/etc/OpenCL/vendors/nvidia.icd`, which a sysext can't hold: a machine adds it, with the line
  `libnvidia-opencl.so.1`.
- **Modules of your own** in an image built on this one can't be found while it is merged: its `modules.dep` lists the image's
  modules and the driver's.

#### Build and test it by hand

It is built with the same commands as the others, in the folder [nvidia](nvidia):

```sh
cd nvidia
just ext build nvidia   # for the kernel of the published image. It compiles two drivers: allow 25 GB of free disk
just ext test nvidia
just boot nvidia        # boots the published workstation with it in a virtual machine
```

With no key, it signs the modules with a test key, made for that build. Secure Boot refuses those, so don't use it on a machine.

For the kernel of an image you built with `just build && just build-workstation`, use these instead. They run as root, whose podman
has that image, so run `sudo rm -r nvidia/output` before you go back to the others:

```sh
just nvidia build
just nvidia test
just workstation=localhost/fedora-bootc-workstation boot nvidia
```

These show that it merges, on its kernel alone, and that the right modules would be loaded. They have no NVIDIA card, so only a
machine with one shows whether the driver works.

#### How it is published

The workflow [Build](.github/workflows/build.yaml) makes it for the kernel of the image it has just built, but only if there is
something new. What is published carries a version, which `just nvidia-version` prints: a hash of the last commit's files that it is
made of, and of the certificates and the key that machines trust it by. If the registry has this version for this kernel, the
workflow only boots it with the new workstation image, and runs its `test` there. So a new kernel builds it, or a change to any of
those files. A change to its `test` doesn't, nor does a newer extendah.

On `main` it is published before the images, so that no machine updates to a kernel that has no driver yet. The keys stay away
from what is downloaded and compiled:

- **The key for the modules** is `MOK_PRIVATE_KEY`, in the environment `publish`. The job that builds the images has it, as it signs
  those with it too. Of the driver's build, only the last step of the [Containerfile](nvidia/extensions/nvidia/Containerfile) sees it.
  That one has nothing but Fedora's tools and no network, and takes only plain files from the steps before it.
- **On `main`, nothing in the sysext runs on the runner,** only in the virtual machine it is booted in. `just nvidia test` does run it there, as
  root, so only pull requests do that.
- **The keys for the image and the registry** are only in the job that publishes, which runs nothing of what was built.
- **A pull request has no keys.** It signs the modules with a test key, and puts the file `/usr/share/nvidia-sysext/TEST-KEY` in
  the image. The publishing job stops if it finds that file.

You shouldn't need to publish it by hand. If you do, use `just nvidia publish`, from a clean checkout: it refuses a test key's modules
too.

#### Change it

- **A new driver:** the versions and their checksums are at the top of the Containerfile. nvdriver's release notes say which
  version of NVIDIA's files it is made for. That one is also in
  [nvdriver.conf](nvidia/extensions/nvidia/usr/share/nvidia-sysext/nvdriver.conf), where `test` checks it, and in the table above.
- **A new MOK:** first enrol its certificate on every machine, beside the old one, [as above](#on-a-machine). A machine with Secure Boot that
  hasn't got it refuses the next image, and the driver. Then change the secret `MOK_PRIVATE_KEY`, and merge the certificate as
  `nvidia/mok.crt`. The workflow stops on `main` if the two don't belong together.
- **To go back on one machine:** `run0 stowah rollback sysext.nvidia`, and reboot. It is for the running kernel alone: the next kernel's sysext
  has the newest driver again. If the driver came with a new kernel, there is no earlier one to go back to, so go back to the old kernel, which still
  has its own: `run0 bootc rollback`, and reboot.
- **To go back on every machine:** revert the change in `nvidia/`. The older driver is then built and published again.

### workstation

The applications the [workstation](#workstation) leaves out, as a sysext for it alone.

| What | From | Key |
|---|---|---|
| Files (Nautilus) | Fedora | Fedora's |
| Disks (`gnome-disk-utility`) | Fedora | Fedora's; not a Flatpak, as it needs the disks themselves |
| [Ghostty](https://ghostty.org) | the [scottames/ghostty](https://copr.fedorainfracloud.org/coprs/scottames/ghostty/) COPR | `2DEF B319 CCC3 F393 B6DA EAB2 97C8 3CA0 FEB5 DAFB` |
| Firefox Beta | [Mozilla's RPM repository](https://packages.mozilla.org/rpm/firefox) | `14F2 6682 D091 6CDD 81E3 7B6D 61B7 B526 D98F 0353` |
| GNOME Extensions & the extensions AppIndicator, Background Logo, Blur my Shell, Caffeine, Dash to Dock, Just Perfection & Launch new instance, installed but not turned on | Fedora | Fedora's |

- The two keys are checked against the SHA-256 pinned in [its Containerfile](extensions/workstation/Containerfile),
  & each repository gives only its own package. A key that changes fails the build until the pin is
  bumped.
- It holds what the packages add to the workstation, & no package of the workstation's may change. It carries
  `ID=novatron-workstation` & `VERSION_ID=45`, no `SYSEXT_LEVEL`: it merges on the workstation only, whose `os-release`
  has `ID_LIKE=novatron-workstation`, whatever its kernel, & outlives kernel updates. The plain base refuses it.
- Its GSettings schemas are compiled in `/usr/share/workstation-sysext/glib-2.0/schemas`, which sessions get as
  `GSETTINGS_SCHEMA_DIR` from `environment.d`, as a sysext cannot rebuild the base's. It carries the hicolor icon cache
  with its icons in it.
- LocalSearch's autostart file, in `/etc`, is left out: Files starts it over D-Bus.

### homebrew

[Homebrew](https://brew.sh) for the base & the workstation. It holds Homebrew, at the commit pinned in
[its Containerfile](extensions/homebrew/Containerfile), with git & tar, which Homebrew needs & the base lacks. Formulae
come from [stowah](https://github.com/defrostediceman/stowah), not from the sysext.

- `homebrew-setup.service` clones Homebrew into `/home/linuxbrew/.linuxbrew` the first time the sysext merges, & never
  again: `brew update` keeps it current from then on, from GitHub. A merge or refresh at runtime restarts it
  (`EXTENSION_RESTART_UNITS`) & returns once it is done, so no reboot is needed: it makes its user & folders itself.
  stowah's brew items run after it as long as the `sysext.homebrew` item comes before them.
- The prefix belongs to `linuxbrew`, a system user from `sysusers.d`, with its directories from `tmpfiles.d`.
  Homebrew lets only one user write its prefix: it runs with `umask go-w`, & git refuses a repository another user
  owns. So stowah installs as `linuxbrew`, & everyone else uses what it installs.
- `/usr/bin/brew` comes ahead of the prefix on `PATH`: what only reads runs as the caller, & what changes the prefix runs as
  `linuxbrew`, through `run0` for anyone but root, so `brew install` works for every admin.
- Login shells find Homebrew's tools after the system's, from `/usr/lib/profile.d/homebrew.sh`, which the base's
  `/etc/profile.d/usr-lib-profile.sh` reads, as Fedora's `/etc/profile` reads no folder in `/usr`. Being last, none stands in for a
  system command. Root's login shell does too, which `run0 --via-shell` gives. A plain `run0 TOOL` does not.
- At boot, `stowah.service` runs after `homebrew-setup.service`.

```toml
# before the brew items, so the first sync has Homebrew
[sysext.homebrew]
image = "ghcr.io/defrostediceman/novatron/fedora/sysext/homebrew:45-x86-64"
key = "/usr/share/pki/sigstore/novatron.pub"

[brew.tools]
file = "/etc/Brewfile"
user = "linuxbrew"
```

### cockpit

[Cockpit](https://cockpit-project.org) for the base & the workstation, with two pages of
[cockpit-machined](https://github.com/defrostediceman/cockpit-machined): `cockpit-machined` (machines, containers, networkd,
extensions & units) & `cockpit-nftables` (firewall).

- [extendah.toml](extendah.toml) has the version of cockpit-machined & the Fedora packages: Cockpit's own, then what the two
  pages need. QEMU is for vmspawn, `swtpm-tools` gives a guest a virtual TPM (`swtpm` is in the base image, as its SELinux
  module needs it) & `virtiofsd` a shared folder. Nothing checks what the release's RPMs ask for, so if a new one needs
  another package, add it there.
- `cockpit.socket` is enabled from `/usr`, so Cockpit listens on 9090 from the first boot with it, or after
  `systemctl start cockpit.socket` once a refresh merged it. The firewall still drops 9090: a machine opens it in its confext.
- Cockpit's PAM service is in `/usr/lib/pam.d`, & refuses root from `/usr/share/cockpit-sysext/disallowed-users`, as
  Cockpit's own scriptlet would from `/etc`. `/etc/cockpit/disallowed-users` still refuses more. It is
  [a copy](extensions/cockpit/usr/lib/pam.d/cockpit) of the package's with one line added, so if Fedora changes its own, change
  this one too.
- Cockpit runs confined: its SELinux module (`cockpit-ws-selinux`) is in the base image, as a sysext cannot load
  policy, & each session moves into its user's SELinux context.
  `cockpit-selinux` is left out too: it needs setroubleshoot & auditd, with their configuration in `/etc`, which the
  base does not run. NetworkManager's page is left out: the base uses networkd, which the machined page manages.
- `cockpit-nftables` keeps its rules in a table of its own, `inet cockpit_nftables`, & novatron's firewall in
  `inet novatron`: neither flushes the ruleset or touches the other's table. A packet is dropped if either table drops it,
  so a rule on the Firewall page cannot let in what novatron's table drops, only keep out more. Ports are opened in
  `/etc/novatron/firewall.d`.
- `qemu-bridge-helper` isn't setuid, as no extension may hold such a program.
- To reach Cockpit from the network, a machine's confext has `/etc/novatron/firewall.d/cockpit.nft`:

  ```nft
  add rule inet novatron machine tcp dport 9090 accept
  ```

### network, firmware, bench & hardware

Fedora packages alone, listed in [extendah.toml](extendah.toml).

- Their units are not enabled: a machine enables what it uses in its confext, with its configuration.
  irqbalance is the exception: it needs none, & starts at boot, or with `systemctl start irqbalance` after a runtime
  merge. A machine that doesn't want it masks it in its confext.
- dnsmasq makes its user & lease folder as it starts, so it runs after a merge at runtime too. hostapd's sysconfig file is
  optional, so `/etc/hostapd/hostapd.conf` from a confext is enough.
- bench's udev rules give a seat's user the devices; a machine driving them over SSH or from a service adds a group in its
  confext. A mux plugged in before a runtime merge needs replugging, or `udevadm trigger`.
- Firmware in a sysext reaches the kernel once it merges, which is in the initramfs on a sealed image, so a driver that
  loads before then finds none.

## Signatures

Images are signed with [cosign.pub](cosign.pub), & a novatron machine takes no others from here. For another machine to do the
same, copy the key there as `/etc/pki/novatron.pub` & put this in `/etc/containers/policy.json`, under `transports`, `docker`:

```json
"ghcr.io/defrostediceman/novatron/fedora/server": [
  {"type": "sigstoreSigned", "keyPath": "/etc/pki/novatron.pub", "signedIdentity": {"type": "matchRepository"}}
]
```

and this in `/etc/containers/registries.d/novatron.yaml`:

```yaml
docker:
  ghcr.io/defrostediceman/novatron/fedora/server:
    use-sigstore-attachments: true
```

## Development

`just build`, then `just test`, which installs the image to a disk, with a certificate made for the test trusted, boots it in a VM and checks it over SSH, with signed, unsigned & wrongly signed extensions. The test needs
sudo, KVM, QEMU and OVMF. Pull requests build both architectures and boot the amd64 one.

`just seal-uki NAME` seals the built image NAME, `fedora` or `workstation`, with a UKI signed by `MOK_PRIVATE_KEY`,
or else a test key, & `just test-uki NAME output/uki/mok.der` installs it, boots it with Secure Boot &
that certificate as a MOK, & checks that shim & systemd-boot started the UKI, with its composefs digest, following its `45`.

`just build-workstation` builds the workstation on the built image. `just workstation-check` checks that it has the
base's kernel, modules, `os-release` & extension policy, & that its initramfs holds all the base's does. `just
test-workstation [RAW CERT TEST]...` boots it in a VM and checks GDM, NetworkManager, resolved, Flathub, preinstall, fwupd & the GNOME defaults, and that each
sysext RAW is refused until its CERT is trusted, then merges & passes its TEST: `just boot nvidia` & `just boot workstation` give it theirs.

[Sysexts](#sysexts) says how to build, test & boot those. `just boot` merges homebrew & cockpit at runtime, then boots again with
them merged in the initramfs: `brew update` & a formula stowah installs, & Cockpit answering on 9090, with a user let in, root
not, & the firewall shut until a rule in `/etc/novatron/firewall.d` opens it.

A pull request must pass `lint` & `ci`, which says that everything the change needed has passed. The sysexts have
[checks of their own](#how-a-change-reaches-the-machines).

## License

Apache-2.0, for the files in this repository. The packages in the images, and NVIDIA's files, have their own licenses.
