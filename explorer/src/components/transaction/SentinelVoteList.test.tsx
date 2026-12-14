// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen } from "@testing-library/react";
import type { Address } from "viem";
import { afterEach, describe, expect, it, vi } from "vitest";
import type { SentinelVote } from "@/lib/oracle";
import { SentinelVoteList } from "./SentinelVoteList";

vi.mock("@/hooks/useSentinelInfo", () => ({
	useSentinelInfoMap: vi.fn(() => ({ data: null })),
}));

afterEach(cleanup);

const SENTINEL_A = "0x0000000000000000000000000000000000000011" as Address;
const SENTINEL_B = "0x0000000000000000000000000000000000000022" as Address;
const SENTINEL_C = "0x0000000000000000000000000000000000000033" as Address;

describe("SentinelVoteList", () => {
	it("renders nothing when no one has voted", () => {
		const { container } = render(<SentinelVoteList votes={[]} />);
		expect(container.textContent).toBe("");
	});

	it("lists every vote, using the emoji suffix to indicate each one's own state", () => {
		const votes: SentinelVote[] = [
			{ sentinel: SENTINEL_A, state: "committed" },
			{ sentinel: SENTINEL_B, state: "approved", context: "looks fine" },
			{ sentinel: SENTINEL_C, state: "denied", context: "suspicious" },
		];
		render(<SentinelVoteList votes={votes} />);

		expect(screen.getByText("Votes:")).toBeTruthy();
		expect(screen.getByText("0x0000…0011 ⏳")).toBeTruthy();
		expect(screen.getByText("0x0000…0022 ✅")).toBeTruthy();
		expect(screen.getByText("0x0000…0033 ❌")).toBeTruthy();

		fireEvent.click(screen.getByText("0x0000…0011 ⏳"));
		expect(screen.getByText(SENTINEL_A)).toBeTruthy();
		fireEvent.click(screen.getByText("0x0000…0022 ✅"));
		expect(screen.getByText(SENTINEL_B)).toBeTruthy();
		expect(screen.getByText("looks fine")).toBeTruthy();
		fireEvent.click(screen.getByText("0x0000…0033 ❌"));
		expect(screen.getByText(SENTINEL_C)).toBeTruthy();
		expect(screen.getByText("suspicious")).toBeTruthy();
	});

	it("shows the rule, then the context as plain text with line breaks kept", () => {
		const context = "line one\nline two <b>bold</b> https://example.com/x";
		render(<SentinelVoteList votes={[{ sentinel: SENTINEL_C, state: "denied", rule: "R-4.6", context }]} />);

		fireEvent.click(screen.getByText("0x0000…0033 ❌"));
		expect(screen.getByText("R-4.6")).toBeTruthy();
		const node = screen.getByText((_, element) => element?.textContent === context && element.children.length === 0);
		expect(node.className).toContain("whitespace-pre-wrap");
		expect(node.closest("a")).toBeNull();
		expect(node.querySelector("b, a")).toBeNull();
	});

	it("shows a bare rule without context", () => {
		render(<SentinelVoteList votes={[{ sentinel: SENTINEL_C, state: "denied", rule: "R-4.6" }]} />);

		fireEvent.click(screen.getByText("0x0000…0033 ❌"));
		expect(screen.getByText("R-4.6")).toBeTruthy();
	});
});
