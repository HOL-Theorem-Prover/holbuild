mod auth;
mod batch;
mod events;
mod worker;

use std::future::IntoFuture;
use std::net::{IpAddr, SocketAddr};
use std::pin::pin;
use std::sync::Arc;
use std::time::Duration;

use axum::Router;
use axum::extract::{DefaultBodyLimit, State};
use axum::http::header;
use axum::middleware::{from_fn, from_fn_with_state};
use axum::response::IntoResponse;
use axum::routing::{get, post};
use futures_util::future::{Either, select};
use holbuild_core::CacheNode;
use sqlx::PgPool;
use sqlx::postgres::{PgConnectOptions, PgPoolOptions};
use tokio::net::TcpListener;
use tokio::sync::oneshot;
use uuid::Uuid;

use crate::migrations::database_url;
use crate::settings::Settings;
use crate::work::Work;

use self::auth::{Authorization, CACHE_MEMBERS_HEADER, authorize};
use crate::batches::Watches;

#[derive(Clone)]
struct Service {
    db: PgPool,
    settings: Arc<Settings>,
    watches: Arc<Watches>,
    work: Arc<Work>,
}

impl Service {
    fn router(self) -> Router {
        let client = Authorization::bearer(&self.settings.client_token);
        let discovery =
            Authorization::cache(&self.settings.client_token, &self.settings.worker_token);
        let batches = Router::new()
            .route("/v1/batches", post(batch::submit))
            .route("/v1/queue", get(batch::queue))
            .route("/v1/checks/summary", get(check_summary))
            .route("/v1/batches/{id}", get(batch::status))
            .route("/v1/batches/{id}/cancel", post(batch::cancel))
            .route("/v1/batches/{id}/events", get(batch::events))
            .route_layer(from_fn_with_state(client, authorize));
        let cache = Router::new()
            .route("/v1/cache/members", get(cache_members))
            .route_layer(from_fn_with_state(discovery, authorize));
        let workers = Router::new()
            .route("/v1/work/claim", post(worker::claim))
            .route_layer(from_fn(worker::claim_access_log))
            .route("/v1/work/report", post(worker::report))
            .route("/v1/work/{token}/heartbeat", post(worker::heartbeat))
            .route("/v1/work/{token}/outlined", post(worker::outlined))
            .route("/v1/work/{token}/published", post(worker::published))
            .route("/v1/work/{token}/complete", post(worker::complete))
            .route_layer(from_fn_with_state(
                Authorization::bearer(&self.settings.worker_token),
                authorize,
            ));
        batches
            .merge(workers)
            .merge(cache)
            .route("/openapi.json", get(openapi))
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
        .acquire_time_level(log::LevelFilter::Trace)
        .connect_with(options)
        .await?;
    let watches = Arc::new(Watches::default());
    let work = Arc::new(Work::new(db.clone(), &settings, Arc::clone(&watches))?);
    work.restore_room().await?;
    let span_writer = work.start_spans().await?;
    work.start_releases();
    work.start_sweeper();
    let app = Service {
        work: Arc::clone(&work),
        db,
        settings: Arc::new(settings),
        watches,
    }
    .router();
    let socket = TcpListener::bind((host, port)).await?;
    eprintln!("coordinator listening on {}", socket.local_addr()?);
    serve_until_shutdown(socket, app).await?;
    span_writer.abort();
    let _stopped = span_writer.await;
    tokio::time::timeout(Duration::from_secs(2), work.flush_spans(true)).await??;
    Ok(())
}

async fn serve_until_shutdown(socket: TcpListener, app: Router) -> std::io::Result<()> {
    let (stopping, stop) = oneshot::channel();
    let server = axum::serve(
        socket,
        app.into_make_service_with_connect_info::<SocketAddr>(),
    )
    .with_graceful_shutdown(async {
        let _stopped = stop.await;
    })
    .into_future();
    let mut server = pin!(server);
    match select(server.as_mut(), pin!(shutdown())).await {
        Either::Left((result, _signal)) => result,
        Either::Right(((), draining)) => {
            let _notified = stopping.send(());
            tokio::time::timeout(Duration::from_secs(2), draining)
                .await
                .unwrap_or(Ok(()))
        }
    }
}

async fn openapi() -> impl IntoResponse {
    (
        [(header::CONTENT_TYPE, "application/json")],
        include_str!("../http/openapi.json"),
    )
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

async fn check_summary(
    State(service): State<Service>,
    query: Result<
        axum::extract::Query<crate::summary::Window>,
        axum::extract::rejection::QueryRejection,
    >,
) -> Result<axum::Json<crate::summary::Summary>, crate::errors::HttpError> {
    use crate::errors::HttpError;
    use axum::http::StatusCode;

    let axum::extract::Query(window) = query
        .map_err(|error| HttpError::new(StatusCode::UNPROCESSABLE_ENTITY, error.body_text()))?;
    if window.since >= window.until {
        return Err(HttpError::new(
            StatusCode::BAD_REQUEST,
            "since and until must be increasing ISO 8601 instants with time zones",
        ));
    }
    Ok(axum::Json(window.summarize(&service.db).await?))
}
