# novatron

[![Build](https://github.com/defrostediceman/novatron/actions/workflows/build.yaml/badge.svg?branch=main)](https://github.com/defrostediceman/novatron/actions/workflows/build.yaml)
[![Sysexts](https://github.com/defrostediceman/novatron/actions/workflows/sysexts.yaml/badge.svg?branch=main)](https://github.com/defrostediceman/novatron/actions/workflows/sysexts.yaml)
[![License](https://img.shields.io/github/license/defrostediceman/novatron)](LICENSE)

The operating system for a set of machines, built from Fedora. GitHub builds, tests, signs and publishes it:

- **server**, with no desktop: `ghcr.io/defrostediceman/novatron/fedora/server:45`
- **workstation**, the server with GNOME: `ghcr.io/defrostediceman/novatron/fedora/workstation:45`
- **sysexts**, one file each, which add programs to a running machine: Cockpit, Homebrew, NVIDIA's driver and
  [others](docs/sysexts.md)

A machine is installed from an image once, and takes its updates from there with [bootc](https://bootc-dev.github.io/bootc/). The
images hold no users, passwords or keys. Those are in the machine's own *confext*, a signed file that is laid over `/etc` and comes
from a private repository. [stowah](https://github.com/defrostediceman/stowah) keeps the confext and the sysexts up to date.

| I want to | |
|---|---|
| install a machine | [docs/install.md](docs/install.md) |
| add a program | [below](#add-a-program) |
| open or close a port | [below](#open-or-close-a-port) |
| go back to an older image | [below](#go-back-to-an-older-image) |
| find out why a build failed | [below](#a-build-failed) |
| change something here | [below](#working-on-novatron) |
| add, change or hold a sysext | [docs/sysexts.md](docs/sysexts.md) |
| know what is in the images | [docs/images.md](docs/images.md) |
| know how a machine starts and stays current | [docs/how-a-novatron-machine-works.md](docs/how-a-novatron-machine-works.md) |
| know what is signed, by which key | [docs/signing.md](docs/signing.md) |

## Add a program

- **For some machines, or to try it:** make a sysext of it, which is [two lines and a test](docs/sysexts.md#add-one).
- **For every machine:** add the package to the `dnf -y install` list in [fedora/Containerfile](fedora/Containerfile), or for
  workstations alone to the one in [fedora-workstation/Containerfile](fedora-workstation/Containerfile), and open a pull request.

## Open or close a port

The firewall lets in SSH, ping, DHCP, replies, and all that containers and virtual machines on the machine send it. The workstation
also lets in mDNS. The rest is dropped.
[firewall-defaults.nft](fedora/system-files/usr/share/novatron/firewall-defaults.nft) has the whole list.

To change it on one machine, put a file such as `/etc/novatron/firewall.d/mine.nft` there, or in its confext:

```
# open a port
add rule inet novatron machine tcp dport 8123 accept
# SSH from the home network only
add rule inet novatron machine ip saddr 192.168.1.0/24 tcp dport 22 accept
add rule inet novatron machine tcp dport 22 drop
```

The first rule that fits decides, and the files are read in alphabetical order. So a file with a `drop` needs a name before that of
one that opens the same port.

To load the change: `run0 systemctl reload-or-restart novatron-firewall`. If there is a mistake in the file, the machine keeps the
rules it had. If it starts with the mistake, it has only the default rules, and `novatron-firewall` shows as failed.
`systemctl status novatron-firewall` says where the mistake is.

## Go back to an older image

A machine that an update keeps from starting [goes back by itself](docs/images.md#an-update-that-does-not-start). Leave it at that:
the command below would start the bad update again. If an update starts, but something is wrong, go back by hand to the image
before, which is still on the machine. This reboots it:

```sh
run0 bootc rollback --apply
```

If the machine updates itself, the next update brings the newer image back. To stay on an older one, name its day. On a
workstation, write `workstation` for `server` in both lines:

```sh
skopeo list-tags docker://ghcr.io/defrostediceman/novatron/fedora/server | grep -E '45-[0-9]{8}"'   # the days there are
run0 bootc switch --apply ghcr.io/defrostediceman/novatron/fedora/server:45-20261225
```

It stays there until you switch it to `server:45` (or `workstation:45`) again.

## A build failed

[Build](.github/workflows/build.yaml) makes the images every Friday, and [Sysexts](.github/workflows/sysexts.yaml) the sysexts every
night. Both also run when `main` changes. Machines keep what they have until one succeeds.

```sh
gh run list --workflow sysexts.yaml --status failure --limit 5
gh run view ID --log-failed | grep -B6 '##\[error\]'   # the reason is just above the word error
gh workflow run sysexts.yaml                           # start it again
```

- `they replace packages the OS has`: [the published image is behind](docs/sysexts.md#when-the-published-image-is-behind).
- `curl: (22)`, or a timeout: somebody else's server. Start it again.
- `FAIL`, and a sentence: a test. See [A test failed?](#working-on-novatron)

## Working on novatron

You need `git`, `podman` and [`just`](https://just.systems). Building an image asks for your password, as it uses root's podman.
Booting one in a virtual machine also needs KVM, QEMU and OVMF (on Fedora the packages `qemu-system-x86` and `edk2-ovmf`).
Everything else runs in containers. `just` lists every command.

| Command | What it does |
|---|---|
| `just hooks` | once, after cloning: runs `just lint` before every commit (`git commit --no-verify` skips it) |
| `just lint` | finds mistakes in the scripts, the tests, the workflows and the links between pages: seconds |
| `just fmt` | puts the scripts and the justfile in the one format |
| `just check` | `lint`, then the next three rows: most of what a pull request must pass. Only CI also boots the nvidia sysext, and the sealed images with a confext. Allow an hour |
| `just build`, `just build-workstation` | build the images here, the server first |
| `just test`, `just test-workstation` | boot them in a virtual machine and check them |
| `just seal-uki NAME`, `just test-uki NAME output/uki/mok.der` | seal one for Secure Boot, with a test key, and boot that. NAME is `fedora`, the server, or `workstation` |
| `just ext build NAME`, `just ext test NAME` | build and test one [sysext](docs/sysexts.md#build-and-test-one-by-hand) |

- **A test failed?** It prints `FAIL`, what should be true, and what the command said. Search the [justfile](justfile) for that
  sentence: the command is on the same line. If the machine didn't answer at all, you get the end of its console.
- **How a change gets out.** A pull request must pass `lint` and `ci`, which says that all it needed has passed. Look at the
  [sysexts' checks](docs/sysexts.md#how-a-change-reaches-the-machines) yourself. Once it is merged, `main` builds and tests it all
  again, signs it, and moves the tag `45` to it. The machines take it at their next update.
- **Versions are pinned:** the lint tools, GitHub's actions, extendah, and the projects in [extendah.toml](extendah.toml).
  [Renovate](renovate.json) opens a pull request when there is a newer one, and merges a new version in extendah.toml by itself once
  every check is green. Fedora is not pinned: each build takes that day's Fedora 45. Three you raise by hand, as a commit or
  checksums go with each: stowah in [fedora/Containerfile](fedora/Containerfile), Homebrew in
  [its Containerfile](extensions/homebrew/Containerfile) and [NVIDIA's driver](docs/sysexts.md#change-it).

### The keys

GitHub has them as secrets, and never shows one again, so there must be a copy of each somewhere else. The first three are in the
environment `publish`, which only `main` gets: a pull request makes throwaway ones. `PCR_PRIVATE_KEY` is a secret of the whole
repository, so a pull request from a branch of it signs with that one too. [A new key](docs/signing.md#a-new-key) has the steps for
replacing one.

| Secret | What it signs | Its public half | If it is lost |
|---|---|---|---|
| `SIGNING_PRIVATE_KEY` | the images and sysexts in the registry | [cosign.pub](cosign.pub) | machines refuse every update until each is told of a new key by hand |
| `EXT_SIGNING_KEY` | the inside of each sysext, which systemd checks | [keys/extension.crt](keys/extension.crt) | publish an image that trusts a new one too, before you use it |
| `MOK_PRIVATE_KEY` | what Secure Boot checks: the kernel, systemd-boot and NVIDIA's modules | [nvidia/mok.crt](nvidia/mok.crt) | every machine has to approve a new one on its screen, before it takes an image signed with it |
| `PCR_PRIVATE_KEY` | what a machine measures as it starts, which its sealed secrets are bound to | in each image | seal the secrets of every machine again |

## License

Apache-2.0, for the files in this repository. The packages in the images, and NVIDIA's files, have their own licenses.
