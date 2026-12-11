use axum::Json;
use axum::http::{StatusCode, header};
use axum::response::{IntoResponse, Response};
use serde::Serialize;

pub(crate) struct HttpError {
    code: StatusCode,
    detail: String,
}

impl HttpError {
    pub(crate) fn new(code: StatusCode, detail: impl Into<String>) -> Self {
        Self {
            code,
            detail: detail.into(),
        }
    }

    pub(crate) fn no_batch(id: uuid::Uuid) -> Self {
        Self::new(StatusCode::NOT_FOUND, format!("no batch {id}"))
    }
}

#[derive(Serialize)]
struct ErrorBody {
    detail: String,
}

impl IntoResponse for HttpError {
    fn into_response(self) -> Response {
        let mut response = (
            self.code,
            Json(ErrorBody {
                detail: self.detail,
            }),
        )
            .into_response();
        if self.code == StatusCode::SERVICE_UNAVAILABLE {
            response.headers_mut().insert(
                header::RETRY_AFTER,
                "5".parse().expect("static Retry-After"),
            );
        }
        response
    }
}

impl From<sqlx::Error> for HttpError {
    fn from(error: sqlx::Error) -> Self {
        if matches!(error, sqlx::Error::PoolTimedOut) {
            return Self::new(StatusCode::SERVICE_UNAVAILABLE, "database busy");
        }
        eprintln!("database request failed: {error}");
        Self::new(StatusCode::INTERNAL_SERVER_ERROR, "internal error")
    }
}
