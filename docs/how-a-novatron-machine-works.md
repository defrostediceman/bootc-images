# How a novatron machine works

An end-to-end walk through a novatron machine, for someone setting one up: what is on the disk, how it boots, what it
trusts, how it is installed & how it stays current. The other pages, [listed in the README](../README.md), have the detail of
each piece; this puts them in order.

## 1. The layers

A machine is built from four layers, each signed, each with its own place:

```mermaid
flowchart TB
    subgraph boot["ESP (boot partition)"]
        shim["shim (Microsoft-signed)"] --> sdboot["systemd-boot (MOK-signed)"]
        sdboot --> uki["UKI: kernel + initramfs + cmdline with composefs digest (MOK-signed, PCR 11 policy)"]
        addons["loader/addons: signed add-ons a machine turns on"] -.-> uki
    end
    subgraph usr["/usr (read-only)"]
        image["image: novatron server or workstation, composefs"]
        sysext["signed sysexts: nvidia, workstation apps, homebrew"]
    end
    subgraph etc["/etc"]
        base_etc["image defaults"]
        confext["one signed confext per machine"]
        mutable["writable layer: /var/lib/extensions.mutable/etc"]
    end
    subgraph var["/var (the machine's own state)"]
        stowah["stowah: Flatpaks, brew formulae, containers, & the extensions themselves"]
    end
    uki --> image
    image --> sysext
    sysext --> confext
    confext --> stowah
```

- **The image** (`ghcr.io/defrostediceman/novatron/fedora/server:45` or `.../workstation:45`) is all of `/usr`, plus
  the defaults in `/etc`. It is generic: no users, passwords, SSH keys, hostname or registry login. It runs on a
  composefs root, & the UKI's command line carries the image's composefs digest, so every file in `/usr` is what was
  signed.
- **Sysexts** add to `/usr` without a new image: the NVIDIA driver (one per kernel), the workstation's applications,
  Cockpit, Homebrew, tools & firmware for real hardware, & others, [listed here](sysexts.md). They are
  dm-verity disk images, signed, kept in `/var/lib/extensions`.
- **One confext per machine** is that machine's `/etc`: its hostname, users, firewall openings, add-ons, network files,
  `stowah/config.toml`. It lives in a private repository, is signed the same way & kept in `/var/lib/confexts`. `/etc` stays
  writable while it is merged (`Mutable=yes`); what is written there goes to `/var/lib/extensions.mutable/etc`.
- **stowah** (`/usr/bin/stowah`, pinned & checksummed in `fedora/Containerfile`) fetches the extensions, Flatpaks,
  Homebrew formulae & Podman containers that a machine's `/etc/stowah/config.toml` lists. It does nothing until that file
  exists.

The rule for where a setting goes: a **secure default belongs in the image**, in `/usr` (`/usr/lib/sysctl.d`,
`/usr/lib/modprobe.d`, `/usr/share/novatron/firewall-defaults.nft`, `/usr/lib/bootc/kargs.d`...). A **machine's exception
belongs in its confext**, in `/etc`, which systemd reads after `/usr` & so has the last word. Nothing is hand-placed
in `/etc`: a machine with its confext removed is back to the image's defaults.

## 2. The boot chain

1. **Firmware** with Secure Boot starts **shim**, Fedora's, signed by Microsoft (the 2011 CA on amd64, the 2023 CA on
   arm64).
2. **shim** starts **systemd-boot**, signed with novatron's MOK. bootc installs systemd-boot alone, so
   `shim-update.service` (`/usr/libexec/shim-update`) puts shim in front of it & keeps both current at every boot. After
   a rollback it keeps the newer pair, as the firmware may refuse older ones.
3. **systemd-boot** starts the one **UKI** in `/boot/EFI/Linux`, signed with the MOK. The UKI holds the kernel, the
   initramfs & a fixed command line: `rw`, the composefs digest & the arguments of
   `/usr/lib/bootc/kargs.d`. The root partition is found by its GPT type, not by a `root=` UUID.
