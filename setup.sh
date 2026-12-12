#!/usr/bin/env bash
# Creates the Slint Discord project in the current folder (run it from your repo root).
set -e
cat > "Cargo.toml" <<'__FILE_END__'
[package]
name = "slint_discord"
version = "0.1.0"
edition = "2021"

[lib]
# cdylib is what Android loads, rlib lets the desktop binary reuse the same code
crate-type = ["cdylib", "rlib"]
path = "src/lib.rs"

[[bin]]
name = "slint_discord_desktop"
path = "src/main.rs"

[dependencies]
slint = { version = "1", features = ["backend-android-activity-06"] }
serenity = { version = "0.12", default-features = false, features = ["default_no_backend", "rustls_backend"] }
tokio = { version = "1", features = ["rt-multi-thread", "macros", "sync"] }

[build-dependencies]
slint-build = "1"

# Optimise the debug profile: the APK is debug-signed (fine for testing),
# but unoptimised Rust is slow and huge.
[profile.dev]
opt-level = 2
debug = false

# ---- Android packaging (cargo-apk) ----
[package.metadata.android]
package = "com.example.slintdiscord"
apk_name = "SlintDiscord"
build_targets = ["aarch64-linux-android"]

[package.metadata.android.sdk]
min_sdk_version = 24
target_sdk_version = 34

[package.metadata.android.application]
label = "Slint Discord"

[[package.metadata.android.uses_permission]]
name = "android.permission.INTERNET"
__FILE_END__
cat > "build.rs" <<'__FILE_END__'
fn main() {
    slint_build::compile("ui/app.slint").expect("failed to compile Slint UI");
}
__FILE_END__
cat > ".gitignore" <<'__FILE_END__'
/target
Cargo.lock.bak
__FILE_END__
cat > "README.md" <<'__FILE_END__'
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
__FILE_END__
mkdir -p "src"
cat > "src/lib.rs" <<'__FILE_END__'
use std::sync::{Arc, Mutex};

use serenity::async_trait;
use serenity::http::Http;
use serenity::model::channel::Message;
use serenity::model::gateway::{GatewayIntents, Ready};
use serenity::model::id::ChannelId;
use serenity::prelude::*;
use slint::{Model, ModelRc, SharedString, VecModel};
use tokio::sync::mpsc::UnboundedSender;

slint::include_modules!();

/// Forwards Discord gateway events to the UI thread through a channel.
struct Handler {
    tx: UnboundedSender<String>,
}

#[async_trait]
impl EventHandler for Handler {
    async fn ready(&self, _ctx: Context, ready: Ready) {
        let _ = self
            .tx
            .send(format!("[system] Connected as {}", ready.user.name));
    }

    async fn message(&self, _ctx: Context, msg: Message) {
        let _ = self.tx.send(format!(
            "[{}] {}: {}",
            msg.channel_id, msg.author.name, msg.content
        ));
    }
}

pub fn run() {
    let rt = tokio::runtime::Runtime::new().expect("failed to start tokio runtime");
    let handle = rt.handle().clone();

    let ui = AppWindow::new().expect("failed to create window");
    ui.set_messages(ModelRc::new(VecModel::<SharedString>::default()));

    // Everything that wants to show a line in the UI sends it through this channel.
    let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<String>();

    // Pump task: receives lines and appends them to the list on the UI thread.
    let weak = ui.as_weak();
    handle.spawn(async move {
        while let Some(line) = rx.recv().await {
            let weak = weak.clone();
            let _ = slint::invoke_from_event_loop(move || {
                if let Some(ui) = weak.upgrade() {
                    let model = ui.get_messages();
                    if let Some(vm) = model.as_any().downcast_ref::<VecModel<SharedString>>() {
                        vm.push(line.into());
                        // keep the list from growing forever
                        if vm.row_count() > 300 {
                            vm.remove(0);
                        }
                    }
                }
            });
        }
    });

    // Filled in once the bot connects; used to send messages over REST.
    let http_slot: Arc<Mutex<Option<Arc<Http>>>> = Arc::new(Mutex::new(None));

    // Connect button
    {
        let tx = tx.clone();
        let handle = handle.clone();
        let http_slot = http_slot.clone();
        ui.on_connect(move |token| {
            let token = token.trim().to_string();
            if token.is_empty() {
                let _ = tx.send("[system] Enter a bot token first".into());
                return;
            }
            let tx = tx.clone();
            let http_slot = http_slot.clone();
            let _ = tx.send("[system] Connecting...".into());
            handle.spawn(async move {
                let intents = GatewayIntents::GUILD_MESSAGES
                    | GatewayIntents::DIRECT_MESSAGES
                    | GatewayIntents::MESSAGE_CONTENT;
                let built = Client::builder(&token, intents)
                    .event_handler(Handler { tx: tx.clone() })
                    .await;
                match built {
                    Ok(mut client) => {
                        *http_slot.lock().unwrap() = Some(client.http.clone());
                        if let Err(e) = client.start().await {
                            let _ = tx.send(format!("[error] Gateway stopped: {e}"));
                        }
                    }
                    Err(e) => {
                        let _ = tx.send(format!("[error] Could not connect: {e}"));
                    }
                }
            });
        });
    }

    // Send button
    {
        let tx = tx.clone();
        let handle = handle.clone();
        let http_slot = http_slot.clone();
        ui.on_send(move |channel, text| {
            let text = text.trim().to_string();
            if text.is_empty() {
                return;
            }
            let channel_id: u64 = match channel.trim().parse() {
                Ok(id) if id != 0 => id,
                _ => {
                    let _ = tx.send("[system] Enter a valid channel ID".into());
                    return;
                }
            };
            let http = http_slot.lock().unwrap().clone();
            let Some(http) = http else {
                let _ = tx.send("[system] Connect the bot first".into());
                return;
            };
            let tx = tx.clone();
            handle.spawn(async move {
                if let Err(e) = ChannelId::new(channel_id).say(&http, text).await {
                    let _ = tx.send(format!("[error] Send failed: {e}"));
                }
            });
        });
    }

    ui.run().expect("UI loop failed");
    drop(rt);
}

