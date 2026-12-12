#!/usr/bin/env bash
# Creates the Pebble project in the current folder (run it from your repo root).
set -e
cat > "Cargo.toml" <<'__FILE_END__'
[package]
name = "pebble"
version = "0.1.0"
edition = "2021"

[lib]
# cdylib is what Android loads, rlib lets the desktop binary reuse the same code
crate-type = ["cdylib", "rlib"]
path = "src/lib.rs"

[[bin]]
name = "pebble_desktop"
path = "src/main.rs"

[dependencies]
slint = { version = "1", features = ["backend-android-activity-06"] }
tokio = { version = "1", features = ["rt-multi-thread", "macros", "time", "sync"] }
reqwest = { version = "0.12", default-features = false, features = ["json", "rustls-tls"] }
serde = { version = "1", features = ["derive"] }
serde_json = "1"
chrono = { version = "0.4", default-features = false, features = ["clock", "std"] }

[build-dependencies]
slint-build = "1"

# The APK is debug-signed (fine for testing), but unoptimised Rust is slow and huge.
[profile.dev]
opt-level = 2
debug = false

# ---- Android packaging (cargo-apk) ----
[package.metadata.android]
package = "com.example.pebble"
apk_name = "Pebble"
build_targets = ["aarch64-linux-android"]

[package.metadata.android.sdk]
min_sdk_version = 24
target_sdk_version = 34

[package.metadata.android.application]
label = "Pebble"

[[package.metadata.android.uses_permission]]
name = "android.permission.INTERNET"
__FILE_END__
cat > "build.rs" <<'__FILE_END__'
fn main() {
    let config = slint_build::CompilerConfiguration::new().with_style("fluent-dark".into());
    slint_build::compile_with_config("ui/app.slint", config).expect("failed to compile Slint UI");
}
__FILE_END__
cat > ".gitignore" <<'__FILE_END__'
/target
/server/target
*.db
*.db-shm
*.db-wal
__FILE_END__
cat > "README.md" <<'__FILE_END__'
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
__FILE_END__
mkdir -p "src"
cat > "src/lib.rs" <<'__FILE_END__'
mod api;

use std::sync::{Arc, Mutex};
use std::time::Duration;

use slint::{Color, ComponentHandle, Model, ModelRc, VecModel, Weak};

use api::{Api, Channel, Member, Msg, Server, User};

slint::include_modules!();

type Ui = Weak<AppWindow>;
type Shared = Arc<Mutex<Ctx>>;

/// Everything the background tasks need to know about the current session.
#[derive(Default)]
struct Ctx {
    api: Option<Api>,
    me: Option<User>,
    servers: Vec<Server>,
    server_id: Option<i64>,
    channel_id: Option<i64>,
    last_msg: i64,
    /// Bumped on login/logout so old poll loops stop themselves.
    generation: u64,
}

// ---------- small helpers ----------

fn initial(s: &str) -> String {
    s.chars()
        .next()
        .map(|c| c.to_uppercase().to_string())
        .unwrap_or_else(|| "?".into())
}

fn tint(id: i64) -> Color {
    const PALETTE: [(u8, u8, u8); 7] = [
        (0x7a, 0x6c, 0xff),
        (0xe0, 0x6c, 0x9f),
        (0x2f, 0x9e, 0x8f),
        (0xe0, 0x8a, 0x3c),
        (0x4a, 0x90, 0xe2),
        (0x8e, 0x5c, 0xc8),
        (0x5b, 0xa8, 0x4f),
    ];
    let (r, g, b) = PALETTE[(id.unsigned_abs() as usize) % PALETTE.len()];
    Color::from_rgb_u8(r, g, b)
}

fn fmt_time(ts: i64) -> String {
    use chrono::{Local, TimeZone};
    match Local.timestamp_opt(ts, 0).single() {
        Some(dt) => {
            if dt.date_naive() == Local::now().date_naive() {
                dt.format("Today at %H:%M").to_string()
            } else {
                dt.format("%d/%m/%Y %H:%M").to_string()
            }
        }
        None => String::new(),
    }
}

fn server_item(s: &Server, me: i64) -> ServerItem {
    ServerItem {
        id: s.id as i32,
        name: s.name.clone().into(),
        initial: initial(&s.name).into(),
        invite: s.invite_code.clone().into(),
        is_owner: s.owner_id == me,
        avatar: tint(s.id),
    }
}

fn message_item(m: &Msg, me: i64) -> MessageItem {
    MessageItem {
        id: m.id as i32,
        author: m.username.clone().into(),
        initial: initial(&m.username).into(),
        text: m.content.clone().into(),
        time: fmt_time(m.created_at).into(),
        mine: m.user_id == me,
        avatar: tint(m.user_id),
    }
}

fn set_messages(ui: &AppWindow, msgs: &[Msg], me: i64) {
    let items: Vec<MessageItem> = msgs.iter().map(|m| message_item(m, me)).collect();
    ui.set_messages(ModelRc::new(VecModel::from(items)));
}

fn push_messages(ui: &AppWindow, msgs: &[Msg], me: i64) {
    let model = ui.get_messages();
    if let Some(vm) = model.as_any().downcast_ref::<VecModel<MessageItem>>() {
        for m in msgs {
            vm.push(message_item(m, me));
        }
        // keep memory bounded on long sessions
        while vm.row_count() > 400 {
            vm.remove(0);
        }
    }
}

fn set_channels_and_members(ui: &AppWindow, channels: &[Channel], members: &[Member]) {
    let ch: Vec<ChannelItem> = channels
        .iter()
        .map(|c| ChannelItem {
            id: c.id as i32,
            name: c.name.clone().into(),
        })
        .collect();
    let mem: Vec<MemberItem> = members
        .iter()
        .map(|m| MemberItem {
            id: m.id as i32,
            name: m.username.clone().into(),
            initial: initial(&m.username).into(),
            avatar: tint(m.id),
        })
        .collect();
    ui.set_channels(ModelRc::new(VecModel::from(ch)));
    ui.set_members(ModelRc::new(VecModel::from(mem)));
}

fn notice(ui: &Ui, msg: String) {
    let _ = ui.upgrade_in_event_loop(move |ui| ui.set_notice(msg.into()));
}

fn get_api(ctx: &Shared) -> Option<(Api, User)> {
    let c = ctx.lock().unwrap();
    Some((c.api.clone()?, c.me.clone()?))
}

// ---------- async actions ----------

async fn do_auth(ui: Ui, ctx: Shared, register: bool, url: String, username: String, password: String) {
    if url.trim().is_empty() || username.trim().is_empty() || password.is_empty() {
        let _ = ui.upgrade_in_event_loop(|ui| {
            ui.set_error_text("Fill in the server address, username and password".into());
            ui.set_busy(false);
        });
        return;
    }

    let api = Api::new(api::normalize_url(&url));
    let res = if register {
        api.register(username.trim(), &password).await
    } else {
        api.login(username.trim(), &password).await
    };

    match res {
        Ok(auth) => {
            let api = api.with_token(auth.token.clone());
            let generation = {
                let mut c = ctx.lock().unwrap();
                c.generation += 1;
                c.api = Some(api);
                c.me = Some(auth.user.clone());
                c.servers.clear();
                c.server_id = None;
                c.channel_id = None;
                c.last_msg = 0;
                c.generation
            };
            let name = auth.user.username.clone();
            let _ = ui.upgrade_in_event_loop(move |ui| {
                ui.set_username(name.into());
                ui.set_error_text("".into());
                ui.set_notice("".into());
                ui.set_busy(false);
                ui.set_selected_server(-1);
                ui.set_in_chat(false);
                ui.set_dialog(0);
                ui.set_servers(ModelRc::new(VecModel::<ServerItem>::default()));
                ui.set_screen(1);
            });
            refresh_servers(&ui, &ctx).await;
            tokio::spawn(poll_loop(ui.clone(), ctx.clone(), generation));
        }
        Err(e) => {
            let _ = ui.upgrade_in_event_loop(move |ui| {
                ui.set_error_text(e.into());
                ui.set_busy(false);
            });
        }
    }
}

async fn refresh_servers(ui: &Ui, ctx: &Shared) {
    let Some((api, me)) = get_api(ctx) else { return };
    match api.servers().await {
        Ok(list) => {
            ctx.lock().unwrap().servers = list.clone();
            let me_id = me.id;
            let _ = ui.upgrade_in_event_loop(move |ui| {
                let items: Vec<ServerItem> = list.iter().map(|s| server_item(s, me_id)).collect();
                ui.set_servers(ModelRc::new(VecModel::from(items)));
            });
        }
        Err(e) => notice(ui, e),
    }
}