4. **UKI add-ons** in `loader/addons` on the ESP add arguments, or CPU microcode. systemd-stub takes an add-on only if the MOK signed it,
   so the command line is always one novatron signed. [signing.md](signing.md#sealed-images) lists them. A machine names the
   ones it wants in `/etc/novatron/uki-addons`, & `novatron-uki-addons.service` copies them to the ESP for the next boot.
5. **The initramfs merges the extensions.** bootc sets up the real `/usr`, `/etc` & `/var`, then `systemd-sysext` &
   `systemd-confext` merge the signed images in `/var/lib/extensions` & `/var/lib/confexts`, before the root's systemd
   starts. So a confext's users, units & hostname count from the first moment, & the NVIDIA sysext's `modprobe.d` is in
   place before udev loads drivers. The confext merge waits for `/var/lib/extensions.mutable/etc` to exist (SELinux is
   not loaded yet to label one). If a merge fails, the machine boots with its plain `/etc`, so keep a way in that does
   not depend on the confext.
6. **Measured boot.** The UKI measures itself into PCR 11 & carries a signature of the PCR 11 values it will reach,
   made with novatron's `PCR_PRIVATE_KEY`; the public half is `/usr/lib/systemd/tpm2-pcr-public-key.pem`. A secret
   sealed with `systemd-creds encrypt --with-key=tpm2-with-public-key --tpm2-pcrs=7` is then bound to the Secure Boot state (PCR 7)
   & to *any* UKI that key signed (PCR 11). It keeps unlocking across image updates, & not under anything else, such as a
   Fedora-signed kernel someone boots with their own initramfs. Today that seals the registry login
   (`stowah.registry`); the same policy is what disk encryption with `systemd-cryptenroll` would use, which novatron
   does not set up yet.

## 3. Trust

Four separate checks:

| What | Checked by | Trusts |
|---|---|---|
| shim, systemd-boot, UKI, add-ons | firmware & shim | Microsoft's CA, then the novatron MOK, enrolled once with `mokutil --import` |
| NVIDIA kernel modules | the kernel, at load | the same MOK (module signing key), whose certificate is [nvidia/mok.crt](../nvidia/mok.crt) |
| sysexts & confexts | `systemd-sysext`/`systemd-confext`, at merge | certificates in `/usr/lib/verity.d`, & the kernel's keyrings |
| container images & OCI artifacts | Podman, skopeo, bootc, stowah | sigstore keys |

- **MOK.** Enrol [its certificate](install.md) once per machine.
  Unsealed local builds use Fedora's signed systemd-boot instead & `run0 shim-enrol`.
- **Extensions.** The image policy (`/usr/lib/systemd/{sysext,confext}.conf.d/60-signed.conf`) merges only disk images
  whose dm-verity root hash is signed: `root=signed+absent:usr=signed+absent` for sysexts, `root=signed+absent` for
  confexts. The extension certificate is `/usr/lib/verity.d/novatron-ext.crt`; the build copies it & the policy into
  the initramfs, & refuses to build with no certificate at all. The kernel is asked first, so anything signed by an
  enrolled MOK merges too. One refused image fails the whole boot-time merge of its kind, so a refused image must never
  reach those folders.
- **Image signatures.** Published images & sysexts are signed with sigstore, key [cosign.pub](../cosign.pub). The
  image ships `/usr/share/containers/policy.json` requiring novatron's signature for
  `ghcr.io/defrostediceman/novatron`, with the key at `/usr/share/pki/sigstore/novatron.pub` & a `registries.d` entry, so
  every machine checks its updates & sysexts from its first boot. An `/etc/containers/policy.json` would replace that
  file whole, so a machine that needs one must keep the novatron rule.
- **stowah's own checks.** Every confext & sysext item needs a `key`; stowah verifies the sigstore signature, then mounts
  the image under the machine's image policy with only `/usr/lib/verity.d` (what the next boot will see), checks SELinux
  labels, merges it from `/run` & runs the item's `check`. Only then is it kept; a failure goes back to the previous
  version at once, & a crash before that comes back up on it. The `key` file must exist on the machine: novatron's,
  `/usr/share/pki/sigstore/novatron.pub`, is in the image.

## 4. Day 0: installing a machine

The image is its own installer: `novatron-provision`, in every image, wraps `bootc install to-disk --composefs-backend`
& adds the machine's details.

- **Two modes.** `novatron-provision disk OUT.raw` builds a raw disk image to `dd` onto a disk or boot in a VM.
  `novatron-provision install /dev/DISK ... -- --wipe` installs straight onto the machine's own disk, from a live USB.
  Both run in a privileged Podman container of the image itself: [Install a machine](install.md) has the command.
- **A machine file.** `--machine machine.toml` describes the machine in one TOML file kept beside its confext:
  `hostname`, `size`, `confext`, `var_tree`, `[user]` (`name`, `uid`, `groups`, `password_hash_file`,
  `ssh_key_files`...), `[[file]]` entries, `[seal]` & `[bootc] args`. Command-line options override it.
- **What it writes.** Nothing is created at install time; it writes the drop-ins systemd reads at first boot, labelled
  for SELinux: `/etc/hostname`, `sysusers.d` & `credstore/passwd.hashed-password.<user>` for the user (a hash only, no
  trailing newline), `tmpfiles.d` for the home, `authorized_keys` & each `--file`.
- **The confext.** `--confext FILE.raw` puts the signed confext in `/var/lib/confexts` & creates
  `/var/lib/extensions.mutable/etc` labelled `etc_t`, so it merges in the initramfs of the very first boot.
  `--var-tree DIR` copies a folder into `/var`, such as stowah's records from a previous install.
- **Secrets.** `--seal NAME=FILE` (install mode only) seals a file with the machine's TPM into
  `/etc/credstore.encrypted`, such as `stowah.registry`. It is sealed without PCRs, as the live system's differ from
  the install's: seal it again on the machine afterwards, with `--with-key=tpm2-with-public-key --tpm2-pcrs=7`.
- **Shim.** It also runs `shim-update` against the new ESP, so the disk boots with Secure Boot on.

**The first boot:**

- the initramfs merges the confext & sysexts; `systemd-sysusers` makes the users with their password credentials;
  tmpfiles makes homes, keys & files;
- `novatron-firewall.service` loads the nftables ruleset before the network comes up: the image's defaults, then the
  machine's rules, so a mistake in those leaves the defaults in force, & a failed unit;
- `novatron-growroot.service` grows the root partition & its file system (ext4 or XFS) to the end of the disk, if it is
  the last partition, so a small image can go on a big disk;
- `shim-update`, `novatron-uki-addons` & `registry-login` run; `stowah.service` syncs what `/etc/stowah/config.toml` lists;
- on the workstation, `novatron-authselect.service` enables the authselect features (fingerprint, `pam-u2f`) that bootc
  would otherwise never bring to an installed machine, `novatron-dconf.service` compiles the dconf databases after the
  confext, & `novatron-flatpak-preinstall.service` installs the Flatpaks named in `preinstall.d`.

## 5. Day 2: keeping it current

- **The OS.** Machines follow the `45` tag. `bootc-fetch-apply-updates.timer` is made to work on composefs (the stock
  unit is always skipped there) but is **not enabled**: as shipped it would update & reboot an hour after boot & every
  eight hours. A machine enables it from its confext with its own schedule, or runs
  `run0 bootc upgrade` by hand. Each update brings a new signed UKI.
- **An update that does not start** gets three tries, then the machine goes back by itself: [what you see & do](images.md#an-update-that-does-not-start).
  `novatron-boot-count` gives the tries as bootc finishes the update at shutdown. Its drop-in,
  `bootc-finalize-staged.service.d/10-boot-count.conf`, starts it all: without it no update is counted. `novatron-boot-retry.service` restarts
  instead of stopping at the emergency prompt. `novatron-boot-check`, run by `systemd-bless-boot.service`, keeps a good
  update. `novatron-fallback.service` tells bootc, after going back, which image is the default again.
- **Rollback.** `bootc rollback` boots the previous image. Every image also has its day as a tag, such as `45-20261225`, [to go
  back further](../README.md#go-back-to-an-older-image). `shim-update` keeps the newer shim & systemd-boot after a
  rollback. Secrets sealed to the PCR 11 policy still open, as both UKIs were signed with the same key.
- **Extensions & apps.** `stowah.timer` runs `stowah sync` daily, & `stowah.service` at boot. `stowah status` shows each
  item, `stowah rollback confext.NAME` goes back a version. Before rebooting into a new kernel,
  `stowah fetch --kernel K` puts that kernel's NVIDIA sysext in place. A confext item's `check` can reload what it
  changed, such as `systemctl reload-or-restart novatron-firewall` or `systemctl reload novatron-uki-addons`, so most confext
  changes need no reboot.
- **The images themselves.** `.github/workflows/build.yaml` builds both images on amd64 & arm64, boots the amd64 ones
  in QEMU with Secure Boot (`just test`, `just test-uki`, `just test-workstation`), seals them (`just seal-uki`) & on
  `main` publishes the nvidia sysext of their kernel first, if it isn't there yet, then the sealed images (`just publish`: signed with sigstore at a
  staging tag, then moved to `45` & named by its day). It runs weekly & on every push to `main`, but for one that only changes the other
  sysexts. Each build takes the Fedora 45 base of that day.
- **The other sysexts.** `.github/workflows/sysexts.yaml` builds what [extendah.toml](../extendah.toml) lists on the
  published images, tests it, boots Cockpit, Homebrew & the workstation's in QEMU, & on `main` signs & publishes what came
  out different. It runs when they change & every night. So a new image doesn't wait for them, nor they for it. [Sysexts](sysexts.md)
  has how to add one, hold one or go back, & what to do when the published image is too old for one.
- **Audit.** `run0 novatron-audit` says `ok`, `WARN` or `FAIL` for each thing it checks, & changes nothing.
  [images.md](images.md#server) has the list.

## 6. Hardening, & where to override it

| What | In the image | A machine overrides it with |
|---|---|---|
| Firewall | `novatron-firewall.service`, `/usr/share/novatron/firewall-defaults.nft`: inbound policy drop; replies, loopback, ICMP & IGMP, DHCP, SSH & container/VM links allowed; forward & outbound left alone | `/etc/novatron/firewall.d/*.nft`, such as `add rule inet novatron machine tcp dport 8123 accept`, or `drop` to shut one, SSH's too (an image adds to `/usr/share/novatron/firewall.d`, as the workstation does for mDNS) |
| sysctls | `/usr/lib/sysctl.d/60-novatron-hardening.conf`: pointers & `dmesg` hidden, no unprivileged BPF or perf, no SysRq or kexec, ptrace scope 1, FIFO/file protections, no redirects or source routing | a later file in `/etc/sysctl.d`, such as a router's redirects |
| Kernel arguments | `/usr/lib/bootc/kargs.d/10-hardening.toml`, sealed in the UKI: `init_on_alloc=1`, `slab_nomerge`, `randomize_kstack_offset=on`, `vsyscall=none`, `page_alloc.shuffle=1`; & in `20-restart.toml` `panic=30`, `systemd.crash_action=reboot` | cannot be removed; more come from signed add-ons named in `/etc/novatron/uki-addons`, & a new argument is a new line in `fedora/uki-addons.conf` |
| Modules | `/usr/lib/modprobe.d/60-novatron-blacklist.conf`: rare protocols, FireWire, rare filesystems, test drivers | `/etc/modprobe.d/60-novatron-blacklist.conf` (replaces it) or an earlier-named file with `install MOD /sbin/modprobe --ignore-install MOD` |
| SSH | `/etc/ssh/sshd_config.d/00-hardening.conf`: keys only, root by key only, 4 tries, no X11 or agent forwarding | a drop-in in the confext named before `00-hardening.conf` (sshd takes the first value it reads) |
| Core dumps | `/usr/lib/systemd/coredump.conf.d/60-novatron.conf`: none kept | `/etc/systemd/coredump.conf.d/` |
| Privilege | `run0` for `wheel`, with a password; no sudo | a polkit rule in the confext |
| Extensions | only signed ones merge (`60-signed.conf`) | not overridable from a confext by design |

## 7. Adding a machine

1. Write its confext in the private repository: network files, `/etc/novatron/firewall.d/*.nft` for each port it serves,
   `/etc/novatron/uki-addons` if any, `/etc/stowah/config.toml`, & a schedule for the bootc timer if it should update itself.
   Build, sign & publish it there.
2. [Install it](install.md) with `--confext NAME.raw`, & `--seal stowah.registry=FILE` for the login to private packages.
3. On it, seal that login again [to the machine's boot](signing.md#sealed-images), & check `stowah status` & `run0 novatron-audit`: a `WARN` for a missing
   TPM or Secure Boot is expected only in a VM.
