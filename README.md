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

## How it works

`./deploy.sh` does everything, in this order:

1. **Fetch upstream.** It clones or updates FUTO's [Grayjay.Desktop](https://gitlab.futo.org/videostreaming/Grayjay.Desktop)
   in `.build/Grayjay.Desktop`, then checks out the commit pinned in [`upstream.ref`](upstream.ref), with submodules.
   Anything left from a previous build is discarded first.
2. **Apply the patches.** It runs `git am --3way` with `patches/*.patch`, so the checkout ends up as upstream plus one commit per patch.
   If a patch doesn't apply, it stops there and says so.
3. **Build the image.** It runs `docker build` with [`docker/Dockerfile`](docker/Dockerfile):
   - The UI is built with Node, and the server with `dotnet publish`.
   - The embedded Chromium (CEF) is left out, since server mode never starts it, so the image contains no X11, GTK or Wayland libraries.
   - Only the Linux native libraries are fetched from Git LFS.
   - The image is tagged `grayjay-server:<upstream commit>-<patch set hash>`, so every build can be told apart and rolled back to.
4. **Deploy.** It copies the image to your server over ssh (`docker save | ssh … docker load`), or uses it right here.
   It then replaces the container on the same data volume and checks that unpaired requests are refused.

```
FUTO upstream ──clone──▶ .build/Grayjay.Desktop ──git am patches/──▶ docker build ──ssh──▶ server
   (pinned in upstream.ref)                                                         container "grayjay"
                                                                                    + volume "grayjay-data"
```

## Quick start

You need git, Docker (with BuildKit), and about 5 GB of free disk for the build.
The server needs Docker and ssh access from the machine you build on.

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
- `./deploy.sh deploy` only deploys the image from the last build.
- `./deploy.sh --help` lists the options.

Leaving `DEPLOY_HOST` empty runs the container on the build machine itself.

### Settings

Set these in `deploy.env` (git-ignored), or in the environment:

| Setting | Default | Meaning |
|---|---|---|
| `DEPLOY_HOST` | *(empty: this machine)* | ssh destination of the server, such as `you@192.168.1.100` |
| `CONTAINER_NAME` | `grayjay` | container to replace |
| `DATA_VOLUME` | `grayjay-data` | Docker volume with Grayjay's data: settings, plugins, pairing token, license |
| `IMAGE_NAME` | `grayjay-server` | image repository name |
| `UPSTREAM_REF` | contents of `upstream.ref` | upstream commit, tag or branch; `--upstream <ref>` overrides it per run |
| `UPSTREAM_URL` | FUTO's GitLab | upstream repository |
| `BUILD_DIR` | `.build/Grayjay.Desktop` | where the upstream checkout lives |

The container runs with `--network host`. The TV must reach the UI on port 11338 and the media proxy on 11339, and casting discovery needs it too.
It also gets the Watchtower label `com.centurylinklabs.watchtower.enable=false`, so Watchtower never swaps it for an unrelated image of the same name.

## What the patches change

| Patch | Change |
|---|---|
| [0001](patches/0001-Make-server-mode-usable-from-other-LAN-devices-TV-th.patch) | Secure, LAN-usable `--server` mode |
| [0002](patches/0002-Let-a-TV-remote-s-arrow-keys-drive-focus-navigation.patch) | TV remote arrow keys drive focus navigation |
| [0003](patches/0003-Let-a-TV-remote-drive-the-player-controls-and-submit.patch) | TV remote drives the player controls; the on-screen keyboard's Done key submits |
| [0004](patches/0004-Make-the-TV-mini-player-reachable-with-a-remote.patch) | TV remote can get back to the mini player, or stop it, from anywhere |

In detail:

- **Pairing instead of `--ignore-security`.** Server mode needs a 256-bit token.
  - It comes from `GRAYJAY_SERVER_TOKEN`, or from `server_token` in the data directory, which is created with mode 0600 on first start.
  - A browser opens `/pair` once (GET `?token=` or a POST form) and gets an HttpOnly, SameSite=Strict cookie.
  - The check runs before static files, the WebSocket and every controller. It also covers `/Developer`, which UI mode leaves open on loopback.
  - `--ignore-security` still turns all of it off.
