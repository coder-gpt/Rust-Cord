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
