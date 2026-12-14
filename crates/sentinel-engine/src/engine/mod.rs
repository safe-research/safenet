//! Transaction-verification logic for the sentinel engine service.
//!
//! This module is independent of the HTTP transport in [`crate::api`]. The
//! API passes decoded Safe transactions to [`SentinelEngine`], which owns the
//! configured checker chain.

mod coverage;
mod proposal;
mod rule;
mod transaction;

use self::proposal::ParseError;
// Test-only and not part of the engine's own public API — exposed so a
// checker's own tests can build a `Proposal` the same way `SentinelEngine`
// itself does, flattening a real batch, rather than `Proposal::from`'s
// unbatched identity wrap.
#[cfg(test)]
pub(crate) use self::proposal::parse;
pub use self::{
    coverage::{AspectSet, Coverage, CoverageLabel},
    proposal::Proposal,
    rule::RuleId,
    transaction::{MetaTransaction, Operation, SafeTransaction},
};
use crate::checkers::{Assessment, Checker};
use alloy::eips::BlockNumberOrTag;
use serde::{Deserialize, Serialize};

/// The transaction-verification engine shared by API handlers.
pub struct SentinelEngine(Vec<Box<dyn Checker>>);

/// Per-request context threaded to every [`Checker`] alongside the
/// transaction being assessed, carrying caller-supplied hints that aren't
/// part of the transaction itself.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct CheckContext {
    /// The block a check that reads RPC-derived state should evaluate
    /// against, from the request's required `block` field. A live caller
    /// (the sentinel) sends [`BlockLabel::Latest`], since it has no view of
    /// the chain the transaction executes on; a replayed historical
    /// transaction supplies the block before the one that mined it. A
    /// check is free to ignore this if it has no RPC-derived state to
    /// anchor.
    pub block: BlockLabel,
    /// The timestamp, in seconds since the Unix epoch, of the consensus-chain
    /// block the transaction was proposed in, from the optional
    /// `x-proposal-timestamp` header. `None` when the caller didn't supply
    /// one; a check relying on it must abstain in that case.
    pub proposal_timestamp: Option<u64>,
}

/// A block reference on the engine's configured chain: either a concrete
/// block number or the chain's `latest` block. Other block tags (`pending`,
/// `safe`, …) are rejected at deserialization.
#[derive(Clone, Copy, Debug, Default, Deserialize, Eq, PartialEq, Serialize)]
#[serde(try_from = "BlockNumberOrTag", into = "BlockNumberOrTag")]
pub enum BlockLabel {
    /// The latest block, resolved by whichever check needs it.
    #[default]
    Latest,
    /// A concrete block number.
    Number(u64),
}

/// An error converting a [`BlockNumberOrTag`] into a [`BlockLabel`].
#[derive(Debug, thiserror::Error)]
#[error("unsupported block tag `{0}`, expected a block number or `latest`")]
pub struct UnsupportedBlockTag(BlockNumberOrTag);

impl TryFrom<BlockNumberOrTag> for BlockLabel {
    type Error = UnsupportedBlockTag;

    fn try_from(block: BlockNumberOrTag) -> Result<Self, Self::Error> {
        match block {
            BlockNumberOrTag::Latest => Ok(Self::Latest),
            BlockNumberOrTag::Number(number) => Ok(Self::Number(number)),
            tag => Err(UnsupportedBlockTag(tag)),
        }
    }
}

impl From<BlockLabel> for BlockNumberOrTag {
    fn from(block: BlockLabel) -> Self {
        match block {
            BlockLabel::Latest => Self::Latest,
            BlockLabel::Number(number) => Self::Number(number),
        }
    }
}

/// The engine's assessment of a proposed transaction.
#[derive(Clone, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "lowercase", tag = "verdict")]
pub enum Verdict {
    /// All configured checks consider the transaction secure.
    Secure {
        /// Optional free-text explanation of the ruling. Not yet set by any
        /// check.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        context: Option<String>,
    },
    /// A check found that the transaction violates a Charter rule.
    Insecure {
        /// The rule violated by the transaction.
        rule: RuleId,
        /// Optional free-text explanation of the ruling. Not yet set by any
        /// check.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        context: Option<String>,
    },
    /// The engine abstains because it cannot give a trustworthy answer.
    Abstain,
}

