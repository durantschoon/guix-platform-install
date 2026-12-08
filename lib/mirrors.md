# Mirror Configuration for Guix Installations

The Go installer picks Git and substitute mirrors by region. The logic lives
in `lib/mirrors.go` (pure functions plus one entry point, `ResolveMirrors`);
the reasons behind each choice are in `lib/mirrors_purpose.txt`.

It was first written as `lib/mirrors.sh`, deleted in `289c2dd` when the
installer moved to Go without porting it, and restored in Go afterwards.

## What It Changes

For the `cloudzy`, `framework` and `framework-dual` installers:

- **`guix pull --url`** in step 4, when `RUN_GUIX_PULL` is set.
- **`--substitute-urls`** on every `guix system init`, `guix system build` and
  `guix build` the installer runs, and in the manual-retry helper script.
  Where the nonguix server is used, `https://substitutes.nonguix.org` stays
  first and the region's list follows.
- **Channel URLs** in the `channels.scm` the installer writes
  (`~/channels.scm`, `~/.config/guix/channels.scm`).
- **framework-dual only:** the generated `/etc/config.scm` carries the same
  channel URLs and the same substitute list in its `guix-service-type`, so
  the installed system keeps using the mirrors. The `cloudzy` and `framework`
  system configs do not (yet) carry substitute mirrors.
- **The install receipt** (`/var/log/guix-install/install-receipt.txt`) lists
  the substitute servers actually used.

A mirror only changes where the same signed history is fetched from. Pinned
commits and channel introductions never change, and no signing key is added:
the substitute mirrors serve narinfos signed by the official build farms,
whose keys Guix already trusts.

## Supported Regions

### Asia / China
**Region codes:** `asia`, `china`, `cn`

- Git: `https://mirror.sjtu.edu.cn/git/guix.git` (Shanghai Jiao Tong University)
- Substitutes, in order:
  - `https://mirror.sjtu.edu.cn/guix`
  - `https://mirrors.tuna.tsinghua.edu.cn/guix` (Tsinghua University;
    returned HTTP 404 for `/nix-cache-info` when probed on 2026-12-07; kept in
    the list for now. Guix is expected to fall through to the next server,
    but that has not been verified on an install)
  - `https://ci.guix.gnu.org` (fallback)
  - `https://bordeaux.guix.gnu.org` (fallback)

### Europe
**Region codes:** `europe`, `eu`

- Git: `https://git.savannah.gnu.org/git/guix.git` (official)
- Substitutes: `https://bordeaux.guix.gnu.org`, then `https://ci.guix.gnu.org`

### Americas
**Region codes:** `americas`, `us`, `na`

- Git: `https://git.savannah.gnu.org/git/guix.git` (official)
- Substitutes: `https://ci.guix.gnu.org`, then `https://bordeaux.guix.gnu.org`

### Global (default)
**Region code:** `global`

Same as Americas. These are the values the installer used before regions
existed, so global and americas installs are unchanged.

The nonguix channel URL is `https://gitlab.com/nonguix/nonguix` in every
region (no mirrors known).

Region codes are case-insensitive. Any other value (for example
`GUIX_REGION=mars` or `custom`) stops the installer with an error that lists
the accepted values; it does not silently fall back to `global`.

---

## Manual Region Selection

Set the region in the environment that launches the installer
(`lib/bootstrap-installer.sh`, which runs `lib/bootstrap-installer.scm`, which
builds and runs `run-remote-steps.go`):

```bash
export GUIX_REGION="asia"
bash lib/bootstrap-installer.sh <platform>
```

`GUIX_REGION=auto` (or unset) means auto-detect, see below.

---

## Custom Mirror Configuration

Each variable overrides one field, on top of whatever region was chosen:

```bash
# Guix Git mirror (guix pull --url, guix channel URL)
export GUIX_GIT_URL="https://your-mirror.example.com/guix.git"

# Nonguix Git mirror (nonguix channel URL)
export NONGUIX_GIT_URL="https://your-mirror.example.com/nonguix.git"

# Substitute servers: space-separated, replaces the region's whole list
export GUIX_SUBSTITUTE_URLS="https://your-mirror.example.com/substitutes https://ci.guix.gnu.org"
```

An empty value changes nothing. Setting only `GUIX_GIT_URL` changes only the
Guix URL; the old shell script needed both Git variables set before it honoured
either. `SUBSTITUTE_URLS` (the old name) is not read; use
`GUIX_SUBSTITUTE_URLS`.

A custom substitute server must serve substitutes signed by a key Guix already
trusts (the official build farms' keys, or nonguix's); the installer does not
authorize new keys.

---

## Auto-Detection

If `GUIX_REGION` is unset, empty or `auto`, the region comes from the
timezone: `TIMEZONE` first, then `/etc/timezone`, then `TZ`.

| Timezone | Detected Region |
|----------|-----------------|
| `Asia/Shanghai`, `Asia/Hong_Kong`, `Asia/Tokyo`, `Asia/Seoul`, `Asia/Singapore` | `asia` |
| `Europe/*`, `Africa/*` | `europe` |
| `America/*`, `US/*` | `americas` |
| anything else, or no timezone found | `global` |