/// Loads channels + members of a server and fills the side panel.
async fn load_server(ui: &Ui, ctx: &Shared, id: i64) {
    let Some((api, _)) = get_api(ctx) else { return };
    let (channels, members) = tokio::join!(api.channels(id), api.members(id));
    if ctx.lock().unwrap().server_id != Some(id) {
        return; // the user moved on while we were loading
    }
    match (channels, members) {
        (Ok(ch), Ok(mem)) => {
            let _ = ui.upgrade_in_event_loop(move |ui| set_channels_and_members(&ui, &ch, &mem));
        }
        (Err(e), _) | (_, Err(e)) => notice(ui, e),
    }
}

async fn open_server(ui: Ui, ctx: Shared, id: i64) {
    let info = {
        let mut c = ctx.lock().unwrap();
        c.server_id = Some(id);
        c.channel_id = None;
        c.last_msg = 0;
        let me = c.me.as_ref().map(|u| u.id).unwrap_or(0);
        c.servers
            .iter()
            .find(|s| s.id == id)
            .map(|s| (s.name.clone(), s.invite_code.clone(), s.owner_id == me))
    };
    if let Some((name, invite, owner)) = info {
        let _ = ui.upgrade_in_event_loop(move |ui| {
            ui.set_server_name(name.into());
            ui.set_server_invite(invite.into());
            ui.set_server_owner(owner);
        });
    }
    load_server(&ui, &ctx, id).await;
}

async fn load_channel(ui: Ui, ctx: Shared, channel: i64) {
    let Some((api, me)) = get_api(&ctx) else { return };
    match api.messages(channel, None).await {
        Ok(list) => {
            {
                let mut c = ctx.lock().unwrap();
                if c.channel_id != Some(channel) {
                    return;
                }
                c.last_msg = list.last().map(|m| m.id).unwrap_or(0);
            }
            let _ = ui.upgrade_in_event_loop(move |ui| set_messages(&ui, &list, me.id));
        }
        Err(e) => notice(&ui, e),
    }
}

async fn poll_channel(ui: &Ui, ctx: &Shared, api: &Api, me: i64, channel: i64, after: i64) {
    if let Ok(new) = api.messages(channel, Some(after)).await {
        let Some(last) = new.last().map(|m| m.id) else { return };
        {
            let mut c = ctx.lock().unwrap();
            if c.channel_id != Some(channel) || c.last_msg != after {
                return;
            }
            c.last_msg = last;
        }
        let _ = ui.upgrade_in_event_loop(move |ui| push_messages(&ui, &new, me));
    }
}

async fn poll_loop(ui: Ui, ctx: Shared, generation: u64) {
    let mut tick: u32 = 0;
    loop {
        tokio::time::sleep(Duration::from_millis(1500)).await;
        tick = tick.wrapping_add(1);
        let (api, me, channel, after, server) = {
            let c = ctx.lock().unwrap();
            match (&c.api, &c.me) {
                (Some(api), Some(me)) if c.generation == generation => {
                    (api.clone(), me.id, c.channel_id, c.last_msg, c.server_id)
                }
                _ => return,
            }
        };
        if let Some(ch) = channel {
            poll_channel(&ui, &ctx, &api, me, ch, after).await;
        }
        // every ~10s, pick up new channels and members added by other people
        if tick % 7 == 0 {
            if let Some(sid) = server {
                load_server(&ui, &ctx, sid).await;
            }
        }
    }
}

async fn send_message(ui: Ui, ctx: Shared, text: String) {
    let channel = ctx.lock().unwrap().channel_id;
    let (Some(channel), Some((api, me))) = (channel, get_api(&ctx)) else { return };
    match api.post_message(channel, &text).await {
        Ok(_) => {
            let after = ctx.lock().unwrap().last_msg;
            poll_channel(&ui, &ctx, &api, me.id, channel, after).await;
        }
        Err(e) => notice(&ui, e),
    }
}

async fn delete_message(ui: Ui, ctx: Shared, id: i64) {
    let Some((api, _)) = get_api(&ctx) else { return };
    match api.delete_message(id).await {
        Ok(()) => {
            let channel = ctx.lock().unwrap().channel_id;
            if let Some(ch) = channel {
                load_channel(ui, ctx, ch).await;
            }
        }
        Err(e) => notice(&ui, e),
    }
}

async fn create_server(ui: Ui, ctx: Shared, name: String) {
    let Some((api, _)) = get_api(&ctx) else { return };
    match api.create_server(name.trim()).await {
        Ok(server) => {
            refresh_servers(&ui, &ctx).await;
            let id = server.id;
            let _ = ui.upgrade_in_event_loop(move |ui| ui.set_selected_server(id as i32));
            open_server(ui, ctx, id).await;
        }
        Err(e) => notice(&ui, e),
    }
}

async fn join_server(ui: Ui, ctx: Shared, code: String) {
    let Some((api, _)) = get_api(&ctx) else { return };
    match api.join_server(code.trim()).await {
        Ok(server) => {
            refresh_servers(&ui, &ctx).await;
            let id = server.id;
            let _ = ui.upgrade_in_event_loop(move |ui| ui.set_selected_server(id as i32));
            open_server(ui, ctx, id).await;
        }
        Err(e) => notice(&ui, e),
    }
}

async fn create_channel(ui: Ui, ctx: Shared, name: String) {
    let server = ctx.lock().unwrap().server_id;
    let (Some(server), Some((api, _))) = (server, get_api(&ctx)) else { return };
    match api.create_channel(server, name.trim()).await {
        Ok(_) => load_server(&ui, &ctx, server).await,
        Err(e) => notice(&ui, e),
    }
}

async fn leave_or_delete_server(ui: Ui, ctx: Shared) {
    let (server, owner) = {
        let c = ctx.lock().unwrap();
        let me = c.me.as_ref().map(|u| u.id).unwrap_or(0);
        let sid = c.server_id;
        let owner = sid
            .and_then(|id| c.servers.iter().find(|s| s.id == id))
            .map(|s| s.owner_id == me)
            .unwrap_or(false);
        (sid, owner)
    };
    let (Some(server), Some((api, _))) = (server, get_api(&ctx)) else { return };
    let res = if owner {
        api.delete_server(server).await
    } else {
        api.leave_server(server).await
    };
    match res {
        Ok(()) => {
            {
                let mut c = ctx.lock().unwrap();
                c.server_id = None;
                c.channel_id = None;
            }
            let _ = ui.upgrade_in_event_loop(|ui| {
                ui.set_selected_server(-1);
                ui.set_in_chat(false);
            });
            refresh_servers(&ui, &ctx).await;
        }
        Err(e) => notice(&ui, e),
    }
}

async fn do_logout(ui: Ui, ctx: Shared) {
    let api = {
        let mut c = ctx.lock().unwrap();
        let api = c.api.take();
        c.generation += 1;
        c.me = None;
        c.servers.clear();
        c.server_id = None;
        c.channel_id = None;
        c.last_msg = 0;
        api
    };
    if let Some(api) = api {
        let _ = api.logout().await;
    }
    let _ = ui.upgrade_in_event_loop(|ui| {
        ui.set_screen(0);
        ui.set_in_chat(false);
        ui.set_dialog(0);
        ui.set_selected_server(-1);
        ui.set_notice("".into());
        ui.set_servers(ModelRc::new(VecModel::<ServerItem>::default()));
        ui.set_channels(ModelRc::new(VecModel::<ChannelItem>::default()));
        ui.set_members(ModelRc::new(VecModel::<MemberItem>::default()));
        ui.set_messages(ModelRc::new(VecModel::<MessageItem>::default()));
    });
}

// ---------- entry point ----------

