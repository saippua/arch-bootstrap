# arch-bootstrap

Standalone Arch Linux installer for **lothlorien**. Boot the Arch live USB, then:

```sh
curl -fsSL https://saippua.github.io/arch-bootstrap/bootstrap.sh | bash -s -- /dev/nvme0n1
```

One file, no dependencies — nothing to clone, no git to install.

It prints every disk and makes you retype the device path before it wipes
anything, then asks for the root and user passwords. It unmounts everything
itself. Reboot when it finishes.

`--help` for flags. The desktop half lives in `saippua/arch-config`.