#[cfg(target_os = "android")]
#[no_mangle]
fn android_main(app: slint::android::AndroidApp) {
    slint::android::init(app).unwrap();
    run();
}
__FILE_END__
mkdir -p "src"
cat > "src/main.rs" <<'__FILE_END__'
// Desktop entry point, handy for fast testing before building the APK.
fn main() {
    slint_discord::run();
}
__FILE_END__
mkdir -p "ui"
cat > "ui/app.slint" <<'__FILE_END__'
import { Button, LineEdit, ListView, VerticalBox, HorizontalBox } from "std-widgets.slint";

export component AppWindow inherits Window {
    title: "Slint Discord";
    preferred-width: 400px;
    preferred-height: 720px;

    in property <[string]> messages;
    callback connect(string);
    callback send(string, string);

    VerticalBox {
        Text {
            text: "Discord bot test client";
            font-size: 18px;
            horizontal-alignment: center;
        }

        HorizontalBox {
            token := LineEdit {
                placeholder-text: "Bot token";
                input-type: InputType.password;
                horizontal-stretch: 1;
            }
            Button {
                text: "Connect";
                clicked => { root.connect(token.text); }
            }
        }

        ListView {
            vertical-stretch: 1;
            for m in root.messages: Text {
                text: m;
                wrap: word-wrap;
            }
        }

        channel := LineEdit {
            placeholder-text: "Channel ID (shown in [brackets] on each message)";
            input-type: InputType.number;
        }

        HorizontalBox {
            msg := LineEdit {
                placeholder-text: "Message";
                horizontal-stretch: 1;
            }
            Button {
                text: "Send";
                clicked => {
                    root.send(channel.text, msg.text);
                    msg.text = "";
                }
            }
        }
    }
}
__FILE_END__
mkdir -p ".github/workflows"
cat > ".github/workflows/build-apk.yml" <<'__FILE_END__'
name: Build APK

# Manual only: runs when you press "Run workflow" in the Actions tab.
# No push, pull_request or schedule triggers on purpose.
on:
  workflow_dispatch:

jobs:
  build:
    runs-on: ubuntu-latest
    timeout-minutes: 60
    steps:
      - uses: actions/checkout@v4

      - uses: dtolnay/rust-toolchain@stable
        with:
          targets: aarch64-linux-android

      - uses: Swatinem/rust-cache@v2

      - uses: actions/setup-java@v4
        with:
          distribution: temurin
          java-version: "17"

      - name: Install cargo-apk
        run: cargo install cargo-apk --locked

      - name: Build APK
        run: |
          export ANDROID_NDK_ROOT="$ANDROID_NDK_LATEST_HOME"
          export ANDROID_NDK_HOME="$ANDROID_NDK_LATEST_HOME"
          cargo apk build --lib --target aarch64-linux-android

      - name: Upload APK
        uses: actions/upload-artifact@v4
        with:
          name: slint-discord-apk
          path: target/debug/apk/*.apk
          if-no-files-found: error
__FILE_END__
echo "Done. Now commit and push, then run the Build APK workflow from the Actions tab."
