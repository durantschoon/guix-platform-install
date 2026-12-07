# Capturing screenshots for the newcomer walkthrough, per OS

Capture plan for [docs/ORACLE_NEWCOMER_WALKTHROUGH.md](../../docs/ORACLE_NEWCOMER_WALKTHROUGH.md).
Read [README.md](README.md) in this directory first: its **redaction list
applies to every image here**. The page is public.

## What actually differs between the three systems

Most of the walkthrough happens in Oracle's web console, which looks the same
in any browser on any OS. **Capture the console screens once.** Only the steps
on the user's own computer differ:

| Step | macOS | Windows 10/11 | Linux |
|---|---|---|---|
| Open a terminal | Terminal (Spotlight → "Terminal") | **PowerShell** or Windows Terminal (not `cmd.exe`) | the desktop's terminal |
| 1. Make a key | `ssh-keygen -t ed25519` | same command, key lands in `C:\Users\<you>\.ssh\` | same as macOS |
| 1. Copy the public key | `pbcopy < ~/.ssh/id_ed25519.pub` | `Get-Content $env:USERPROFILE\.ssh\id_ed25519.pub \| Set-Clipboard` | `wl-copy < ~/.ssh/id_ed25519.pub` (Wayland) or `xclip -sel clip < ...` (X11) |
| 3. Checksum | `shasum -a 256 <file>` | `Get-FileHash <file> -Algorithm SHA256` (upper-case output) | `sha256sum <file>` |
| 3. Where the download went | `~/Downloads` | `C:\Users\<you>\Downloads` | `~/Downloads` |
| 7. First `ssh` | host-key prompt | same prompt; may first need the OpenSSH client feature (see below) | same as macOS |

**So:** one shared console set plus a **small companion per OS** (about 4
screenshots each) is enough. Three full walkthroughs would repeat the same
twenty console screens three times.

## A. Shared console set: capture once, any OS

Use a **fresh Oracle account** if possible. That is also the newcomer test
run, and an existing tenancy shows instances, buckets and compartments a
newcomer will not have. Crop to the page content; no browser chrome.

| File | Screen | Must be visible |
|---|---|---|
| `console-01-signup-region.png` | sign-up form, home region field | the region selector and the "cannot be changed" wording |
| `console-02-bucket-create.png` | Storage → Buckets → Create Bucket | name field, Standard tier, compartment selector |
| `console-03-upload.png` | bucket → Objects → Upload, file chosen | file name `guix-oracle-generic.qcow2` |
| `import-image.png` *(already specified)* | Compute → Custom Images → Import image | **Image type QCOW2**, **Launch mode Paravirtualized**, the bucket/object source; the OS dropdown with what you picked (fills in the walkthrough's vague "generic Linux option") |
| `console-05-image-available.png` | custom image list | state **Available** |
| `console-06-vcn-wizard.png` | Start VCN Wizard dialog | **Create VCN with Internet Connectivity** selected |
| `console-07-ingress-22.png` | Default Security List → Ingress Rules | the `0.0.0.0/0` TCP **22** row (settles whether the wizard adds it, which the walkthrough and `web/index.html` disagree on) |
| `console-08-image-shape.png` | Create instance → Image and shape | custom image `guix-oracle`, shape **VM.Standard.E2.1.Micro**, "Always Free-eligible" label |
| `console-09-shape-picker.png` | Change shape dialog | the **Specialty and previous generation** tab with E2.1.Micro, so people do not pick an ARM shape |
| `add-ssh-keys.png` *(already specified)* | Create instance → Add SSH keys | **Paste public keys** selected, a public key in the box |
| `console-11-public-ip.png` | instance details | **Running**, the Public IP field (**blur the address**) |
| `console-12-serial-console.png` *(optional)* | Console connection | where to find it; useful for "it does not boot" |

Also write down, while you are there, every menu name that differs from the
walkthrough text. Those are the fixes for the newcomer run.

## B. Per-OS companion: about 4 screenshots each

Same four moments on each system, so the three sets line up side by side.
Use a terminal at a readable size (about 100×30, 14pt+), light theme, a short
prompt (`PS1='$ '`, or `function prompt {'PS> '}` in PowerShell), and a
throwaway user name so no real name shows in paths.

| File (`<os>` = `macos`, `windows`, `linux`) | Moment | Must be visible |
|---|---|---|
| `<os>-01-terminal.png` | opening the terminal | how to find it: Spotlight / Start menu / app launcher |
| `<os>-02-keygen.png` | `ssh-keygen -t ed25519` finished | the default path prompt, the passphrase prompt, the **`.pub` path** printed at the end |
| `<os>-03-copy-key.png` | printing or copying the public key | the `ssh-ed25519 AAAA...` line (safe to show), and the copy-to-clipboard command |
| `<os>-04-checksum.png` | checksum of the download | the command and a hash **matching** the published one; on Windows note the upper case |
| `<os>-05-first-ssh.png` | first `ssh guix@<ip>` | the host-key `yes/no` prompt and the Guix login banner (**blur the IP**) |

### Per-system things to make sure are shown

**macOS**
- Terminal found via Spotlight. Many newcomers have never opened it.
- `shasum -a 256`. macOS has no `sha256sum` by default, and people copy
  Linux commands.
- If `ssh-add`/the keychain prompts for the passphrase, show that dialog
  once.

**Windows**
- Use **PowerShell**, not Command Prompt. `Get-Content`, `Get-FileHash` and
  `$env:USERPROFILE` do not exist in `cmd.exe`.
- If `ssh` is "not recognized": Settings → System → Optional features →
  **OpenSSH Client**. Screenshot that page. It is the one Windows-only
  failure.
- The key path `C:\Users\<you>\.ssh\id_ed25519.pub`, since `~` is not obvious
  to Windows users.
- `Get-FileHash` prints upper case; show the match anyway so nobody thinks
  it failed.
- Optional: **Windows Terminal** if installed (nicer for the long reconfigure);
  PuTTY is deliberately not covered.

**Linux**
- Pick **one** distribution and say which (Ubuntu or Pop!_OS are the likely
  audience). Other desktops differ only in how to open the terminal.
- The clipboard command depends on Wayland vs X11 (`wl-copy` vs `xclip`);
  show which one applies, or just `cat` the key and select it with the mouse.
- Usually nothing to install: `ssh` and `sha256sum` are present. If the distro
  lacks `ssh`, show the one-line package install.

## C. Over-SSH steps (8, 9): capture once

These run on the Guix instance and look the same from any OS.

| File | Must be visible |
|---|---|
| `guix-08-preferences.png` | `preferences.scm` asking host name / timezone / shell, and the change summary |
| `guix-09-personal-config-key.png` | the pause where it prints the **second** key and waits for it to be added on GitHub |

## Saving and naming

- PNG, each under ~300 KB if you can (`pngquant` or `oxipng` shrink them).
- Exact names above, in this directory. Then say so, and the walkthrough and
  `web/index.html` get the markup and the per-OS companions.
- Redact per [README.md](README.md): OCIDs, namespace, account name/email,
  public IPs, any pre-authenticated request URL. Public keys are fine.
