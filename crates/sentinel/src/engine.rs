//! Client for the sentinel engine used to check proposed transactions.

use crate::{bindings::consensus::SafeTransaction, metrics::EngineCheckVerdict};
use alloy::{eips::BlockNumberOrTag, primitives::B256};
use reqwest::RequestBuilder;
use serde::{Deserialize, Deserializer, Serialize, Serializer, de};
use std::{borrow::Cow, fmt, time::Duration};
use tracing::{Instrument as _, Span, field};
use url::Url;

/// The result of checking a proposed transaction.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CheckOutcome {
    /// The transaction should receive an approving vote.
    Approved {
        /// Optional free-text context supplied by the engine.
        context: Option<RulingContext>,
    },
    /// The transaction should receive a denying vote citing this rule.
    Denied {
        /// The Charter rule that was violated.
        rule: RuleId,
        /// Optional free-text context supplied by the engine.
        context: Option<RulingContext>,
    },
    /// There is no trustworthy verdict, so the request is dropped unanswered
    /// rather than guessed at.
    Unknown,
}

#[cfg(test)]
impl CheckOutcome {
    /// An approval without context.
    pub const fn approved() -> Self {
        Self::Approved { context: None }
    }

    /// A denial citing `rule` without context.
    pub const fn denied(rule: RuleId) -> Self {
        Self::Denied {
            rule,
            context: None,
        }
    }
}

/// The maximum size, in UTF-8 bytes, of a [`RulingContext`].
pub const MAX_RULING_CONTEXT_BYTES: usize = 1024;

/// Free-text context an engine attaches to its ruling, explaining it beyond
/// the cited rule.
///
/// Guaranteed to be non-empty and at most [`MAX_RULING_CONTEXT_BYTES`] bytes.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct RulingContext(String);

/// The reason a string is not a valid [`RulingContext`].
#[derive(Clone, Copy, Debug, Eq, PartialEq, thiserror::Error)]
pub enum InvalidRulingContext {
    #[error("ruling context is empty")]
    Empty,
    #[error("ruling context is too long")]
    TooLong,
}

impl RulingContext {
    /// Validates `context`, rejecting empty and oversized values. A thin
    /// generic wrapper around the [`TryFrom<String>`] implementation, so the
    /// validation itself is not monomorphized per argument type.
    pub fn new(context: impl Into<String>) -> Result<Self, InvalidRulingContext> {
        Self::try_from(context.into())
    }

    /// The context text.
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl TryFrom<String> for RulingContext {
    type Error = InvalidRulingContext;

    fn try_from(context: String) -> Result<Self, Self::Error> {
        if context.is_empty() {
            Err(InvalidRulingContext::Empty)
        } else if context.len() > MAX_RULING_CONTEXT_BYTES {
            Err(InvalidRulingContext::TooLong)
        } else {
            Ok(Self(context))
        }
    }
}

impl<'de> Deserialize<'de> for RulingContext {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        let context = String::deserialize(deserializer)?;
        Self::try_from(context).map_err(de::Error::custom)
    }
}

/// A Safenet Arbitration Charter rule citation.
///
/// The sentinel deliberately treats this as an open-ended identifier rather
/// than an enum: the connected engine may implement rules added after this
/// sentinel version was released.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct RuleId(u32, u32);

impl RuleId {
    /// Creates the rule `R-{section}.{rule}`.
    pub const fn new(section: u32, rule: u32) -> Self {
        Self(section, rule)
    }

    pub(crate) fn parse(code: &str) -> Option<Self> {
        let (section, rule) = code.strip_prefix("R-")?.split_once('.')?;
        let section = section.parse().ok()?;
        let rule = rule.parse().ok()?;
        Some(Self::new(section, rule))
    }
}

impl fmt::Display for RuleId {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(formatter, "R-{}.{}", self.0, self.1)
    }
}

