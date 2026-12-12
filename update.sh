#!/usr/bin/env bash
# Updates Pebble: overwrites only the files that changed. Run it from your repo root.
set -e
mkdir -p src ui server/src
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
jni = "0.21"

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
cat > "README.md" <<'__FILE_END__'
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
__FILE_END__
cat > "src/lib.rs" <<'__FILE_END__'
mod android_ui;
mod api;

use std::sync::{Arc, Mutex};
use std::time::Duration;

use slint::{Color, ComponentHandle, Model, ModelRc, SharedString, VecModel, Weak};

use api::{AdminServer, AdminStats, AdminUser, Api, Channel, Member, Msg, Server, User};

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

/// Avatar colors. Keep in the same order as `palette` in ui/app.slint.
const PALETTE: [(u8, u8, u8); 7] = [
    (0x7a, 0x6c, 0xff),
    (0xe0, 0x6c, 0x9f),
    (0x2f, 0x9e, 0x8f),
    (0xe0, 0x8a, 0x3c),
    (0x4a, 0x90, 0xe2),
    (0x8e, 0x5c, 0xc8),
    (0x5b, 0xa8, 0x4f),
];

/// `color >= 0` is the color the user picked; otherwise one is derived from their id.
fn tint(id: i64, color: i64) -> Color {
    let idx = if color >= 0 {
        color as usize
    } else {
        id.unsigned_abs() as usize
    } % PALETTE.len();
    let (r, g, b) = PALETTE[idx];
    Color::from_rgb_u8(r, g, b)
}

fn initial(s: &str) -> String {
    s.chars()
        .next()
        .map(|c| c.to_uppercase().to_string())
        .unwrap_or_else(|| "?".into())
}

fn shown_name(display: &str, username: &str) -> String {
    if display.trim().is_empty() {
        username.to_string()
    } else {
        display.to_string()
    }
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
        avatar: tint(s.id, -1),
    }
}

fn message_item(m: &Msg, me: i64) -> MessageItem {
    let name = shown_name(&m.display_name, &m.username);
    MessageItem {
        id: m.id as i32,
        initial: initial(&name).into(),
        author: name.into(),
        text: m.content.clone().into(),
        time: fmt_time(m.created_at).into(),
        mine: m.user_id == me,
        avatar: tint(m.user_id, m.color),
    }
}

