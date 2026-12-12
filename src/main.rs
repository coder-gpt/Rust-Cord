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

fn user_out(db: &Connection, id: i64) -> Result<UserOut, ApiError> {
    db.query_row(
        "SELECT id, username, COALESCE(NULLIF(display_name, ''), username), bio, status, color
         FROM users WHERE id = ?1",
        [id],
        |r| {
            let username: String = r.get(1)?;
            Ok(UserOut {
                id: r.get(0)?,
                is_admin: is_owner_name(&username),
                username,
                display_name: r.get(2)?,
                bio: r.get(3)?,
                status: r.get(4)?,
                color: r.get(5)?,
            })
        },
    )
    .optional()?
    .ok_or_else(|| not_found("User not found"))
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
        display_name: r.get(3)?,
        content: r.get(4)?,
        created_at: r.get(5)?,
        color: r.get(6)?,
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
    validate_username(&username)?;
    if c.password.chars().count() < 6 {
        return Err(bad("Password must be at least 6 characters"));
    }
    let hash = hash_password(&c.password)?;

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
    let user = user_out(&db, id)?;
    Ok(Json(AuthOut { token, user }))
}

async fn login(State(st): State<AppState>, Json(c): Json<Creds>) -> ApiResult<AuthOut> {
    let row: Option<(i64, String)> = {
        let db = st.db.lock().unwrap();
        db.query_row(
            "SELECT id, password_hash FROM users WHERE username = ?1",
            [c.username.trim()],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?
    };
    let wrong = || unauthorized("Wrong username or password");
    let (id, hash) = row.ok_or_else(wrong)?;
    let parsed = PasswordHash::new(&hash).map_err(|_| internal())?;
    if Argon2::default()
        .verify_password(c.password.as_bytes(), &parsed)
        .is_err()
    {
        return Err(wrong());
    }
    let db = st.db.lock().unwrap();
    let token = new_session(&db, id)?;
    let user = user_out(&db, id)?;
    Ok(Json(AuthOut { token, user }))
}

async fn logout(user: AuthUser, State(st): State<AppState>) -> ApiResult<Value> {
    let db = st.db.lock().unwrap();
    db.execute("DELETE FROM sessions WHERE token = ?1", [&user.token])?;
    Ok(Json(json!({ "ok": true })))
}

// ---------- profiles ----------

async fn get_me(user: AuthUser, State(st): State<AppState>) -> ApiResult<UserOut> {
    let db = st.db.lock().unwrap();
    Ok(Json(user_out(&db, user.id)?))
}

#[derive(Deserialize)]
struct ProfileIn {
    display_name: Option<String>,
    bio: Option<String>,
    status: Option<String>,
    color: Option<i64>,
}

async fn update_me(
    user: AuthUser,
    State(st): State<AppState>,
    Json(b): Json<ProfileIn>,
) -> ApiResult<UserOut> {
    if let Some(d) = &b.display_name {
        let d = d.trim();
        let n = d.chars().count();
        if n == 0 || n > 32 || d.chars().any(|c| c.is_control()) {
            return Err(bad("Display name must be 1-32 characters"));
        }
        if !user.is_admin() && RESERVED.iter().any(|r| r.eq_ignore_ascii_case(d)) {
            return Err(bad("That display name is reserved"));
        }
    }
    if let Some(s) = &b.status {
        if s.trim().chars().count() > 64 || s.chars().any(|c| c.is_control()) {
            return Err(bad("Status can be at most 64 characters"));
        }
    }
    if let Some(s) = &b.bio {
        if s.trim().chars().count() > 190 {
            return Err(bad("About me can be at most 190 characters"));
        }
    }
    if let Some(c) = b.color {
        if !(-1..=6).contains(&c) {
            return Err(bad("Invalid avatar color"));
        }
    }

    let db = st.db.lock().unwrap();
    if let Some(d) = &b.display_name {
        db.execute(
            "UPDATE users SET display_name = ?1 WHERE id = ?2",
            params![d.trim(), user.id],
        )?;
    }
    if let Some(s) = &b.status {
        db.execute(
            "UPDATE users SET status = ?1 WHERE id = ?2",
            params![s.trim(), user.id],
        )?;
    }
    if let Some(s) = &b.bio {
        db.execute(
            "UPDATE users SET bio = ?1 WHERE id = ?2",
            params![s.trim(), user.id],
        )?;
    }
    if let Some(c) = b.color {
        db.execute(
            "UPDATE users SET color = ?1 WHERE id = ?2",
            params![c, user.id],
        )?;
    }
    Ok(Json(user_out(&db, user.id)?))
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
        "SELECT u.id, u.username, COALESCE(NULLIF(u.display_name, ''), u.username),
                u.status, u.bio, u.color
         FROM members m JOIN users u ON u.id = m.user_id
         WHERE m.server_id = ?1 ORDER BY u.username COLLATE NOCASE",
    )?;
    let rows = stmt.query_map([server_id], |r| {
        Ok(MemberOut {
            id: r.get(0)?,
            username: r.get(1)?,
            display_name: r.get(2)?,
            status: r.get(3)?,
            bio: r.get(4)?,
            color: r.get(5)?,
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
                "SELECT m.id, m.user_id, u.username,
                        COALESCE(NULLIF(u.display_name, ''), u.username) AS display_name,
                        m.content, m.created_at, u.color
                 FROM messages m JOIN users u ON u.id = m.user_id
                 WHERE m.channel_id = ?1 AND m.id > ?2 ORDER BY m.id ASC LIMIT 200",
            )?;
            let rows = stmt.query_map(params![channel_id, after], message_from_row)?;
            rows.collect::<Result<Vec<_>, _>>()?
        }
        None => {
            let mut stmt = db.prepare(
                "SELECT * FROM (
                   SELECT m.id, m.user_id, u.username,
                          COALESCE(NULLIF(u.display_name, ''), u.username) AS display_name,
                          m.content, m.created_at, u.color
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
    let (username, display_name, color): (String, String, i64) = db.query_row(
        "SELECT username, COALESCE(NULLIF(display_name, ''), username), color
         FROM users WHERE id = ?1",
        [user.id],
        |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
    )?;
    Ok(Json(MessageOut {
        id,
        user_id: user.id,
        username,
        display_name,
        content,
        created_at: created,
        color,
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

// ---------- owner panel ----------

#[derive(Serialize)]
struct StatsOut {
    users: i64,
    servers: i64,
    channels: i64,
    messages: i64,
}

#[derive(Serialize)]
struct AdminUserOut {
    id: i64,
    username: String,
    display_name: String,
    created_at: i64,
    is_admin: bool,
}

#[derive(Serialize)]
struct AdminServerOut {
    id: i64,
    name: String,
    owner: String,
    members: i64,
    invite_code: String,
}

async fn admin_stats(_a: AdminUser, State(st): State<AppState>) -> ApiResult<StatsOut> {
    let db = st.db.lock().unwrap();
    let count = |table: &str| -> Result<i64, rusqlite::Error> {
        db.query_row(&format!("SELECT COUNT(*) FROM {table}"), [], |r| r.get(0))
    };
    Ok(Json(StatsOut {
        users: count("users")?,
        servers: count("servers")?,
        channels: count("channels")?,
        messages: count("messages")?,
    }))
}

async fn admin_users(_a: AdminUser, State(st): State<AppState>) -> ApiResult<Vec<AdminUserOut>> {
    let db = st.db.lock().unwrap();
    let mut stmt = db.prepare(
        "SELECT id, username, COALESCE(NULLIF(display_name, ''), username), created_at
         FROM users ORDER BY id",
    )?;
    let rows = stmt.query_map([], |r| {
        let username: String = r.get(1)?;
        Ok(AdminUserOut {
            id: r.get(0)?,
            is_admin: is_owner_name(&username),
            username,
            display_name: r.get(2)?,
            created_at: r.get(3)?,
        })
    })?;
    let list = rows.collect::<Result<Vec<_>, _>>()?;
    Ok(Json(list))
}

async fn admin_delete_user(
    _a: AdminUser,
    State(st): State<AppState>,
    Path(id): Path<i64>,
) -> ApiResult<Value> {
    let db = st.db.lock().unwrap();
    let name: Option<String> = db
        .query_row("SELECT username FROM users WHERE id = ?1", [id], |r| r.get(0))
        .optional()?;
    let name = name.ok_or_else(|| not_found("User not found"))?;
    if is_owner_name(&name) {
        return Err(forbidden("The owner account can't be deleted"));
    }
    db.execute("DELETE FROM users WHERE id = ?1", [id])?;
    Ok(Json(json!({ "ok": true })))
}

#[derive(Deserialize)]
struct PasswordIn {
    password: String,
}

async fn admin_reset_password(
    _a: AdminUser,
    State(st): State<AppState>,
    Path(id): Path<i64>,
    Json(b): Json<PasswordIn>,
) -> ApiResult<Value> {
    if b.password.chars().count() < 6 {
        return Err(bad("Password must be at least 6 characters"));
    }
    let hash = hash_password(&b.password)?;
    let db = st.db.lock().unwrap();
    let name: Option<String> = db
        .query_row("SELECT username FROM users WHERE id = ?1", [id], |r| r.get(0))
        .optional()?;
    let name = name.ok_or_else(|| not_found("User not found"))?;
    if is_owner_name(&name) {
        return Err(forbidden(
            "Change the owner password with PEBBLE_OWNER_PASSWORD",
        ));
    }
    db.execute(
        "UPDATE users SET password_hash = ?1 WHERE id = ?2",
        params![hash, id],
    )?;
    // log them out everywhere
    db.execute("DELETE FROM sessions WHERE user_id = ?1", [id])?;
    Ok(Json(json!({ "ok": true })))
}

async fn admin_servers(
    _a: AdminUser,
    State(st): State<AppState>,
) -> ApiResult<Vec<AdminServerOut>> {
    let db = st.db.lock().unwrap();
    let mut stmt = db.prepare(
        "SELECT s.id, s.name, u.username,
                (SELECT COUNT(*) FROM members m WHERE m.server_id = s.id), s.invite_code
         FROM servers s JOIN users u ON u.id = s.owner_id ORDER BY s.id",
    )?;
    let rows = stmt.query_map([], |r| {
        Ok(AdminServerOut {
            id: r.get(0)?,
            name: r.get(1)?,
            owner: r.get(2)?,
            members: r.get(3)?,
            invite_code: r.get(4)?,
        })
    })?;
    let list = rows.collect::<Result<Vec<_>, _>>()?;
    Ok(Json(list))
}

async fn admin_delete_server(
    _a: AdminUser,
    State(st): State<AppState>,
    Path(id): Path<i64>,
) -> ApiResult<Value> {
    let db = st.db.lock().unwrap();
    let n = db.execute("DELETE FROM servers WHERE id = ?1", [id])?;
    if n == 0 {
        return Err(not_found("Server not found"));
    }
    Ok(Json(json!({ "ok": true })))
}

// ---------- setup ----------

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

/// Adds a column to an existing table if an older database doesn't have it yet.
fn add_column(conn: &Connection, table: &str, column: &str, ddl: &str) {
    let mut stmt = conn
        .prepare(&format!("PRAGMA table_info({table})"))
        .expect("table_info failed");
    let exists = stmt
        .query_map([], |r| r.get::<_, String>(1))
        .expect("table_info query failed")
        .filter_map(Result::ok)
        .any(|c| c == column);
    drop(stmt);
    if !exists {
        conn.execute_batch(&format!("ALTER TABLE {table} ADD COLUMN {column} {ddl}"))
            .expect("migration failed");
    }
}

/// Creates the owner account "pebble", or resets its password, from PEBBLE_OWNER_PASSWORD.
fn ensure_owner(conn: &Connection) {
    let exists: bool = conn
        .query_row(
            "SELECT 1 FROM users WHERE username = ?1",
            [OWNER_NAME],
            |_| Ok(()),
        )
        .optional()
        .expect("owner lookup failed")
        .is_some();

    match std::env::var("PEBBLE_OWNER_PASSWORD") {
        Ok(pw) if pw.chars().count() >= 6 => {
            let hash = match hash_password(&pw) {
                Ok(h) => h,
                Err(_) => {
                    eprintln!("Could not hash the owner password");
                    return;
                }
            };
            if exists {
                conn.execute(
                    "UPDATE users SET password_hash = ?1 WHERE username = ?2",
                    params![hash, OWNER_NAME],
                )
                .expect("owner update failed");
            } else {
                conn.execute(
                    "INSERT INTO users (username, password_hash, display_name, created_at)
                     VALUES (?1, ?2, 'Pebble', ?3)",
                    params![OWNER_NAME, hash, now()],
                )
                .expect("owner insert failed");
            }
            println!("Owner account '{OWNER_NAME}' is ready.");
        }
        Ok(_) => eprintln!("PEBBLE_OWNER_PASSWORD must be at least 6 characters; owner account unchanged."),
        Err(_) => {
            if !exists {
                println!(
                    "No owner account yet. Start the server with PEBBLE_OWNER_PASSWORD='your-password' \
                     to create the '{OWNER_NAME}' owner account."
                );
            }
        }
    }
}

#[tokio::main]
async fn main() {
    let path = std::env::var("PEBBLE_DB").unwrap_or_else(|_| "pebble.db".into());
    let conn = Connection::open(&path).expect("could not open database");
    conn.execute_batch("PRAGMA foreign_keys = ON; PRAGMA journal_mode = WAL;")
        .expect("pragma failed");
    conn.execute_batch(SCHEMA).expect("could not create tables");
    add_column(&conn, "users", "display_name", "TEXT NOT NULL DEFAULT ''");
    add_column(&conn, "users", "bio", "TEXT NOT NULL DEFAULT ''");
    add_column(&conn, "users", "status", "TEXT NOT NULL DEFAULT ''");
    add_column(&conn, "users", "color", "INTEGER NOT NULL DEFAULT -1");
    ensure_owner(&conn);

    let state = AppState {
        db: Arc::new(Mutex::new(conn)),
    };

    let app = Router::new()
        .route("/api/health", get(|| async { "ok" }))
        .route("/api/register", post(register))
        .route("/api/login", post(login))
        .route("/api/logout", post(logout))
        .route("/api/me", get(get_me).patch(update_me))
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
        .route("/api/admin/stats", get(admin_stats))
        .route("/api/admin/users", get(admin_users))
        .route("/api/admin/users/:id", delete(admin_delete_user))
        .route("/api/admin/users/:id/password", post(admin_reset_password))
        .route("/api/admin/servers", get(admin_servers))
        .route("/api/admin/servers/:id", delete(admin_delete_server))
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
