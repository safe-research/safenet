import type { Address } from "viem";
import { AnnotatedAddressList } from "@/components/common/AnnotatedAddressList";
import { useSentinelInfoMap } from "@/hooks/useSentinelInfo";
import type { SentinelVote } from "@/lib/oracle";
import { mapAddressLabel } from "@/lib/utils";

const STATE_SUFFIXES: Record<SentinelVote["state"], string> = {
	committed: "⏳",
	approved: "✅",
	denied: "❌",
};

// Only sentinels who voted appear — no roster, so no "missing vote" rows (unlike
// `AnnotatedAddressList`'s accounts-vs-active framing, every account here is active).
// Renders nothing (not an empty-state message) when nobody has voted yet.
export function SentinelVoteList({ votes }: { votes: SentinelVote[] }) {
	const sentinelInfo = useSentinelInfoMap();

	if (votes.length === 0) return null;

	const sentinels = votes.map((vote) => vote.sentinel);
	const suffixBySentinel = new Map(votes.map((vote) => [vote.sentinel, STATE_SUFFIXES[vote.state]]));
	const voteBySentinel = new Map(votes.map((vote) => [vote.sentinel, vote]));

	return (
		<div className="md:flex md:justify-between">
			<p className="ml-4">Votes:</p>
			<div>
				<AnnotatedAddressList
					accounts={sentinels}
					label={(address: Address) => mapAddressLabel(sentinelInfo.data, suffixBySentinel.get(address) ?? "", address)}
					popoverContent={(address: Address) => {
						const vote = voteBySentinel.get(address);
						if (!vote || vote.state === "committed" || (!vote.rule && !vote.context)) return null;
						// Context is untrusted third-party text: a plain text child only, never HTML or links.
						return (
							<div className="text-muted">
								{vote.rule && <p>{vote.rule}</p>}
								{vote.context && <p className="whitespace-pre-wrap">{vote.context}</p>}
							</div>
						);
					}}
				/>
			</div>
		</div>
	);
}