fn member_item(m: &Member) -> MemberItem {
    let name = shown_name(&m.display_name, &m.username);
    MemberItem {
        id: m.id as i32,
        initial: initial(&name).into(),
        name: name.into(),
        username: m.username.clone().into(),
        status: m.status.clone().into(),
        bio: m.bio.clone().into(),
        avatar: tint(m.id, m.color),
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
    let mem: Vec<MemberItem> = members.iter().map(member_item).collect();
    ui.set_channels(ModelRc::new(VecModel::from(ch)));
    ui.set_members(ModelRc::new(VecModel::from(mem)));
}

fn apply_profile(ui: &AppWindow, u: &User) {
    let name = shown_name(&u.display_name, &u.username);
    ui.set_username(u.username.clone().into());
    ui.set_my_initial(initial(&name).into());
    ui.set_my_display(name.into());
    ui.set_my_status(u.status.clone().into());
    ui.set_my_bio(u.bio.clone().into());
    ui.set_my_color(u.color as i32);
    ui.set_my_avatar(tint(u.id, u.color));
    ui.set_is_admin(u.is_admin);
}

fn set_admin_lists(
    ui: &AppWindow,
    stats: &AdminStats,
    users: &[AdminUser],
    servers: &[AdminServer],
) {
    ui.set_admin_stats(
        format!(
            "{} users | {} servers | {} channels | {} messages",
            stats.users, stats.servers, stats.channels, stats.messages
        )
        .into(),
    );
    let u: Vec<AdminUserItem> = users
        .iter()
        .map(|u| AdminUserItem {
            id: u.id as i32,
            username: u.username.clone().into(),
            display: shown_name(&u.display_name, &u.username).into(),
            is_admin: u.is_admin,
        })
        .collect();
    let s: Vec<AdminServerItem> = servers
        .iter()
        .map(|s| AdminServerItem {
            id: s.id as i32,
            name: s.name.clone().into(),
            owner: s.owner.clone().into(),
            members: s.members as i32,
            invite: s.invite_code.clone().into(),
        })
        .collect();
    ui.set_admin_users(ModelRc::new(VecModel::from(u)));
    ui.set_admin_servers(ModelRc::new(VecModel::from(s)));
}

fn notice(ui: &Ui, msg: String) {
    let _ = ui.upgrade_in_event_loop(move |ui| {
        ui.set_notice_ok(false);
        ui.set_notice(msg.into());
    });
}

fn notice_ok(ui: &Ui, msg: String) {
    let _ = ui.upgrade_in_event_loop(move |ui| {
        ui.set_notice_ok(true);
        ui.set_notice(msg.into());
    });
}

fn get_api(ctx: &Shared) -> Option<(Api, User)> {
    let c = ctx.lock().unwrap();
    Some((c.api.clone()?, c.me.clone()?))
}

fn clear_models(ui: &AppWindow) {
    ui.set_servers(ModelRc::new(VecModel::<ServerItem>::default()));
    ui.set_channels(ModelRc::new(VecModel::<ChannelItem>::default()));
    ui.set_members(ModelRc::new(VecModel::<MemberItem>::default()));
    ui.set_messages(ModelRc::new(VecModel::<MessageItem>::default()));
    ui.set_admin_users(ModelRc::new(VecModel::<AdminUserItem>::default()));
    ui.set_admin_servers(ModelRc::new(VecModel::<AdminServerItem>::default()));
}

// ---------- async actions ----------

async fn do_auth(
    ui: Ui,
    ctx: Shared,
    register: bool,
    url: String,
    username: String,
    password: String,
) {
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
            let user = auth.user.clone();
            let _ = ui.upgrade_in_event_loop(move |ui| {
                apply_profile(&ui, &user);
                clear_models(&ui);
                ui.set_error_text("".into());
                ui.set_notice("".into());
                ui.set_busy(false);
                ui.set_selected_server(-1);
                ui.set_in_chat(false);
                ui.set_in_admin(false);
                ui.set_dialog(0);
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

async fn save_profile(ui: Ui, ctx: Shared, display: String, status: String, bio: String, color: i64) {
    let Some((api, _)) = get_api(&ctx) else { return };
    match api
        .update_profile(display.trim(), status.trim(), bio.trim(), color)
        .await
    {
        Ok(user) => {
            ctx.lock().unwrap().me = Some(user.clone());
            let _ = ui.upgrade_in_event_loop(move |ui| apply_profile(&ui, &user));
            notice_ok(&ui, "Profile saved".into());
            // refresh names and colors already on screen
            let (server, channel) = {
                let c = ctx.lock().unwrap();
                (c.server_id, c.channel_id)
            };
            if let Some(sid) = server {
                load_server(&ui, &ctx, sid).await;
            }
            if let Some(ch) = channel {
                load_channel(ui, ctx, ch).await;
            }
        }
        Err(e) => notice(&ui, e),
    }
}

async fn load_admin(ui: Ui, ctx: Shared) {
    let Some((api, _)) = get_api(&ctx) else { return };
    let (stats, users, servers) =
        tokio::join!(api.admin_stats(), api.admin_users(), api.admin_servers());
    match (stats, users, servers) {
        (Ok(st), Ok(us), Ok(sv)) => {
            let _ = ui.upgrade_in_event_loop(move |ui| set_admin_lists(&ui, &st, &us, &sv));
        }
        (Err(e), _, _) | (_, Err(e), _) | (_, _, Err(e)) => notice(&ui, e),
    }
}

async fn admin_delete(ui: Ui, ctx: Shared, kind: i32, id: i64) {
    let Some((api, _)) = get_api(&ctx) else { return };
    let res = if kind == 1 {
        api.admin_delete_user(id).await
    } else {
        api.admin_delete_server(id).await
    };
    match res {
        Ok(()) => {
            notice_ok(&ui, "Deleted".into());
            load_admin(ui.clone(), ctx.clone()).await;
            refresh_servers(&ui, &ctx).await;
        }
        Err(e) => notice(&ui, e),
    }
}

async fn admin_reset(ui: Ui, ctx: Shared, id: i64, password: String) {
    let Some((api, _)) = get_api(&ctx) else { return };
    match api.admin_reset_password(id, &password).await {
        Ok(()) => notice_ok(&ui, "Password reset".into()),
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
        ui.set_in_admin(false);
        ui.set_dialog(0);
        ui.set_selected_server(-1);
        ui.set_notice("".into());
        ui.set_is_admin(false);
        clear_models(&ui);
    });
}

// ---------- entry point ----------

pub fn run() {
    let rt = tokio::runtime::Runtime::new().expect("failed to start tokio runtime");
    let handle = rt.handle().clone();
    let ctx: Shared = Arc::new(Mutex::new(Ctx::default()));

    let ui = AppWindow::new().expect("failed to create window");
    clear_models(&ui);

    // Hide the Android navigation buttons; re-applied every few seconds because the
    // keyboard and some gestures can bring them back.
    #[cfg(target_os = "android")]
    let _immersive = {
        let timer = slint::Timer::default();
        timer.start(
            slint::TimerMode::Repeated,
            Duration::from_secs(3),
            move || {
                if let Some((vm, activity)) = ANDROID_PTRS.get() {
                    let _ = android_ui::hide_system_ui(*vm as *mut _, *activity as *mut _);
                }
            },
        );
        timer
    };

    // Login / register
    for register in [false, true] {
        let (weak, ctx, handle) = (ui.as_weak(), ctx.clone(), handle.clone());
        let on = move |url: SharedString, user: SharedString, pass: SharedString| {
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

    {
        let (weak, ctx, handle) = (ui.as_weak(), ctx.clone(), handle.clone());
        ui.on_save_profile(move |display, status, bio, color| {
            handle.spawn(save_profile(
                weak.clone(),
                ctx.clone(),
                display.to_string(),
                status.to_string(),
                bio.to_string(),
                color as i64,
            ));
        });
    }

    {
        let (weak, ctx, handle) = (ui.as_weak(), ctx.clone(), handle.clone());
        ui.on_open_admin(move || {
            handle.spawn(load_admin(weak.clone(), ctx.clone()));
        });
    }

    {
        let (weak, ctx, handle) = (ui.as_weak(), ctx.clone(), handle.clone());
        ui.on_admin_delete(move |kind, id| {
            handle.spawn(admin_delete(weak.clone(), ctx.clone(), kind, id as i64));
        });
    }

    {
        let (weak, ctx, handle) = (ui.as_weak(), ctx.clone(), handle.clone());
        ui.on_admin_reset_password(move |id, password| {
            handle.spawn(admin_reset(
                weak.clone(),
                ctx.clone(),
                id as i64,
                password.to_string(),
            ));
        });
    }

    ui.run().expect("UI loop failed");
    drop(rt);
}

/// JVM and activity pointers, saved by `android_main` for the fullscreen helper.
#[cfg(target_os = "android")]
static ANDROID_PTRS: std::sync::OnceLock<(usize, usize)> = std::sync::OnceLock::new();

#[cfg(target_os = "android")]
#[no_mangle]
fn android_main(app: slint::android::AndroidApp) {
    let _ = ANDROID_PTRS.set((app.vm_as_ptr() as usize, app.activity_as_ptr() as usize));
    slint::android::init(app).unwrap();
    run();
}
__FILE_END__
cat > "src/api.rs" <<'__FILE_END__'
//! Thin async wrapper around the Pebble server's JSON API.

use reqwest::{Client, RequestBuilder};
use serde::de::DeserializeOwned;
use serde::Deserialize;
use serde_json::json;

fn no_color() -> i64 {
    -1
}

#[derive(Clone, Debug, Deserialize)]
pub struct User {
    pub id: i64,
    pub username: String,
    #[serde(default)]
    pub display_name: String,
    #[serde(default)]
    pub bio: String,
    #[serde(default)]
    pub status: String,
    #[serde(default = "no_color")]
    pub color: i64,
    #[serde(default)]
    pub is_admin: bool,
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
    #[serde(default)]
    pub display_name: String,
    #[serde(default)]
    pub status: String,
    #[serde(default)]
    pub bio: String,
    #[serde(default = "no_color")]
    pub color: i64,
}

#[derive(Clone, Debug, Deserialize)]
pub struct Msg {
    pub id: i64,
    pub user_id: i64,
    pub username: String,
    #[serde(default)]
    pub display_name: String,
    pub content: String,
    pub created_at: i64,
    #[serde(default = "no_color")]
    pub color: i64,
}

#[derive(Clone, Debug, Deserialize)]
pub struct AdminStats {
    pub users: i64,
    pub servers: i64,
    pub channels: i64,
    pub messages: i64,
}

#[derive(Clone, Debug, Deserialize)]
pub struct AdminUser {
    pub id: i64,
    pub username: String,
    pub display_name: String,
    pub is_admin: bool,
}

#[derive(Clone, Debug, Deserialize)]
pub struct AdminServer {
    pub id: i64,
    pub name: String,
    pub owner: String,
    pub members: i64,
    pub invite_code: String,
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

    async fn send_ok(&self, req: RequestBuilder) -> Result<(), String> {
        self.send::<serde_json::Value>(req).await.map(|_| ())
    }

    // ----- accounts & profile -----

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
        self.send_ok(self.http.post(self.url("/logout"))).await
    }

    pub async fn update_profile(
        &self,
        display_name: &str,
        status: &str,
        bio: &str,
        color: i64,
    ) -> Result<User, String> {
        let req = self.http.patch(self.url("/me")).json(&json!({
            "display_name": display_name,
            "status": status,
            "bio": bio,
            "color": color,
        }));
        self.send(req).await
    }

    // ----- servers -----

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
        self.send_ok(self.http.delete(self.url(&format!("/servers/{id}"))))
            .await
    }

    pub async fn leave_server(&self, id: i64) -> Result<(), String> {
        self.send_ok(self.http.post(self.url(&format!("/servers/{id}/leave"))))
            .await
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

    // ----- messages -----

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
        self.send_ok(self.http.delete(self.url(&format!("/messages/{id}"))))
            .await
    }

    // ----- owner panel -----

    pub async fn admin_stats(&self) -> Result<AdminStats, String> {
        self.send(self.http.get(self.url("/admin/stats"))).await
    }

    pub async fn admin_users(&self) -> Result<Vec<AdminUser>, String> {
        self.send(self.http.get(self.url("/admin/users"))).await
    }

    pub async fn admin_servers(&self) -> Result<Vec<AdminServer>, String> {
        self.send(self.http.get(self.url("/admin/servers"))).await
    }

    pub async fn admin_delete_user(&self, id: i64) -> Result<(), String> {
        self.send_ok(self.http.delete(self.url(&format!("/admin/users/{id}"))))
            .await
    }

    pub async fn admin_delete_server(&self, id: i64) -> Result<(), String> {
        self.send_ok(self.http.delete(self.url(&format!("/admin/servers/{id}"))))
            .await
    }

    pub async fn admin_reset_password(&self, id: i64, password: &str) -> Result<(), String> {
        let req = self
            .http
            .post(self.url(&format!("/admin/users/{id}/password")))
            .json(&json!({ "password": password }));
        self.send_ok(req).await
    }
}
__FILE_END__
cat > "src/android_ui.rs" <<'__FILE_END__'
//! Android-only helper: hides the status bar and the navigation buttons (immersive mode).
//! The bars come back for a moment when you swipe from the screen edge, then hide again.
//! The code compiles on every platform (the `jni` crate is plain Rust), but it is only
//! called from the Android entry point.

#![allow(dead_code)]

use std::ffi::c_void;

use jni::objects::{JObject, JValue};
use jni::JavaVM;

// View.SYSTEM_UI_FLAG_* values
const FLAGS: i32 = 0x0000_1000 // IMMERSIVE_STICKY
    | 0x0000_0002 // HIDE_NAVIGATION
    | 0x0000_0004 // FULLSCREEN
    | 0x0000_0100 // LAYOUT_STABLE
    | 0x0000_0200 // LAYOUT_HIDE_NAVIGATION
    | 0x0000_0400; // LAYOUT_FULLSCREEN

/// `vm` and `activity` are the raw pointers from `AndroidApp::vm_as_ptr()` and
/// `AndroidApp::activity_as_ptr()`.
pub fn hide_system_ui(vm: *mut c_void, activity: *mut c_void) -> jni::errors::Result<()> {
    let vm = unsafe { JavaVM::from_raw(vm.cast())? };
    let mut env = vm.attach_current_thread()?;
    let activity = unsafe { JObject::from_raw(activity.cast()) };

    // A local frame frees the temporary Java references after every call, so running this
    // repeatedly can't exhaust the reference table.
    env.with_local_frame(16, |env| -> jni::errors::Result<()> {
        let window = env
            .call_method(&activity, "getWindow", "()Landroid/view/Window;", &[])?
            .l()?;
        let decor = env
            .call_method(&window, "getDecorView", "()Landroid/view/View;", &[])?
            .l()?;
        env.call_method(&decor, "setSystemUiVisibility", "(I)V", &[JValue::Int(FLAGS)])?;
        Ok(())
    })
}
__FILE_END__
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
    username: string,
    status: string,
    bio: string,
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

export struct AdminUserItem {
    id: int,
    username: string,
    display: string,
    is-admin: bool,
}

export struct AdminServerItem {
    id: int,
    name: string,
    owner: string,
    members: int,
    invite: string,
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
    // Avatar colors. Keep in the same order as PALETTE in src/lib.rs.
    out property <[color]> palette: [#7a6cff, #e06c9f, #2f9e8f, #e08a3c, #4a90e2, #8e5cc8, #5ba84f];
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

component SmallBtn inherits Rectangle {
    in property <string> label;
    in property <color> fill: Theme.rail;
    callback clicked;
    width: 62px;
    height: 32px;
    border-radius: 6px;
    background: ta.pressed ? root.fill.darker(0.25) : root.fill;
    Text {
        text: root.label;
        color: white;
        font-size: 12px;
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

component NoticeBar inherits Rectangle {
    in property <string> text;
    in property <bool> ok;
    callback dismiss;
    height: 40px;
    background: root.ok ? Theme.good : Theme.danger;
    Text {
        text: root.text;
        color: white;
        font-size: 12px;
        width: 100%;
        height: 100%;
        horizontal-alignment: center;
        vertical-alignment: center;
        overflow: elide;
    }
    TouchArea {
        clicked => { root.dismiss(); }
    }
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
            url := LineEdit { placeholder-text: "https://your-server.example"; }
            Caption { text: "USERNAME (lowercase, no spaces)"; }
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
    in property <bool> notice-ok;

    // my profile
    in property <string> username;
    in property <string> my-display;
    in property <string> my-initial;
    in property <string> my-status;
    in property <string> my-bio;
    in property <int> my-color: -1;
    in property <color> my-avatar: #7a6cff;
    in property <bool> is-admin;
    in-out property <int> edit-color: -1;
    in-out property <MemberItem> viewed;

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

    // owner panel
    in-out property <bool> in-admin: false;
    in-out property <int> admin-tab: 0;
    in property <string> admin-stats;
    in property <[AdminUserItem]> admin-users;
    in property <[AdminServerItem]> admin-servers;
    in-out property <int> target-id;
    in-out property <string> target-name;
    in-out property <int> confirm-kind;

    // 0 none, 1 add-chooser, 2 create server, 3 join server, 4 create channel,
    // 5 server options, 6 members, 7 edit profile, 8 view profile,
    // 9 reset password, 10 confirm delete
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
    callback save-profile(string, string, string, int);
    callback open-admin();
    callback admin-delete(int, int);
    callback admin-reset-password(int, string);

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

                if root.notice != "": NoticeBar {
                    text: root.notice;
                    ok: root.notice-ok;
                    dismiss => { root.notice = ""; }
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

                    Rectangle {
                        height: 68px;
                        background: Theme.field;
                        border-radius: 10px;
                        HorizontalLayout {
                            padding: 10px;
                            spacing: 12px;
                            VerticalLayout {
                                alignment: center;
                                Avatar {
                                    initial: root.my-initial;
                                    tint: root.my-avatar;
                                    size: 48px;
                                }
                            }
                            VerticalLayout {
                                alignment: center;
                                horizontal-stretch: 1;
                                Text {
                                    text: root.my-display;
                                    color: Theme.text;
                                    font-weight: 700;
                                    overflow: elide;
                                }
                                Text {
                                    text: root.my-status != "" ? root.my-status : "@" + root.username;
                                    color: Theme.muted;
                                    font-size: 12px;
                                    overflow: elide;
                                }
                            }
                            Text {
                                text: "Edit";
                                color: Theme.accent;
                                font-weight: 600;
                                vertical-alignment: center;
                            }
                        }
                        TouchArea {
                            clicked => {
                                root.edit-color = root.my-color;
                                root.dialog = 7;
                            }
                        }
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
                    if root.is-admin: Btn {
                        label: "Owner panel";
                        fill: Theme.good;
                        clicked => {
                            root.in-admin = true;
                            root.open-admin();
                        }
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

                if root.notice != "": NoticeBar {
                    text: root.notice;
                    ok: root.notice-ok;
                    dismiss => { root.notice = ""; }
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

        // ---------- owner panel (covers everything) ----------
        if root.in-admin: Rectangle {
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
                                clicked => { root.in-admin = false; }
                            }
                        }
                        Text {
                            text: "Owner panel";
                            color: Theme.text;
                            font-size: 17px;
                            font-weight: 700;
                            vertical-alignment: center;
                            horizontal-stretch: 1;
                        }
                    }
                }

                if root.notice != "": NoticeBar {
                    text: root.notice;
                    ok: root.notice-ok;
                    dismiss => { root.notice = ""; }
                }

                HorizontalLayout {
                    padding: 12px;
                    Text {
                        text: root.admin-stats;
                        color: Theme.muted;
                        font-size: 12px;
                        wrap: word-wrap;
                    }
                }

                HorizontalLayout {
                    padding-left: 12px;
                    padding-right: 12px;
                    padding-bottom: 8px;
                    spacing: 8px;
                    Btn {
                        label: "Users";
                        fill: root.admin-tab == 0 ? Theme.accent : Theme.field;
                        clicked => { root.admin-tab = 0; }
                    }
                    Btn {
                        label: "Servers";
                        fill: root.admin-tab == 1 ? Theme.accent : Theme.field;
                        clicked => { root.admin-tab = 1; }
                    }
                }

                ScrollView {
                    vertical-stretch: 1;
                    VerticalLayout {
                        padding-left: 12px;
                        padding-right: 12px;
                        padding-bottom: 12px;
                        spacing: 8px;
                        alignment: start;

                        if root.admin-tab == 0: VerticalLayout {
                            spacing: 8px;
                            for u in root.admin-users: Rectangle {
                                height: 62px;
                                background: Theme.field;
                                border-radius: 8px;
                                HorizontalLayout {
                                    padding: 10px;
                                    spacing: 6px;
                                    VerticalLayout {
                                        alignment: center;
                                        horizontal-stretch: 1;
                                        Text {
                                            text: u.display;
                                            color: Theme.text;
                                            font-weight: 700;
                                            overflow: elide;
                                        }
                                        Text {
                                            text: "@" + u.username + (u.is-admin ? "  (owner)" : "");
                                            color: Theme.muted;
                                            font-size: 12px;
                                            overflow: elide;
                                        }
                                    }
                                    if !u.is-admin: VerticalLayout {
                                        alignment: center;
                                        SmallBtn {
                                            label: "Reset";
                                            clicked => {
                                                root.target-id = u.id;
                                                root.target-name = u.username;
                                                root.dialog = 9;
                                            }
                                        }
                                    }
                                    if !u.is-admin: VerticalLayout {
                                        alignment: center;
                                        SmallBtn {
                                            label: "Delete";
                                            fill: Theme.danger;
                                            clicked => {
                                                root.confirm-kind = 1;
                                                root.target-id = u.id;
                                                root.target-name = u.username;
                                                root.dialog = 10;
                                            }
                                        }
                                    }
                                }
                            }
                        }

                        if root.admin-tab == 1: VerticalLayout {
                            spacing: 8px;
                            for sv in root.admin-servers: Rectangle {
                                height: 62px;
                                background: Theme.field;
                                border-radius: 8px;
                                HorizontalLayout {
                                    padding: 10px;
                                    spacing: 6px;
                                    VerticalLayout {
                                        alignment: center;
                                        horizontal-stretch: 1;
                                        Text {
                                            text: sv.name;
                                            color: Theme.text;
                                            font-weight: 700;
                                            overflow: elide;
                                        }
                                        Text {
                                            text: "@" + sv.owner + " | " + sv.members + " members | " + sv.invite;
                                            color: Theme.muted;
                                            font-size: 11px;
                                            overflow: elide;
                                        }
                                    }
                                    VerticalLayout {
                                        alignment: center;
                                        SmallBtn {
                                            label: "Delete";
                                            fill: Theme.danger;
                                            clicked => {
                                                root.confirm-kind = 2;
                                                root.target-id = sv.id;
                                                root.target-name = sv.name;
                                                root.dialog = 10;
                                            }
                                        }
                                    }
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
                    height: card.preferred-height;
                    TouchArea { }

                    card := VerticalLayout {
                    padding: 18px;
                    spacing: 10px;

                    if root.dialog == 1: VerticalLayout {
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
                        spacing: 10px;
                        Text {
                            text: "Members (" + root.members.length + ")";
                            color: Theme.text;
                            font-size: 20px;
                            font-weight: 700;
                        }
                        ScrollView {
                            height: min(root.members.length * 54px + 8px, 340px);
                            VerticalLayout {
                                spacing: 4px;
                                alignment: start;
                                for mem in root.members: Rectangle {
                                    height: 50px;
                                    border-radius: 8px;
                                    background: mta.pressed ? Theme.field : transparent;
                                    HorizontalLayout {
                                        padding-left: 4px;
                                        spacing: 12px;
                                        VerticalLayout {
                                            alignment: center;
                                            Avatar {
                                                initial: mem.initial;
                                                tint: mem.avatar;
                                                size: 38px;
                                            }
                                        }
                                        VerticalLayout {
                                            alignment: center;
                                            horizontal-stretch: 1;
                                            Text {
                                                text: mem.name;
                                                color: Theme.text;
                                                font-weight: 600;
                                                overflow: elide;
                                            }
                                            if mem.status != "": Text {
                                                text: mem.status;
                                                color: Theme.muted;
                                                font-size: 11px;
                                                overflow: elide;
                                            }
                                        }
                                    }
                                    mta := TouchArea {
                                        clicked => {
                                            root.viewed = mem;
                                            root.dialog = 8;
                                        }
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

                    if root.dialog == 7: VerticalLayout {
                        spacing: 8px;
                        Text {
                            text: "Edit profile";
                            color: Theme.text;
                            font-size: 20px;
                            font-weight: 700;
                        }
                        Caption { text: "DISPLAY NAME (capitals and spaces are fine here)"; }
                        dn := LineEdit {
                            text: root.my-display;
                            placeholder-text: "Display name";
                        }
                        Caption { text: "STATUS"; }
                        st := LineEdit {
                            text: root.my-status;
                            placeholder-text: "What are you up to?";
                        }
                        Caption { text: "ABOUT ME"; }
                        ab := LineEdit {
                            text: root.my-bio;
                            placeholder-text: "A little about you";
                        }
                        Caption { text: "AVATAR COLOR"; }
                        HorizontalLayout {
                            spacing: 8px;
                            alignment: center;
                            for c[i] in Theme.palette: Rectangle {
                                width: 34px;
                                height: 34px;
                                border-radius: 17px;
                                background: c;
                                border-width: root.edit-color == i ? 3px : 0px;
                                border-color: white;
                                TouchArea {
                                    clicked => { root.edit-color = i; }
                                }
                            }
                        }
                        Btn {
                            label: "Save";
                            clicked => {
                                root.save-profile(dn.text, st.text, ab.text, root.edit-color);
                                root.dialog = 0;
                            }
                        }
                        Btn {
                            label: "Cancel";
                            fill: Theme.rail;
                            clicked => { root.dialog = 0; }
                        }
                    }

                    if root.dialog == 8: VerticalLayout {
                        spacing: 8px;
                        HorizontalLayout {
                            alignment: center;
                            Avatar {
                                initial: root.viewed.initial;
                                tint: root.viewed.avatar;
                                size: 72px;
                            }
                        }
                        Text {
                            text: root.viewed.name;
                            color: Theme.text;
                            font-size: 20px;
                            font-weight: 700;
                            horizontal-alignment: center;
                            wrap: word-wrap;
                        }
                        Text {
                            text: "@" + root.viewed.username;
                            color: Theme.muted;
                            horizontal-alignment: center;
                        }
                        if root.viewed.status != "": Text {
                            text: root.viewed.status;
                            color: Theme.text;
                            horizontal-alignment: center;
                            wrap: word-wrap;
                        }
                        if root.viewed.bio != "": Caption { text: "ABOUT ME"; }
                        if root.viewed.bio != "": Text {
                            text: root.viewed.bio;
                            color: Theme.text;
                            wrap: word-wrap;
                        }
                        Btn {
                            label: "Close";
                            fill: Theme.rail;
                            clicked => { root.dialog = 0; }
                        }
                    }

                    if root.dialog == 9: VerticalLayout {
                        spacing: 10px;
                        Text {
                            text: "Reset password for @" + root.target-name;
                            color: Theme.text;
                            font-size: 18px;
                            font-weight: 700;
                            wrap: word-wrap;
                        }
                        Text {
                            text: "They will be logged out everywhere. Tell them the new password.";
                            color: Theme.muted;
                            font-size: 12px;
                            wrap: word-wrap;
                        }
                        Caption { text: "NEW PASSWORD (at least 6 characters)"; }
                        npw := LineEdit { placeholder-text: "new password"; }
                        Btn {
                            label: "Reset password";
                            clicked => {
                                root.admin-reset-password(root.target-id, npw.text);
                                root.dialog = 0;
                            }
                        }
                        Btn {
                            label: "Cancel";
                            fill: Theme.rail;
                            clicked => { root.dialog = 0; }
                        }
                    }

                    if root.dialog == 10: VerticalLayout {
                        spacing: 10px;
                        Text {
                            text: root.confirm-kind == 1 ? "Delete user @" + root.target-name + "?" : "Delete server " + root.target-name + "?";
                            color: Theme.text;
                            font-size: 18px;
                            font-weight: 700;
                            wrap: word-wrap;
                        }
                        Text {
                            text: root.confirm-kind == 1 ? "Their account, the servers they own and their messages are removed for good." : "The server, its channels and all its messages are removed for good.";
                            color: Theme.muted;
                            font-size: 12px;
                            wrap: word-wrap;
                        }
                        Btn {
                            label: "Delete";
                            fill: Theme.danger;
                            clicked => {
                                root.admin-delete(root.confirm-kind, root.target-id);
                                root.dialog = 0;
                            }
                        }
                        Btn {
                            label: "Cancel";
                            fill: Theme.rail;
                            clicked => { root.dialog = 0; }
                        }
                    }
                    }
                }
            }
        }
    }
}
__FILE_END__
cat > "server/src/main.rs" <<'__FILE_END__'
//! Pebble server: accounts, profiles, servers, channels and messages over a small JSON API.
//! Data is stored in a SQLite file (PEBBLE_DB, default ./pebble.db).
//! Listens on 0.0.0.0:$PORT (default 3000). No TLS: put it behind HTTPS (a Codespace
//! public port or a Cloudflare tunnel does this for you).
//!
//! The site owner is the account named "pebble". Set PEBBLE_OWNER_PASSWORD when starting
//! the server and the account is created (or its password reset) on every start.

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

const OWNER_NAME: &str = "pebble";
const RESERVED: [&str; 11] = [
    "pebble",
    "admin",
    "administrator",
    "owner",
    "system",
    "mod",
    "moderator",
    "support",
    "staff",
    "everyone",
    "here",
];

fn is_owner_name(name: &str) -> bool {
    name.eq_ignore_ascii_case(OWNER_NAME)
}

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

// ---------- auth extractors ----------

struct AuthUser {
    id: i64,
    username: String,
    token: String,
}

impl AuthUser {
    fn is_admin(&self) -> bool {
        is_owner_name(&self.username)
    }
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
        let row: Option<(i64, String)> = db
            .query_row(
                "SELECT s.user_id, u.username FROM sessions s
                 JOIN users u ON u.id = s.user_id WHERE s.token = ?1",
                [&token],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        match row {
            Some((id, username)) => Ok(AuthUser { id, username, token }),
            None => Err(unauthorized("Session expired, please log in again")),
        }
    }
}

/// Only the owner account ("pebble") gets through.
#[allow(dead_code)]
struct AdminUser(AuthUser);

#[async_trait]
impl FromRequestParts<AppState> for AdminUser {
    type Rejection = ApiError;

    async fn from_request_parts(parts: &mut Parts, state: &AppState) -> Result<Self, ApiError> {
        let user = AuthUser::from_request_parts(parts, state).await?;
        if user.is_admin() {
            Ok(AdminUser(user))
        } else {
            Err(forbidden("Owner access only"))
        }
    }
}

// ---------- output types ----------

#[derive(Serialize)]
struct UserOut {
    id: i64,
    username: String,
    display_name: String,
    bio: String,
    status: String,
    color: i64,
    is_admin: bool,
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
    display_name: String,
    status: String,
    bio: String,
    color: i64,
}
#[derive(Serialize)]
struct MessageOut {
    id: i64,
    user_id: i64,
    username: String,
    display_name: String,
    content: String,
    created_at: i64,
    color: i64,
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

fn hash_password(pw: &str) -> Result<String, ApiError> {
    let salt = SaltString::generate(&mut OsRng);
    Argon2::default()
        .hash_password(pw.as_bytes(), &salt)
        .map(|h| h.to_string())
        .map_err(|_| internal())
}

fn validate_username(u: &str) -> Result<(), ApiError> {
    if u.chars().any(|c| c.is_whitespace()) {
        return Err(bad("Usernames can't contain spaces"));
    }
    if u.chars().any(|c| c.is_uppercase()) {
        return Err(bad("Usernames must be lowercase (no capital letters)"));
    }
    let len = u.chars().count();
    if !(2..=32).contains(&len) {
        return Err(bad("Usernames must be 2-32 characters long"));
    }
    if !u
        .chars()
        .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || matches!(c, '_' | '.' | '-'))
    {
        return Err(bad(
            "Usernames can only use lowercase letters, numbers, _ . and -",
        ));
    }
    if RESERVED.contains(&u) {
        return Err(bad("That username is reserved"));
    }
    Ok(())
}

fn is_member(db: &Connection, server_id: i64, user_id: i64) -> Result<bool, rusqlite::Error> {
    Ok(db
        .query_row(
            "SELECT 1 FROM members WHERE server_id = ?1 A
