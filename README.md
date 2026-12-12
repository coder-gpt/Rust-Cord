# Slint Discord (test client)

A minimal Discord client in Rust using Slint for the UI and serenity for the
Gateway and REST API. It logs in with a **bot token** (not a user account).

## Discord setup

1. Go to https://discord.com/developers/applications and create an application.
2. Bot tab: reset/copy the token, and turn on **Message Content Intent**.
3. OAuth2 > URL Generator: scope `bot`, permissions View Channels, Send Messages,
   Read Message History. Open the URL and add the bot to a test server.

## Run on desktop (fast iteration)

    cargo run --bin slint_discord_desktop

Paste the bot token, press Connect. Incoming messages show as
`[channel_id] author: text`. Copy a channel ID into the Channel ID box to send.

## Build the APK with GitHub Actions

1. Push this folder to a GitHub repo.
2. Open the **Actions** tab > **Build APK** > **Run workflow**.
3. When it finishes, download the `slint-discord-apk` artifact (a zip containing the APK).

The workflow only runs when you start it by hand. Pushing commits does not trigger it.

The APK is debug-signed, which is fine for installing on your own phone for testing
(you may need to allow installs from unknown sources).

## Notes

- Target is arm64 (aarch64) only, which covers nearly all modern phones. Add more
  targets to `build_targets` in `Cargo.toml` (and to the workflow) if you need them.
- The token is typed into the app each launch and is not stored.
