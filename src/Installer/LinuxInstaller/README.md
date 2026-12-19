# Purple Pen Linux Installer

Builds `.deb`, `.rpm` and AppImage distributions of Purple Pen for Linux.

```bash
./build-linux-packages.sh
```

Output lands in `output/`:

```
output/purplepen_4.0.0~beta1-1_amd64.deb
output/purplepen-4.0.0~beta1-1.x86_64.rpm
output/PurplePen-4.0.0~beta1-x86_64.AppImage
```

All three install a **self-contained** build, so the target machine does not
need .NET installed. All three are built from one staged tree, so they ship
byte-identical application content and a bug cannot appear in one format but
not the others.

## Files

| File | Purpose |
|---|---|
| `build-linux-packages.sh` | The build script. Run this. |
| `publish-linux-repos.sh` | Files the built packages into signed apt and dnf repositories, publishes the AppImage, and records everything in the download tree's `manifest.json`. Run this after the build, when releasing. |
| `config.sh` | Settings — package identity, dependencies, architecture, versioning, AppImage options, and repository publishing. Every value can be overridden by an environment variable of the same name. |
| `purplepen-archive-keyring.asc` | The **public** half of the repository signing key, shipped inside the packages so they can configure the repository. Safe in version control; the build fails if it does not match `SIGNING_KEY_FINGERPRINT`. |
| `publish-exclude.txt` | rsync exclusion list controlling exactly which published files go into the packages. |
| `default_message.txt` | The release notes recorded for a packaged installation, which has to update through apt or dnf rather than from inside Purple Pen. |
| `purplepen.desktop.template` | Desktop menu entry. |
| `purplepen-mime.xml.template` | shared-mime-info definition registering `.ppen` files. |
| `AppRun.template` | The AppImage entry point, which sets up the bundled-library path. |
| `purplepen.appdata.xml.template` | AppStream metadata, so software centres and AppImage managers can describe the application. |

Templates use at-sign-delimited tokens that the script substitutes; it fails
the build if any are left over.

`build/` (staging) and `output/` are generated and git-ignored.

## Prerequisites