impl Serialize for RuleId {
    fn serialize<S>(&self, serializer: S) -> Result<S::Ok, S::Error>
    where
        S: Serializer,
    {
        serializer.collect_str(self)
    }
}

impl<'de> Deserialize<'de> for RuleId {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        let code = Cow::<str>::deserialize(deserializer)?;
        Self::parse(&code)
            .ok_or_else(|| de::Error::custom(format_args!("invalid rule ID `{code}`")))
    }
}

#[derive(Serialize)]
struct Request<'a> {
    block: BlockNumberOrTag,
    transaction: &'a SafeTransaction,
}

#[derive(Deserialize)]
#[serde(rename_all = "lowercase", tag = "verdict")]
enum Response {
    Secure {
        #[serde(default, deserialize_with = "optional_context")]
        context: Option<RulingContext>,
    },
    Insecure {
        rule: RuleId,
        #[serde(default, deserialize_with = "optional_context")]
        context: Option<RulingContext>,
    },
    Abstain,
}

/// Reads an optional context, treating an empty string as absent. A context
/// over [`MAX_RULING_CONTEXT_BYTES`] fails the whole response.
fn optional_context<'de, D>(deserializer: D) -> Result<Option<RulingContext>, D::Error>
where
    D: Deserializer<'de>,
{
    Option::<String>::deserialize(deserializer)?
        .filter(|context| !context.is_empty())
        .map(|context| RulingContext::new(context).map_err(de::Error::custom))
        .transpose()
}

/// Posts a proposed transaction to an operator-configured sentinel engine and
/// parses its verdict.
///
/// A failed request is *not* treated as approval or denial: an unreachable
/// or malfunctioning sentinel engine isn't evidence about the transaction
/// either way, so the caller drops the request rather than voting on it.
pub struct EngineClient {
    endpoint: Url,
    client: reqwest::Client,
}

/// An error constructing an [`EngineClient`].
#[derive(Debug, thiserror::Error)]
#[error("sentinel engine URL cannot be used as a base URL")]
pub struct InvalidBaseUrl;

impl EngineClient {
    /// Creates a client for the engine at `base_url`.
    pub fn new(mut base_url: Url) -> Result<Self, InvalidBaseUrl> {
        base_url
            .path_segments_mut()
            .map_err(|_| InvalidBaseUrl)?
            .pop_if_empty()
            .extend(["v1", "security-check"]);

        Ok(Self {
            endpoint: base_url,
            client: reqwest::Client::new(),
        })
    }

    /// Requests a verdict for `transaction`, correlating the HTTP request with
    /// the onchain request through the `x-request-id` header. `block` is the
    /// block, on the chain the transaction executes on, that the engine
    /// should use as its reference point when reading chain state.
    ///
    /// An invalid transaction, transport failure, timeout, non-success status,
    /// or invalid response is not evidence for either vote and therefore
    /// resolves to [`CheckOutcome::Unknown`].
    pub fn security_check(
        &self,
        block: BlockNumberOrTag,
        transaction: &SafeTransaction,
    ) -> SecurityCheck {
        let span = tracing::info_span!(
            "security_check",
            safe = %transaction.safe,
            request_id = field::Empty,
        );
        let request = self
            .client
            .post(self.endpoint.clone())
            .json(&Request { block, transaction });

        SecurityCheck { span, request }
    }
}

/// A security check.
pub struct SecurityCheck {
    span: Span,
    request: RequestBuilder,
}

impl SecurityCheck {
    /// Configure the request ID for the security check.
    pub fn request_id(mut self, request_id: B256) -> Self {
        self.span.record("request_id", field::display(request_id));
        self.request = self.request.header("x-request-id", request_id.to_string());
        self
    }

    /// Configure the timestamp, in seconds since the Unix epoch, of the
    /// consensus-chain block the transaction was proposed in.
    pub fn proposal_timestamp(mut self, timestamp: u64) -> Self {
        self.request = self.request.header("x-proposal-timestamp", timestamp);
        self
    }

