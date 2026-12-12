# Pebble

A fan-made, Discord-style chat app written in Rust. It has its own accounts,
servers and channels. It does not connect to Discord and is not affiliated with it.

- `server/`  the backend (axum + SQLite): accounts, profiles, servers, invites, channels, messages
- `src/`, `ui/`  the app (Slint UI), builds for desktop and Android

## What it does

- Accounts: usernames are lowercase with no spaces (letters, numbers, `_ . -`)
- Profiles: display name (capitals and spaces allowed), status, about me, avatar color.
  Tap **Edit** on the Home page. Tap a member in the member list to see their profile.
- Home page, server rail, channel list, members list, invite codes
- Owners can add channels and delete the server; members can leave
- Text chat with avatars, timestamps, auto-scroll and deleting your own messages
- Owner panel for the `pebble` account: stats, delete users, reset passwords, delete servers
- On Android the app is fullscreen (status bar and navigation buttons hidden;
  swipe from the screen edge to bring them back for a moment)
- New messages arrive within about 1.5 seconds (polling)

Not included yet: direct messages and friends, voice, images and files, reactions,
roles, real-time WebSockets, staying logged in after closing the app, push notifications.

## 1. Run the server

    cd server
    PEBBLE_OWNER_PASSWORD='choose-a-strong-password' cargo run --release

`PEBBLE_OWNER_PASSWORD` creates the owner account named `pebble` (or resets its
password) every time the server starts. Nobody can register that name any other way.
Log in to the app as `pebble` with that password to get the **Owner panel** button
on the Home page.

Other settings (environment variables): `PORT` (default 3000),
`PEBBLE_DB` (default `pebble.db`).

Older databases are upgraded automatically on start (profile columns are added).

The server has no rate limiting and no TLS of its own. Put it behind HTTPS
(a Codespace public port or a Cloudflare tunnel) and treat it as a testing server.

## 2. Try the app on desktop first

    cargo run --bin pebble_desktop

Enter the server address, pick a username and password, and press Create account.

## 3. Build the APK with GitHub Actions

1. Push this folder to a GitHub repo.
2. Open **Actions > Build APK > Run workflow**.
3. Download the `slint-discord-apk` artifact when it finishes (a zip containing Pebble.apk).

The workflow only runs when you start it by hand. Commits never trigger it.
The APK is debug-signed, fine for installing on your own phone. Each build gets a new
signing key, so uninstall the old version before installing a new one.

## Updating

- Changed anything in `server/`: stop the server (Ctrl+C), `git pull`, start it again.
  Your data in `pebble.db` is kept. Any tunnel can stay running.
- Changed only the app (`src/`, `ui/`): rebuild the APK. The server keeps running.
