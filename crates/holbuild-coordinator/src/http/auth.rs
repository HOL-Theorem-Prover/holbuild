use std::sync::Arc;

use axum::extract::{Request, State};
use axum::http::{StatusCode, header};
use axum::middleware::Next;
use axum::response::Response;
use hmac::{Hmac, KeyInit, Mac};
use sha2::Sha256;
use subtle::ConstantTimeEq;

use crate::errors::HttpError;

pub(crate) const CACHE_MEMBERS_HEADER: &str = "holbuild-cache-members-v1";

#[derive(Clone)]
pub(super) struct Authorization(Arc<[String]>);

impl Authorization {
    pub(super) fn bearer(token: &str) -> Self {
        Self(Arc::new([format!("Bearer {token}")]))
    }

    pub(super) fn cache(client: &str, worker: &str) -> Self {
        let mut mac = <Hmac<Sha256> as KeyInit>::new_from_slice(worker.as_bytes())
            .expect("HMAC supports all key lengths");
        mac.update(CACHE_MEMBERS_HEADER.as_bytes());
        let discovery = hex::encode(mac.finalize().into_bytes());
        Self(Arc::new([
            format!("Bearer {client}"),
            format!("Bearer {worker}"),
            format!("Bearer {discovery}"),
        ]))
    }
}

pub(super) async fn authorize(
    State(tokens): State<Authorization>,
    request: Request,
    next: Next,
) -> Result<Response, HttpError> {
    let supplied = request
        .headers()
        .get(header::AUTHORIZATION)
        .map_or(&[][..], axum::http::HeaderValue::as_bytes);
    let allowed = tokens
        .0
        .iter()
        .fold(subtle::Choice::from(0), |allowed, token| {
            allowed | token.as_bytes().ct_eq(supplied)
        });
    if bool::from(allowed) {
        Ok(next.run(request).await)
    } else {
        Err(HttpError::new(
            StatusCode::UNAUTHORIZED,
            "bad or missing bearer token",
        ))
    }
}