pub fn run() {
    let rt = tokio::runtime::Runtime::new().expect("failed to start tokio runtime");
    let handle = rt.handle().clone();
    let ctx: Shared = Arc::new(Mutex::new(Ctx::default()));

    let ui = AppWindow::new().expect("failed to create window");
    ui.set_servers(ModelRc::new(VecModel::<ServerItem>::default()));
    ui.set_channels(ModelRc::new(VecModel::<ChannelItem>::default()));
    ui.set_members(ModelRc::new(VecModel::<MemberItem>::default()));
    ui.set_messages(ModelRc::new(VecModel::<MessageItem>::default()));

    // Login / register
    for register in [false, true] {
        let (weak, ctx, handle) = (ui.as_weak(), ctx.clone(), handle.clone());
        let on = move |url: slint::SharedString, user: slint::SharedString, pass: slint::SharedString| {
            if let Some(ui) = weak.upgrade() {
                ui.set_busy(true);
                ui.set_error_text("".into());
            }
            handle.spawn(do_auth(
                weak.clone(),
                ctx.clone(),
                register,
                url.to_string(),
                user.to_string(),
                pass.to_string(),
            ));
        };
        if register {
            ui.on_register(on);
        } else {
            ui.on_login(on);
        }
    }

    {
        let (weak, ctx, handle) = (ui.as_weak(), ctx.clone(), handle.clone());
        ui.on_logout(move || {
            handle.spawn(do_logout(weak.clone(), ctx.clone()));
        });
    }

    {
        let (weak, ctx, handle) = (ui.as_weak(), ctx.clone(), handle.clone());
        ui.on_select_server(move |id| {
            if let Some(ui) = weak.upgrade() {
                ui.set_in_chat(false);
                ui.set_channels(ModelRc::new(VecModel::<ChannelItem>::default()));
                ui.set_members(ModelRc::new(VecModel::<MemberItem>::default()));
                ui.set_messages(ModelRc::new(VecModel::<MessageItem>::default()));
                ui.set_notice("".into());
            }
            if id < 0 {
                let mut c = ctx.lock().unwrap();
                c.server_id = None;
                c.channel_id = None;
                return;
            }
            handle.spawn(open_server(weak.clone(), ctx.clone(), id as i64));
        });
    }

    {
        let (weak, ctx, handle) = (ui.as_weak(), ctx.clone(), handle.clone());
        ui.on_select_channel(move |id| {
            if id < 0 {
                let mut c = ctx.lock().unwrap();
                c.channel_id = None;
                c.last_msg = 0;
                return;
            }
            if let Some(ui) = weak.upgrade() {
                ui.set_messages(ModelRc::new(VecModel::<MessageItem>::default()));
            }
            {
                let mut c = ctx.lock().unwrap();
                c.channel_id = Some(id as i64);
                c.last_msg = 0;
            }
            handle.spawn(load_channel(weak.clone(), ctx.clone(), id as i64));
        });
    }

    {
        let (weak, ctx, handle) = (ui.as_weak(), ctx.clone(), handle.clone());
        ui.on_create_server(move |name| {
            if !name.trim().is_empty() {
                handle.spawn(create_server(weak.clone(), ctx.clone(), name.to_string()));
            }
        });
    }

    {
        let (weak, ctx, handle) = (ui.as_weak(), ctx.clone(), handle.clone());
        ui.on_join_server(move |code| {
            if !code.trim().is_empty() {
                handle.spawn(join_server(weak.clone(), ctx.clone(), code.to_string()));
            }
        });
    }

    {
        let (weak, ctx, handle) = (ui.as_weak(), ctx.clone(), handle.clone());
        ui.on_create_channel(move |name| {
            if !name.trim().is_empty() {
                handle.spawn(create_channel(weak.clone(), ctx.clone(), name.to_string()));
            }
        });
    }

    {
        let (weak, ctx, handle) = (ui.as_weak(), ctx.clone(), handle.clone());
        ui.on_leave_server(move || {
            handle.spawn(leave_or_delete_server(weak.clone(), ctx.clone()));
        });
    }

    {
        let (weak, ctx, handle) = (ui.as_weak(), ctx.clone(), handle.clone());
        ui.on_send_message(move |text| {
            let text = text.trim().to_string();
            if !text.is_empty() {
                handle.spawn(send_message(weak.clone(), ctx.clone(), text));
            }
        });
    }

    {
        let (weak, ctx, handle) = (ui.as_weak(), ctx.clone(), handle.clone());
        ui.on_delete_message(move |id| {
            handle.spawn(delete_message(weak.clone(), ctx.clone(), id as i64));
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
    pebble::run();
}
__FILE_END__
mkdir -p "src"
cat > "src/api.rs" <<'__FILE_END__'
//! Thin async wrapper around the Pebble server's JSON API.

use reqwest::{Client, RequestBuilder};
use serde::de::DeserializeOwned;
use serde::Deserialize;
use serde_json::json;

#[derive(Clone, Debug, Deserialize)]
pub struct User {
    pub id: i64,
    pub username: String,
}

#[derive(Clone, Debug, Deserialize)]
pub struct AuthResp {
    pub token: String,
    pub user: User,
}

#[derive(Clone, Debug, Deserialize)]
pub struct Server {
    pub id: i64,
    pub name: String,
    pub invite_code: String,
    pub owner_id: i64,
}

#[derive(Clone, Debug, Deserialize)]
pub struct Channel {
    pub id: i64,
    pub name: String,
}

#[derive(Clone, Debug, Deserialize)]
pub struct Member {
    pub id: i64,
    pub username: String,
}

#[derive(Clone, Debug, Deserialize)]
pub struct Msg {
    pub id: i64,
    pub user_id: i64,
    pub username: String,
    pub content: String,
    pub created_at: i64,
}

#[derive(Clone)]
pub struct Api {
    http: Client,
    base: String,
    token: Option<String>,
}

/// Adds https:// when the user typed a bare address, and strips trailing slashes.
pub fn normalize_url(input: &str) -> String {
    let s = input.trim().trim_end_matches('/').to_string();
    if s.starts_with("http://") || s.starts_with("https://") {
        s
    } else {
        format!("https://{s}")
    }
}

impl Api {
    pub fn new(base: String) -> Self {
        let http = Client::builder()
            .timeout(std::time::Duration::from_secs(20))
            .build()
            .expect("failed to build http client");
        Api {
            http,
            base,
            token: None,
        }
    }

    pub fn with_token(mut self, token: String) -> Self {
        self.token = Some(token);
        self
    }

    fn url(&self, path: &str) -> String {
        format!("{}/api{}", self.base, path)
    }

    async fn send<T: DeserializeOwned>(&self, req: RequestBuilder) -> Result<T, String> {
        let req = match &self.token {
            Some(t) => req.bearer_auth(t),
            None => req,
        };
        let resp = req
            .send()
            .await
            .map_err(|e| format!("Can't reach the server: {e}"))?;
        let status = resp.status();
        if status.is_success() {
            resp.json::<T>()
                .await
                .map_err(|e| format!("Unexpected reply from server: {e}"))
        } else {
            let body = resp.text().await.unwrap_or_default();
            let msg = serde_json::from_str::<serde_json::Value>(&body)
                .ok()
                .and_then(|v| v.get("error").and_then(|e| e.as_str()).map(String::from));
            Err(msg.unwrap_or_else(|| format!("Server error ({status})")))
        }
    }

    pub async fn register(&self, username: &str, password: &str) -> Result<AuthResp, String> {
        let req = self
            .http
            .post(self.url("/register"))
            .json(&json!({ "username": username, "password": password }));
        self.send(req).await
    }

    pub async fn login(&self, username: &str, password: &str) -> Result<AuthResp, String> {
        let req = self
            .http
            .post(self.url("/login"))
            .json(&json!({ "username": username, "password": password }));
        self.send(req).await
    }

    pub async fn logout(&self) -> Result<(), String> {
        let req = self.http.post(self.url("/logout"));
        self.send::<serde_json::Value>(req).await.map(|_| ())
    }

    pub async fn servers(&self) -> Result<Vec<Server>, String> {
        self.send(self.http.get(self.url("/servers"))).await
    }

    pub async fn create_server(&self, name: &str) -> Result<Server, String> {
        let req = self
            .http
            .post(self.url("/servers"))
            .json(&json!({ "name": name }));
        self.send(req).await
    }

    pub async fn join_server(&self, code: &str) -> Result<Server, String> {
        let req = self
            .http
            .post(self.url("/servers/join"))
            .json(&json!({ "invite_code": code }));
        self.send(req).await
    }

    pub async fn delete_server(&self, id: i64) -> Result<(), String> {
        let req = self.http.delete(self.url(&format!("/servers/{id}")));
        self.send::<serde_json::Value>(req).await.map(|_| ())
    }

    pub async fn leave_server(&self, id: i64) -> Result<(), String> {
        let req = self.http.post(self.url(&format!("/servers/{id}/leave")));
        self.send::<serde_json::Value>(req).await.map(|_| ())
    }

    pub async fn channels(&self, server_id: i64) -> Result<Vec<Channel>, String> {
        self.send(self.http.get(self.url(&format!("/servers/{server_id}/channels"))))
            .await
    }

    pub async fn create_channel(&self, server_id: i64, name: &str) -> Result<Channel, String> {
        let req = self
            .http
            .post(self.url(&format!("/servers/{server_id}/channels")))
            .json(&json!({ "name": name }));
        self.send(req).await
    }

    pub async fn members(&self, server_id: i64) -> Result<Vec<Member>, String> {
        self.send(self.http.get(self.url(&format!("/servers/{server_id}/members"))))
            .await
    }

    /// `after = None` returns the latest 100 messages, `Some(id)` only newer ones.
    pub async fn messages(&self, channel_id: i64, after: Option<i64>) -> Result<Vec<Msg>, String> {
        let mut req = self
            .http
            .get(self.url(&format!("/channels/{channel_id}/messages")));
        if let Some(a) = after {
            req = req.query(&[("after", a)]);
        }
        self.send(req).await
    }

    pub async fn post_message(&self, channel_id: i64, content: &str) -> Result<Msg, String> {
        let req = self
            .http
            .post(self.url(&format!("/channels/{channel_id}/messages")))
            .json(&json!({ "content": content }));
        self.send(req).await
    }

    pub async fn delete_message(&self, id: i64) -> Result<(), String> {
        let req = self.http.delete(self.url(&format!("/messages/{id}")));
        self.send::<serde_json::Value>(req).await.map(|_| ())
    }
}
__FILE_END__
mkdir -p "ui"
cat > "ui/app.slint" <<'__FILE_END__'
import { LineEdit, ScrollView } from "std-widgets.slint";

export struct ServerItem {
    id: int,
    name: string,
    initial: string,
    invite: string,
    is-owner: bool,
    avatar: color,
}

export struct ChannelItem {
    id: int,
    name: string,
}

export struct MemberItem {
    id: int,
    name: string,
    initial: string,
    avatar: color,
}

export struct MessageItem {
    id: int,
    author: string,
    initial: string,
    text: string,
    time: string,
    mine: bool,
    avatar: color,
}

global Theme {
    out property <color> rail: #1a1b20;
    out property <color> panel: #24262c;
    out property <color> chat: #2c2f36;
    out property <color> field: #383b44;
    out property <color> accent: #7a6cff;
    out property <color> text: #eceef2;
    out property <color> muted: #9aa0ad;
    out property <color> danger: #e5484d;
    out property <color> good: #3fbf7f;
}

component Avatar inherits Rectangle {
    in property <string> initial;
    in property <color> tint;
    in property <length> size: 40px;
    width: size;
    height: size;
    border-radius: size / 2;
    background: tint;
    Text {
        text: root.initial;
        color: white;
        font-weight: 700;
        font-size: root.size * 0.45;
        width: 100%;
        height: 100%;
        horizontal-alignment: center;
        vertical-alignment: center;
    }
}

component Btn inherits Rectangle {
    in property <string> label;
    in property <color> fill: Theme.accent;
    callback clicked;
    height: 44px;
    border-radius: 8px;
    background: ta.pressed ? root.fill.darker(0.25) : root.fill;
    Text {
        text: root.label;
        color: white;
        font-weight: 600;
        width: 100%;
        height: 100%;
        horizontal-alignment: center;
        vertical-alignment: center;
    }
    ta := TouchArea {
        clicked => { root.clicked(); }
    }
}

component Caption inherits Text {
    color: Theme.muted;
    font-size: 11px;
    font-weight: 700;
}

component LoginScreen inherits Rectangle {
    in property <string> error;
    in property <bool> busy;
    callback login(string, string, string);
    callback register(string, string, string);
    background: Theme.chat;

    ScrollView {
        VerticalLayout {
            padding: 24px;
            spacing: 10px;
            alignment: center;

            Text {
                text: "Pebble";
                font-size: 38px;
                font-weight: 800;
                color: Theme.text;
                horizontal-alignment: center;
            }
            Text {
                text: "A fan-made chat app. Not affiliated with Discord.";
                color: Theme.muted;
                font-size: 12px;
                wrap: word-wrap;
                horizontal-alignment: center;
            }
            Rectangle { height: 10px; }

            Caption { text: "SERVER ADDRESS"; }
            url := LineEdit { placeholder-text: "https://your-server.app.github.dev"; }
            Caption { text: "USERNAME"; }
            user := LineEdit { placeholder-text: "username"; }
            Caption { text: "PASSWORD"; }
            pass := LineEdit {
                placeholder-text: "password";
                input-type: InputType.password;
            }

            if root.error != "": Text {
                text: root.error;
                color: Theme.danger;
                wrap: word-wrap;
            }

            Btn {
                label: root.busy ? "Please wait..." : "Log in";
                clicked => {
                    if (!root.busy) { root.login(url.text, user.text, pass.text); }
                }
            }
            Btn {
                label: "Create account";
                fill: Theme.field;
                clicked => {
                    if (!root.busy) { root.register(url.text, user.text, pass.text); }
                }
            }
        }
    }
}

export component AppWindow inherits Window {
    title: "Pebble";
    preferred-width: 400px;
    preferred-height: 760px;
    background: Theme.chat;

    in property <int> screen: 0;
    in property <string> error-text;
    in property <bool> busy;
    in-out property <string> notice;
    in property <string> username;

    in property <[ServerItem]> servers;
    in-out property <int> selected-server: -1;
    in property <string> server-name;
    in property <string> server-invite;
    in property <bool> server-owner;
    in property <[ChannelItem]> channels;
    in property <[MemberItem]> members;

    in-out property <bool> in-chat: false;
    in-out property <string> channel-title;
    in property <[MessageItem]> messages;

    // 0 none, 1 add-chooser, 2 create server, 3 join server,
    // 4 create channel, 5 server options, 6 members
    in-out property <int> dialog: 0;

    callback login(string, string, string);
    callback register(string, string, string);
    callback logout();
    callback select-server(int);
    callback select-channel(int);
    callback create-server(string);
    callback join-server(string);
    callback create-channel(string);
    callback leave-server();
    callback send-message(string);
    callback delete-message(int);

    if root.screen == 0: LoginScreen {
        width: parent.width;
        height: parent.height;
        error: root.error-text;
        busy: root.busy;
        login(u, n, p) => { root.login(u, n, p); }
        register(u, n, p) => { root.register(u, n, p); }
    }

    if root.screen == 1: Rectangle {
        width: parent.width;
        height: parent.height;
        background: Theme.panel;

        HorizontalLayout {
            // ---------- server rail ----------
            Rectangle {
                width: 68px;
                background: Theme.rail;
                ScrollView {
                    VerticalLayout {
                        padding: 10px;
                        spacing: 10px;
                        alignment: start;

                        Rectangle {
                            height: 48px;
                            background: root.selected-server == -1 ? Theme.accent : Theme.field;
                            border-radius: root.selected-server == -1 ? 16px : 24px;
                            Text {
                                text: "H";
                                color: white;
                                font-weight: 700;
                                width: 100%;
                                height: 100%;
                                horizontal-alignment: center;
                                vertical-alignment: center;
                            }
                            TouchArea {
                                clicked => {
                                    root.selected-server = -1;
                                    root.select-server(-1);
                                }
                            }
                        }

                        for s in root.servers: Rectangle {
                            height: 48px;
                            background: s.avatar;
                            border-radius: root.selected-server == s.id ? 16px : 24px;
                            Text {
                                text: s.initial;
                                color: white;
                                font-weight: 700;
                                font-size: 18px;
                                width: 100%;
                                height: 100%;
                                horizontal-alignment: center;
                                vertical-alignment: center;
                            }
                            TouchArea {
                                clicked => {
                                    root.selected-server = s.id;
                                    root.select-server(s.id);
                                }
                            }
                        }

                        Rectangle {
                            height: 48px;
                            background: Theme.field;
                            border-radius: 24px;
                            Text {
                                text: "+";
                                color: Theme.good;
                                font-size: 26px;
                                font-weight: 700;
                                width: 100%;
                                height: 100%;
                                horizontal-alignment: center;
                                vertical-alignment: center;
                            }
                            TouchArea {
                                clicked => { root.dialog = 1; }
                            }
                        }
                    }
                }
            }

            // ---------- side panel ----------
            VerticalLayout {
                horizontal-stretch: 1;

                if root.notice != "": Rectangle {
                    height: 40px;
                    background: Theme.danger;
                    Text {
                        text: root.notice;
                        color: white;
                        font-size: 12px;
                        width: 100%;
                        height: 100%;
                        horizontal-alignment: center;
                        vertical-alignment: center;
                        overflow: elide;
                    }
                    TouchArea {
                        clicked => { root.notice = ""; }
                    }
                }

                // Home page
                if root.selected-server == -1: VerticalLayout {
                    vertical-stretch: 1;
                    padding: 16px;
                    spacing: 12px;

                    Text {
                        text: "Home";
                        font-size: 26px;
                        font-weight: 800;
                        color: Theme.text;
                    }
                    Text {
                        text: "Welcome back, " + root.username;
                        color: Theme.muted;
                        wrap: word-wrap;
                    }
                    Btn {
                        label: "Create a server";
                        clicked => { root.dialog = 2; }
                    }
                    Btn {
                        label: "Join a server";
                        fill: Theme.field;
                        clicked => { root.dialog = 3; }
                    }
                    Caption { text: "YOUR SERVERS"; }

                    ScrollView {
                        vertical-stretch: 1;
                        VerticalLayout {
                            spacing: 8px;
                            alignment: start;

                            if root.servers.length == 0: Text {
                                text: "You're not in any servers yet. Create one, or join with an invite code.";
                                color: Theme.muted;
                                wrap: word-wrap;
                            }

                            for s in root.servers: Rectangle {
                                height: 56px;
                                background: Theme.field;
                                border-radius: 8px;
                                HorizontalLayout {
                                    padding: 8px;
                                    spacing: 12px;
                                    Avatar {
                                        initial: s.initial;
                                        tint: s.avatar;
                                        size: 40px;
                                    }
                                    Text {
                                        text: s.name;
                                        color: Theme.text;
                                        font-weight: 600;
                                        vertical-alignment: center;
                                        overflow: elide;
                                        horizontal-stretch: 1;
                                    }
                                }
                                TouchArea {
                                    clicked => {
                                        root.selected-server = s.id;
                                        root.select-server(s.id);
                                    }
                                }
                            }
                        }
                    }

                    Btn {
                        label: "Log out";
                        fill: Theme.danger;
                        clicked => { root.logout(); }
                    }
                }

                // A server: channel list
                if root.selected-server != -1: VerticalLayout {
                    vertical-stretch: 1;

                    Rectangle {
                        height: 56px;
                        background: Theme.panel;
                        HorizontalLayout {
                            padding-left: 16px;
                            padding-right: 4px;
                            Text {
                                text: root.server-name;
                                font-size: 18px;
                                font-weight: 700;
                                color: Theme.text;
                                vertical-alignment: center;
                                overflow: elide;
                                horizontal-stretch: 1;
                            }
                            Rectangle {
                                width: 52px;
                                Text {
                                    text: "...";
                                    color: Theme.text;
                                    font-size: 20px;
                                    font-weight: 700;
                                    width: 100%;
                                    height: 100%;
                                    horizontal-alignment: center;
                                    vertical-alignment: center;
                                }
                                TouchArea {
                                    clicked => { root.dialog = 5; }
                                }
                            }
                        }
                    }

                    ScrollView {
                        vertical-stretch: 1;
                        VerticalLayout {
                            padding: 10px;
                            spacing: 4px;
                            alignment: start;

                            Caption { text: "TEXT CHANNELS"; }

                            for c in root.channels: Rectangle {
                                height: 44px;
                                border-radius: 6px;
                                background: cta.pressed ? Theme.field : transparent;
                                Text {
                                    text: "#  " + c.name;
                                    color: Theme.text;
                                    x: 10px;
                                    height: 100%;
                                    vertical-alignment: center;
                                }
                                cta := TouchArea {
                                    clicked => {
                                        root.channel-title = c.name;
                                        root.in-chat = true;
                                        root.select-channel(c.id);
                                    }
                                }
                            }

                            if root.server-owner: Rectangle {
                                height: 44px;
                                border-radius: 6px;
                                background: acta.pressed ? Theme.field : transparent;
                                Text {
                                    text: "+  Add channel";
                                    color: Theme.good;
                                    x: 10px;
                                    height: 100%;
                                    vertical-alignment: center;
                                }
                                acta := TouchArea {
                                    clicked => { root.dialog = 4; }
                                }
                            }
                        }
                    }

                    Rectangle {
                        height: 64px;
                        background: Theme.rail;
                        HorizontalLayout {
                            padding: 10px;
                            Btn {
                                label: "Members (" + root.members.length + ")";
                                fill: Theme.field;
                                clicked => { root.dialog = 6; }
                            }
                        }
                    }
                }
            }
        }

        // ---------- chat view (covers everything) ----------
        if root.in-chat: Rectangle {
            width: parent.width;
            height: parent.height;
            background: Theme.chat;

            VerticalLayout {
                Rectangle {
                    height: 56px;
                    background: Theme.panel;
                    HorizontalLayout {
                        padding-right: 8px;
                        Rectangle {
                            width: 52px;
                            Text {
                                text: "<";
                                color: Theme.text;
                                font-size: 24px;
                                font-weight: 700;
                                width: 100%;
                                height: 100%;
                                horizontal-alignment: center;
                                vertical-alignment: center;
                            }
                            TouchArea {
                                clicked => {
                                    root.in-chat = false;
                                    root.select-channel(-1);
                                }
                            }
                        }
                        Text {
                            text: "# " + root.channel-title;
                            color: Theme.text;
                            font-size: 17px;
                            font-weight: 700;
                            vertical-alignment: center;
                            overflow: elide;
                            horizontal-stretch: 1;
                        }
                        Rectangle {
                            width: 84px;
                            Text {
                                text: "Members";
                                color: Theme.muted;
                                font-size: 13px;
                                font-weight: 600;
                                width: 100%;
                                height: 100%;
                                horizontal-alignment: center;
                                vertical-alignment: center;
                            }
                            TouchArea {
                                clicked => { root.dialog = 6; }
                            }
                        }
                    }
                }

                msgs := ScrollView {
                    vertical-stretch: 1;
                    changed content-height => {
                        self.content-y = min(0px, self.height - self.content-height);
                    }

                    VerticalLayout {
                        padding: 8px;
                        spacing: 6px;
                        alignment: start;

                        if root.messages.length == 0: Text {
                            text: "No messages yet. Say hello!";
                            color: Theme.muted;
                            horizontal-alignment: center;
                        }

                        for m in root.messages: HorizontalLayout {
                            spacing: 10px;
                            VerticalLayout {
                                alignment: start;
                                Avatar {
                                    initial: m.initial;
                                    tint: m.avatar;
                                    size: 38px;
                                }
                            }
                            VerticalLayout {
                                spacing: 2px;
                                horizontal-stretch: 1;
                                HorizontalLayout {
                                    spacing: 8px;
                                    Text {
                                        text: m.author;
                                        color: m.mine ? Theme.accent : Theme.text;
                                        font-weight: 700;
                                    }
                                    Text {
                                        text: m.time;
                                        color: Theme.muted;
                                        font-size: 11px;
                                        vertical-alignment: center;
                                    }
                                    Rectangle { horizontal-stretch: 1; }
                                    if m.mine: Rectangle {
                                        width: 56px;
                                        Text {
                                            text: "delete";
                                            color: Theme.danger;
                                            font-size: 11px;
                                            width: 100%;
                                            height: 100%;
                                            horizontal-alignment: right;
                                            vertical-alignment: center;
                                        }
                                        TouchArea {
                                            clicked => { root.delete-message(m.id); }
                                        }
                                    }
                                }
                                Text {
                                    text: m.text;
                                    color: Theme.text;
                                    wrap: word-wrap;
                                }
                            }
                        }
                    }
                }

                Rectangle {
                    height: 68px;
                    background: Theme.panel;
                    HorizontalLayout {
                        padding: 10px;
                        spacing: 8px;
                        msg := LineEdit {
                            placeholder-text: "Message #" + root.channel-title;
                            horizontal-stretch: 1;
                            accepted(t) => {
                                root.send-message(t);
                                self.text = "";
                            }
                        }
                        Rectangle {
                            width: 68px;
                            border-radius: 8px;
                            background: Theme.accent;
                            Text {
                                text: "Send";
                                color: white;
                                font-weight: 600;
                                width: 100%;
                                height: 100%;
                                horizontal-alignment: center;
                                vertical-alignment: center;
                            }
                            TouchArea {
                                clicked => {
                                    root.send-message(msg.text);
                                    msg.text = "";
                                }
                            }
                        }
                    }
                }
            }
        }

        // ---------- dialogs ----------
        if root.dialog != 0: Rectangle {
            width: parent.width;
            height: parent.height;
            background: #000000aa;

            TouchArea {
                clicked => { root.dialog = 0; }
            }

            VerticalLayout {
                alignment: center;
                padding: 24px;

                Rectangle {
                    background: Theme.panel;
                    border-radius: 14px;
                    TouchArea { }

                    if root.dialog == 1: VerticalLayout {
                        padding: 18px;
                        spacing: 10px;
                        Text {
                            text: "Add a server";
                            color: Theme.text;
                            font-size: 20px;
                            font-weight: 700;
                        }
                        Btn {
                            label: "Create my own";
                            clicked => { root.dialog = 2; }
                        }
                        Btn {
                            label: "Join with an invite code";
                            fill: Theme.field;
                            clicked => { root.dialog = 3; }
                        }
                        Btn {
                            label: "Cancel";
                            fill: Theme.rail;
                            clicked => { root.dialog = 0; }
                        }
                    }

                    if root.dialog == 2: VerticalLayout {
                        padding: 18px;
                        spacing: 10px;
                        Text {
                            text: "Create a server";
                            color: Theme.text;
                            font-size: 20px;
                            font-weight: 700;
                        }
                        Caption { text: "SERVER NAME"; }
                        sname := LineEdit { placeholder-text: "My cool server"; }
                        Btn {
                            label: "Create";
                            clicked => {
                                root.create-server(sname.text);
                                root.dialog = 0;
                            }
                        }
                        Btn {
                            label: "Cancel";
                            fill: Theme.rail;
                            clicked => { root.dialog = 0; }
                        }
                    }

                    if root.dialog == 3: VerticalLayout {
                        padding: 18px;
                        spacing: 10px;
                        Text {
                            text: "Join a server";
                            color: Theme.text;
                            font-size: 20px;
                            font-weight: 700;
                        }
                        Caption { text: "INVITE CODE"; }
                        jcode := LineEdit { placeholder-text: "AB12CD34"; }
                        Btn {
                            label: "Join";
                            clicked => {
                                root.join-server(jcode.text);
                                root.dialog = 0;
                            }
                        }
                        Btn {
                            label: "Cancel";
                            fill: Theme.rail;
                            clicked => { root.dialog = 0; }
                        }
                    }

                    if root.dialog == 4: VerticalLayout {
                        padding: 18px;
                        spacing: 10px;
                        Text {
                            text: "Add a channel";
                            color: Theme.text;
                            font-size: 20px;
                            font-weight: 700;
                        }
                        Caption { text: "CHANNEL NAME"; }
                        cname := LineEdit { placeholder-text: "new-channel"; }
                        Btn {
                            label: "Create channel";
                            clicked => {
                                root.create-channel(cname.text);
                                root.dialog = 0;
                            }
                        }
                        Btn {
                            label: "Cancel";
                            fill: Theme.rail;
                            clicked => { root.dialog = 0; }
                        }
                    }

                    if root.dialog == 5: VerticalLayout {
                        padding: 18px;
                        spacing: 10px;
                        Text {
                            text: root.server-name;
                            color: Theme.text;
                            font-size: 20px;
                            font-weight: 700;
                            overflow: elide;
                        }
                        Caption { text: "INVITE CODE (share it so friends can join)"; }
                        LineEdit {
                            text: root.server-invite;
                            read-only: true;
                        }
                        Btn {
                            label: root.server-owner ? "Delete server" : "Leave server";
                            fill: Theme.danger;
                            clicked => {
                                root.leave-server();
                                root.dialog = 0;
                            }
                        }
                        Btn {
                            label: "Close";
                            fill: Theme.rail;
                            clicked => { root.dialog = 0; }
                        }
                    }

                    if root.dialog == 6: VerticalLayout {
                        padding: 18px;
                        spacing: 10px;
                        Text {
                            text: "Members (" + root.members.length + ")";
                            color: Theme.text;
                            font-size: 20px;
                            font-weight: 700;
                        }
                        ScrollView {
                            height: min(root.members.length * 50px + 8px, 340px);
                            VerticalLayout {
                                spacing: 6px;
                                alignment: start;
                                for mem in root.members: HorizontalLayout {
                                    spacing: 12px;
                                    height: 44px;
                                    Avatar {
                                        initial: mem.initial;
                                        tint: mem.avatar;
                                        size: 38px;
                                    }
                                    Text {
                                        text: mem.name;
                                        color: Theme.text;
                                        vertical-alignment: center;
                                        overflow: elide;
                                        horizontal-stretch: 1;
                                    }
                                }
                            }
                        }
                        Btn {
                            label: "Close";
                            fill: Theme.rail;
                            clicked => { root.dialog = 0; }
                        }
                    }
                }
            }
        }
    }
}
__FILE_END__
mkdir -p "server"
cat > "server/Cargo.toml" <<'__FILE_END__'
[package]
name = "pebble_server"
version = "0.1.0"
edition = "2021"

[dependencies]
axum = "0.7"
tokio = { version = "1", features = ["rt-multi-thread", "macros", "net"] }
serde = { version = "1", features = ["derive"] }
serde_json = "1"
rusqlite = { version = "0.31", features = ["bundled"] }
argon2 = "0.5"
rand = "0.8"

# Keeps this crate separate from the app crate in the parent folder.
[workspace]

[profile.dev]
opt-level = 2
__FILE_END__
mkdir -p "server/src"
cat > "server/src/main.rs" <<'__FILE_END__'
//! Pebble server: accounts, servers, channels and messages over a small JSON API.
//! Data is stored in a SQLite file (PEBBLE_DB, default ./pebble.db).
//! Listens on 0.0.0.0:$PORT (default 3000). No TLS: put it behind HTTPS (a Codespace
//! public port or a reverse proxy does this for you).

use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};

use argon2::password_hash::rand_core::OsRng;
use argon2::password_hash::{PasswordHash, PasswordHasher, PasswordVerifier, SaltString};
use argon2::Argon2;
use axum::async_trait;
use axum::extract::{FromRequestParts, Path, Query, State};
use axum::http::request::Parts;
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use axum::routing::{delete, get, post};
use axum::{Json, Router};
use rand::distributions::Alphanumeric;
use rand::Rng;
use rusqlite::{params, Connection, OptionalExtension};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

// ---------- state & errors ----------

#[derive(Clone)]
struct AppState {
    db: Arc<Mutex<Connection>>,
}

struct ApiError(StatusCode, String);

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        (self.0, Json(json!({ "error": self.1 }))).into_response()
    }
}