impl SentinelEngine {
    /// Creates an engine that runs `checkers` in order.
    pub fn new(checkers: Vec<Box<dyn Checker>>) -> Self {
        Self(checkers)
    }

    /// Assesses a proposed Safe transaction using the configured checks.
    ///
    /// `transaction` is first parsed into a [`Proposal`] — recognizing and
    /// flattening a MultiSend batch into its packed sub-calls (see
    /// [`Proposal`]'s docs). A batch nested deeper than the parser's
    /// recursion bound can't be turned into a usable view at all; the
    /// engine abstains without running any check in that case.
    ///
    /// Any `Insecure` assessment is the engine's verdict — denials are never
    /// masked by an affirmation, and the first denial short-circuits the
    /// run. Otherwise, the engine answers `Secure` only once the union of
    /// every affirming check's claimed [`Coverage`] covers every call
    /// the proposal actually has, and `Abstain` otherwise.
    pub async fn security_check(
        &self,
        transaction: SafeTransaction,
        context: CheckContext,
    ) -> Verdict {
        let proposal = match proposal::parse(transaction) {
            Ok(proposal) => proposal,
            Err(ParseError(why)) => {
                tracing::trace!(why, "abstaining: transaction could not be parsed");
                return Verdict::Abstain;
            }
        };

        let mut covered = Coverage::none(proposal.calls.len());
        for checker in &self.0 {
            let assessment = checker.check(&proposal, &context).await;
            tracing::trace!(checker = checker.name(), ?assessment, "checker assessment");
            match assessment {
                Assessment::Insecure { rule } => {
                    let verdict = Verdict::Insecure {
                        rule,
                        context: None,
                    };
                    tracing::trace!(?verdict, "security check verdict");
                    return verdict;
                }
                Assessment::Secure { coverage } => covered = covered.union(coverage),
                Assessment::Abstain => {}
            }
        }

        let required = Coverage::required_for(&proposal);
        let verdict = if covered.contains(&required) {
            Verdict::Secure { context: None }
        } else {
            let missing = covered.missing(&required);
            tracing::trace!(%covered, %missing, "abstaining: incomplete coverage");
            for label in missing.labels() {
                crate::metrics::missing_coverage_total(label).increment(1);
            }
            Verdict::Abstain
        };
        tracing::trace!(?verdict, "security check verdict");
        verdict
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    struct StubChecker(Assessment);

    #[async_trait::async_trait]
    impl Checker for StubChecker {
        fn name(&self) -> &'static str {
            "stub"
        }

        async fn check(&self, _: &Proposal, _: &CheckContext) -> Assessment {
            self.0.clone()
        }
    }

    /// A transaction with no aspects to trivially cover, so composing to
    /// `Secure` requires an explicit voucher for every one of them.
    fn transaction_requiring_every_aspect() -> SafeTransaction {
        SafeTransaction {
            value: alloy::primitives::U256::from(1u64),
            data: vec![0xde, 0xad].into(),
            gas_price: alloy::primitives::U256::from(1u64),
            ..Default::default()
        }
    }

    #[tokio::test]
    async fn abstains_when_every_checker_abstains() {
        let engine = SentinelEngine::new(vec![Box::new(StubChecker(Assessment::Abstain))]);

        assert_eq!(
            engine
                .security_check(SafeTransaction::default(), CheckContext::default())
                .await,
            Verdict::Abstain
        );
    }

    #[tokio::test]
    async fn a_denial_dominates_a_preceding_secure() {
        let engine = SentinelEngine::new(vec![
            Box::new(StubChecker(Assessment::Secure {
                coverage: Coverage::calls(1, AspectSet::all()).union(Coverage::refund(1)),
            })),
            Box::new(StubChecker(Assessment::Insecure {
                rule: RuleId::R4_3ValueTarget,
            })),
        ]);

        assert_eq!(
            engine
                .security_check(SafeTransaction::default(), CheckContext::default())
                .await,
            Verdict::Insecure {
                rule: RuleId::R4_3ValueTarget,
                context: None,
            }
        );
    }

