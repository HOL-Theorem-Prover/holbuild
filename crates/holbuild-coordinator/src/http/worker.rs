use std::net::SocketAddr;

use axum::Json;
use axum::body::Body;
use axum::extract::rejection::{JsonRejection, PathRejection};
use axum::extract::{ConnectInfo, Path, Request, State};
use axum::http::{StatusCode, header};
use axum::middleware::Next;
use axum::response::{IntoResponse, Response};
use holbuild_core::{WorkerClaimRequest, WorkerHeartbeat, WorkerPublished, WorkerReport};
use serde::Serialize;
use uuid::Uuid;

use crate::errors::HttpError;
use crate::work::{ClaimDelivery, validate_host, validate_identity};

use super::Service;

pub(super) async fn claim(
    State(service): State<Service>,
    body: Result<Json<WorkerClaimRequest>, JsonRejection>,
) -> Result<Response, HttpError> {
    let body = payload(body)?;
    let spill_host = (body.identity.tier == holbuild_core::WorkerTier::High)
        .then(|| body.identity.host.as_ref().map(|host| host.id.clone()))
        .flatten();
    let receiver = service.work.start_claim(body).map_err(invalid)?;
    let delivery = receiver
        .await
        .map_err(|_| HttpError::new(StatusCode::INTERNAL_SERVER_ERROR, "claim interrupted"))??;
    if let Some(delivery) = delivery {
        return Ok(claim_response(delivery));
    }
    let mut response = StatusCode::NO_CONTENT.into_response();
    if spill_host.is_some_and(|host| service.work.spilled(&host)) {
        response
            .headers_mut()
            .insert("holbuild-spilled", header::HeaderValue::from_static("1"));
    }
    Ok(response)
}

fn claim_response(delivery: ClaimDelivery) -> Response {
    let stream = futures_util::stream::once(async move { serde_json::to_vec(&delivery.deliver()) });
    (
        [(header::CONTENT_TYPE, "application/json")],
        Body::from_stream(stream),
    )
        .into_response()
}

pub(super) async fn claim_access_log(
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    request: Request,
    next: Next,
) -> Response {
    let version = request.version();
    let response = next.run(request).await;
    let status = response.status();
    eprintln!("INFO:     {peer} - \"POST /v1/work/claim {version:?}\" {status}");
    response
}

pub(super) async fn report(
    State(service): State<Service>,
    body: Result<Json<WorkerReport>, JsonRejection>,
) -> Result<StatusCode, HttpError> {
    let report = payload(body)?;
    validate_identity(&report.identity).map_err(invalid)?;
    service
        .work
        .worker_report(&report.identity, report.idle, report.draining);
    Ok(StatusCode::NO_CONTENT)
}

#[derive(Serialize)]
pub(super) struct LeaseTime {
    lease_s: i32,
}

pub(super) async fn heartbeat(
    State(service): State<Service>,
    path: Result<Path<Uuid>, PathRejection>,
    body: Option<Json<WorkerHeartbeat>>,
) -> Result<Json<LeaseTime>, HttpError> {
    let arrived = chrono::Utc::now();
    let body = body.map_or_else(WorkerHeartbeat::default, |Json(body)| body);
    if let Some(host) = &body.host {
        validate_host(host).map_err(invalid)?;
    }
    let lease_s = service
        .work
        .heartbeat(token(path)?, body, arrived)
        .await?
        .ok_or_else(|| {
            HttpError::new(
                StatusCode::CONFLICT,
                "lease expired or revoked; stop the action",
            )
        })?;
    Ok(Json(LeaseTime { lease_s }))
}

pub(super) async fn outlined(
    State(service): State<Service>,
    path: Result<Path<Uuid>, PathRejection>,
) -> Result<StatusCode, HttpError> {
    service.work.outlined(token(path)?).await?;
    Ok(StatusCode::NO_CONTENT)
}

pub(super) async fn published(
    State(service): State<Service>,
    path: Result<Path<Uuid>, PathRejection>,
    body: Result<Json<WorkerPublished>, JsonRejection>,
) -> Result<StatusCode, HttpError> {
    service
        .work
        .published(token(path)?, payload(body)?.ok)
        .await?;
    Ok(StatusCode::NO_CONTENT)
}

fn token(path: Result<Path<Uuid>, PathRejection>) -> Result<Uuid, HttpError> {
    path.map(|Path(id)| id).map_err(invalid)
}

fn payload<T>(body: Result<Json<T>, JsonRejection>) -> Result<T, HttpError> {
    body.map(|Json(payload)| payload).map_err(invalid)
}

fn invalid(error: impl std::fmt::Display) -> HttpError {
    HttpError::new(StatusCode::UNPROCESSABLE_ENTITY, error.to_string())
}

#[derive(Serialize)]
pub(super) struct Accepted {
    accepted: bool,
}

pub(super) async fn complete(
    State(service): State<Service>,
    path: Result<Path<Uuid>, PathRejection>,
    text: String,
) -> Result<Json<Accepted>, HttpError> {
    let arrived = chrono::Utc::now();
    let result = text
        .parse::<holbuild_core::ActionResult>()
        .map_err(|detail| HttpError::new(StatusCode::BAD_REQUEST, detail))?;
    let batch = service
        .work
        .complete(token(path)?, &result, arrived)
        .await
        .map_err(|error| match error {
            crate::work::CompleteError::Database(error) => HttpError::from(error),
            crate::work::CompleteError::Mismatch(detail) => {
                HttpError::new(StatusCode::BAD_REQUEST, detail)
            }
        })?;
    let id = batch.ok_or_else(|| {
        HttpError::new(StatusCode::CONFLICT, "stale attempt token; result dropped")
    })?;
    service.batch_changed(id);
    Ok(Json(Accepted { accepted: true }))
}
