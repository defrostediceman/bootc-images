# What is signed, & what a machine trusts

## Sealed images

The published images, `server:45` & `workstation:45`, start with Secure Boot on. The firmware starts shim, which Microsoft signed. shim
starts systemd-boot, which starts the UKI: one file with the kernel, the initramfs & the command line. Both are signed with
novatron's MOK (machine owner key), which each machine approves once: [Install a machine](install.md) says how. Its secret is
`MOK_PRIVATE_KEY` & its certificate [nvidia/mok.crt](../nvidia/mok.crt). It signs the [nvidia](sysexts.md#nvidia) modules too.

The command line names the composefs digest of the image, so the kernel, initramfs, arguments & every file in `/usr` are what was
signed.

- shim also trusts Fedora's own certificate, so someone who can write the ESP can still boot a Fedora-signed kernel
  with their own initramfs & command line. The seal covers what novatron publishes, not that; secrets sealed to the
  signed PCR 11 (below) do: they unlock only under a UKI novatron signed.
- **Measured boot:** the UKI carries a signature of the PCR 11 values it measures to, made with the secret
  `PCR_PRIVATE_KEY` (unset, the UKI is not signed for PCR 11, & a test build signs it with a test key).
  Its public half is `/usr/lib/systemd/tpm2-pcr-public-key.pem`, where `systemd-creds` & `systemd-cryptenroll` look for
  it. So a secret sealed with `systemd-creds encrypt --with-key=tpm2-with-public-key --tpm2-pcrs=7` binds to Secure Boot's
  state & to any UKI that key signed: it keeps unlocking across updates, & not under anything else. A new
  `PCR_PRIVATE_KEY` means sealing every such secret again, so keep it backed up.
  With `--with-key=tpm2` it would bind to Secure Boot's state alone, & `novatron-provision --seal` binds to the TPM alone:
  seal such a secret again on the machine.
- `shim-update.service` keeps shim & systemd-boot current, & machines follow their `45`, so each `bootc upgrade` brings a new signed UKI.
- The command line holds `rw`, the hardening arguments of `/usr/lib/bootc/kargs.d` & the digest, in bootc's present form
  (`composefs.digest=`) & in its older one (`composefs=`), which it tries next. The root partition is found by its type.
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
  keeping nouveau away, belong to the [nvidia](sysexts.md#nvidia) sysext: nouveau is not in the initramfs, & the sysext's
  `modprobe.d` is merged before the root's udev loads drivers, so they apply only where its driver does.
- arm64 is built & its UKI checked, but only amd64 is booted in the tests: the arm64 runners have no KVM. There,
  shim is signed only by Microsoft's 2023 certificate (see [Secure Boot](#secure-boot)).
- The UKI is made last, by `bootc container ukify`, as it carries the image's digest, & is copied into `/boot/EFI/Linux`,
  which the digest leaves out. Anything else added after it changes the digest & the image refuses to install, so the
  MOK-signed systemd-boot goes into `/usr/lib/shim` before it. A UKI a test key signed is never published.

## Signed extensions

sysexts & confexts merge only if they are disk images whose dm-verity root hash is signed for a certificate the machine
trusts: the image policy is `root=signed+absent:usr=signed+absent` for sysexts and `root=signed+absent` for confexts
(`/usr/lib/systemd/{sysext,confext}.conf.d/60-signed.conf`), in the initramfs too. A plain file system, an image with
unsigned verity or one signed for another certificate is refused, and a refused image never merges.
[extendah](https://github.com/defrostediceman/extendah) builds & signs them. Directories in `/var/lib/extensions` are not
disk images, & no policy covers them.

**One extension that isn't signed properly stops all the others of its kind at the next boot.** The machine still starts, but
without its sysexts, or without its own `/etc`. Then find the bad file with
`journalctl -b -u systemd-sysext-sysroot -u systemd-confext-sysroot`, delete it from `/var/lib/extensions` or `/var/lib/confexts`, &
reboot. stowah checks each file before it puts it there, so this happens only with files copied by hand.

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

The published `server:45` & `workstation:45` are the [sealed images](#sealed-images): with Secure Boot on, they boot only where
novatron's MOK is enrolled. What follows is for an image built here unsealed (`just build`), which needs no key of your own.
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

## Signatures

Images are signed with [cosign.pub](../cosign.pub), & a novatron machine takes no others from here. For another machine to do the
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

## A new key

The four keys, & what each one signs, are [in the README](../README.md#the-keys). Make a new one only if the old one is lost, or
if somebody else may have it. Each private half goes into GitHub's settings as a secret, & a copy of it somewhere safe outside
GitHub, which never shows a secret again. Never into git. None of this has been rehearsed yet: try it on one machine first.

**`SIGNING_PRIVATE_KEY`.** An installed machine refuses every update the new key signs, until it has the new public half:

1. `skopeo generate-sigstore-key --output-prefix registry --passphrase-file /dev/null`. The secret is the content of `registry.private`.
2. Put `registry.pub` in place of `cosign.pub`, `keys/registry.pub` & `fedora/system-files/usr/share/pki/sigstore/novatron.pub`, & merge.
3. Copy `registry.pub` to each machine, & where it is, run:

   ```sh
   run0 cp registry.pub /etc/pki/novatron.pub
   sed 's|/usr/share/pki/sigstore/novatron.pub|/etc/pki/novatron.pub|' /usr/share/containers/policy.json | run0 tee /etc/containers/policy.json
   ```

   Then `run0 bootc upgrade`, & reboot. The new image has the key, so delete `/etc/pki/novatron.pub` & `/etc/containers/policy.json`.
   stowah takes sysexts signed with the new key only after that reboot.

**`EXT_SIGNING_KEY`.** The images have to trust the new certificate before anything is signed with it:

1. `openssl req -new -x509 -newkey rsa:4096 -nodes -days 3650 -subj "/CN=novatron extension signing" -keyout extension.key -out extension.crt`
2. Put `extension.crt` beside the old certificate in `fedora/system-files/usr/lib/verity.d/`, under another name, & merge. Update & reboot
   every machine.
3. Only then put it in place of `keys/extension.crt`, & the content of `extension.key` in the secret. Keep the old certificate in
   the image for as long as a machine has something it signed.

**`MOK_PRIVATE_KEY`.** Every machine has to approve the new certificate on its own screen before it gets an image signed with it:

1. `openssl req -new -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=novatron" -addext extendedKeyUsage=codeSigning -keyout mok.key -out mok.crt`
2. Enrol it on every machine, beside the old one, [as for a new machine](install.md).
3. Put it in place of `nvidia/mok.crt`, & what `base64 -w0 mok.key` prints in the secret, & merge.

**`PCR_PRIVATE_KEY`.** `openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 | base64 -w0` prints the secret. After the
update that brings it, the secrets sealed on a machine no longer open: seal each one again.