- **Remote playback.** Media requests from another device go through the LAN media proxy, at the address that device connected to.
  In server mode that proxy listens on a fixed port, 11339, so it can be firewalled.
- **WebSocket host.** The UI connects to `location.host` instead of a hard-coded `127.0.0.1`.
- **DASH on TVs.** The player only hands a DASH manifest to the native `<video>` when `canPlayType` answers "probably".
  Tizen answers "maybe" and then can't play it, so it gets dash.js.
- **TV remote keys** (on Tizen only, in `src/tvKeys.ts`):
  - Back becomes Escape.
  - Play/Pause, Fast-forward and Rewind become the player's Space, L and J.
  - The on-screen keyboard's Done key submits like Enter.
  - The D-pad drives focus navigation like a gamepad, and Up/Down leave text fields.
  - In the player, the D-pad shows the controls, and Down selects the control bar: play/pause, and settings for quality and speed.
    Each Back steps out one level: menu, control bar, fullscreen, the details view, then the mini player.
  - While the mini player is open, the sidebar leads with **Now Playing** (back to full screen) and **Stop Video**.
    Play/Pause also brings it back to full screen (resuming it if paused), and the mini player says so.
  - With the mini player open, Back keeps going back through pages, and closes it only on a top-level page.
  - The key-hint box names the remote's OK and Back instead of keyboard keys, and makes way for the mini player.
- **No self-updater in server mode.** It would replace this build with an upstream one.

## Updating to a newer upstream

Try it first:

```bash
./deploy.sh build --upstream master
```

If the patches still apply and the build works, pin that commit, then commit the change:

```bash
git -C .build/Grayjay.Desktop rev-parse HEAD~4 > upstream.ref
```

(`HEAD~4` is the upstream commit under the four patches.)

If a patch no longer applies, rebase the patches in a full clone and export them again, as described below.

## Changing the patches

Work in a full clone of upstream with the patches applied as commits. `.build/Grayjay.Desktop` after a build is one.
Edit, commit or amend there as normal, then turn the commits back into patch files:

```bash
scripts/export-patches.sh .build/Grayjay.Desktop                # same upstream base
scripts/export-patches.sh ~/src/Grayjay.Desktop my-branch <new-upstream-commit>   # after a rebase
```

That rewrites `patches/` (one file per commit) and `upstream.ref`. Review the diff and commit it here.
Note that `deploy.sh build` resets `.build/Grayjay.Desktop` to upstream plus the patches, so export before building again.

## Running it safely

- **Firewall:** only the TV needs ports 11338 and 11339. With ufw, for example:
  `sudo ufw allow from <tv-ip> to any port 11338:11339 proto tcp`
- **Rotating the token:** delete `server_token` from the data volume, restart the container, and rebuild the TV app with the new token.
- **Known limits:**
  - Traffic is plain HTTP on the LAN, including the token during pairing.
  - Media URLs on 11339 are unauthenticated capability URLs: random GUIDs, valid while registered.
  - One shared session: the TV and any other paired browser drive the same player.
  - Plugin sign-in (for example YouTube login), captchas, and import/export are unavailable. Upstream needs a desktop window (CEF) for those.
  - The server can take a while to stop. `docker stop` falls back to killing it after the timeout.

## Related

- [grayjay-tizen](https://github.com/slickwarren/grayjay-tizen): the Samsung TV app that connects to this server.
- [Grayjay Desktop upstream](https://gitlab.futo.org/videostreaming/Grayjay.Desktop): FUTO's source, which every build starts from.

## License

Grayjay is © FUTO and licensed under the Source First License 1.1. The patches modify Grayjay, so they,
and any image built with them, fall under that license: free for non-commercial use, like Grayjay itself.