impl From<rusqlite::Error> for ApiError {
    fn from(e: rusqlite::Error) -> Self {
        eprintln!("database error: {e}");
        ApiError(StatusCode::INTERNAL_SERVER_ERROR, "Database error".into())
    }
}

fn bad(msg: &str) -> ApiError {
    ApiError(StatusCode::BAD_REQUEST, msg.into())
}
fn forbidden(msg: &str) -> ApiError {
    ApiError(StatusCode::FORBIDDEN, msg.into())
}
fn not_found(msg: &str) -> ApiError {
    ApiError(StatusCode::NOT_FOUND, msg.into())
}
fn unauthorized(msg: &str) -> ApiError {
    ApiError(StatusCode::UNAUTHORIZED, msg.into())
}
fn internal() -> ApiError {
    ApiError(StatusCode::INTERNAL_SERVER_ERROR, "Something went wrong".into())
}

type ApiResult<T> = Result<Json<T>, ApiError>;

// ---------- auth extractor ----------

struct AuthUser {
    id: i64,
    token: String,
}

#[async_trait]
impl FromRequestParts<AppState> for AuthUser {
    type Rejection = ApiError;

    async fn from_request_parts(parts: &mut Parts, state: &AppState) -> Result<Self, ApiError> {
        let token = parts
            .headers
            .get("authorization")
            .and_then(|v| v.to_str().ok())
            .and_then(|v| v.strip_prefix("Bearer "))
            .ok_or_else(|| unauthorized("Not logged in"))?
            .to_string();
        let db = state.db.lock().unwrap();
        let id: Option<i64> = db
            .query_row(
                "SELECT user_id FROM sessions WHERE token = ?1",
                [&token],
                |r| r.get(0),
            )
            .optional()?;
        match id {
            Some(id) => Ok(AuthUser { id, token }),
            None => Err(unauthorized("Session expired, please log in again")),
        }
    }
}

