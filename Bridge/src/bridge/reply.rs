use axum::Json;
use axum::extract::rejection::{BytesRejection, JsonRejection, PathRejection};
use axum::http::{StatusCode, header};
use axum::response::{IntoResponse, Response};
use serde_json::{Value, json};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Failure(pub StatusCode, pub &'static str);

impl Failure {
    pub const INVALID: Self = Self(StatusCode::BAD_REQUEST, "invalid_request");
    pub const UNAUTHORIZED: Self = Self(StatusCode::UNAUTHORIZED, "unauthorized");
    pub const CODE_MISMATCH: Self = Self(StatusCode::FORBIDDEN, "code_mismatch");
    pub const NOT_FOUND: Self = Self(StatusCode::NOT_FOUND, "not_found");
    pub const PAIRING_PENDING: Self = Self(StatusCode::CONFLICT, "pairing_pending");
    pub const ALREADY_APPROVED: Self = Self(StatusCode::CONFLICT, "already_approved");
    pub const ORIGIN_CONFLICT: Self = Self(StatusCode::CONFLICT, "origin_conflict");
    pub const RATE_LIMITED: Self = Self(StatusCode::TOO_MANY_REQUESTS, "rate_limited");
    pub const OWNER_DENIED: Self = Self(StatusCode::FORBIDDEN, "owner_access_denied");
    pub const OWNER_SESSION: Self = Self(StatusCode::FORBIDDEN, "owner_session_required");
    pub const UPSTREAM_DENIED: Self = Self(StatusCode::BAD_GATEWAY, "upstream_denied");
    pub const DELIVERY_UNKNOWN: Self = Self(StatusCode::BAD_GATEWAY, "delivery_unknown");
    pub const SEND_FAILED: Self = Self(StatusCode::BAD_GATEWAY, "send_failed");
    pub const PAYLOAD_TOO_LARGE: Self = Self(StatusCode::PAYLOAD_TOO_LARGE, "payload_too_large");
    pub const UPSTREAM: Self = Self(StatusCode::BAD_GATEWAY, "upstream_unavailable");
    pub const INTERNAL: Self = Self(StatusCode::INTERNAL_SERVER_ERROR, "internal");
}

impl IntoResponse for Failure {
    fn into_response(self) -> Response {
        respond(self.0, json!({ "error": self.1 }))
    }
}

impl From<PathRejection> for Failure {
    fn from(_: PathRejection) -> Self {
        Self::NOT_FOUND
    }
}

impl From<JsonRejection> for Failure {
    fn from(rejection: JsonRejection) -> Self {
        if rejection.status() == StatusCode::PAYLOAD_TOO_LARGE {
            Self::PAYLOAD_TOO_LARGE
        } else {
            Self::INVALID
        }
    }
}

impl From<BytesRejection> for Failure {
    fn from(rejection: BytesRejection) -> Self {
        if rejection.status() == StatusCode::PAYLOAD_TOO_LARGE {
            Self::PAYLOAD_TOO_LARGE
        } else {
            Self::INVALID
        }
    }
}

pub fn respond(status: StatusCode, body: Value) -> Response {
    (status, [(header::CACHE_CONTROL, "no-store")], Json(body)).into_response()
}

pub async fn not_found() -> Response {
    Failure::NOT_FOUND.into_response()
}