    #[tokio::test]
    async fn two_partial_claims_compose_to_secure() {
        let engine = SentinelEngine::new(vec![
            Box::new(StubChecker(Assessment::Secure {
                coverage: Coverage::calls(1, AspectSet::TO | AspectSet::OPERATION),
            })),
            Box::new(StubChecker(Assessment::Secure {
                coverage: Coverage::calls(1, AspectSet::VALUE | AspectSet::DATA)
                    .union(Coverage::refund(1)),
            })),
        ]);

        assert_eq!(
            engine
                .security_check(
                    transaction_requiring_every_aspect(),
                    CheckContext::default()
                )
                .await,
            Verdict::Secure { context: None }
        );
    }

    #[tokio::test]
    async fn base_checker_never_abstains() {
        use crate::checkers::BaseChecker;

        let safe = alloy::primitives::Address::new([1u8; 20]);
        let other = alloy::primitives::Address::new([2u8; 20]);

        let allowed_call = SafeTransaction {
            safe,
            to: other,
            ..Default::default()
        };
        let denied_call = SafeTransaction {
            safe,
            to: safe,
            data: vec![0xde, 0xad, 0xbe, 0xef].into(),
            ..Default::default()
        };
        let allowed_delegatecall = SafeTransaction {
            safe,
            to: alloy::primitives::address!("526643F69b81B008F46d95CD5ced5eC0edFFDaC6"),
            data: alloy::primitives::bytes!("ed007fc6"),
            operation: Operation::DelegateCall,
            ..Default::default()
        };
        let denied_delegatecall = SafeTransaction {
            safe,
            to: other,
            operation: Operation::DelegateCall,
            ..Default::default()
        };

        for transaction in [
            allowed_call,
            denied_call,
            allowed_delegatecall,
            denied_delegatecall,
        ] {
            assert_ne!(
                BaseChecker
                    .check(&Proposal::from(transaction), &CheckContext::default())
                    .await,
                Assessment::Abstain
            );
        }
    }

    /// The epic's headline fix: a relayed nested `execTransaction` no longer
    /// affirms just because `NestedSafeChecker` doesn't inspect the refund
    /// leg. Not expressible as a corpus vector — see "Behavior changes not
    /// expressible as test vectors" in the verdict-composition epic.
    #[tokio::test]
    async fn relayed_nested_exec_transaction_abstains() {
        use crate::{checkers::NestedSafeChecker, contracts::bindings::safe};
        use alloy::{primitives::U256, sol_types::SolCall as _};

        let engine = SentinelEngine::new(vec![Box::new(NestedSafeChecker)]);
        let transaction = SafeTransaction {
            safe: alloy::primitives::Address::new([1u8; 20]),
            to: alloy::primitives::Address::new([2u8; 20]),
            gas_price: U256::from(1u64),
            data: safe::execTransactionCall {
                to: alloy::primitives::Address::ZERO,
                value: U256::ZERO,
                data: Default::default(),
                operation: 0,
                safeTxGas: U256::ZERO,
                baseGas: U256::ZERO,
                gasPrice: U256::ZERO,
                gasToken: alloy::primitives::Address::ZERO,
                refundReceiver: alloy::primitives::Address::ZERO,
                signatures: Default::default(),
            }
            .abi_encode()
            .into(),
            ..Default::default()
        };

        assert_eq!(
            engine
                .security_check(transaction, CheckContext::default())
                .await,
            Verdict::Abstain
        );
    }