// ---------- output types ----------

#[derive(Serialize)]
struct UserOut {
    id: i64,
    username: String,
}
#[derive(Serialize)]
struct AuthOut {
    token: String,
    user: UserOut,
}
#[derive(Serialize)]
struct ServerOut {
    id: i64,
    name: String,
    invite_code: String,
    owner_id: i64,
}
#[derive(Serialize)]
struct ChannelOut {
    id: i64,
    name: String,
}
#[derive(Serialize)]
struct MemberOut {
    id: i64,
    username: String,
}
#[derive(Serialize)]
struct MessageOut {
    id: i64,
    user_id: i64,
    username: String,
    content: String,
    created_at: i64,
}

// ---------- helpers ----------

fn now() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

fn random_string(n: usize) -> String {
    rand::thread_rng()
        .sample_iter(&Alphanumeric)
        .take(n)
        .map(char::from)
        .collect()
}

fn is_member(db: &Connection, server_id: i64, user_id: i64) -> Result<bool, rusqlite::Error> {
    Ok(db
        .query_row(
            "SELECT 1 FROM members WHERE server_id = ?1 AND user_id = ?2",
            params![server_id, user_id],
            |_| Ok(()),
        )
        .optional()?
        .is_some())
}

fn require_member(db: &Connection, server_id: i64, user_id: i64) -> Result<(), ApiError> {
    let exists: Option<i64> = db
        .query_row("SELECT id FROM servers WHERE id = ?1", [server_id], |r| r.get(0))
        .optional()?;
    if exists.is_none() {
        return Err(not_found("Server not found"));
    }
    if is_member(db, server_id, user_id)? {
        Ok(())
    } else {
        Err(forbidden("You are not in this server"))
    }
}

