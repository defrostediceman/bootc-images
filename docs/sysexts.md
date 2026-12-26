# Sysexts

A sysext adds programs to `/usr` without a new image. [extendah.toml](../extendah.toml) says which there are and what each one is
made of, and [extendah](https://github.com/defrostediceman/extendah) builds, tests, signs and publishes them. [nvidia](#nvidia)
has a folder and an extendah.toml of its own, as it fits one kernel and is built with the image that has it.

| Sysext | What it is for |
|---|---|
| [`workstation`](#workstation) | Files, Disks, Ghostty, Firefox Beta and GNOME extensions, for the workstation image alone |
| [`nvidia`](#nvidia) | NVIDIA's driver, for one kernel of the image |
| [`homebrew`](#homebrew) | Homebrew: command line tools that Fedora lacks |
| [`cockpit`](#cockpit) | looking after a machine from a browser, with pages for virtual machines and the firewall, and QEMU |
| `crampon` | [builds Alpine Linux images](https://github.com/defrostediceman/crampon): disks for virtual machines, and container images |
| `spawnah` | [virtual machines and containers](https://github.com/defrostediceman/spawnah). For machines it needs the `cockpit` sysext too, which has QEMU: `spawnah check` says what is missing |
| [`network`](#network-firmware-bench--hardware) | a router, a WireGuard tunnel, a Wi-Fi client or access point |
| [`firmware`](#network-firmware-bench--hardware) | a machine on real hardware: the server image has no firmware |
| [`hardware`](#network-firmware-bench--hardware) | a machine on real hardware: its network cards, PCI devices, board and interrupts |
| [`bench`](#network-firmware-bench--hardware) | a hardware bench: phones and boards over USB, SD cards through a USB-SD-Mux |
| [`sudo`](#sudo) | a real `sudo`, for a machine whose scripts call it. The others have `run0` |

A machine names the ones it wants in its [stowah](https://github.com/defrostediceman/stowah) configuration, and stowah keeps
them up to date:

```toml
[sysext.network]
image = "ghcr.io/defrostediceman/novatron/fedora/sysext/network:45-x86-64"
key = "/usr/share/pki/sigstore/novatron.pub"
```

**The tag.** `tag` at the top of extendah.toml says where all but nvidia are published. Machines read it as `45-x86-64` or
`45-arm64`, and take what is merged here at their next update.

- **Why `45` and not `main`:** most sysexts hold programs made for Fedora 45, and systemd does not merge those on another
  release. So a machine names the release it runs, and changes the tag in its configuration when it moves to the next one.
- **To try a big change on one machine first:** set the tag to another, such as `next`, and name that in the machine's
  configuration. Don't leave it there for long: meanwhile the other machines get nothing new, not even Fedora's updates.

## Add one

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

Open a pull request, and merge it when its checks are green. Once the workflow Sysexts is green on `main` too, a machine takes it
with this in `/etc/stowah/config.toml`:

```toml
[sysext.scan]
image = "ghcr.io/defrostediceman/novatron/fedora/sysext/scan:45-x86-64"
key = "/usr/share/pki/sigstore/novatron.pub"
```

## Build and test one by hand

You need `podman` and `just`. These are the commands that CI runs:

```sh
just ext build network      # leaves it in output/network-x86-64
just ext test network       # merges it in a container of the published image, and runs its test. It asks for your password
just ext show network       # lists what is in it
just ext each build test    # builds and tests all of them, but nvidia
```

`just ext` fetches extendah at the commit that [sysexts.yaml](../.github/workflows/sysexts.yaml) names, so both are always the same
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

## How a change reaches the machines

A pull request that touches extendah.toml or `extensions/` starts the workflow
[Sysexts](../.github/workflows/sysexts.yaml). It builds and tests every sysext on both architectures, and boots those three on
x86-64. On `main` it then signs and publishes them. It also runs every night, for Fedora's updates. One that comes out the same
isn't published again, so machines download only what changed. If one fails, none is published until it is fixed.

- **Look at its checks before you merge.** GitHub doesn't wait for them. The two that `main` requires, `lint` and `ci`, belong to the
  images, and the sysexts' can't be required, as most pull requests don't start them.
- A change to the images or the justfile doesn't start it. To try one with the sysexts, boot them on an image built here, as above.

## A new release of crampon, spawnah or cockpit-machined

extendah.toml has the version of each, with its project in a comment behind it:

```toml
version = "0.19.22" # defrostediceman/spawnah
```

Renovate looks for releases every few hours. It opens a pull request with the new version, and merges it itself once every check
is green, the sysexts' too. If one is red, the pull request stays open and is assigned to you, and the machines keep what they have. You
can also change the version yourself. The build only takes RPMs of that version, signed with
[our key](../extensions/RPM-GPG-KEY-defrostediceman).

## Hold a version, or go back

- **To hold one of the three:** delete the comment behind its version. Renovate no longer sees it.
- **To go back on one machine, at once:** `run0 stowah rollback sysext.NAME`. It keeps the previous version until a newer one
  is published, even if that has the same fault. So put it right here too:
- **To go back on every machine,** make a pull request with one of these, and merge it. Once Sysexts is green on `main`, the
  machines take it at their next update, or at once with `run0 stowah sync sysext.NAME`.
  - A bad release of one of the three: put the older version in extendah.toml, and delete its comment.
  - A bad Fedora package: name the version you want, `"dnsmasq-2.93-2.fc45"`. `dnf list --showduplicates dnsmasq` shows which
    there are.
  - A bad change made here: `git revert COMMIT`.

## When the published image is behind

Sysexts are built on the published images. If a build stops with `they replace packages the OS has`, a package needs something
newer than the image holds. Each new Cockpit does this, about every two weeks: it needs `cockpit-ws-selinux` of its own version,
and that is in the image. Nothing is broken, as machines keep what they have. But no sysext is published until the image has caught
up, and new releases of the three projects wait too.

1. Make a new image: run the workflow Build on `main` by hand. It also runs every Friday.
2. Once Build has published the image, run Sysexts on `main` by hand, or wait for the night.
3. If a pull request is waiting, run its failed checks again.

## nvidia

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

### On a machine

- **Secure Boot.** Its modules are signed with novatron's MOK, whose certificate is [nvidia/mok.crt](../nvidia/mok.crt). A machine
  that boots a [sealed image](signing.md#sealed-images) with Secure Boot has it enrolled already. On any other, enrol it
  once: steps 1 and 4 of [Install a machine](install.md) say how.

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

### Build and test it by hand

It is built with the same commands as the others, in the folder [nvidia](../nvidia):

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

### How it is published

The workflow [Build](../.github/workflows/build.yaml) makes it for the kernel of the image it has just built, but only if there is
something new. What is published carries a version, which `just nvidia-version` prints: a hash of the last commit's files that it is
made of, and of the certificates and the key that machines trust it by. If the registry has this version for this kernel, the
workflow only boots it with the new workstation image, and runs its `test` there. So a new kernel builds it, or a change to any of
those files. A change to its `test` doesn't, nor does a newer extendah.

On `main` it is published before the images, so that no machine updates to a kernel that has no driver yet. The keys stay away
from what is downloaded and compiled:

- **The key for the modules** is `MOK_PRIVATE_KEY`, in the environment `publish`. The job that builds the images has it, as it signs
  those with it too. Of the driver's build, only the last step of the [Containerfile](../nvidia/extensions/nvidia/Containerfile) sees it.
  That one has nothing but Fedora's tools and no network, and takes only plain files from the steps before it.
- **On `main`, nothing in the sysext runs on the runner,** only in the virtual machine it is booted in. `just nvidia test` does run it there, as
  root, so only pull requests do that.
- **The keys for the image and the registry** are only in the job that publishes, which runs nothing of what was built.
- **A pull request has no keys.** It signs the modules with a test key, and puts the file `/usr/share/nvidia-sysext/TEST-KEY` in
  the image. The publishing job stops if it finds that file.

You shouldn't need to publish it by hand. If you do, use `just nvidia publish`, from a clean checkout: it refuses a test key's modules
too.

### Change it

- **A new driver:** the versions and their checksums are at the top of the Containerfile. nvdriver's release notes say which
  version of NVIDIA's files it is made for. That one is also in
  [nvdriver.conf](../nvidia/extensions/nvidia/usr/share/nvidia-sysext/nvdriver.conf), where `test` checks it, and in the table above.
- **A new MOK:** [signing.md](signing.md#a-new-key) has the steps. A machine with Secure Boot that hasn't enrolled it refuses the next
  image, and the driver. The workflow stops on `main` if the secret and `nvidia/mok.crt` don't belong together.
- **To go back on one machine:** `run0 stowah rollback sysext.nvidia`, and reboot. It is for the running kernel alone: the next kernel's sysext
  has the newest driver again. If the driver came with a new kernel, there is no earlier one to go back to, so go back to the old kernel, which still
  has its own: `run0 bootc rollback`, and reboot.
- **To go back on every machine:** revert the change in `nvidia/`. The older driver is then built and published again.

## workstation

The applications the [workstation](images.md#workstation) leaves out, as a sysext for it alone.

| What | From | Key |
|---|---|---|
| Files (Nautilus) | Fedora | Fedora's |
| Disks (`gnome-disk-utility`) | Fedora | Fedora's; not a Flatpak, as it needs the disks themselves |
| [Ghostty](https://ghostty.org) | the [scottames/ghostty](https://copr.fedorainfracloud.org/coprs/scottames/ghostty/) COPR | `2DEF B319 CCC3 F393 B6DA EAB2 97C8 3CA0 FEB5 DAFB` |
| Firefox Beta | [Mozilla's RPM repository](https://packages.mozilla.org/rpm/firefox) | `14F2 6682 D091 6CDD 81E3 7B6D 61B7 B526 D98F 0353` |
| GNOME Extensions & the extensions AppIndicator, Background Logo, Blur my Shell, Caffeine, Dash to Dock, Just Perfection & Launch new instance, installed but not turned on | Fedora | Fedora's |

- The two keys are checked against the SHA-256 pinned in [its Containerfile](../extensions/workstation/Containerfile),
  & each repository gives only its own package. A key that changes fails the build until the pin is
  bumped.
- It holds what the packages add to the workstation, & no package of the workstation's may change. It carries
  `ID=novatron-workstation` & `VERSION_ID=45`, no `SYSEXT_LEVEL`: it merges on the workstation only, whose `os-release`
  has `ID_LIKE=novatron-workstation`, whatever its kernel, & outlives kernel updates. The server refuses it.
- Its GSettings schemas are compiled in `/usr/share/workstation-sysext/glib-2.0/schemas`, which sessions get as
  `GSETTINGS_SCHEMA_DIR` from `environment.d`, as a sysext cannot rebuild the image's. It carries the hicolor icon cache
  with its icons in it.
- LocalSearch's autostart file, in `/etc`, is left out: Files starts it over D-Bus.

## homebrew

[Homebrew](https://brew.sh) for the server & the workstation. It holds Homebrew, at the commit pinned in
[its Containerfile](../extensions/homebrew/Containerfile), with git & tar, which Homebrew needs & the images lack. Formulae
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
- Login shells find Homebrew's tools after the system's, from `/usr/lib/profile.d/homebrew.sh`, which the images'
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

## cockpit

[Cockpit](https://cockpit-project.org) for the server & the workstation, with three packages of
[cockpit-machined](https://github.com/defrostediceman/cockpit-machined): `cockpit-machined` (machines, containers, networkd
& units), `cockpit-image` (the system image & its extensions) & `cockpit-nftables` (firewall).

- [extendah.toml](../extendah.toml) has the version of cockpit-machined & the Fedora packages: Cockpit's own, then what those
  packages need. QEMU is for vmspawn, `swtpm-tools` gives a guest a virtual TPM (`swtpm` is in the images, as its SELinux
  module needs it) & `virtiofsd` a shared folder. `restic` makes backups, & `nfsv4-client-utils` mounts the share they go to:
  NFS 4 alone, without Kerberos. Nothing checks what the release's RPMs ask for, so if a new one needs
  another package, add it there.
- `cockpit.socket` is enabled from `/usr`, so Cockpit listens on 9090 from the first boot with it, or after
  `systemctl start cockpit.socket` once a refresh merged it. The firewall still drops 9090: a machine opens it in its confext.
- Cockpit's PAM service is in `/usr/lib/pam.d`, & refuses root from `/usr/share/cockpit-sysext/disallowed-users`, as
  Cockpit's own scriptlet would from `/etc`. `/etc/cockpit/disallowed-users` still refuses more. It is
  [a copy](../extensions/cockpit/usr/lib/pam.d/cockpit) of the package's with one line added, so if Fedora changes its own, change
  this one too.
- Cockpit has novatron's colours in dark mode, & light mode keeps its own. They are in
  [branding.css](../extensions/cockpit/usr/share/cockpit-sysext/branding/branding.css): change a colour there. Cockpit looks
  for them in `/etc/cockpit/branding`, which the images link to that folder. Dark or light is the browser's choice, or the
  user's in Cockpit's menu. The pages for logs, services, the terminal & hardware don't read the file, so they keep Cockpit's grey.
- Cockpit runs confined: its SELinux module (`cockpit-ws-selinux`) is in the images, as a sysext cannot load
  policy, & each session moves into its user's SELinux context.
  `cockpit-selinux` is left out too: it needs setroubleshoot & auditd, with their configuration in `/etc`, which the
  images do not run. NetworkManager's page is left out: the server uses networkd, which the machined page manages.
- `cockpit-nftables` keeps its rules in a table of its own, `inet cockpit_nftables`, & novatron's firewall in
  `inet novatron`: neither flushes the ruleset or touches the other's table. A packet is dropped if either table drops it,
  so a rule on the Firewall page cannot let in what novatron's table drops, only keep out more. Ports are opened in
  `/etc/novatron/firewall.d`.
- `qemu-bridge-helper` isn't setuid, as [extendah.toml](../extendah.toml) doesn't name it as one that may be.
- To reach Cockpit from the network, a machine's confext has `/etc/novatron/firewall.d/cockpit.nft`:

  ```nft
  add rule inet novatron machine tcp dport 9090 accept
  ```

## network, firmware, bench & hardware

Fedora packages alone, listed in [extendah.toml](../extendah.toml).

- Their units are not enabled: a machine enables what it uses in its confext, with its configuration.
  irqbalance is the exception: it needs none, & starts at boot, or with `systemctl start irqbalance` after a runtime
  merge. A machine that doesn't want it masks it in its confext.
- dnsmasq makes its user & lease folder as it starts, so it runs after a merge at runtime too. hostapd's sysconfig file is
  optional, so `/etc/hostapd/hostapd.conf` from a confext is enough.
- bench's udev rules give a seat's user the devices; a machine driving them over SSH or from a service adds a group in its
  confext. A mux plugged in before a runtime merge needs replugging, or `udevadm trigger`.
- Firmware in a sysext reaches the kernel once it merges, which is in the initramfs on a sealed image, so a driver that
  loads before then finds none.

## sudo

The images have no `sudo`: `run0` does its work, with no setuid program. This is for a machine with many scripts that call
`sudo`. It is [sudo-rs](https://github.com/trifectatechfoundation/sudo-rs), from Fedora.

- **The machine says who may use it,** in `/etc/sudoers`, which its confext brings. Without that file `sudo` refuses everyone. This lets
  `wheel` become root without a password:

  ```
  root ALL=(ALL:ALL) ALL
  %wheel ALL=(ALL:ALL) NOPASSWD: ALL
  ```

  `visudo -c -f /etc/sudoers` checks the file. Without `-f` it insists on the mode 0440, which files in a confext don't have.
  `sudo` takes them as they are.
- **It does less than the older sudo:** sudo-rs's page [lists what differs](https://github.com/trifectatechfoundation/sudo-rs#differences-from-original-sudo).
  The man pages here are the older one's. `sudo -E` only warns, and leaves the environment out. Name what a command needs:
  `sudo --preserve-env=NAME COMMAND`, or `sudo NAME=value COMMAND`.
- **Its setuid program** is `/usr/bin/sudo-rs`, the only one that a sysext here holds: `setuid` in [extendah.toml](../extendah.toml) names
  it. `sudo` and `visudo` are links. Fedora's package brings the older sudo along, whose programs aren't setuid, and `su-rs`,
  which isn't either.
- **To turn it off,** delete `[sysext.sudo]` from the machine's stowah configuration. Once that has reached the machine, delete
  `/var/lib/extensions/sudo.raw` there and reboot. Any sooner, and stowah brings it back. `run0` works with or without it.
