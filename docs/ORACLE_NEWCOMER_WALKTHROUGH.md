# Guix System on Oracle Cloud: a Walkthrough for Newcomers

This is for someone who has never used Guix and has no Oracle Cloud
account. At the end you have a free Guix System machine in Oracle's cloud
that you can reach over SSH, running your own configuration.

You install nothing on your own computer except an SSH client, which macOS,
Windows 10/11 and every Linux desktop already have. Everything else happens in
your web browser and, at the end, over SSH.

**Status.** This is [roadmap step 3](ORACLE_ONE_CLICK_ROADMAP.md#step-3--the-console-only-path).
The image, the import and the SSH login were verified on live instances on
2026-08-11. The click-by-click console instructions below were written
2026-12-06 from that verified flow and from Oracle's documented console, but
have **not yet been followed end to end by a newcomer**, and there are no
screenshots yet. Oracle renames menus from time to time: if a menu name
here does not match what you see, the console's search box (top of every page)
finds the same page by name.

**Per-OS versions planned.** Separate walkthroughs (or screenshot sets) for
**macOS, Windows and Linux** are wanted, because the parts on your own computer
differ: making an SSH key, checking the download's checksum, and the SSH
client. Until they exist, those steps below give all three in one place. See
[What is still to do](#what-is-still-to-do).

**Time:** about an hour, most of it waiting for the upload and the image import.

---

## Overview

```
 your computer            Oracle console (browser)                 SSH
 -------------            ------------------------                 ---
 1. SSH key        2. account   4. bucket + upload   5. import   7. log in
 3. download image              6. network + launch               8. preferences
                                                                  9. your config
```

| Step | Where | Waiting time |
|---|---|---|
| 1. Make an SSH key | your computer | — |
| 2. Create the Oracle account | browser | minutes to a day (verification) |
| 3. Download the image | your computer | a few minutes (585 MB) |
| 4. Upload it to Object Storage | browser | upload time |
| 5. Import it as a custom image | browser | 10–30 minutes |
| 6. Create a network and launch | browser | a few minutes |
| 7. Log in | your computer | — |
| 8. Set host name, timezone, shell | over SSH | a reconfigure: slow on 1 GB |
| 9. Load your own configuration | over SSH | depends on your config |

---

## 1. Make an SSH key

You log in with an SSH key, never a password: password login is disabled by
design. If you already have `~/.ssh/id_ed25519.pub`, skip to step 2.

**macOS** (Terminal) and **Linux** (any terminal):

```sh
ssh-keygen -t ed25519
cat ~/.ssh/id_ed25519.pub
```

**Windows 10/11** (PowerShell; the OpenSSH client is built in):

```powershell
ssh-keygen -t ed25519
Get-Content $env:USERPROFILE\.ssh\id_ed25519.pub
```

Press Enter to accept the default file name. A passphrase is recommended;
you will type it when you log in.

The line printed by the second command, starting `ssh-ed25519 AAAA...`, is
your **public** key. That is the one you paste into Oracle. The file without
`.pub` is your **private** key. It never leaves your computer and you never
paste it anywhere.

## 2. Create the Oracle Cloud account

Sign up at <https://www.oracle.com/cloud/free/>.

- **A credit card is required** to verify who you are. Always Free resources are
  not charged to it. Only upgrading the account to "Pay As You Go" would make
  paid resources possible.
- **Choose your home region carefully: you cannot change it later.**
  Always Free compute only runs in your home region. Pick one close to you.
  Busy regions run out of free capacity more often (see
  [Out of capacity](#out-of-host-capacity)).
- Verification can take from minutes up to a day. You get an email when
  the account is ready.

Sign in to the console at <https://cloud.oracle.com/>.

## 3. Download the image and check it

The image is published on GitHub. You do not build anything.

- Release: <https://github.com/durantschoon/guix-platform-install/releases/tag/oracle-image-20260811>
- File: `guix-oracle-generic.qcow2`, 585,105,408 bytes
- sha256: `327ae991eebdd333baf00f315d038113b902564bdea257758aa22baf55106592`

Check the download before uploading it, so a broken download is not discovered
an hour later as an instance that does not boot:

```sh
# macOS
shasum -a 256 guix-oracle-generic.qcow2
# Linux
sha256sum guix-oracle-generic.qcow2
```

```powershell
# Windows (PowerShell); prints the hash in upper case, which is the same value
Get-FileHash guix-oracle-generic.qcow2 -Algorithm SHA256
```

The printed hash must equal the sha256 above. If it does not, download again.

No SSH key is baked into this image. Yours is added when you launch it, in
step 6.

## 4. Upload it to Object Storage

Oracle cannot import from a GitHub link. Its importer only reads from Oracle's
own Object Storage, so the file has to go there first.

1. Console menu (☰) → **Storage** → **Buckets**.
2. Check the **Compartment** selector on the left. For a new account the
   root compartment (named after your account) is fine. Use the same
   compartment in every step below.
3. **Create Bucket**. Name it, e.g. `guix-images`. Leave the defaults
   (Standard tier, private). **Create**.
4. Open the bucket → **Objects** → **Upload** → choose
   `guix-oracle-generic.qcow2` → **Upload**. Keep the browser tab open
   until it finishes.

Keep the bucket private. Do not create a "pre-authenticated request" for it:
anyone holding that link can download the object.

## 5. Import it as a custom image

1. Console menu → **Compute** → **Custom Images** → **Import image**.
2. Fill in:

   | Field | Value |
   |---|---|
   | Compartment | the same one as the bucket |
   | Name | `guix-oracle` |
   | Operating system | a generic Linux option (the name in the list varies) |
   | Source | **Import from an Object Storage bucket**, then your bucket and `guix-oracle-generic.qcow2` |
   | Image type | **QCOW2** |
   | Launch mode | **Paravirtualized mode** |

3. **Import image**.

**Launch mode must be Paravirtualized.** The image uses BIOS/MBR booting.
*Native* mode boots with UEFI, and an instance from this image in that mode
never boots, with no useful error message.

The import runs in the background. Wait until the image's state is
**Available**, typically 10–30 minutes.

## 6. Create a network, then launch the instance

### The network (once per account)

1. Console menu → **Networking** → **Virtual cloud networks** →
   **Start VCN Wizard** → **Create VCN with Internet Connectivity**.
2. Give it a name and keep the defaults. **Next** → **Create**.

This makes a public subnet with an internet gateway. Then check that SSH is
allowed in:

3. Open the new VCN → **Security Lists** → **Default Security List for ...** →
   **Ingress Rules**. There should be a rule with source `0.0.0.0/0`,
   protocol TCP, destination port `22`. If it is missing, **Add Ingress
   Rules** with exactly those values.

### The instance

1. Console menu → **Compute** → **Instances** → **Create instance**.
2. **Name:** anything, e.g. `guix-oracle`.
3. **Image and shape**:
   - **Change image** → **My images** → **Custom images** → `guix-oracle`.
   - **Change shape** → **Specialty and previous generation** →
     **VM.Standard.E2.1.Micro** (marked "Always Free-eligible").
     Do **not** choose an Ampere/ARM shape (`A1.Flex`): this image is
     x86-64 and does not boot on ARM.
   - If E2.1.Micro is not offered, try a different **Availability domain**
     in the placement section. It is often available in only one of them.
4. **Networking**: the VCN and public subnet from the wizard, and
   **Assign a public IPv4 address**: yes.
5. **Add SSH keys** → **Paste public keys** → paste the whole line from step 1
   (`ssh-ed25519 AAAA... you@yourcomputer`).
6. **Boot volume**: leave the defaults.
7. **Create**.

When the instance shows **Running**, copy its **Public IP address** from the
instance page.

The key you pasted goes into the instance's metadata. At boot, a small service
in the image reads it and installs it for the user `guix`. This is how one
published image can serve everyone.

## 7. Log in

Give it a minute or two after **Running** (the key service retries for up
to about two minutes while the network comes up). Then, on any OS:

```sh
ssh guix@<public-ip>
```

Answer `yes` to the host-key question the first time. The user is always
`guix`.

If it says `Permission denied (publickey)`:

- the key pasted in step 6 is not the one this computer uses (check
  `~/.ssh/id_ed25519.pub`), or
- you logged in too soon; wait a minute and retry.

If it **times out** instead, see [It does not answer](#it-does-not-answer).

## 8. Your host name, timezone and login shell

The image ships with host name `guix-oracle`, timezone `America/New_York` and
bash for everyone. Change them. A fresh system has no `git`, so borrow one
for the clone:

```sh
guix shell git -- git clone https://github.com/durantschoon/guix-platform-install
cd guix-platform-install
guile --no-auto-compile -s oracle/postinstall/preferences.scm
```

It asks for a host name, a timezone (e.g. `Europe/Berlin`) and a shell (bash,
zsh or fish), shows exactly what it will change, takes a backup, and then
**offers** to run `guix system reconfigure`. On a 1 GB machine that takes a
long time and uses the swap file. Let it finish. Log out and back in
afterwards for a new shell to take effect.

The account name `guix` cannot be changed, deliberately: renaming it would
orphan the key you log in with.

## 9. Load your own configuration

This is what makes it *your* machine. Run on the instance:

```sh
wget -qO- https://raw.githubusercontent.com/durantschoon/guix-platform-install/main/postinstall/recipes/add/personal-config.scm \
  | guile --no-auto-compile -s /dev/stdin
```

It asks for the URL of your configuration (dotfiles) repository, installs
`git`, makes a **second** SSH key, and pauses while you add that key to your
GitHub (or other forge) account. This key lets the instance reach your
repository, the opposite direction from the key in step 1. Then it clones
your repository and runs what that repository declares.

What it runs is declared by a `guix-personal.scm` file at the root of your
repository. If you do not have one yet, here is a minimal starting point:

```scheme
(personal-config
  (version 1)
  (name "my-config")
  (description "My settings for a new Guix machine")

  ;; Installed into your user profile before any step runs.
  (requires "git" "make")

  (steps
    (step (name "install")
          (run "make install")          ; whatever sets up your dotfiles
          (description "Link my dotfiles into $HOME")
          (default? #t))))
```

Without one, the script still clones the repository and offers whatever it
can find (a `Makefile` target, a `bootstrap.sh`, a `home-configuration.scm`).
The full format, including how to check the file before you need it, is in
[PERSONAL_CONFIG_CONTRACT.md](PERSONAL_CONFIG_CONTRACT.md).

If you have no configuration repository at all, stop after step 8: you have
a working Guix System. The [Guix manual](https://guix.gnu.org/manual/) is
the next stop, and `guix install <package>` adds software for your user
without root.

---

## Living with a 1 GB machine

- **`guix pull` and reconfigures are slow** and lean on the 2 GB swap file the
  image creates. Start them and let them run. Running them in `tmux` or `screen`
  means a dropped SSH connection does not kill them (`guix install tmux`).
- **Free limit: two E2.1.Micro instances per account.** A third fails with
  `LimitExceeded`. That is the limit, not a capacity problem.
- **Every change is a new generation.** If a `guix system reconfigure` breaks
  something, `sudo guix system roll-back` and a reboot (or picking the older
  entry in the GRUB menu on the serial console) brings the previous system
  back.

## When something goes wrong

### Out of host capacity

`Out of host capacity` when you click **Create** means Oracle has no free
hardware in that availability domain right now. It is not your mistake. Try
another availability domain, or try again later (hours, sometimes a day). The
ARM shape often suggested for this does **not** help here, because this image
is x86-64 only.

### It does not answer

`ssh` times out (rather than refusing the key):

1. The instance is **Running** and has a **public** IP.
2. The subnet's security list allows TCP 22 from `0.0.0.0/0` (step 6).
3. The subnet's route table sends `0.0.0.0/0` to an internet gateway (the
   wizard does this; a hand-made VCN may not).

### It does not boot

Instance page → **Console connection** (the serial console). The image
puts the GRUB menu and a login prompt there for this moment. Usual causes,
most likely first:

1. The image was imported with launch mode **Native** instead of
   **Paravirtualized** (step 5). Import it again; the instance cannot be
   fixed in place.
2. A corrupted upload: check the checksum (step 3) and upload again.

More detail: [../oracle/README.md](../oracle/README.md#if-it-does-not-boot)
and [../oracle/postinstall/README.md](../oracle/postinstall/README.md).

---

## What is still to do

- **Per-OS walkthroughs or screenshot sets: macOS, Windows and Linux.** The
  user-side steps (1, 3, 7) differ by operating system. Planned: one version per
  system, or one shared console walkthrough with an OS-specific companion for
  the SSH key, checksum and login. Which Linux to show is undecided.
  Screenshots go in [`web/screenshots/`](../web/screenshots/README.md),
  redacted as that file describes.
- **Console screenshots**: at least the import dialog (step 5) and the
  **Add SSH keys** box (step 6), as already specified in
  `web/screenshots/README.md`.
- **A newcomer run**: someone follows this page exactly, on a fresh account,
  and every mismatch with the live console gets fixed here.
- **`web/index.html`** says the security list does not allow port 22 by default
  and suggests the ARM shape for capacity problems. Both conflict with this page
  (the wizard's default list usually includes port 22; the image does not boot on
  ARM). Reconcile them after the newcomer run.