Only those five Asian timezones match; for example `Asia/Taipei` is `global`.
Set `GUIX_REGION` explicitly if the table does not fit you.

---

## Seeing Which Mirrors Are Used

At the start of system init (step 4) the installer logs one line:

```
[INFO] Mirrors: region=asia (detected from Asia/Shanghai) guix=https://mirror.sjtu.edu.cn/git/guix.git nonguix=https://gitlab.com/nonguix/nonguix.git substitutes=https://mirror.sjtu.edu.cn/guix https://mirrors.tuna.tsinghua.edu.cn/guix https://ci.guix.gnu.org https://bordeaux.guix.gnu.org
```

Step 4's "Environment variables used by this step" listing also shows
`GUIX_REGION`, `GUIX_GIT_URL`, `NONGUIX_GIT_URL` and `GUIX_SUBSTITUTE_URLS`
with their resolved values.

Without installing anything, from a checkout:

```bash
go test ./lib/ -run TestMirrorResolutionDemo -v
```

The demo prints the `[INFO] Mirrors:` line for three scenarios it sets up
itself: `GUIX_REGION=asia`, `TIMEZONE=Europe/Paris` with auto, and no mirror
variables set (which falls back to `/etc/timezone` or `TZ`).

---

## Known Mirrors

### Chinese Mirrors

**Shanghai Jiao Tong University (SJTU)**
- Git: `https://mirror.sjtu.edu.cn/git/guix.git`
- Substitutes: `https://mirror.sjtu.edu.cn/guix`
- Documentation: https://mirror.sjtu.edu.cn/

**Tsinghua University (TUNA)**
- Substitutes: `https://mirrors.tuna.tsinghua.edu.cn/guix`
- Documentation: https://mirrors.tuna.tsinghua.edu.cn/

### Official

**GNU Savannah**
- Git: `https://git.savannah.gnu.org/git/guix.git`

**CI build farm**
- Substitutes: `https://ci.guix.gnu.org`

**Bordeaux build farm**
- Substitutes: `https://bordeaux.guix.gnu.org`

### Nonguix

**GitLab**
- Git: `https://gitlab.com/nonguix/nonguix.git`
- Substitutes: `https://substitutes.nonguix.org`

---

## Adding a Mirror or Region

1. Add the URL to `MirrorsFor` in `lib/mirrors.go` (and, for a new region, a
   `Region` constant, a `ParseRegion` case and a `RegionFromTimezone` row).
2. Update the table test `TestMirrorsFor_MatchesOldMirrorsSh` in
   `lib/mirrors_test.go` and the reasoning in `lib/mirrors_purpose.txt`.
3. Probe it first: `curl -sS -m 20 -o /dev/null -w '%{http_code}' <url>/nix-cache-info`
   for substitutes, `git ls-remote --heads <url>` for Git.
4. Only add substitute mirrors that serve officially signed narinfos.

---

## Troubleshooting

### Mirror is slow or unreachable

Pick another region, or override the list:

```bash
export GUIX_REGION="global"
# or
export GUIX_SUBSTITUTE_URLS="https://ci.guix.gnu.org https://bordeaux.guix.gnu.org"
```

### Wrong region detected

Check the `[INFO] Mirrors:` line, then set `GUIX_REGION` explicitly.

### "unknown GUIX_REGION"

The value is not one of `auto`, `global`, `americas`/`us`/`na`,
`europe`/`eu`, `asia`/`china`/`cn`. Fix or unset it.

---

## Peer-to-Peer Substitutes: GIPS (IPFS Swarm)

In addition to traditional centralized HTTP substitute mirrors (`ci.guix.gnu.org`, `bordeaux.guix.gnu.org`), this repository supports **GIPS (GNU Guix IPFS Package Substitutes)**.

GIPS distributes substitute binaries over a local IPFS swarm with GNS addressing, transitive web-of-trust capability delegation, and offline snapshot distribution.

### When to use GIPS
- **Personal multi-machine synchronization:** Share binaries built on your desktop/laptop directly with your cloud VPS (Oracle / Cloudzy) over IPFS without maintaining public build farms or VPNs.
- **Resilience:** Fall back to peer-to-peer substitute mirrors during upstream build farm outages or rate limits.
- **Offline & reproducible environments:** Distribute frozen snapshot manifests (.tar bundles or CIDs) across nodes.

### Enabling GIPS Substitutes
Run the post-install recipe:
```bash
guile -s postinstall/recipes/add/gips.scm
```
Then configure your `guix-daemon` to include `http://127.0.0.1:8080`:
```bash
guix-daemon --substitute-urls="http://127.0.0.1:8080 https://ci.guix.gnu.org"
```

---

## References

- [Guix Substitute Servers](https://guix.gnu.org/manual/en/html_node/Substitutes.html)
- [Guix Channels](https://guix.gnu.org/manual/en/html_node/Channels.html)
- [Nonguix Channel](https://gitlab.com/nonguix/nonguix)
- [SJTU Mirror Help](https://mirror.sjtu.edu.cn/)
- [TUNA Mirror Help](https://mirrors.tuna.tsinghua.edu.cn/)
- [GIPS Documentation](../gips/README.md)