    /// Configure the timeout for the security check.
    pub fn timeout(mut self, timeout: Duration) -> Self {
        self.request = self.request.timeout(timeout).header(
            "x-request-timeout",
            u64::try_from(timeout.as_millis()).unwrap_or(u64::MAX),
        );
        self
    }

    /// Executes the security check.
    pub async fn execute(self) -> CheckOutcome {
        let Self { span, request } = self;
        async move {
            let result: Result<Response, reqwest::Error> =
                async { request.send().await?.error_for_status()?.json().await }.await;

            let (outcome, verdict) = match result {
                Ok(Response::Secure { context }) => (
                    CheckOutcome::Approved { context },
                    EngineCheckVerdict::Secure,
                ),
                Ok(Response::Insecure { rule, context }) => (
                    CheckOutcome::Denied { rule, context },
                    EngineCheckVerdict::Insecure,
                ),
                Ok(Response::Abstain) => (CheckOutcome::Unknown, EngineCheckVerdict::Abstain),
                // A failed request is *not* treated as approval or denial: an
                // unreachable or malfunctioning sentinel engine isn't evidence
                // about the transaction either way, so it resolves to
                // [`CheckOutcome::Unknown`], dropping the request rather than
                // voting on it.
                Err(err) => {
                    tracing::error!(
                        %err,
                        "sentinel engine request failed; dropping the request unanswered",
                    );
                    (CheckOutcome::Unknown, EngineCheckVerdict::Error)
                }
            };
            crate::metrics::engine_check_verdicts_total(verdict).increment(1);
            outcome
        }
        .instrument(span)
        .await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::{
        io::{AsyncReadExt, AsyncWriteExt},
        net::TcpListener,
        sync::oneshot,
        time,
    };

    #[test]
    fn ruling_context_accepts_the_maximum_size() {
        let context = "a".repeat(MAX_RULING_CONTEXT_BYTES);
        assert_eq!(
            RulingContext::new(context.clone()).unwrap().as_str(),
            context
        );
    }

    #[test]
    fn ruling_context_rejects_empty_and_oversized() {
        assert_eq!(RulingContext::new(""), Err(InvalidRulingContext::Empty));
        assert_eq!(
            RulingContext::new("a".repeat(MAX_RULING_CONTEXT_BYTES + 1)),
            Err(InvalidRulingContext::TooLong)
        );
    }

    #[test]
    fn ruling_context_deserialization_is_validated() {
        let context: RulingContext = serde_json::from_str(r#""because""#).unwrap();
        assert_eq!(context.as_str(), "because");
        assert!(serde_json::from_str::<RulingContext>(r#""""#).is_err());
    }

    /// Serves `body` (with `status`, e.g. `"200 OK"`) after a `delay` to
    /// the single request a test sends, on a one-shot localhost listener.
    ///
    /// Returns a channel for receiving the request body.
    async fn respond_once_ex(
        status: &'static str,
        body: impl Into<String>,
        delay: Duration,
    ) -> (Url, oneshot::Receiver<String>) {
        let body = body.into();
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = Url::parse(&format!("http://{}", listener.local_addr().unwrap())).unwrap();
        let (sender, receiver) = oneshot::channel();
        tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            let mut buf = [0u8; 4096];
            let size = stream.read(&mut buf).await.unwrap();
            let request = str::from_utf8(&buf[..size]).unwrap().to_owned();
            let _ = sender.send(request);
            let response = format!(
                "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            tokio::time::sleep(delay).await;
            let _ = stream.write_all(response.as_bytes()).await;
        });
        (url, receiver)
    }

    /// Serves `body` (with `status`, e.g. `"200 OK"`) to the single request
    /// a test sends, on a one-shot localhost listener.
    async fn respond_once(status: &'static str, body: impl Into<String>) -> Url {
        let (url, _) = respond_once_ex(status, body, Duration::ZERO).await;
        url
    }

    #[tokio::test]
    async fn forwards_request_headers() {
        let (url, request) =
            respond_once_ex("200 OK", r#"{"verdict":"secure"}"#, Duration::ZERO).await;
        let engine = EngineClient::new(url).unwrap();

        let _ = engine
            .security_check(BlockNumberOrTag::Number(1), &SafeTransaction::default())
            .request_id(B256::repeat_byte(0x42))
            .proposal_timestamp(1_700_000_000)
            .timeout(Duration::from_millis(1337))
            .execute()
            .await;
        let request = request.await.unwrap();

        for header in [
            "x-request-id: 0x4242424242424242424242424242424242424242424242424242424242424242",
            "x-proposal-timestamp: 1700000000",
            "x-request-timeout: 1337",
        ] {
            assert!(
                request.contains(&format!("{header}\r\n")),
                "request does not container header '{header}':\n---\n{request}\n---"
            )
        }
    }

    #[tokio::test]
    async fn sends_the_block_label() {
        for (block, expected) in [
            (BlockNumberOrTag::Latest, r#"{"block":"latest","#),
            (
                BlockNumberOrTag::Number(0x1361f5),
                r#"{"block":"0x1361f5","#,
            ),
        ] {
            let (url, request) =
                respond_once_ex("200 OK", r#"{"verdict":"secure"}"#, Duration::ZERO).await;
            let engine = EngineClient::new(url).unwrap();

            let _ = engine
                .security_check(block, &SafeTransaction::default())
                .execute()
                .await;
            let request = request.await.unwrap();

            assert!(
                request.contains(&format!("\r\n\r\n{expected}")),
                "request body does not start with '{expected}':\n---\n{request}\n---"
            )
        }
    }

    #[tokio::test]
    async fn approves_when_the_endpoint_approves() {
        let url = respond_once("200 OK", r#"{"verdict":"secure"}"#).await;
        let engine = EngineClient::new(url).unwrap();
        assert_eq!(
            engine
                .security_check(BlockNumberOrTag::Number(1), &SafeTransaction::default())
                .execute()
                .await,
            CheckOutcome::approved()
        );
    }

    #[tokio::test]
    async fn denies_with_the_cited_rule() {
        let url = respond_once("200 OK", r#"{"verdict":"insecure","rule":"R-4.6"}"#).await;
        let engine = EngineClient::new(url).unwrap();
        assert_eq!(
            engine
                .security_check(BlockNumberOrTag::Number(1), &SafeTransaction::default())
                .execute()
                .await,
            CheckOutcome::denied(RuleId::new(4, 6))
        );
    }

    #[tokio::test]
    async fn accepts_a_rule_not_known_to_the_sentinel() {
        let url = respond_once("200 OK", r#"{"verdict":"insecure","rule":"R-42.1337"}"#).await;
        let engine = EngineClient::new(url).unwrap();
        assert_eq!(
            engine
                .security_check(BlockNumberOrTag::Number(1), &SafeTransaction::default())
                .execute()
                .await,
            CheckOutcome::denied(RuleId::new(42, 1337))
        );
    }

    #[tokio::test]
    async fn fails_on_a_malformed_rule_code() {
        let url = respond_once(
            "200 OK",
            r#"{"verdict":"insecure","rule":"not-a-real-rule"}"#,
        )
        .await;
        let engine = EngineClient::new(url).unwrap();
        assert_eq!(
            engine
                .security_check(BlockNumberOrTag::Number(1), &SafeTransaction::default())
                .execute()
                .await,
            CheckOutcome::Unknown
        );
    }

    async fn check(body: impl Into<String>) -> CheckOutcome {
        let url = respond_once("200 OK", body).await;
        EngineClient::new(url)
            .unwrap()
            .security_check(BlockNumberOrTag::Number(1), &SafeTransaction::default())
            .execute()
            .await
    }

    fn context(text: &str) -> Option<RulingContext> {
        Some(RulingContext::new(text).unwrap())
    }

    #[tokio::test]
    async fn carries_context_on_approvals_and_denials() {
        assert_eq!(
            check(r#"{"verdict":"secure","context":"looks fine\nreally"}"#).await,
            CheckOutcome::Approved {
                context: context("looks fine\nreally")
            }
        );
        assert_eq!(
            check(r#"{"verdict":"insecure","rule":"R-4.6","context":"why"}"#).await,
            CheckOutcome::Denied {
                rule: RuleId::new(4, 6),
                context: context("why")
            }
        );
    }

    #[tokio::test]
    async fn treats_empty_context_as_absent() {
        assert_eq!(
            check(r#"{"verdict":"secure","context":""}"#).await,
            CheckOutcome::approved()
        );
        assert_eq!(
            check(r#"{"verdict":"insecure","rule":"R-4.6","context":""}"#).await,
            CheckOutcome::denied(RuleId::new(4, 6))
        );
    }

    #[tokio::test]
    async fn bounds_context_size() {
        let max = "a".repeat(MAX_RULING_CONTEXT_BYTES);
        assert_eq!(
            check(format!(r#"{{"verdict":"secure","context":"{max}"}}"#)).await,
            CheckOutcome::Approved {
                context: context(&max)
            }
        );
        let over = "a".repeat(MAX_RULING_CONTEXT_BYTES + 1);
        for body in [
            format!(r#"{{"verdict":"secure","context":"{over}"}}"#),
            format!(r#"{{"verdict":"insecure","rule":"R-4.6","context":"{over}"}}"#),
        ] {
            assert_eq!(check(body).await, CheckOutcome::Unknown);
        }
    }

    #[test]
    fn rule_id_json_roundtrip() {
        let rule = RuleId::new(42, 1337);
        let json = serde_json::to_string(&rule).unwrap();

        assert_eq!(json, r#""R-42.1337""#);
        assert_eq!(serde_json::from_str::<RuleId>(&json).unwrap(), rule);
    }

    #[tokio::test]
    async fn abstains_when_the_endpoint_abstains() {
        let url = respond_once("200 OK", r#"{"verdict":"abstain"}"#).await;
        let engine = EngineClient::new(url).unwrap();
        assert_eq!(
            engine
                .security_check(BlockNumberOrTag::Number(1), &SafeTransaction::default())
                .execute()
                .await,
            CheckOutcome::Unknown
        );
    }

    #[tokio::test]
    async fn fails_when_the_endpoint_returns_an_error() {
        let url = respond_once("503 Service Unavailable", r#"{"error":"unavailable"}"#).await;
        let engine = EngineClient::new(url).unwrap();
        assert_eq!(
            engine
                .security_check(BlockNumberOrTag::Number(1), &SafeTransaction::default())
                .execute()
                .await,
            CheckOutcome::Unknown
        );
    }

    #[tokio::test]
    async fn fails_when_the_endpoint_is_unreachable() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = Url::parse(&format!("http://{}", listener.local_addr().unwrap())).unwrap();
        drop(listener);

        let engine = EngineClient::new(url).unwrap();
        assert_eq!(
            engine
                .security_check(BlockNumberOrTag::Number(1), &SafeTransaction::default())
                .execute()
                .await,
            CheckOutcome::Unknown
        );
    }

    #[tokio::test(start_paused = true)]
    async fn fails_when_the_request_times_out() {
        let (url, _) =
            respond_once_ex("200 OK", r#"{"verdict":"secure"}"#, Duration::from_secs(60)).await;

        let engine = EngineClient::new(url).unwrap();
        let outcome = time::timeout(
            Duration::from_secs(50),
            engine
                .security_check(BlockNumberOrTag::Number(1), &SafeTransaction::default())
                .timeout(Duration::from_secs(1))
                .execute(),
        )
        .await
        .expect("the engine request timeout did not fire");

        assert_eq!(outcome, CheckOutcome::Unknown);
    }
}