fn require_channel_access(db: &Connection, channel_id: i64, user_id: i64) -> Result<(), ApiError> {
    let sid: Option<i64> = db
        .query_row(
            "SELECT server_id FROM channels WHERE id = ?1",
            [channel_id],
            |r| r.get(0),
        )
        .optional()?;
    match sid {
        None => Err(not_found("Channel not found")),
        Some(sid) => {
            if is_member(db, sid, user_id)? {
                Ok(())
            } else {
                Err(forbidden("You are not in this server"))
            }
        }
    }
}

fn new_session(db: &Connection, user_id: i64) -> Result<String, ApiError> {
    let token = random_string(48);
    db.execute(
        "INSERT INTO sessions (token, user_id, created_at) VALUES (?1, ?2, ?3)",
        params![token, user_id, now()],
    )?;
    Ok(token)
}

fn server_by_id(db: &Connection, id: i64) -> Result<Option<ServerOut>, rusqlite::Error> {
    db.query_row(
        "SELECT id, name, invite_code, owner_id FROM servers WHERE id = ?1",
        [id],
        |r| {
            Ok(ServerOut {
                id: r.get(0)?,
                name: r.get(1)?,
                invite_code: r.get(2)?,
                owner_id: r.get(3)?,
            })
        },
    )
    .optional()
}

