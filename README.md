# Pebble

A fan-made, Discord-style chat app written in Rust. It has its own accounts,
servers and channels. It does not connect to Discord and is not affiliated with it.

- `server/`  the backend (axum + SQLite): accounts, servers, invites, channels, messages
- `src/`, `ui/`  the app (Slint UI), builds for desktop and Android

## What it does

- Create an account and log in (passwords are hashed with Argon2)
- Home page with your servers, plus Create a server and Join a server
- Server rail on the left, channel list, members list, invite codes
- Owners can add channels and delete the server; members can leave
- Text chat with avatars, timestamps, auto-scroll and deleting your own messages
- New messages arrive within about 1.5 seconds (polling)

Not included yet: direct messages and friends, voice, images and files, reactions,
roles, real-time WebSockets, staying logged in after closing the app, push notifications.

## 1. Run the server

You need the server running somewhere your phone can reach.

In a GitHub Codespace (easiest):

    cd server
    cargo run --release

Then open the **Ports** tab, find port 3000, right-click it, set **Port Visibility**
to **Public**, and copy its address (https://something-3000.app.github.dev).
Keep the codespace running while you test. Your data lives in `server/pebble.db`.

On your own computer:

    cd server && cargo run --release

and use `http://YOUR-LAN-IP:3000` in the app (phone and computer on the same Wi-Fi).

Settings (environment variables): `PORT` (default 3000), `PEBBLE_DB` (default `pebble.db`).

The server has no rate limiting and no TLS of its own. It is meant for testing
with friends, not for the open internet as-is.

## 2. Try the app on desktop first

    cargo run --bin pebble_desktop

Enter the server address, pick a username and password, and press Create account.

## 3. Build the APK with GitHub Actions

1. Push this folder to a GitHub repo.
2. Open **Actions > Build APK > Run workflow**.
3. Download the `slint-discord-apk` artifact when it finishes (a zip containing the APK).

The workflow only runs when you start it by hand. Commits never trigger it.
The APK is debug-signed, fine for installing on your own phone.

## Using it

- Log in with the server address, then tap **Create account**, or **Log in** next time.
- The **+** button on the left creates or joins a server. Share the invite code
  (server name > ... > invite code) with friends so they can join.
- Tap a channel to open the chat. The back arrow returns to the channel list.
