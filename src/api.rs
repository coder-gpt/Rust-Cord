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