fn message_from_row(r: &rusqlite::Row) -> rusqlite::Result<MessageOut> {
    Ok(MessageOut {
        id: r.get(0)?,
        user_id: r.get(1)?,
        username: r.get(2)?,
        content: r.get(3)?,
        created_at: r.get(4)?,
    })
}

// ---------- accounts ----------

#[derive(Deserialize)]
struct Creds {
    username: String,
    password: String,
}

async fn register(State(st): State<AppState>, Json(c): Json<Creds>) -> ApiResult<AuthOut> {
    let username = c.username.trim().to_string();
    let len = username.chars().count();
    if !(2..=32).contains(&len)
        || !username
            .chars()
            .all(|ch| ch.is_alphanumeric() || ch == '_' || ch == '.' || ch == '-')
    {
        return Err(bad(
            "Username must be 2-32 characters: letters, numbers, _ . -",
        ));
    }
    if c.password.chars().count() < 6 {
        return Err(bad("Password must be at least 6 characters"));
    }

    let salt = SaltString::generate(&mut OsRng);
    let hash = Argon2::default()
        .hash_password(c.password.as_bytes(), &salt)
        .map_err(|_| internal())?
        .to_string();

    let db = st.db.lock().unwrap();
    match db.execute(
        "INSERT INTO users (username, password_hash, created_at) VALUES (?1, ?2, ?3)",
        params![username, hash, now()],
    ) {
        Ok(_) => {}
        Err(rusqlite::Error::SqliteFailure(e, _))
            if e.code == rusqlite::ErrorCode::ConstraintViolation =>
        {
            return Err(ApiError(StatusCode::CONFLICT, "That username is taken".into()));
        }
        Err(e) => return Err(e.into()),
    }
    let id = db.last_insert_rowid();
    let token = new_session(&db, id)?;
    Ok(Json(AuthOut {
        token,
        user: UserOut { id, username },
    }))
}

async fn login(State(st): State<AppState>, Json(c): Json<Creds>) -> ApiResult<AuthOut> {
    let row: Option<(i64, String, String)> = {
        let db = st.db.lock().unwrap();
        db.query_row(
            "SELECT id, username, password_hash FROM users WHERE username = ?1",
            [c.username.trim()],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .optional()?
    };
    let wrong = || unauthorized("Wrong username or password");
    let (id, username, hash) = row.ok_or_else(wrong)?;
    let parsed = PasswordHash::new(&hash).map_err(|_| internal())?;
    if Argon2::default()
        .verify_password(c.password.as_bytes(), &parsed)
        .is_err()
    {
        return Err(wrong());
    }
    let db = st.db.lock().unwrap();
    let token = new_session(&db, id)?;
    Ok(Json(AuthOut {
        token,
        user: UserOut { id, username },
    }))
}

async fn logout(user: AuthUser, State(st): State<AppState>) -> ApiResult<Value> {
    let db = st.db.lock().unwrap();
    db.execute("DELETE FROM sessions WHERE token = ?1", [&user.token])?;
    Ok(Json(json!({ "ok": true })))
}

// ---------- servers ----------

#[derive(Deserialize)]
struct NameIn {
    name: String,
}

async fn list_servers(user: AuthUser, State(st): State<AppState>) -> ApiResult<Vec<ServerOut>> {
    let db = st.db.lock().unwrap();
    let mut stmt = db.prepare(
        "SELECT s.id, s.name, s.invite_code, s.owner_id FROM servers s
         JOIN members m ON m.server_id = s.id WHERE m.user_id = ?1 ORDER BY s.id",
    )?;
    let rows = stmt.query_map([user.id], |r| {
        Ok(ServerOut {
            id: r.get(0)?,
            name: r.get(1)?,
            invite_code: r.get(2)?,
            owner_id: r.get(3)?,
        })
    })?;
    let list = rows.collect::<Result<Vec<_>, _>>()?;
    Ok(Json(list))
}

async fn create_server(
    user: AuthUser,
    State(st): State<AppState>,
    Json(b): Json<NameIn>,
) -> ApiResult<ServerOut> {
    let name = b.name.trim().to_string();
    let len = name.chars().count();
    if !(2..=50).contains(&len) {
        return Err(bad("Server name must be 2-50 characters"));
    }
    let db = st.db.lock().unwrap();
    let mut inserted = None;
    for _ in 0..10 {
        let code = random_string(8).to_uppercase();
        match db.execute(
            "INSERT INTO servers (name, owner_id, invite_code, created_at) VALUES (?1, ?2, ?3, ?4)",
            params![name, user.id, code, now()],
        ) {
            Ok(_) => {
                inserted = Some(db.last_insert_rowid());
                break;
            }
            Err(rusqlite::Error::SqliteFailure(e, _))
                if e.code == rusqlite::ErrorCode::ConstraintViolation => {}
            Err(e) => return Err(e.into()),
        }
    }
    let id = inserted.ok_or_else(internal)?;
    db.execute(
        "INSERT INTO members (server_id, user_id, joined_at) VALUES (?1, ?2, ?3)",
        params![id, user.id, now()],
    )?;
    db.execute(
        "INSERT INTO channels (server_id, name, created_at) VALUES (?1, 'general', ?2)",
        params![id, now()],
    )?;
    let out = server_by_id(&db, id)?.ok_or_else(internal)?;
    Ok(Json(out))
}

#[derive(Deserialize)]
struct JoinIn {
    invite_code: String,
}

async fn join_server(
    user: AuthUser,
    State(st): State<AppState>,
    Json(b): Json<JoinIn>,
) -> ApiResult<ServerOut> {
    let code = b.invite_code.trim().to_uppercase();
    let db = st.db.lock().unwrap();
    let id: Option<i64> = db
        .query_row(
            "SELECT id FROM servers WHERE invite_code = ?1",
            [&code],
            |r| r.get(0),
        )
        .optional()?;
    let id = id.ok_or_else(|| not_found("Invalid invite code"))?;
    db.execute(
        "INSERT OR IGNORE INTO members (server_id, user_id, joined_at) VALUES (?1, ?2, ?3)",
        params![id, user.id, now()],
    )?;
    let out = server_by_id(&db, id)?.ok_or_else(internal)?;
    Ok(Json(out))
}

async fn delete_server(
    user: AuthUser,
    State(st): State<AppState>,
    Path(id): Path<i64>,
) -> ApiResult<Value> {
    let db = st.db.lock().unwrap();
    let server = server_by_id(&db, id)?.ok_or_else(|| not_found("Server not found"))?;
    if server.owner_id != user.id {
        return Err(forbidden("Only the owner can delete this server"));
    }
    db.execute("DELETE FROM servers WHERE id = ?1", [id])?;
    Ok(Json(json!({ "ok": true })))
}

async fn leave_server(
    user: AuthUser,
    State(st): State<AppState>,
    Path(id): Path<i64>,
) -> ApiResult<Value> {
    let db = st.db.lock().unwrap();
    let server = server_by_id(&db, id)?.ok_or_else(|| not_found("Server not found"))?;
    if server.owner_id == user.id {
        return Err(bad("Owners can't leave. Delete the server instead"));
    }
    db.execute(
        "DELETE FROM members WHERE server_id = ?1 AND user_id = ?2",
        params![id, user.id],
    )?;
    Ok(Json(json!({ "ok": true })))
}

// ---------- channels & members ----------

async fn list_channels(
    user: AuthUser,
    State(st): State<AppState>,
    Path(server_id): Path<i64>,
) -> ApiResult<Vec<ChannelOut>> {
    let db = st.db.lock().unwrap();
    require_member(&db, server_id, user.id)?;
    let mut stmt =
        db.prepare("SELECT id, name FROM channels WHERE server_id = ?1 ORDER BY id")?;
    let rows = stmt.query_map([server_id], |r| {
        Ok(ChannelOut {
            id: r.get(0)?,
            name: r.get(1)?,
        })
    })?;
    let list = rows.collect::<Result<Vec<_>, _>>()?;
    Ok(Json(list))
}

async fn create_channel(
    user: AuthUser,
    State(st): State<AppState>,
    Path(server_id): Path<i64>,
    Json(b): Json<NameIn>,
) -> ApiResult<ChannelOut> {
    let name: String = b
        .name
        .trim()
        .to_lowercase()
        .chars()
        .map(|c| if c.is_whitespace() { '-' } else { c })
        .filter(|c| c.is_alphanumeric() || *c == '-' || *c == '_')
        .collect();
    if name.is_empty() || name.chars().count() > 32 {
        return Err(bad("Channel name must be 1-32 characters"));
    }
    let db = st.db.lock().unwrap();
    let server = server_by_id(&db, server_id)?.ok_or_else(|| not_found("Server not found"))?;
    if server.owner_id != user.id {
        return Err(forbidden("Only the owner can add channels"));
    }
    match db.execute(
        "INSERT INTO channels (server_id, name, created_at) VALUES (?1, ?2, ?3)",
        params![server_id, name, now()],
    ) {
        Ok(_) => {}
        Err(rusqlite::Error::SqliteFailure(e, _))
            if e.code == rusqlite::ErrorCode::ConstraintViolation =>
        {
            return Err(ApiError(
                StatusCode::CONFLICT,
                "A channel with that name already exists".into(),
            ));
        }
        Err(e) => return Err(e.into()),
    }
    Ok(Json(ChannelOut {
        id: db.last_insert_rowid(),
        name,
    }))
}

async fn list_members(
    user: AuthUser,
    State(st): State<AppState>,
    Path(server_id): Path<i64>,
) -> ApiResult<Vec<MemberOut>> {
    let db = st.db.lock().unwrap();
    require_member(&db, server_id, user.id)?;
    let mut stmt = db.prepare(
        "SELECT u.id, u.username FROM members m JOIN users u ON u.id = m.user_id
         WHERE m.server_id = ?1 ORDER BY u.username COLLATE NOCASE",
    )?;
    let rows = stmt.query_map([server_id], |r| {
        Ok(MemberOut {
            id: r.get(0)?,
            username: r.get(1)?,
        })
    })?;
    let list = rows.collect::<Result<Vec<_>, _>>()?;
    Ok(Json(list))
}

// ---------- messages ----------

#[derive(Deserialize)]
struct AfterQuery {
    after: Option<i64>,
}

async fn get_messages(
    user: AuthUser,
    State(st): State<AppState>,
    Path(channel_id): Path<i64>,
    Query(q): Query<AfterQuery>,
) -> ApiResult<Vec<MessageOut>> {
    let db = st.db.lock().unwrap();
    require_channel_access(&db, channel_id, user.id)?;
    let list = match q.after {
        Some(after) => {
            let mut stmt = db.prepare(
                "SELECT m.id, m.user_id, u.username, m.content, m.created_at
                 FROM messages m JOIN users u ON u.id = m.user_id
                 WHERE m.channel_id = ?1 AND m.id > ?2 ORDER BY m.id ASC LIMIT 200",
            )?;
            let rows = stmt.query_map(params![channel_id, after], message_from_row)?;
            rows.collect::<Result<Vec<_>, _>>()?
        }
        None => {
            let mut stmt = db.prepare(
                "SELECT * FROM (
                   SELECT m.id, m.user_id, u.username, m.content, m.created_at
                   FROM messages m JOIN users u ON u.id = m.user_id
                   WHERE m.channel_id = ?1 ORDER BY m.id DESC LIMIT 100
                 ) ORDER BY id ASC",
            )?;
            let rows = stmt.query_map(params![channel_id], message_from_row)?;
            rows.collect::<Result<Vec<_>, _>>()?
        }
    };
    Ok(Json(list))
}

