<p align="center">
  <img src="docs/icon.png" width="128" height="128" alt="Nextcloud Folder Sync icon">
</p>

<h1 align="center">Nextcloud Folder Sync</h1>

<p align="center">
  A tiny macOS menu bar app that keeps <b>selected folders</b> in real two-way sync with your <b>Nextcloud</b> –<br>
  right next to the official client's on-demand “Locations”.
</p>

<p align="center">
  <a href="../../releases/tag/latest"><b>⬇︎ Download the latest build</b></a>
  &nbsp;·&nbsp; macOS 13 Ventura or later &nbsp;·&nbsp; Apple silicon &amp; Intel &nbsp;·&nbsp; English / Deutsch
</p>

---

## Why?

The official Nextcloud desktop client for macOS now uses Apple's **File Provider**: your cloud shows up under *Locations* in Finder and files are downloaded on demand. That's great for most data, but with File Provider enabled, **classic sync folders are no longer available**.

So there is no supported way to, say, keep your **Desktop** or a project folder as a *real, fully local folder* that mirrors a folder in Nextcloud, while still using on-demand files for everything else. Symlinking into `~/Library/CloudStorage` sort of works, until the client re-creates its domain after a sync error and every link breaks.

**Nextcloud Folder Sync** fills exactly that gap and does nothing else.

## Features

- 📁 **Folder pairs**: any local folder ↔ any folder in your Nextcloud
- ⚡️ **Near real-time**: local changes are uploaded a few seconds after they happen (FSEvents); server changes are picked up within about a minute through a lightweight ETag check
- 🤝 **Conflict-safe**: the newer file wins, the other one is kept as `name.conflict1.ext`, so nothing is silently lost
- 🛑 **Safety stop**: if an unusually large share of files would be deleted, the app pauses and asks first
- 🚚 **Moves stay moves**: moved or renamed files are moved on the server too, instead of being uploaded again and deleted at the old place
- 🧘 **Waits for quiet**: while you reorganize a folder, syncing waits until nothing has changed for a few seconds; a full merge only starts after a quiet minute and at most once an hour, so moved or deleted files don't come back
- 🔑 Uses a revocable Nextcloud **app password**, stored in a file only your user can read (no keychain prompts after updates, see below)
- 🚀 Starts at login and lives quietly in the **menu bar**
- 📦 **Batteries included**: [rclone](https://rclone.org) is bundled, so there's no Homebrew and no Terminal
- 🔄 **Built-in updater**: new builds are installed automatically from the GitHub release, so no “Open Anyway” after updates
- 🌍 **English and German** UI, following your system language
- 🤝 Works side by side with the official client's File Provider

## Installation

1. Download **`NextcloudFolderSync.dmg`** from the [latest release](../../releases/tag/latest).
2. Open it and drag **Nextcloud Folder Sync** into **Applications**.
3. The app is open source but not notarized by Apple, so macOS blocks the first launch.
   Open **System Settings → Privacy & Security**, scroll down and click **Open Anyway**.
4. In your Nextcloud web interface, create an **app password**:
   *Personal settings → Security → Create new app password*.
5. In the app, enter your server address, user name and the app password, then click **Save & test**.
6. Click **Add folder …**, pick a local folder and enter the matching path inside your Nextcloud (it's created if it doesn't exist).

The first sync of a pair **merges** both sides and never deletes anything. macOS asks once for permission when you pick a folder in Desktop, Documents or Downloads.

### Moving your Desktop out of a symlink

If you previously symlinked `~/Desktop` into the Nextcloud File Provider folder, wait until everything is synced and then replace the link with a real folder:

```bash
rm ~/Desktop && mkdir ~/Desktop
```

Then add `~/Desktop` ↔ `Desktop` in the app. The first sync downloads everything again.

## How it works

| | |
|---|---|
| Sync engine | `rclone bisync` against Nextcloud WebDAV (`/remote.php/dav/files/<user>`), with `--resilient --recover` |
| Local changes | FSEvents per folder, debounced by ~3 s |
| Server changes | `PROPFIND` of each folder's ETag every 45 s (Nextcloud changes a folder's ETag whenever anything inside it changes), plus a full run every 15 min |
| Conflicts | `--conflict-resolve newer --conflict-loser num` |
| Ignored files | `.DS_Store`, `._*`, `.localized`, `Icon\r`, Office lock files (macOS housekeeping files only) plus your own exclusions per folder |
| State & logs | `~/Library/Application Support/NextcloudFolderSync/`, `~/Library/Logs/NextcloudFolderSync/` |

The app uses its own empty rclone config and passes the connection through environment variables, so it never touches an existing `rclone.conf`.

## Good to know

- Folders inside `~/Library/CloudStorage` and symlinks are refused on purpose.
- Removing a folder pair only stops syncing. Files stay on both sides.
- Builds are signed with a self-signed certificate (not notarized by Apple). Only the very first install needs **Open Anyway**; updates come through the built-in updater, which only accepts builds signed with the same certificate.
- Why not the keychain? Without a paid Apple developer account, macOS ties keychain entries to each individual build, so every update would ask for the keychain password. The app password is therefore stored in `~/Library/Application Support/NextcloudFolderSync/credentials` (mode 600), like `rclone.conf`. You can revoke it any time in Nextcloud.
- Full Disk Access is only needed for specially protected locations such as the Photos library. macOS doesn't let apps enable it themselves; *Settings → Access* opens the right pane.
- When something goes wrong, **Settings → Show logs** opens the full rclone output.

## Building from source

Requires macOS 13+ with the Xcode command line tools.

```bash
git clone https://github.com/wayne-vo/nextcloud-folder-sync.git
cd nextcloud-folder-sync
scripts/build.sh
open dist/NextcloudFolderSync.dmg
```

The version lives in `Resources/Info.plist` (`CFBundleShortVersionString`); the build number is the CI run number. Every push updates the rolling [`latest`](../../releases/tag/latest) release, and the first build of each new version also gets a permanent `vX.Y.Z` release.

`build.sh` compiles a universal binary, downloads the current rclone for both architectures, assembles and ad-hoc signs the app, and creates the DMG. Every push to `main` is built by GitHub Actions and published as the [`latest`](../../releases/tag/latest) release.

The app icon is generated by `scripts/make_icon.py`.

**Forks:** to get a stable signature (so macOS keeps keychain and folder permissions across updates), create a self-signed code-signing certificate named “Nextcloud Folder Sync Signing”, export it as `.p12` with the password `ncfs` and store it base64-encoded as the repository secret `MACOS_SIGNING_P12`. Without it, builds are ad-hoc signed.

## Contributing

Issues and pull requests are welcome, especially translations: add a `Resources/<lang>.lproj/Localizable.strings` and the language code to `CFBundleLocalizations` in `Resources/Info.plist`.

## License

[MIT](LICENSE). The bundled rclone binary is MIT-licensed as well ([rclone/rclone](https://github.com/rclone/rclone)).
Not affiliated with or endorsed by Nextcloud GmbH.