| Tool | Needed for | Install |
|---|---|---|
| .NET 10 SDK | always | [dotnet install docs](https://learn.microsoft.com/dotnet/core/install/linux) |
| `rsync`, `dpkg-deb` | the `.deb` | base system on Debian/Ubuntu; `dpkg` package elsewhere |
| `rpmbuild` | the `.rpm` | `sudo apt install rpm` / `sudo dnf install rpm-build` |
| `curl`, `ldconfig` | the AppImage | base system |
| `desktop-file-validate` | recommended | `desktop-file-utils` — the build validates both menu entries when present |
| `appstreamcli` | recommended | `appstream` — the build validates the AppStream metadata with it. Without it the file is only checked for being well-formed XML (`xmllint` or `python3`, whichever is present) |
| `lintian` | optional | reports Debian policy notes, informational only |
| `apt-ftparchive`, `createrepo_c`, `rpmsign`, `gpg` | publishing repositories | `sudo apt install apt-utils gnupg createrepo-c rpm xz-utils` — only needed by `publish-linux-repos.sh`, not by the build |

You do **not** need a Fedora machine to build the `.rpm`; `rpmbuild` runs fine
on Debian and Ubuntu.

`appimagetool` is fetched automatically on first use and cached in
`~/.cache/purplepen-linuxinstaller`. The version and a per-architecture SHA-256
are pinned in `config.sh`, and the download is refused if the hash does not
match — a git tag can be moved and a release asset can be replaced, so the hash
is the only thing that actually pins what gets executed. Set `APPIMAGETOOL` to
use a copy you already have, or `--skip-appimage` to build without it.

**The AppImage build needs network access even when appimagetool is cached.**
appimagetool downloads its type-2 runtime from the AppImage project on every
run. Pre-fetch it and set `APPIMAGE_RUNTIME_FILE` to build offline — see that
setting in `config.sh`.

## Building from Windows via WSL

The script must run inside WSL, not from PowerShell:

```bash
wsl bash ./build-linux-packages.sh
```

Two things about a Windows checkout are worth knowing, because both were hit
while developing this and neither fails in an obvious way.

**Permissions cannot be stored on a Windows drive.** `/mnt/d` is mounted 9p
without the `metadata` option, so every file reports mode `0777` and `chmod` is
silently ignored. Staging a package there produces one that installs
world-writable files — including a world-writable executable, which is a local
privilege escalation on every machine that installs it. The script detects this
by creating a probe file, chmod-ing it and reading the mode back; when the check
fails it stages under `$TMPDIR` instead and says so. The finished packages are
still copied to `output/` either way. `BUILD_DIR` overrides the choice.

The build also sets every payload file's mode explicitly, from its *content*
rather than its name or current bits: ELF binaries get `0755`, everything else
`0644`. That makes the result identical no matter which filesystem it was
staged on, and the finished packages are re-inspected for stray writable files
before the build is allowed to succeed.

**`obj/` is shared with the Windows build.** If Visual Studio wrote
`obj/project.assets.json`, the file names a fallback package folder that does
not exist in WSL, and a build that skips restore dies well into the publish:

```
error MSB4018: Unable to find fallback package folder
'C:\Program Files (x86)\Microsoft Visual Studio\Shared\NuGetPackages'
```

The script restores AvPurplePen and its referenced projects explicitly up front
so this cannot happen. The cost is that alternating between a Windows build and
a WSL build makes each one re-restore; that is a few seconds, not a failure.

## What the script does

1. **Restore + publish** — `dotnet publish` of `AvPurplePen.csproj` in Release
   for `net10.0` / `linux-x64`, self-contained, into the project's usual
   publish directory.
2. **Stage** — `rsync --archive --delete --delete-excluded
   --exclude-from=publish-exclude.txt` into `build/payload`. This is where you
   control the package's contents.
3. **Normalize permissions** — ELF binaries to `0755`, everything else `0644`,
   decided by reading each file's magic number.
4. **Assemble** — builds `build/tree` as the exact filesystem to be installed:
   the payload at `/opt/purplepen`, a `/usr/bin/purplepen` symlink, icons,
   the desktop entry, the MIME definition, the Roboto fonts and a copyright
   file.
5. **Package** — `dpkg-deb --root-owner-group --build` for the `.deb`,
   `rpmbuild` against a generated spec for the `.rpm`, and `appimagetool` over
   an AppDir for the AppImage, all from that one tree.
6. **Verify** — reads all three finished artifacts back and fails on a
   non-executable apphost, a writable file, a non-root owner, a missing symlink
   or desktop entry, a version mismatch, bundled libraries leaking into RPM
   `Provides`, a bad AppImage magic number, or missing AppImage desktop
   integration.

## Iterating

```bash
./build-linux-packages.sh --skip-publish --deb-only
```

| Option | Effect |
|---|---|
| `--skip-publish` | Reuse the existing publish output. |
| `--deb-only` | Build only the `.deb`. |
| `--rpm-only` | Build only the `.rpm`. |
| `--appimage-only` | Build only the AppImage. |
| `--skip-appimage` | Build the `.deb` and `.rpm` only. Useful when offline. |
| `--skip-verify` | Do not inspect the finished artifacts. Not recommended. |
| `--show-deps` | List the shared libraries the payload links against and which package provides each, then exit. |

## Installing and removing

```bash
sudo apt install ./output/purplepen_4.0.0~beta1-1_amd64.deb
sudo dnf install ./output/purplepen-4.0.0~beta1-1.x86_64.rpm
```

Use `apt install ./file.deb` rather than `dpkg -i`: `dpkg` does not resolve
dependencies, so it leaves the package unconfigured if anything is missing.

```bash
sudo apt remove purplepen
sudo dnf remove purplepen
```

After installing, `purplepen` is on `PATH`, Purple Pen appears in the
applications menu, and double-clicking a `.ppen` file opens it.

## The packages configure the repository themselves

A user's first install is a `.deb` or `.rpm` downloaded from the web site.
Installing it configures the matching repository, so every update after that
arrives through their own package manager. Chrome, VS Code and Docker all ship
this way. Set `SETUP_REPO=false` to build a package that installs the
application and nothing else.

**A prerelease package subscribes to both channels; a release package subscribes
to `stable` only.** That asymmetry is deliberate. The beta pool holds only
prereleases, so a package pointed at `beta` alone would leave a tester sitting on
`4.0.0~rc1` forever — `4.0.0` lands in the stable pool, which they are not
watching. Subscribed to both, they are offered the release, and installing it
rewrites their configuration to `stable` only, so they graduate off the beta
channel by the ordinary act of taking the update. The channel follows from the
tilde in the version, the same test `publish-linux-repos.sh` uses to decide which
pool a package goes into; `REPO_CHANNEL` overrides it.

### What ships, and what is written at install time

The packages carry the public key in both forms under `/usr/share/keyrings/` —
dearmored for apt's `Signed-By:`, armored for `rpm --import` and dnf's
`gpgkey=`. Under `/usr` rather than `/etc`, so neither package has to treat it as
a config file.

The repository configuration itself is **not** shipped. It is written by the
`postinst` / `%post`. Shipping it would make it a dpkg conffile that prompts the
user mid-upgrade if they had edited it, and would put it inside the AppImage,
which is built from the same install tree and must configure nothing. (The
AppImage also has the keyring stripped out, and the build fails if it does not.)

### Who owns the file afterwards

The generated file carries a marker comment on its first line. While that line is
there the package owns the file and rewrites it on every install — which is what
makes switching channels work, since installing the other package rewrites it.
Delete the line and the package never touches the file again.

The file is removed on `remove`, not only on `purge`. The keyring is an ordinary
package file and disappears on `remove`, so a sources file left pointing at it
would make every later `apt update` fail with "the following signatures couldn't
be verified" — a broken system from having once installed Purple Pen. That bug is
live in VS Code's packaging today.

### Testing the maintainer scripts without root

The generated scripts honour `DPKG_ROOT`, which dpkg sets when installing into a
directory other than `/`. That makes the whole state machine drivable against a
temporary directory:

```bash
dpkg-deb -e output/purplepen_*.deb /tmp/ctrl
DPKG_ROOT=/tmp/root sh /tmp/ctrl/postinst configure
```

## Publishing to the apt and dnf repositories

Downloading a file by hand gets a user one version and no upgrade path.
`publish-linux-repos.sh` takes the packages in `output/` and files them into a
signed apt repository and a signed dnf repository, so that `apt install
purplepen` works and updates arrive with the rest of the system.

The same run also publishes the AppImage, which belongs to no package manager,
and records all of it in the download tree's `manifest.json` — the file Purple
Pen reads to find out whether a newer version exists. See *The update manifest*
below.

```bash
sudo apt install apt-utils gnupg createrepo-c rpm xz-utils
./publish-linux-repos.sh ~/ppdownload /mnt/e/PurplePenSigning
```

The first argument is the publishing directory, the second the directory holding
the GPG signing key — normally the USB drive. Nothing is ever written to the key
directory, and the secret key is never copied into the publishing directory: it
is imported into a throwaway keyring under `$TMPDIR` that is shredded when the
script exits.

`--dry-run` reports what would be published and where without writing anything
or asking for the passphrase. Run it first.

### What comes out

```
~/ppdownload/
├── root/          upload this to the web site
│   ├── manifest.json                          update manifest, shared with the
│   │                                          Windows and macOS builds
│   └── linux/
│       ├── purplepen-archive-keyring.asc      the public key users install
│       ├── README.md                          generated install instructions
│       ├── deb/       pool/<channel>/… and dists/<channel>/…
│       ├── rpm/       purplepen.repo and <channel>/<arch>/…
│       └── appimage/  <arch>/PurplePen-<version>-linux-<arch>.AppImage
└── data/          do NOT upload this
```

Windows and macOS publish into this same tree — see
`Innosetup/publish-setup.bat` and `Installer/MacInstaller/publish-mac-app.sh`,
which put their installers under `windows/` and `mac/` and write their entries
into the same `manifest.json`.

`data/` holds the index cache and a log of what was published. Nothing in it is
secret and nothing is irreplaceable — the repositories can be rebuilt from the
packages in `root/` alone — but it does not belong on a web server.

The generated `root/linux/README.md` carries the copy-paste setup commands for
both package managers. It is generated from `config.sh` on every run, so its
URLs and key fingerprint cannot drift from what the repository actually holds.

### Channels

Packages go to the `beta` channel if their version carries a prerelease marker
(the tilde in `4.0.0~beta1`) and to `stable` otherwise, so the channel follows
from `VersionNumber.cs` with nothing to remember. `--channel` overrides it.

The two channels are independent and additive rather than nested: someone who
wants betas subscribes to both, exactly as Debian's backports and Fedora's
`updates-testing` work. The `.repo` file ships the beta section disabled, so a
single file can be given to everyone.

### The update manifest

`root/manifest.json` is what a running copy of Purple Pen reads to find out
whether a newer version exists. Each entry is added or replaced on its own, so
the three platforms' publish scripts never have to be run together or in any
particular order.

Linux gets **two** entries, because a Linux installation is one of two rather
different things:

| Platform | What it is | What the entry offers |
|---|---|---|
| `linux-x64` | installed from the `.deb` or `.rpm` | release notes and **no download** |
| `linux-appimage-x64` | running from an AppImage | the AppImage published above |

The split is not cosmetic. A packaged installation belongs to apt or dnf, and
replacing those files from inside the application would leave the package
manager describing a version that is no longer on disk — so that entry carries
nothing but the text in `default_message.txt`, telling the user to update the
way they installed. An AppImage belongs to nobody but whoever downloaded it, so
Purple Pen fetches a newer one and moves it over the running file.
`UpdateManager.GetPlatformName` reports which of the two it is, so neither is
ever offered the update it cannot use.

The version and title in both entries — `4.0.0.210`, "Purple Pen 4.0.0 Beta 1" —
are read out of `PurplePenCore.dll`, extracted from one of the packages being
published, by the same `Installer/GetVersion.cs` that the Windows and macOS
scripts use. Nothing converts `4.0.0~beta1` back into a four-part version
number, and nothing composes that title a second time.

Because the manifest names one version per platform, everything in `output/` has
to be one release: two builds side by side stop the run rather than publishing
files that the manifest does not mention. An AppImage is required for the same
reason — its entry has to name a file that exists — so `--deb-only` and
`--rpm-only` publish it too. Set `MANIFEST_MESSAGE_FILE` for a release that
needs to say something other than the default.

### How the two repositories differ

Worth knowing before debugging one of them, because the trust models are
mirror images.

In an **apt repository** the `.deb` files are *not* signed. `dists/<channel>/`
holds an index of every package with its SHA256, and one GPG signature over the
`Release` file covers that index — signature → `Release` → `Packages` checksums
→ package checksums. Breaking any link breaks the chain.

In a **dnf repository** each `.rpm` carries its own signature inside the package
header, put there by `rpmsign`, and the generated `repodata/` gets a separate
detached signature over `repomd.xml`. dnf checks both, which is why the `.repo`
file sets `gpgcheck=1` and `repo_gpgcheck=1`.

So an RPM is signed in the repository, not in `output/` — signing rewrites the
file, and the build output is left untouched.

### Things that bite

**The passphrase is asked for exactly once**, then handed to gpg through a
loopback pinentry. That is not a shortcut: `rpmsign` runs gpg without any way to
prompt, so a protected key otherwise fails outright. Set
`SIGNING_PASSPHRASE_FILE` to run unattended.

**`rpmsign` cannot be handed a file name containing a space.** It signs nothing
itself — it expands rpm's `%__gpg_sign_cmd` macro and runs the result — and that
macro does not quote the file names it passes to gpg. rpm 4.17's ends `-sbo
%{__signature_filename} %{__plaintext_filename}`, quoting only the key name, so
a publishing directory such as `OneDrive/Purple Pen/Downloads` reaches gpg as
two truncated paths and fails with `No such file or directory`. Each `.rpm` is
therefore signed in the scratch directory and copied into the tree afterwards,
which also means a failure leaves nothing unsigned in the published tree. The
one requirement this puts on the machine is that `TMPDIR` must not contain a
space either; the script checks and says so.

**`rpmsign` is broken out of the box on Ubuntu.** Ubuntu's `rpm` package
hardcodes the gpg path to `/usr/bin/gpg2`, and Ubuntu's `gnupg` package installs
only `/usr/bin/gpg`, so signing fails with `Could not exec gpg: No such file or
directory`. The script overrides the path, so this is handled — but it is worth
knowing if you ever sign an RPM by hand.

**Old versions are kept.** Nothing is pruned, so the direct download URL of
every package ever published keeps working. That is deliberate: the pool is also
the download site.

**Republishing one version twice needs `AlwaysStat`, which is why it is set.**
`apt-ftparchive` will not even stat a package it already holds a `--db` cache
entry for, so rebuilding `4.0.0~beta1-1` and publishing it again would index the
*previous* build's size and checksums while the pool holds the new file — and
every download would then fail its hash check. `APT::FTPArchive::AlwaysStat` is
passed on every run to stop that; apt defaults it off on the grounds that
republishing a version is not recommended. The check is on mtime, which is why
nothing here preserves timestamps when staging.

The dnf side has no equivalent trap: `createrepo_c --update` re-reads a package
whose size or mtime changed, and `stage_and_sign_rpms` compares `%{PKGID}` so a
genuine rebuild is re-signed rather than skipped.

Even with all that correct, republishing a version is worth avoiding: apt and
dnf both compare version strings, so nobody who already installed
`4.0.0~beta1-1` is *offered* the rebuild, and any CDN or `apt-cacher-ng` in the
way may go on serving the old bytes from the same URL. Bumping `PACKAGE_RELEASE`
to 2 — giving `4.0.0~beta1-2` — costs nothing and avoids both.

**The AppImage is renamed on the way in.** `output/` holds
`PurplePen-4.0.0~beta1-x86_64.AppImage`; the tree gets
`PurplePen-4.0.0-beta1-linux-x64.AppImage`. A tilde has no business in a URL,
and the architecture is spelled the way the manifest and the rest of the
download tree spell it — matching `PurplePen-4.0.0-beta1-osx-arm64.dmg` sitting
beside it.

**The script only prepares the directory.** Getting `root/` onto the web site is
a separate step.

## The AppImage

A single executable file. No installation, no root, no package manager:

```bash
chmod +x PurplePen-4.0.0~beta1-x86_64.AppImage
./PurplePen-4.0.0~beta1-x86_64.AppImage
./PurplePen-4.0.0~beta1-x86_64.AppImage ~/events/national.ppen
```

Unlike the `.deb` and `.rpm`, an AppImage has no package manager watching over
it, so it keeps itself up to date: Purple Pen finds a newer AppImage in the
manifest, downloads it, and replaces its own file. See *The update manifest*
above.

### What it carries for desktop integration

An AppImage does not install anything by itself. But if the user runs an
AppImage manager — [AppImageLauncher](https://github.com/TheAssassin/AppImageLauncher),
`appimaged`, Gearlever — that tool extracts this metadata and installs it, and
then Purple Pen appears in the menu with its icon and `.ppen` files open in it.
All of it is inside the image:

| Path in the AppImage | What it gives you |
|---|---|
| `purplepen.desktop` (root) | The entry the AppImage spec requires and managers read |
| `usr/share/applications/purplepen.desktop` | Where a manager copies it from |
| `purplepen.png` (root) + `.DirIcon` | The icon managers install, and what a file manager shows for the file itself |
| `usr/share/icons/hicolor/<N>x<N>/apps/` | All 9 sizes plus the scalable SVG |
| `usr/share/mime/packages/purplepen.xml` | The `.ppen` MIME type, which is what makes the file association possible |
| `usr/share/metainfo/purplepen.appdata.xml` | AppStream data — name, summary, description, categories, homepage |

The desktop entry also carries `X-AppImage-Version`, which managers display.
This key is added *only* to the AppImage's copy; the `.deb` and `.rpm` entries
must not claim to be AppImages, and the build keeps them separate.

Note the AppStream file is named after the *desktop entry* here, not after the
component id, because that is what appimagetool looks for — it reports metadata
as missing otherwise, however correct the file inside is (verified against the
pinned appimagetool 1.9.1). The id stays reverse-DNS
(`org.purple-pen.PurplePen`, the same identity as the macOS bundle) and
`<launchable>` ties it back to the desktop entry.

**The `.deb` and `.rpm` name the same file after the component id instead**, as
AppStream requires. The two conventions cannot both be satisfied in one file
name, and the disagreement is not academic: appimagetool runs `appstreamcli` on
the AppDir, appstreamcli reports `metainfo-filename-cid-mismatch` as a
*warning*, and appimagetool treats any warning as fatal — so once `appstreamcli`
is installed, the build fails on a file that is perfectly correct.

The build therefore passes `--no-appstream` to appimagetool and validates the
metadata itself, in `render_appstream_metainfo`, against the copy whose name
AppStream is happy with. Nothing is lost: it is the same content, and validating
it once covers both copies.

Two informational findings remain, and neither fails a build, since
`appstreamcli` fails only on warnings and errors:

| Finding | Why it stays |
|---|---|
| `cid-contains-hyphen` | The component id must stay stable across releases and match the macOS bundle identifier. Renaming it would make every store treat Purple Pen as a new and unrelated application |
| `url-not-secure` | `PACKAGE_URL` is `http://purple-pen.org`. The site also serves https, so this one is fixable whenever you care to change the setting |

### What is bundled, and why that is the whole design problem

This is the one place the AppImage genuinely differs from the `.deb`/`.rpm`.
Those declare dependencies and let the package manager satisfy them. **An
AppImage has no dependency resolution at all** — anything not inside it must
already exist on the host.

The AppImage project publishes an
[excludelist](https://github.com/AppImage/pkg2appimage/blob/master/excludelist)
of libraries that must *not* be bundled because they are tied to the host's
kernel, display server or font configuration. It covers nearly everything
Purple Pen touches — glibc, libstdc++, libgcc\_s, libX11, libICE, libSM,
fontconfig, freetype, expat, uuid, zlib. Bundling those causes the failures it
is meant to prevent; fontconfig in particular is documented as making
applications hang at startup.

**ICU is the exception, and it is bundled.** It is not on the excludelist, and
it is the one dependency whose absence is *fatal rather than degrading*:

```
Couldn't find a valid ICU package installed on the system.
```

.NET aborts at startup. Purple Pen is heavily localized, so
`InvariantGlobalization` is not an acceptable escape. `AppRun` prepends the
bundled copy to `LD_LIBRARY_PATH`, which is a floor rather than an override —
and for a stronger reason than path order. .NET probes for ICU **by version
number**, trying `libicuuc.so.<N>` downwards, so a host with a newer ICU
satisfies the probe out of `ld.so.cache` before the loader is ever asked for
the bundled copy. The host's ICU wins whenever it is newer, regardless of what
`LD_LIBRARY_PATH` says, and either works.

This was verified rather than assumed. Masking the host's ICU inside a private
mount namespace and running both ways:

| | Result |
|---|---|
| Payload run directly, bundled ICU not on the path | aborts with the error above |
| Same host, run through `AppRun` | starts and runs normally |

So the bundle is both necessary and sufficient. It costs ~33 MB uncompressed
(28 MB of that is `libicudata`'s tables), which squashfs compresses to about
20 MB of the finished file.

**OpenSSL is deliberately *not* bundled** (`BUNDLE_OPENSSL=true` to change
that). Missing OpenSSL only degrades TLS — the application still starts and
every offline feature works; what breaks is the update check. Against that, a
bundled crypto library never receives security updates and can conflict with a
host's crypto policy, and every mainstream distribution ships OpenSSL.

### Which hosts it runs on

Because Purple Pen compiles **no native code** — every `.so` in the payload
comes prebuilt from Microsoft or SkiaSharp — the host requirement is fixed by
those binaries and **does not depend on the machine that built the AppImage**.
The usual AppImage advice to build inside an ancient distro does not apply.

Measured from the payload's own symbol versions:

| Requirement | Floor | First met by |
|---|---|---|
| glibc | 2.27 | Ubuntu 18.04, Debian 10, RHEL 8 |
| libstdc++ | GLIBCXX\_3.4.22 | GCC 6.1, comfortably older |

Re-measure after a .NET major upgrade with:

```bash
objdump -T build/payload/*.so | grep -o 'GLIBC_[0-9.]*' | sort -uV | tail -1
```

An AppImage mounts itself with FUSE to run. The widely repeated advice that
this needs `libfuse2` applies to the *old* AppImageKit runtime, not the type-2
runtime embedded here — **verified**: this AppImage self-mounts and runs on a
system with only `libfuse3` installed and no `libfuse.so.2` present at all.

Where FUSE genuinely is unavailable — many containers and CI runners — either
of these works without it:

```bash
./PurplePen-4.0.0~beta1-x86_64.AppImage --appimage-extract-and-run
APPIMAGE_EXTRACT_AND_RUN=1 ./PurplePen-4.0.0~beta1-x86_64.AppImage
```

The build handles the same problem for itself: appimagetool is an AppImage too,
so the script probes whether it can run and falls back to extract-and-run mode
automatically rather than failing with a confusing libfuse error.

## Install layout

```
/opt/purplepen/                                    the self-contained payload
/usr/bin/purplepen                    -> /opt/purplepen/PurplePen
/usr/share/applications/purplepen.desktop
/usr/share/metainfo/org.purple-pen.PurplePen.metainfo.xml
/usr/share/icons/hicolor/<N>x<N>/apps/purplepen.png    9 sizes, 16 to 512
/usr/share/icons/hicolor/scalable/apps/purplepen.svg
/usr/share/pixmaps/purplepen.png                       48px legacy fallback
/usr/share/mime/packages/purplepen.xml
/usr/share/fonts/truetype/purplepen/Roboto*.ttf       .deb and .rpm only
/usr/share/doc/purplepen/copyright
/usr/share/doc/purplepen/roboto-fonts-LICENSE.txt
```

`/opt` is the conventional home for third-party bundles that ship their own
runtime; it keeps ~145 MB of .NET out of `/usr/lib`, which is meant for
distribution-managed libraries.

The `metainfo` file is AppStream data: what GNOME Software, KDE Discover and
Ubuntu's App Center read to describe an installed application — its name,
summary, description and category. Without it an application still installs,
runs and appears in the menu, but shows in those tools as a bare name and icon,
or not at all. It is the same content the AppImage carries, rendered from the
same template, but named after the component id rather than after the desktop
entry: that is the AppStream convention and what distribution tooling expects,
while appimagetool insists on the other name. Both copies are checked for
well-formedness as they are written.

Note this describes Purple Pen once it is *installed*. Having it listed in those
tools before installing, straight from the apt repository, would additionally
need the repository to publish generated catalogue metadata, which
`publish-linux-repos.sh` does not do.

### The Roboto fonts

Purple Pen expects Roboto and Roboto Condensed to be installed as system fonts,
and offers to install them itself on Windows and macOS. On Linux the `.deb` and
`.rpm` install them instead: every `Roboto*.ttf` / `Roboto*.otf` in
`PurplePenCore/fonts` goes into `/usr/share/fonts/truetype/purplepen/`, where
fontconfig finds them for every user. Turn this off with `INSTALL_FONTS=false`;
the directory is `FONT_INSTALL_DIR`.

They are ordinary files owned by the package, not files a script copies in, so
the package manager keeps them right across later installs: an upgrade replaces
them and removes any no longer shipped, `remove` deletes them, and a
distribution's own Roboto package (`fonts-roboto`, `google-roboto-fonts`)
installs to a different directory, so the two never conflict. The maintainer
scripts run `fc-cache -s` afterwards: the `.deb` from `postinst` and `postrm`,
the `.rpm` from `%posttrans` (not `%post`, which on an upgrade runs before the
old version's files are erased) and from `%postun` on a real removal. Both
distributions' fontconfig packages also refresh the cache by trigger; the
explicit call covers derivatives that dropped those triggers.

The AppImage does not carry the system copy, since it installs nothing; its
users still have to install Roboto themselves. The build verifies all of this: the font count in each package,
mode `0644`, the `.rpm` owning the directory, the cache refresh in the scripts,
and the directory's absence from the AppImage.

`/usr/bin/purplepen` is a **symlink**, not a wrapper script. .NET's apphost
finds its assemblies by resolving `/proc/self/exe`, which follows symlinks, so
the application directory comes out correct with nothing in between.

## Things to be aware of

**The Debian ICU dependency is generated, and deliberately over-wide.** The
package name tracks the library soname (`libicu78`), so it moves with every ICU
release; `DEB_ICU_MIN`/`DEB_ICU_MAX` in `config.sh` generate the whole
alternation instead of anyone maintaining a list. Unsatisfiable alternatives are
free, so the range extends well past what exists. The `.rpm` is immune — RPM's
`libicu` is unversioned — and the AppImage is immune because it bundles ICU.

**Switch between the beta and release icon with `ICON_FAMILY`.**
`AvPurplePen/Assets/AppIcon` holds two families of pre-rendered PNGs. It
defaults to `PurplePenBeta`; set it to `PurplePen` for a release build:

```bash
ICON_FAMILY=PurplePen ./build-linux-packages.sh
```

Icons are installed at their native pixel sizes rather than resampled from one
large source, so hand-tuning of the small sizes is preserved. The build checks
each PNG's real width against the size its name claims, because an icon
installed into the wrong hicolor directory looks broken in exactly one place
and nowhere else. The 1024px file is deliberately skipped: hicolor has no 1024
slot, so it would land in a directory no icon lookup searches.

**The prerelease stage is folded into the version, and this matters.**
`VersionNumber.cs` holds `4.0.0.210`, whose last component encodes the release
stage rather than a build number (100s alpha, 200s beta, 300s RC, 500 stable).
Shipping that verbatim would be wrong in a way that only surfaces much later:
both dpkg and rpm sort `4.0.0.210` *after* the eventual stable `4.0.0`, so
anyone who installed the beta would never be offered the release as an upgrade.
Both systems spell "sorts before" with a tilde, so the script produces
`4.0.0~beta1` instead, and `4.0.0` once the stage reaches 500.

Verify the ordering yourself with:

```bash
dpkg --compare-versions '4.0.0~beta1' lt '4.0.0' && echo correct
```

`PACKAGE_VERSION` overrides the derived value; `PACKAGE_RELEASE` is the
packaging revision, to bump when the packaging changes but the application does
not.

**PDF map templates are rasterized in-process.** `PdfConverter` is a plain
library referenced by PurplePenCore, so its native `libpdfium.so` arrives
through the normal publish and is flattened to the top level of the payload
like `libSkiaSharp.so`. The staging step warns if it is missing. It used to be a
separate helper executable that needed its own self-contained republish and
overlay; that is gone.

The `runtimes/` line in `publish-exclude.txt` dates from when AvPurplePen.csproj
copied PdfConverter's entire RID-agnostic build output into the publish
directory, which made the payload ~721 MB instead of ~145 MB. That copy no
longer happens; the exclusion stays as a safety net, as does the detection of
other platforms' RID directories at staging time.

**Dependencies are hand-maintained, and most of them are invisible to `ldd`.**
The payload's binaries record only four external `DT_NEEDED` dependencies —
`libc6`, `libgcc-s1`, `libstdc++6` and `libfontconfig1`. Everything else that
matters is opened with `dlopen` and so appears in no linker metadata at all:

| Loaded lazily | By | Consequence if missing |
|---|---|---|
| ICU | .NET globalization | fails at startup |
| OpenSSL | .NET TLS | update check fails |
| libX11, libICE, libSM | Avalonia's X11 backend | installs, then no window |

So the X11 entries in `DEB_DEPENDS` are *not* redundant even though nothing
links against them. Conversely expat, freetype, png, brotli, uuid and zlib are
deliberately **not** listed: they show up in `ldd` output only because
`libfontconfig1` depends on them, and it pulls them in by itself.

`--show-deps` reports the direct set with the providing package for each, and
lists the dlopen'd libraries separately as a reminder.

The Debian list spells the versioned libraries as alternatives
(`libicu78 | libicu76 | ...`) because those packages carry their soname in the
package name, so it differs on every distribution release. There is no
unversioned name and dpkg has no wildcard syntax, so enumerating them is the
only encoding available. RPM's `libicu` and `openssl-libs` are stable by
comparison, which is why only the `.deb` has ever broken this way.

**The ICU enumeration is generated, not curated.** `config.sh` holds a `@ICU@`
token in `DEB_DEPENDS` and a range in `DEB_ICU_MIN`/`DEB_ICU_MAX` (63–90);
`deb_icu_alternation()` expands it at build time. An alternative that matches
no package in any archive costs nothing — dpkg needs only one alternative to
resolve and apt skips names it has never heard of — so the range is
deliberately far wider than the set of names that exist. It is not a claim
about which packages exist; it is headroom, and the point of the headroom is
that the list cannot go stale on a release cadence.

It was a hand-written list until it did exactly that. `4.0.0~beta1-1` declared
`libicu76 | libicu74 | … | libicu66`; Ubuntu 26.04 ships only `libicu78`, so
nothing resolved and apt refused to install. The part worth remembering is
that **the application was never broken** — .NET loads the highest installed
system ICU, so Purple Pen runs perfectly well against ICU 78. Only the dpkg
metadata refused. A comment telling a maintainer to extend a list every time a
distribution releases is not a mechanism; generating the list is.

`build_deb` also calls `check_icu_alternation()`, which warns if the build
machine's own ICU falls outside the range. That is the one cheap check there
is — nothing else in the build can see this dependency at all — and it warns
rather than fails, since what ICU the build host has says nothing about what
the package may declare.

**The RPM dependency names target Fedora/RHEL.** openSUSE and Mageia name
several of these differently (`libX11-6`, `libopenssl3`), so a package built
here needs `RPM_REQUIRES` adjusted for those distributions.

**The spec turns off most of rpm's automation, deliberately.** `AutoReqProv: no`
stops rpm scanning the ~90 bundled `.so` files and generating both `Provides`
for them — which would advertise `libSkiaSharp.so` system-wide and let this
package be dragged in to satisfy an unrelated dependency — and `Requires` for
every symbol version they reference. `__os_install_post` is emptied because the
`brp-*` scripts would strip the bundled binaries. The build fails if bundled
libraries ever start leaking into `Provides` again.

**Only `linux-x64` has been built and tested.** `RUNTIME_IDENTIFIER` also
understands `linux-arm64`, `linux-arm` and `linux-x86`, and the architecture
names map through to all three formats, but nothing has been run on those. For
the AppImage they additionally need an appimagetool SHA-256 recorded for that
architecture in `config.sh`; the build refuses to download an unverified
binary rather than proceeding. musl targets are rejected outright — Alpine uses
apk, not deb or rpm.

**Package signing is not implemented.** `dpkg-sig`/`debsign` and
`rpm --addsign` are both GPG-based and mainly matter if you publish an apt or
yum repository; a directly downloaded package does not need one. There is no
Linux equivalent of macOS notarization.

**Wayland and printing.** Avalonia uses its X11 backend, so the packages depend
on `libx11-6`/`libX11` and run under XWayland on Wayland desktops. Printing
works by generating a PDF and handing it to the system viewer, which is why
`xdg-utils` is a Recommends.