#[derive(Deserialize)]
struct ContentIn {
    content: String,
}

async fn post_message(
    user: AuthUser,
    State(st): State<AppState>,
    Path(channel_id): Path<i64>,
    Json(b): Json<ContentIn>,
) -> ApiResult<MessageOut> {
    let content = b.content.trim().to_string();
    if content.is_empty() {
        return Err(bad("Message is empty"));
    }
    if content.chars().count() > 2000 {
        return Err(bad("Message is too long (max 2000 characters)"));
    }
    let db = st.db.lock().unwrap();
    require_channel_access(&db, channel_id, user.id)?;
    let created = now();
    db.execute(
        "INSERT INTO messages (channel_id, user_id, content, created_at) VALUES (?1, ?2, ?3, ?4)",
        params![channel_id, user.id, content, created],
    )?;
    let id = db.last_insert_rowid();
    let username: String = db.query_row(
        "SELECT username FROM users WHERE id = ?1",
        [user.id],
        |r| r.get(0),
    )?;
    Ok(Json(MessageOut {
        id,
        user_id: user.id,
        username,
        content,
        created_at: created,
    }))
}

async fn delete_message(
    user: AuthUser,
    State(st): State<AppState>,
    Path(id): Path<i64>,
) -> ApiResult<Value> {
    let db = st.db.lock().unwrap();
    let n = db.execute(
        "DELETE FROM messages WHERE id = ?1 AND user_id = ?2",
        params![id, user.id],
    )?;
    if n == 0 {
        return Err(not_found("Message not found, or it isn't yours"));
    }
    Ok(Json(json!({ "ok": true })))
}

// ---------- main ----------

const SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS users (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    username TEXT NOT NULL UNIQUE COLLATE NOCASE,
    password_hash TEXT NOT NULL,
    created_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS sessions (
    token TEXT PRIMARY KEY,
    user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    created_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS servers (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    name TEXT NOT NULL,
    owner_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    invite_code TEXT NOT NULL UNIQUE,
    created_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS members (
    server_id INTEGER NOT NULL REFERENCES servers(id) ON DELETE CASCADE,
    user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    joined_at INTEGER NOT NULL,
    PRIMARY KEY (server_id, user_id)
);
CREATE TABLE IF NOT EXISTS channels (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    server_id INTEGER NOT NULL REFERENCES servers(id) ON DELETE CASCADE,
    name TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    UNIQUE (server_id, name)
);
CREATE TABLE IF NOT EXISTS messages (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    channel_id INTEGER NOT NULL REFERENCES channels(id) ON DELETE CASCADE,
    user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    content TEXT NOT NULL,
    created_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_messages_channel ON messages (channel_id, id);
";

#[tokio::main]
async fn main() {
    let path = std::env::var("PEBBLE_DB").unwrap_or_else(|_| "pebble.db".into());
    let conn = Connection::open(&path).expect("could not open database");
    conn.execute_batch("PRAGMA foreign_keys = ON; PRAGMA journal_mode = WAL;")
        .expect("pragma failed");
    conn.execute_batch(SCHEMA).expect("could not create tables");

    let state = AppState {
        db: Arc::new(Mutex::new(conn)),
    };

    let app = Router::new()
        .route("/api/health", get(|| async { "ok" }))
        .route("/api/register", post(register))
        .route("/api/login", post(login))
        .route("/api/logout", post(logout))
        .route("/api/servers", get(list_servers).post(create_server))
        .route("/api/servers/join", post(join_server))
        .route("/api/servers/:id", delete(delete_server))
        .route("/api/servers/:id/leave", post(leave_server))
        .route(
            "/api/servers/:id/channels",
            get(list_channels).post(create_channel),
        )
        .route("/api/servers/:id/members", get(list_members))
        .route(
            "/api/channels/:id/messages",
            get(get_messages).post(post_message),
        )
        .route("/api/messages/:id", delete(delete_message))
        .with_state(state);

    let port: u16 = std::env::var("PORT")
        .ok()
        .and_then(|p| p.parse().ok())
        .unwrap_or(3000);
    let listener = tokio::net::TcpListener::bind(("0.0.0.0", port))
        .await
        .expect("could not bind port");
    println!("Pebble server listening on port {port} (database: {path})");
    axum::serve(listener, app).await.expect("server error");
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
echo "Done. Now: git add -A && git commit -m \"Add Pebble\" && git push"