    /// `NestedSafeChecker` doesn't inspect `value`, so it can't affirm a
    /// nested call that also carries native currency.
    #[tokio::test]
    async fn nested_exec_transaction_with_native_value_abstains() {
        use crate::{checkers::NestedSafeChecker, contracts::bindings::safe};
        use alloy::{primitives::U256, sol_types::SolCall as _};

        let engine = SentinelEngine::new(vec![Box::new(NestedSafeChecker)]);
        let transaction = SafeTransaction {
            safe: alloy::primitives::Address::new([1u8; 20]),
            to: alloy::primitives::Address::new([2u8; 20]),
            value: U256::from(1u64),
            data: safe::execTransactionCall {
                to: alloy::primitives::Address::ZERO,
                value: U256::ZERO,
                data: Default::default(),
                operation: 0,
                safeTxGas: U256::ZERO,
                baseGas: U256::ZERO,
                gasPrice: U256::ZERO,
                gasToken: alloy::primitives::Address::ZERO,
                refundReceiver: alloy::primitives::Address::ZERO,
                signatures: Default::default(),
            }
            .abi_encode()
            .into(),
            ..Default::default()
        };

        assert_eq!(
            engine
                .security_check(transaction, CheckContext::default())
                .await,
            Verdict::Abstain
        );
    }

    /// A relayed escape-hatch call is just as structurally safe as an
    /// unrelayed one, but `EscapeHatchChecker` can't vouch for the refund
    /// leg, so the engine abstains on that leg alone rather than affirming
    /// outright. Not expressible as a corpus vector — see "Behavior changes
    /// not expressible as test vectors" in the verdict-composition epic.
    #[tokio::test]
    async fn relayed_escape_hatch_call_abstains() {
        use crate::{checkers::EscapeHatchChecker, contracts::bindings::safenet_guard};
        use alloy::{primitives::U256, sol_types::SolCall as _};

        let engine = SentinelEngine::new(vec![Box::new(EscapeHatchChecker)]);
        let transaction = SafeTransaction {
            safe: alloy::primitives::Address::new([1u8; 20]),
            to: alloy::primitives::Address::new([2u8; 20]),
            gas_price: U256::from(1u64),
            data: safenet_guard::cancelAnnouncementCall {
                announcementHash: Default::default(),
            }
            .abi_encode()
            .into(),
            ..Default::default()
        };

        assert_eq!(
            engine
                .security_check(transaction, CheckContext::default())
                .await,
            Verdict::Abstain
        );
    }

    #[tokio::test]
    async fn one_partial_claim_abstains() {
        let engine = SentinelEngine::new(vec![Box::new(StubChecker(Assessment::Secure {
            coverage: Coverage::calls(1, AspectSet::TO | AspectSet::OPERATION),
        }))]);

        assert_eq!(
            engine
                .security_check(
                    transaction_requiring_every_aspect(),
                    CheckContext::default()
                )
                .await,
            Verdict::Abstain
        );
    }

    #[test]
    fn block_label_is_a_number_or_latest() {
        let parse = |json| serde_json::from_str::<BlockLabel>(json).ok();

        assert_eq!(parse(r#""latest""#), Some(BlockLabel::Latest));
        assert_eq!(parse(r#""0x1361f5""#), Some(BlockLabel::Number(0x1361f5)));
        assert_eq!(parse(r#""pending""#), None);
        assert_eq!(parse(r#""finalized""#), None);
        assert_eq!(
            serde_json::to_string(&BlockLabel::Number(0x1361f5)).unwrap(),
            r#""0x1361f5""#
        );
    }

    #[test]
    fn verdicts_without_context_serialize_unchanged() {
        let json = |verdict| serde_json::to_string(&verdict).unwrap();
        assert_eq!(
            json(Verdict::Secure { context: None }),
            r#"{"verdict":"secure"}"#
        );
        assert_eq!(
            json(Verdict::Insecure {
                rule: RuleId::R4_3ValueTarget,
                context: None,
            }),
            r#"{"verdict":"insecure","rule":"R-4.3"}"#
        );
        assert_eq!(json(Verdict::Abstain), r#"{"verdict":"abstain"}"#);
    }

    #[test]
    fn verdicts_with_context_serialize_it() {
        assert_eq!(
            serde_json::to_string(&Verdict::Secure {
                context: Some("why".into()),
            })
            .unwrap(),
            r#"{"verdict":"secure","context":"why"}"#
        );
    }
}
