import Foundation

/// Decisions about the effort levels each model offers, when the adapter names
/// them on its `model` option entries (`ACPModelReasoningEfforts`). Without
/// them, Alas keeps its behavior from before: it shows no levels and leaves
/// the effort to the adapter.
public enum ACPModelEfforts {
    /// The effort to set again after a switch to a model, or nil. The adapter
    /// may reset the effort to the new model's default; the user's choice
    /// stays when the new model offers it.
    public static func effortToKeep(
        previousEffort: String?,
        newModelEfforts: ACPModelReasoningEfforts?,
        effortOption: ACPConfigOption?
    ) -> String? {
        guard let previousEffort, let newModelEfforts, let effortOption,
              newModelEfforts.values.contains(previousEffort),
              effortOption.options.contains(where: { $0.id == previousEffort }),
              effortOption.currentStringValue != previousEffort
        else { return nil }
        return previousEffort
    }

    /// One line naming a model's levels, e.g. "Effort: Low · Medium · High".
    /// `names` are the effort option's display names by id; a level it does
    /// not name is shown capitalized.
    public static func summary(_ efforts: ACPModelReasoningEfforts, names: [String: String]) -> String {
        "Effort: " + efforts.values.map { names[$0] ?? $0.capitalized }.joined(separator: " · ")
    }
}
