# bootc-images

Small [bootc](https://bootc-dev.github.io/bootc/) base images to build machines from.

| Image | Architectures |
|---|---|
| `ghcr.io/defrostediceman/fedora-bootc:45` | amd64, arm64 |

## Fedora

The minimal Fedora bootc system, changed in these ways:

- It boots with systemd-boot and a composefs root. GRUB, shim and bootupd are left out.
- It adds Podman, skopeo, jq, OpenSSH, chrony, the QEMU guest agent and `systemd-container`.
- systemd-networkd runs DHCP on every wired port. Any `.network` file that sorts before `89-` replaces that for its port.
- `bootc-fetch-apply-updates.timer` works on composefs, where the stock one is always skipped. It is not enabled.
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

## Development

`just build`, then `just test`, which installs the image to a disk, boots it in a VM and checks it over SSH. The test needs
sudo, KVM, QEMU and OVMF. Pull requests build both architectures and boot the amd64 one.

## License

GPL-3.0, for the files in this repository. The packages in the images have their own licenses.
