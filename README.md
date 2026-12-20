# bootc-images

Small [bootc](https://bootc-dev.github.io/bootc/) base images to build machines from.

| Image | Architectures |
|---|---|
| `ghcr.io/defrostediceman/fedora-bootc:45` | amd64, arm64 |

## Fedora

The minimal Fedora bootc system, changed in these ways:

- It boots with systemd-boot and a composefs root. GRUB, shim and bootupd are left out.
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
  does not depend on a confext.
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

It is not signed for Secure Boot.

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

`just build`, then `just test`, which installs the image to a disk, boots it in a VM and checks it over SSH. The test needs
sudo, KVM, QEMU and OVMF. Pull requests build both architectures and boot the amd64 one.

## License

Apache-2.0, for the files in this repository. The packages in the images have their own licenses.
