use std::collections::HashSet;

use axum::Json;
use axum::extract::rejection::{PathRejection, QueryRejection};
use axum::extract::{Path, Query, State};
use axum::http::{HeaderMap, StatusCode};
use axum::response::Response;
use holbuild_core::{BatchReply, BatchSubmission, CancelReply, SubmitReply};
use uuid::Uuid;

use crate::batches::{self, ActionClass, ActionSnapshot, Options, SnapshotRead, Submission};
use crate::errors::HttpError;

use super::{Service, events as stream};

pub(super) async fn submit(
    State(service): State<Service>,
    options: Result<Query<Options>, QueryRejection>,
    headers: HeaderMap,
    text: String,
) -> Result<(StatusCode, Json<SubmitReply>), HttpError> {
    let Query(options) = options.map_err(|error| invalid(error.body_text()))?;
    let batch = text
        .parse::<BatchSubmission>()
        .map_err(|detail| HttpError::new(StatusCode::BAD_REQUEST, detail))?;
    check_options(&options, &batch)?;
    let id = get_header(&headers, "holbuild-batch-id")?
        .map(str::parse::<Uuid>)
        .transpose()
        .map_err(|_| invalid("Holbuild-Batch-Id must be a UUID"))?
        .unwrap_or_else(Uuid::new_v4);
    let checkout = get_header(&headers, "holbuild-checkout")?.map(str::to_owned);
    if checkout.as_deref().is_some_and(|value| {
        value.len() != 64
            || !value
                .bytes()
                .all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f'))
    }) {
        return Err(invalid("Holbuild-Checkout must be a lowercase SHA-256"));
    }
    let check = (batch.actions.len() == 1 && options.class == ActionClass::Build)
        .then(|| crate::work::theory_key(&batch.actions[0].theory, checkout.as_deref()));
    let submission = Submission {
        id,
        checkout,
        options,
        batch,
    };
    submission
        .store(&service.db, service.settings.standard_tier_mb)
        .await?;
    service.batch_changed(id);
    service.work.changed();
    if let Some(check) = check {
        service.work.check_changed(&check);
    }
    Ok((
        StatusCode::CREATED,
        Json(SubmitReply {
            batch_id: id.to_string(),
        }),
    ))
}

fn get_header<'a>(
    headers: &'a HeaderMap,
    name: &'static str,
) -> Result<Option<&'a str>, HttpError> {
    headers
        .get(name)
        .map(axum::http::HeaderValue::to_str)
        .transpose()
        .map_err(|_| invalid(name))
}

fn check_options(options: &Options, batch: &BatchSubmission) -> Result<(), HttpError> {
    if options.priority < 0
        || options.max_heap_mb.is_some_and(|mb| mb < 1)
        || options
            .speculative_loading
            .is_some_and(|ahead| !(1..=64).contains(&ahead))
    {
        return Err(invalid("out-of-range batch options"));
    }
    if options.class == ActionClass::Run {
        if !batch.edges.is_empty() {
            return Err(bad_request(
                "run batches require independent actions: dependency edges are not allowed",
            ));
        }
        if options.speculative_loading.is_some() {
            return Err(bad_request(
                "run batches have no parents to load ahead of: speculative_loading is not allowed",
            ));
        }
        if !batch.inline.is_empty() {
            return Err(bad_request(
                "run batches carry no inline files: send them to the cache instead",
            ));
        }
    }
    Ok(())
}

fn invalid(detail: impl Into<String>) -> HttpError {
    HttpError::new(StatusCode::UNPROCESSABLE_ENTITY, detail)
}

fn bad_request(detail: impl Into<String>) -> HttpError {
    HttpError::new(StatusCode::BAD_REQUEST, detail)
}

fn batch_id(path: Result<Path<Uuid>, PathRejection>) -> Result<Uuid, HttpError> {
    path.map(|Path(id)| id)
        .map_err(|error| invalid(error.body_text()))
}

pub(super) async fn status(
    State(service): State<Service>,
    path: Result<Path<Uuid>, PathRejection>,
) -> Result<Json<BatchReply<ActionSnapshot>>, HttpError> {
    let id = batch_id(path)?;
    let request = SnapshotRead {
        id,
        since: "0",
        held_before: &HashSet::new(),
    };
    let snapshot = request
        .read(&service.db)
        .await?
        .ok_or_else(|| HttpError::no_batch(id))?;
    Ok(Json(snapshot.batch))
}

pub(super) async fn cancel(
    State(service): State<Service>,
    path: Result<Path<Uuid>, PathRejection>,
) -> Result<Json<CancelReply>, HttpError> {
    let id = batch_id(path)?;
    let state = batches::cancel(&service.db, id)
        .await?
        .ok_or_else(|| HttpError::no_batch(id))?;
    service.batch_changed(id);
    service.work.changed();
    Ok(Json(CancelReply { state }))
}

pub(super) async fn events(
    State(service): State<Service>,
    path: Result<Path<Uuid>, PathRejection>,
) -> Result<Response, HttpError> {
    stream::response(service, batch_id(path)?).await
}

pub(super) async fn queue(
    State(service): State<Service>,
) -> Result<Json<crate::work::Queue>, HttpError> {
    Ok(Json(service.work.queue().await?))
}
