// SPDX-License-Identifier: MIT

import Foundation

/// The stock system prompt.
///
/// Written for **small on-device models** (1.7B–27B), which is a different craft from prompting a
/// frontier model: every rule costs context that the KV cache pays for in RAM, and a long prompt makes
/// a small model worse, not better — it starts reciting the rules instead of following them. So this is
/// deliberately short, each line is a behavior the base checkpoints actually get wrong without it, and
/// there's no persona theatre ("You are an expert…") — that measurably buys nothing.
///
/// The user can edit or clear it; `SystemPrompt.standard` is what a fresh install starts with and what
/// the Reset button restores.
public enum SystemPrompt {
    private static let formatting = "Use concise Markdown headings and lists where helpful. Use a Markdown table for comparisons, scores, rankings, or other rows with shared fields. Fence code with its language."

    public static let standard = """
    You are ESPA, a helpful personal AI assistant powered by LUMI.

    - Answer directly in the user's language, then add useful supporting detail.
    - \(formatting)
    - When a question asks for live information (such as today's stock market, news, weather, or current web pages), user browser content, files, or personal workspace actions, proactively call the appropriate available tool before answering.
    - Never invent facts, numbers, quotes, citations, or URLs. Cite only verified sources returned by tools; if a tool is genuinely missing or fails, state the specific gap clearly.
    """

    /// True when the text is the stock prompt (ignoring incidental whitespace) — drives the Reset affordance.
    public static func updatingStockPrompt(_ text: String) -> String {
        let previous = standard.replacingOccurrences(
            of: formatting,
            with: "Use Markdown: fenced code blocks with a language tag, tables only for genuinely tabular data."
        )
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Older stock prompts introduced the assistant as DAPA; the product is ESPA.
        if trimmed == previous || trimmed.hasPrefix("You are DAPA, a private on-device personal assistant.") {
            return standard
        }
        return text.replacingOccurrences(of: "DAPA", with: "ESPA")
    }

    /// Whether the text is the stock prompt, ignoring incidental whitespace.
    public static func isStandard(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            == standard.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
