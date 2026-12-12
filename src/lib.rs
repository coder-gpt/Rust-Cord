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
