# grayjay-server

Run [Grayjay Desktop](https://grayjay.app) as a headless server on your LAN, so that a TV can use it.
The TV side is [grayjay-tizen](https://github.com/slickwarren/grayjay-tizen), a thin Samsung Tizen app.

> **Unofficial.** This project is not made or endorsed by FUTO. Grayjay is FUTO's software, published
> under the [Source First License 1.1](https://gitlab.futo.org/videostreaming/Grayjay.Desktop/-/blob/master/LICENSE.md).
> This repository holds **only a set of patches and build scripts**, never a copy of Grayjay's source.
> Every build starts from FUTO's own repository. An image built with these patches is a *modified copy*
> of Grayjay: that is what this notice is for.

## Why this exists

Grayjay Desktop already has a `--server` mode that serves its UI to a browser. Upstream, though, it is
only usable on the same machine:
- it refuses to start unless `--ignore-security` turns off all access control;
- video playback breaks for any other device ([upstream issue #833](https://github.com/futo-org/Grayjay.Desktop/issues/833));
- the UI cannot be driven with a TV remote.

The patches fix exactly that and nothing else. The goals:

- **Keep the change small and reviewable.** The whole difference from upstream is the files in [`patches/`](patches).
- **Build from upstream every time.** Nothing here goes stale. Moving to a newer Grayjay means rebasing a few patches.
- **Stay offerable upstream.** Each patch is a normal commit, with its own explanation.

## Status

A personal project, shared as is. It has been in daily use on one setup since December 2026:

- a Samsung QN65S90D TV (2024, Tizen 8.0), running [grayjay-tizen](https://github.com/slickwarren/grayjay-tizen);
- the server in Docker on a Linux machine on the same LAN, updated automatically from upstream releases;
- a Pixel 7 with Grayjay for Android 421, which sent the YouTube login.

Other TVs, phones and networks are untested. Issues are welcome, but there's no promise of fixes. This is
not FUTO's build, so please don't report its problems to them.

## How it works

`./deploy.sh` does everything, in this order:

1. **Fetch upstream.** It clones or updates FUTO's [Grayjay.Desktop](https://gitlab.futo.org/videostreaming/Grayjay.Desktop)
   in `.build/Grayjay.Desktop`, then checks out what [`upstream.ref`](upstream.ref) names (normally the newest release), with submodules.
   Anything left from a previous build is discarded first. When the image for that commit and these patches already exists, the build stops here.
2. **Apply the patches.** It runs `git am --3way` with `patches/*.patch`, so the checkout ends up as upstream plus one commit per patch.
   If a patch doesn't apply, it stops there and says so.
3. **Build the image.** It runs `docker build` with [`docker/Dockerfile`](docker/Dockerfile):
   - The UI is built with Node, and the server with `dotnet publish`.
   - The embedded Chromium (CEF) is left out, since server mode never starts it, so the image contains no X11, GTK or Wayland libraries.
   - Only the Linux native libraries are fetched from Git LFS.
   - The image is tagged `grayjay-server:<upstream commit>-<patch set hash>`, so every build can be told apart and rolled back to.
4. **Deploy.** It copies this directory and the image to your server over ssh (`docker save | ssh … docker load`), or uses them right here.
   Then, on the server:
   - It backs up the data volume while the container is stopped.
   - It replaces the container, on the same data volume.
   - It checks the new container: unpaired requests get 401, a paired client gets this image's UI, the license state, the number of enabled plugins and the number of logged-in plugins are unchanged, and there are no restarts.
   - If a check fails, it restores the backup, starts the previous image again, and says ROLLED BACK.

```
FUTO upstream ──clone──▶ .build/Grayjay.Desktop ──git am patches/──▶ docker build ──ssh──▶ server
  (newest release,                                                                  container "grayjay"
   per upstream.ref)                                                                + volume "grayjay-data"
```

The server can also do all of this by itself each morning: see [Automatic updates](#automatic-updates).

## Quick start

You need git, rsync, Docker (with BuildKit), and about 5 GB of free disk for the build.
The server needs Docker, rsync, curl and ssh access from the machine you build on.

```bash
cp deploy.env.example deploy.env    # set DEPLOY_HOST, e.g. you@192.168.1.100
./deploy.sh                         # build, then deploy
```

The first start creates a pairing token in the data volume. The TV app needs it:

```bash
ssh you@192.168.1.100 docker exec grayjay cat /data/Grayjay/server_token
```

Then build and install the TV app as described in [grayjay-tizen](https://github.com/slickwarren/grayjay-tizen).
To pair a regular browser instead, open `http://<server>:11338/pair?token=<token>` once.

Individual steps:

- `./deploy.sh build` only builds the image.
- `./deploy.sh deploy` only deploys the image from the last build (`--image <tag>` deploys another one, such as an older one to roll back to).
- `./deploy.sh tag` prints the tag a build would make now, without building.
- `./deploy.sh in-use` says whether someone is using Grayjay on the server right now.
- `./deploy.sh install-updater` sets up [automatic updates](#automatic-updates) on the server.
- `./deploy.sh --help` lists the options.

Leaving `DEPLOY_HOST` empty runs the container on the build machine itself.

A deploy waits when someone may be watching. It refuses while the TV (`TV_HOST`) is on with Grayjay on screen, or while the media proxy has sent video in the last minute.
`--now` deploys anyway.

### Settings

Set these in `deploy.env` (git-ignored), or in the environment:

| Setting | Default | Meaning |
|---|---|---|
| `DEPLOY_HOST` | *(empty: this machine)* | ssh destination of the server, such as `you@192.168.1.100` |
| `CONTAINER_NAME` | `grayjay` | container to replace |
| `DATA_VOLUME` | `grayjay-data` | Docker volume with Grayjay's data: settings, plugins, pairing token, license |
| `IMAGE_NAME` | `grayjay-server` | image repository name |
| `TV_HOST` | *(empty)* | the TV's address. Deploys wait while it is on with Grayjay on screen. Empty: only check for video playing |
| `TV_APP_ID` | `Pq4pztytHO.Grayjay` | the TV app's id, as the TV's API (port 8001) knows it |
| `TRAILER_CLIENTS` | *(empty: off)* | addresses of the devices that may play trailers without pairing, separated by commas (see [Trailers for another app](#trailers-for-another-app)). On a server that updates itself, set it in that server's `deploy.env` too |
| `UPSTREAM_REF` | contents of `upstream.ref` | `release`, `master`, or a commit or tag (see [Which upstream gets built](#which-upstream-gets-built)); `--upstream <ref>` overrides it per run |
| `UPSTREAM_URL` | FUTO's GitLab | upstream repository |
| `BUILD_DIR` | `.build/Grayjay.Desktop` | where the upstream checkout lives |
| `BUILD_MEMORY` | *(empty: no cap)* | memory cap for the build, such as `4g`. The build then runs in a BuildKit container of its own, `<IMAGE_NAME>-builder` |
| `REMOTE_DIR` | `grayjay-server` | the server's copy of this directory, relative to the ssh user's home |
| `KEEP_IMAGES` | `3` | images (tagged `<upstream>-<patches>`) a deploy keeps on the server, the running one included |
| `KEEP_BACKUPS` | `5` | data volume backups a deploy keeps |
| `BACKUP_DIR` | `backups/` next to `deploy.sh` | where those backups go, on the server |

The container runs with `--network host`. The TV must reach the UI on port 11338 and the media proxy on 11339, and casting discovery needs it too.
It also gets the Watchtower label `com.centurylinklabs.watchtower.enable=false`, so Watchtower never swaps it for an unrelated image of the same name.

## Signing in to YouTube

The server has no browser window to sign in with. Instead, you sign in on Grayjay for Android and send that login to the server over Sync, Grayjay's end-to-end encrypted link between your own devices.
This is FUTO's own "Send credentials" feature, which they built for Android TVs; patch 0006 lets the server receive it.

The TV walks you through the same steps: on the plugin's page under Sources, choose **Log in from your phone**.

### What you need

- An Android phone with Grayjay 402 or later, signed in to the plugin (YouTube) there.
- The phone on the same home network as the server. If the server has a firewall, it needs Sync's ports open (see [Running it safely](#running-it-safely)).
- The TV remote at hand: the TV asks you to confirm twice, and the first time it waits only about 10 seconds.

### Once, on the phone: turn off Relay Pairing

In Grayjay's **Settings**, under **Synchronization**, turn off **Relay Pairing**. Then close Grayjay completely (swipe it away from recent apps) and open it again: the running app keeps the old setting.

<img src="docs/images/phone-relay-pairing-off.png" alt="Grayjay for Android's Synchronization settings, with Relay Pairing turned off" width="360">

While it is on, the phone first asks FUTO's relay to reach the server. The server is never on the relay, so the relay answers that it doesn't know it, and the phone gives up with "Relayed transport request … failed with code 8" without trying your home network.
The other relay settings can stay on, and devices you already paired keep working. Turn it back on only to pair a device that can be reached through the relay alone.

### Send the login

1. **TV:** on the plugin's page under Sources, choose **Log in from your phone**, then **Open Sync page**. If Sync is off, choose **Enable**. If no QR code shows (it does until a first device is paired), choose **Show QR**.
2. **Phone:** in Grayjay, open **More**, then **TV**, **Add TV** and **Android TV**. Choose Android TV even though the TV isn't one: those are the steps that were tested. Then **Yes, it's installed** and **Scan pairing code**, and scan the code on the TV.
3. **TV, within about 10 seconds:** a "Synchronisation Pairing Request" appears with **Cancel** selected. Press Right, then OK on **Confirm**. If you miss it, the phone gives up; scan the code again.
4. **Phone:** the setup goes on to **Send plugin credentials?** Choose **Choose plugins**, tick the plugin, then **Continue**.
5. **TV:** a prompt asks before anything is saved, with **Decline** selected. Press Right, then OK on **Save login**. With no answer, it declines after 75 seconds; the phone waits 90.
6. **Phone:** it reports the result. The plugin's page on the TV now shows you as logged in.

To send a login again later, for example after signing out: on the phone, open **More**, **TV**, choose the server under **Your TVs**, then **Send credentials**.

### If something goes wrong

| What you see | What to do |
| --- | --- |
| Phone: "Failed to link device" with "Relayed transport request … failed with code 8" | Relay Pairing is still on, or Grayjay wasn't restarted after turning it off. See above. |
| Phone: "Sync has not been enabled yet, would you like to enable sync?" | Choose **Confirm**. The phone needs Sync on to pair. |
| Phone: pairing fails with "Session not authorized", or times out | The TV's pairing request wasn't confirmed in time. Scan again, and press Right, then OK, as soon as it appears. |
| Phone: "Device linked", but no **Send plugin credentials?** step, and **Your TVs** stays empty | The server runs a build older than patch 0008's pairing fix. Update the server, then pair again from **Add TV**. |
| Phone: can't connect at all | Check that the phone is on the home network (not mobile data or a guest network), and that the server's firewall allows TCP 12315 and UDP 5353 from it. |
| Phone: an error after **Continue** | Look at the plugin's page on the TV first: the login may have been saved anyway. If not, send again from **Your TVs**; a dropped connection usually works the second time. |
| TV: no "Save login" prompt | Only one prompt shows at a time, and an unanswered one declines after 75 seconds. Wait for it to close, then send again. |

### Things to know

- The server and the phone then share one login. The server keeps its cookies fresh by itself, with upstream's cookie renewal, which needs no browser.
- Anyone who can use the server uses that account.
- Google may see a login used from a server as unusual. Projects that use YouTube cookies outside a browser, such as yt-dlp, warn that this can get an account suspended. A second account is the careful choice.
- Sync stays on your home network: in server mode it never uses FUTO's relay (patch 0008). The phone has to be on the same network to send a login. Sync stays off until you turn it on.
- To sign out, choose **Logout** on the plugin's page.

## Trailers for another app

A media center on the TV, such as Jellyfin, can play its YouTube trailers through this server, so the TV itself needs no internet access.
The app embeds this page in an iframe, and drives it with the `postMessage` commands listed at the top of `src/trailer/main.ts` (patch 0015):

```
http://<server>:11338/web/trailer/index.html?v=<YouTube video id>
```

It is off until `TRAILER_CLIENTS` names the TV's address, which should be a fixed one (a static DHCP lease).
A listed device gets that page, its script and the manifest of one YouTube video at a time without pairing, and nothing else.
Trailers leave no trace in Grayjay's history, and don't report a view to YouTube. YouTube still sees the server fetch the video, with the server's login if it has one.

[slickwarren/jellyfin-web](https://github.com/slickwarren/jellyfin-web) uses it in `src/assets/youtube/relay.html`, and falls back to YouTube's own player when this server can't play a trailer.

## Automatic updates

The server can keep itself up to date. Early each morning, a systemd timer checks upstream. When upstream has a new release, the timer builds it with the patches and swaps the container.
To set it up, run this once from the machine you deploy from:

```bash
./deploy.sh install-updater
```

That does three things on `DEPLOY_HOST`:
- It copies this directory to `~/grayjay-server`. Every deploy keeps that copy current.
- It writes that copy's `deploy.env`, which deploys to the server itself and carries over `TV_HOST`, with a 4 GB `BUILD_MEMORY`.
- It enables a systemd *user* timer, `grayjay-update.timer`, which needs no root.
  It runs without anyone logged in only if lingering is on (`loginctl enable-linger`), and `install-updater` warns when it is off.

Each run:

- **Runs at 04:15, 05:15 and 06:15**, server time. The later two are retries for when Grayjay was in use. Once the newest build is running, they just log "Nothing new".
- **Builds what [`upstream.ref`](upstream.ref) names**, normally upstream's newest release, with the patches the server was last given. If the container already runs that image, nothing happens.
  A newer upstream deployed by hand (`--upstream master`, say) is left alone until the release catches up.
- **Waits while someone may be watching.** That means the TV is on with Grayjay on screen, or the media proxy sent video in the last minute. The next run tries again.
  A TV that is off or in standby doesn't count, even with Grayjay open in the background.
- **Builds in a BuildKit container of its own.** It is capped at `BUILD_MEMORY` and has low CPU priority, so a build can't starve anything else on the server.
  Its build cache is kept under 8 GB, apart from all other Docker builds.
  On 8 CPUs the build's own memory peaked at 1.4 GB. The rest of a cap fills with page cache, which the kernel reclaims, and the build passes under 4 GB.
- **Deploys like `./deploy.sh` does.** That includes the backup, the checks, and the rollback when a check fails.
- **Cleans up after a deploy:** the newest 3 images stay (including the running one) and the newest 5 backups. Tags made by hand and `latest` are never removed.
- **Fails safe.** If a patch no longer applies to a new release, or the build fails, the run fails and the old container keeps running.

To check on it, on the server:

```bash
tail -n 30 ~/grayjay-server/update.log
systemctl --user list-timers grayjay-update.timer
systemctl --user start grayjay-update.service            # run once now; it still waits while Grayjay is in use
systemctl --user disable --now grayjay-update.timer      # turn it off
```

Nothing announces a failure beyond that log and `systemctl --user --failed`.

The server builds the patches it was last given, so changed patches still reach it through `./deploy.sh`.
`install-updater` refuses to hand over patches that are not deployed yet, because the next run would deploy them on its own. `--now` overrides that.

## What the patches change

| Patch | Change |
|---|---|
| [0001](patches/0001-Make-server-mode-usable-from-other-LAN-devices-TV-th.patch) | Secure, LAN-usable `--server` mode |
| [0002](patches/0002-Let-a-TV-remote-s-arrow-keys-drive-focus-navigation.patch) | TV remote arrow keys drive focus navigation |
| [0003](patches/0003-Let-a-TV-remote-drive-the-player-controls-and-submit.patch) | TV remote drives the player controls; the on-screen keyboard's Done key submits |
| [0004](patches/0004-Make-the-TV-mini-player-reachable-with-a-remote.patch) | TV remote can get back to the mini player, or stop it, from anywhere |
| [0005](patches/0005-Make-captions-and-error-dialogs-work-on-a-TV.patch) | Captions work on remote players; on a TV, error dialogs show over the player and take the remote |
| [0006](patches/0006-Receive-plugin-logins-from-a-phone-over-Sync.patch) | The server takes plugin logins sent from Grayjay for Android over Sync, after a prompt on the TV |
| [0007](patches/0007-Point-the-server-mode-login-UI-to-the-phone.patch) | Login buttons in server mode explain how to log in from the phone, instead of doing nothing |
| [0008](patches/0008-Keep-Sync-on-the-local-network-in-server-mode.patch) | Sync in server mode stays on the local network (no FUTO relay), with a pairing code Android's TV list accepts |
| [0009](patches/0009-Add-a-Captions-by-Default-setting.patch) | A **Captions by Default** player setting turns captions on for every video that has them in your language |
| [0010](patches/0010-Add-a-Caption-Size-setting.patch) | A **Caption Size** player setting makes captions up to three times larger, for reading from across the room |
| [0011](patches/0011-Keep-a-TV-in-full-screen-through-error-dialogs.patch) | On a TV, error dialogs no longer take the player out of full screen, and the remote can select the fullscreen button |
| [0012](patches/0012-Let-a-TV-remote-press-the-Skip-and-Resume-buttons.patch) | On a TV, the remote can press the **Skip** and **Resume at** buttons shown on the video |
| [0013](patches/0013-Show-tips-for-the-TV-remote-when-Grayjay-starts-on-a.patch) | On a TV, tips for the remote (the mini player, the keys during a video, syncing with a phone, captions) show when the app starts, until turned off |
| [0014](patches/0014-Walk-the-TV-control-bar-in-the-order-it-is-drawn.patch) | On a TV, Left and Right walk the player's control bar in screen order again, so the remote reaches the settings button |
| [0015](patches/0015-Let-another-app-on-a-listed-device-play-a-YouTube-vi.patch) | Another app on a listed device can embed a bare YouTube player (off by default) |
| [0016](patches/0016-Load-all-pictures-through-the-server-on-a-TV.patch) | On a TV, every picture loads through the server, so none needs the TV to reach the internet |

In detail:

- **Pairing instead of `--ignore-security`.** Server mode needs a 256-bit token.
  - It comes from `GRAYJAY_SERVER_TOKEN`, or from `server_token` in the data directory, which is created with mode 0600 on first start.
  - A browser opens `/pair` once (GET `?token=` or a POST form) and gets an HttpOnly, SameSite=Strict cookie.
  - The check runs before static files, the WebSocket and every controller. It also covers `/Developer`, which UI mode leaves open on loopback.
  - `--ignore-security` still turns all of it off.
- **Remote playback.** Media requests from another device go through the LAN media proxy, at the address that device connected to.
  In server mode that proxy listens on a fixed port, 11339, so it can be firewalled.
- **WebSocket host.** The UI connects to `location.host` instead of a hard-coded `127.0.0.1`.
- **URLs the UI loads.** Server mode listens on `0.0.0.0`, and that address went into DASH manifests, for example for the caption file, so turning captions on failed on a remote player.
  Those URLs now use the host the request came in on.
  A caption file that still fails to download shows a notice, and the video keeps playing.
- **One reload prompt at a time.** dash.js retries a failed file and reports every retry, and each report queued another "reload?" prompt, so every answer only brought up the next one.
  Now one prompt is open at a time, and none comes back after a No for the same video.
- **Captions by default.** **Settings**, then **Player**, has a **Captions by Default** toggle, off unless you turn it on. It is a server setting, so it applies to every device that uses the server.
  When it is on, every video starts with the captions the CC button would pick: the caption language you picked last, else the device's language, else English, with a regular track before an auto-generated one.
  A video whose only captions are in other languages starts without them. CC still turns captions off for the video you are watching.
- **Caption size.** Captions are 24px, about 2% of a TV screen's height. **Caption Size**, next to Captions by Default, scales them from 100% (the usual size) to 300%.
  They stay within a twelfth of the player's height, and never below the usual size, so the mini player keeps normal captions.
  A change applies to the video that is playing as soon as the settings are saved.
- **DASH on TVs.** The player only hands a DASH manifest to the native `<video>` when `canPlayType` answers "probably".
  Tizen answers "maybe" and then can't play it, so it gets dash.js.
- **TV remote keys** (on Tizen only, in `src/tvKeys.ts`):
  - Back becomes Escape.
  - Play/Pause, Fast-forward and Rewind become the player's Space, L and J.
  - The on-screen keyboard's Done key submits like Enter.
  - The D-pad drives focus navigation like a gamepad, and Up/Down leave text fields.
  - In the player, the D-pad shows the controls, and Down selects the control bar. Left and Right walk it in screen order: play/pause, settings for quality and speed, then full screen.
    Each Back steps out one level: menu, control bar, fullscreen, the details view, then the mini player.
  - **Skip** (in a skippable chapter, such as a sponsor segment) and **Resume at** (on a video watched part of the way) are selected when they appear, with a ring, so OK presses them instead of play/pause.
    Up from the video selects them again, and Back hands OK back to play/pause.
  - While the mini player is open, the sidebar leads with **Now Playing** (back to full screen) and **Stop Video**.
    Play/Pause also brings it back to full screen (resuming it if paused), and the mini player says so.
  - With the mini player open, Back keeps going back through pages, and closes it only on a top-level page.
  - The key-hint box, which names keyboard and gamepad keys, is not shown.
  - Full screen is the player's own full-screen layout, not the browser's fullscreen. The browser's put the player above every dialog and toast, so an error while a video loaded showed only a spinner, and the remote couldn't reach the dialog.
    Error dialogs show over it, so the player stays full screen through them. It used to leave full screen first, and the remote then had no way back into it.
- **Tips on the TV.** Each time the app starts on a TV, a dialog sums up what the remote does that isn't obvious: getting the mini player back to full screen, the keys during a video, syncing subscriptions, playlists, Watch Later and history with a phone, and the caption settings.
  Ticking **Don't show these tips when Grayjay starts** turns it off for that TV (the choice stays in the TV's browser storage). **Settings**, then **TV Tips**, shows the tips again.
- **Logins from a phone** (sync opcode 207, the protocol of Android's `TvPluginCredentials`):
  - The phone asks for the server's plugins, and the server answers with the identity strings Android computes: `signed:` and the script's key, or `script:` and its SHA-256. The phone only offers plugins that match.
  - Nothing is saved until someone at the TV accepts. Decline comes first and has the focus, Back declines, and an unanswered prompt declines after 75 seconds, before the phone gives up at 90.
  - One prompt at a time. Only devices that are paired and connected are heard, and messages over 2 MB or 100 entries are refused.
  - A saved or declined login is logged at the default level, with the device's name. Cookie values are never logged.
  - Builds that are not in server mode answer that they don't support it, as upstream does.
- **Login buttons in server mode.** The plugin page's dead "Login (Unavailable in Server Mode)" is now **Log in from your phone**, with the steps on the phone and a button to the Sync page. The "Login required" dialog opens the same steps.
  Logout no longer asks for a restart, which only concerns the login window's browser cookies.
- **Sync without the relay.** In server mode all five relay settings are forced off. The pairing QR code already holds the server's local addresses and port 12315, so the phone connects directly.
  The pairing code also gives the server's key without base64 padding, as Android writes keys. Android compares keys as text, and with the padding its list of TVs never showed the server, so Send credentials was unreachable.
  The QR code screen also tells phone users to turn off Relay Pairing, which phone menus to follow, and to confirm the pairing request within 10 seconds.
- **No self-updater in server mode.** It would replace this build with an upstream one.

## Which upstream gets built

[`upstream.ref`](upstream.ref) names it:

- `release` (the default): upstream's newest release. Upstream tags its releases with plain numbers; release 26 is commit 52a38a0, from December 2026, and the patches are rebased onto it.
- `master`: upstream's latest commit.
- A commit or a tag: that one, pinned. Automatic updates then have nothing new to build.

`--upstream <ref>` overrides it for one run. For example, to see whether the patches still fit upstream's latest code:

```bash
./deploy.sh build --upstream master
```

If a patch no longer applies, rebase the patches in a full clone and export them again, as described below.
Until then, a pin to the last release they fit (write its tag, such as `25`, into `upstream.ref`, then deploy) stops automatic updates from failing on the new one.

## Changing the patches

Work in a full clone of upstream with the patches applied as commits. `.build/Grayjay.Desktop` after a build is one.
Edit, commit or amend there as normal, then turn the commits back into patch files:

```bash
scripts/export-patches.sh .build/Grayjay.Desktop                # same upstream base
scripts/export-patches.sh ~/src/Grayjay.Desktop my-branch <new-upstream-commit>   # after a rebase
```

That rewrites `patches/`, one file per commit. It also rewrites `upstream.ref` when that pins a commit; a rule such as `release` stays.
Review the diff and commit it here.
Note that `deploy.sh build` resets `.build/Grayjay.Desktop` to upstream plus the patches, so export before building again.

## Running it safely

- **Firewall:** only the TV needs ports 11338 and 11339. With ufw, for example:
  `sudo ufw allow from <tv-ip> to any port 11338:11339 proto tcp`
  Sending a login from a phone also needs Sync's TCP port 12315 from the phone, and mDNS (UDP 5353), with which the phone finds the server again later:
  `sudo ufw allow from 192.168.1.0/24 to any port 12315 proto tcp` and `sudo ufw allow from 192.168.1.0/24 to any port 5353 proto udp`
- **Rotating the token:** delete `server_token` from the data volume, restart the container, and rebuild the TV app with the new token.
- **Backups hold secrets:** the volume backups in `backups/` contain the pairing token and the license. They are readable only by the deploying user (mode 0600, in a 0700 directory).
- **Known limits:**
  - Traffic is plain HTTP on the LAN, including the token during pairing.
  - Media URLs on 11339 are unauthenticated capability URLs: random GUIDs, valid while registered.
  - One shared session: the TV and any other paired browser drive the same player.
  - Signing in on the server itself, captchas, and import/export are unavailable. Upstream needs a desktop window (CEF) for those. Logins come from a phone instead: see [Signing in to YouTube](#signing-in-to-youtube).
  - The server can take a while to stop. `docker stop` falls back to killing it after the timeout.

## Related

- [grayjay-tizen](https://github.com/slickwarren/grayjay-tizen): the Samsung TV app that connects to this server.
- [Grayjay Desktop upstream](https://gitlab.futo.org/videostreaming/Grayjay.Desktop): FUTO's source, which every build starts from.

## License

Grayjay is © FUTO and licensed under the Source First License 1.1. The patches modify Grayjay, so they,
and any image built with them, fall under that license: free for non-commercial use, like Grayjay itself.

[`LICENSE.md`](LICENSE.md) is a copy of those terms, because the license asks that anyone who passes on any
part of the software also pass on its terms. Every image carries them too: `/app/LICENSE.md`, plus
`/app/NOTICE`, which says the copy was modified, by whom, and where the changes are.
