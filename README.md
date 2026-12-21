# bootc-images

Small [bootc](https://bootc-dev.github.io/bootc/) base images to build machines from.

| Image | Architectures |
|---|---|
| `ghcr.io/defrostediceman/fedora-bootc:45` | amd64, arm64 |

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
  `/var/lib/extensions.mutable/etc`. [stowah](https://github.com/defrostediceman/stowah) fetches them, and does nothing
  until there is an `/etc/stowah.toml`. If a merge fails, the machine boots with its plain `/etc`, so keep a way in that
  does not depend on a confext. Only [signed extensions](#signed-extensions) merge.
- It adds Podman, skopeo, jq, OpenSSH, the QEMU guest agent and `systemd-container`.
- `bootc-fetch-apply-updates.timer` works on composefs, where the stock one is always skipped. It is not enabled: turned on as it is, it updates and reboots an hour after boot and every eight
  hours. Give it your own schedule first.
- SSH takes keys only.
- Home directories under `/var/home` get the right SELinux labels.

It has no users, passwords, SSH keys or registry logins. Add your own:

```dockerfile
FROM ghcr.io/defrostediceman/fedora-bootc:45
COPY system-files/ /
RUN bootc container lint
```

Install it with the composefs backend:

```sh
bootc install to-disk --composefs-backend --generic-image /dev/DISK
```

## Signed extensions

sysexts & confexts merge only if they are disk images whose dm-verity root hash is signed for a certificate the machine
trusts: the image policy is `root=signed+absent:usr=signed+absent` for sysexts and `root=signed+absent` for confexts
(`/usr/lib/systemd/{sysext,confext}.conf.d/60-signed.conf`), in the initramfs too. A plain file system, an image with
unsigned verity or one signed for another certificate is refused, and a refused image never merges. The
[ext action](https://github.com/defrostediceman/actions) builds & signs them. Directories in `/var/lib/extensions` are not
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

**A build needs a certificate.** With none, every extension would be refused, so the build fails unless
`--build-arg EXTENSION_CERTS=optional` is given, as pull requests & tests do (`just build --build-arg
EXTENSION_CERTS=optional`): what is published always trusts one. The extension signing certificate goes in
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

No key of your own is needed. Microsoft signed Fedora's shim, and Fedora signed systemd-boot and the kernel. But Fedora 45's shim does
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

## Signatures

Images are signed with [cosign.pub](cosign.pub). To accept only signed ones, put this in `/etc/containers/policy.json`, under
`transports`, `docker`:

```json
"ghcr.io/defrostediceman/fedora-bootc": [
  {"type": "sigstoreSigned", "keyPath": "/usr/share/pki/cosign.pub", "signedIdentity": {"type": "matchRepository"}}
]
```

and this in `/etc/containers/registries.d/fedora-bootc.yaml`:

```yaml
docker:
  ghcr.io/defrostediceman/fedora-bootc:
    use-sigstore-attachments: true
```

## Development

`just build` (with `--build-arg EXTENSION_CERTS=optional` while no certificate is in `fedora/system-files/usr/lib/verity.d`), then `just test`, which installs the image to a disk, with a certificate made for the test trusted, boots it in a VM and checks it over SSH, with signed, unsigned & wrongly signed extensions. The test needs
sudo, KVM, QEMU and OVMF. Pull requests build both architectures and boot the amd64 one.

## License

Apache-2.0, for the files in this repository. The packages in the images have their own licenses.
