mod auth;
mod batch;
mod events;

use std::net::IpAddr;
use std::sync::Arc;

use axum::Router;
use axum::extract::{DefaultBodyLimit, State};
use axum::http::header;
use axum::middleware::from_fn_with_state;
use axum::response::IntoResponse;
use axum::routing::{get, post};
use holbuild_core::CacheNode;
use sqlx::PgPool;
use sqlx::postgres::{PgConnectOptions, PgPoolOptions};
use tokio::net::TcpListener;
use uuid::Uuid;

use crate::migrations::database_url;
use crate::settings::Settings;

use self::auth::{Authorization, CACHE_MEMBERS_HEADER, authorize};
use self::events::Watches;

#[derive(Clone)]
struct Service {
    db: PgPool,
    settings: Arc<Settings>,
    watches: Arc<Watches>,
}

impl Service {
    fn router(self) -> Router {
        let client = Authorization::bearer(&self.settings.client_token);
        let discovery =
            Authorization::cache(&self.settings.client_token, &self.settings.worker_token);
        let batches = Router::new()
            .route("/v1/batches", post(batch::submit))
            .route("/v1/batches/{id}", get(batch::status))
            .route("/v1/batches/{id}/cancel", post(batch::cancel))
            .route("/v1/batches/{id}/events", get(batch::events))
            .route_layer(from_fn_with_state(client, authorize));
        let cache = Router::new()
            .route("/v1/cache/members", get(cache_members))
            .route_layer(from_fn_with_state(discovery, authorize));
        batches
            .merge(cache)
            .layer(DefaultBodyLimit::disable())
            .with_state(self)
    }

    fn batch_changed(&self, id: Uuid) {
        self.watches.changed(id);
    }
}

pub(crate) async fn serve(host: IpAddr, port: u16) -> Result<(), Box<dyn std::error::Error>> {
    let settings = Settings::load()?;
    let options = database_url()?.parse::<PgConnectOptions>()?.options([
        ("statement_timeout", "60000"),
        ("idle_in_transaction_session_timeout", "60000"),
    ]);
    let db = PgPoolOptions::new()
        .max_connections(settings.pool_size)
        .acquire_timeout(settings.pool_timeout)
        .connect_with(options)
        .await?;
    let app = Service {
        db,
        settings: Arc::new(settings),
        watches: Arc::default(),
    }
    .router();
    let socket = TcpListener::bind((host, port)).await?;
    eprintln!("coordinator listening on {}", socket.local_addr()?);
    axum::serve(socket, app)
        .with_graceful_shutdown(shutdown())
        .await?;
    Ok(())
}

async fn cache_members(State(service): State<Service>) -> impl IntoResponse {
    let mut body = format!("{CACHE_MEMBERS_HEADER}\n");
    for node in &service.settings.cache_nodes {
        body.push_str(CacheNode::identity(node));
        body.push('\n');
    }
    (
        [
            (header::CONTENT_TYPE, "text/plain; charset=utf-8"),
            (header::CACHE_CONTROL, "no-store"),
        ],
        body,
    )
}

async fn shutdown() {
    let mut termination = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
        .expect("install SIGTERM listener");
    let _signal = futures_util::future::select(
        std::pin::pin!(tokio::signal::ctrl_c()),
        std::pin::pin!(termination.recv()),
    )
    .await;
}
