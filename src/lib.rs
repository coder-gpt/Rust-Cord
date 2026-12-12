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

    // Hide the Android navigation buttons once, shortly after start-up.
    #[cfg(target_os = "android")]
    let _immersive = {
        let timer = slint::Timer::default();
        timer.start(
            slint::TimerMode::SingleShot,
            Duration::from_millis(1500),
            move || {
                if let Some((vm, activity)) = ANDROID_PTRS.get() {
                    // Never let this cosmetic feature take the app down.
                    let _ = std::panic::catch_unwind(|| {
                        let _ = android_ui::hide_system_ui(*vm as *mut _, *activity as *mut _);
                    });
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
