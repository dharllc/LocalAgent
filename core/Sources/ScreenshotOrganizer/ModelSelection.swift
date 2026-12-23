import AppCore
import Foundation

/// Chooses the model that classifies, from the models the catalog found, and checks that it
/// can be shown an image. See docs/spec/screenshot-organizer.md, "The model".
///
/// Whether a model takes images is the catalog's answer (`ModelDescriptor.supportsImages`),
/// the same one the chat's model picker shows as "Images". No model is assumed to.
public enum ModelSelection {
    /// The models a screenshot can be classified with: chat models that are available,
    /// have a chat template and take images.
    public static func eligible(_ models: [ModelDescriptor]) -> [ModelDescriptor] {
        models.filter { $0.availability.isAvailable && $0.hasChatTemplate && $0.supportsImages }
    }

    /// The model named `wanted`, by repository (in any letter case) or by the part of it
    /// after the organization. With no name, the one eligible model when there is exactly
    /// one.
    public static func choose(_ wanted: String?, from models: [ModelDescriptor]) throws(OrganizeFailure)
        -> ModelDescriptor
    {
        let eligible = eligible(models)
        let listed =
            eligible.isEmpty
            ? "No installed model takes images. docs/adding-a-model.md says how to add one."
            : "Installed models that take images: " + eligible.map(\.ref.repoID).joined(separator: ", ") + "."
        guard let wanted, !wanted.isEmpty else {
            guard eligible.count == 1 else {
                throw .modelUnavailable(
                    eligible.isEmpty ? listed : "Choose a model in the Tasks window, or with --model. \(listed)"
                )
            }
            return eligible[0]
        }
        let named = models.filter {
            $0.ref.repoID.caseInsensitiveCompare(wanted) == .orderedSame
                || $0.ref.shortName.caseInsensitiveCompare(wanted) == .orderedSame
        }
        guard let model = named.first(where: { eligible.contains($0) }) ?? named.first else {
            throw .modelUnavailable("\(wanted) is not installed. \(listed)")
        }
        if let reason = model.availability.unavailableReason {
            throw .modelUnavailable("\(model.ref.repoID) cannot be used: \(reason) \(listed)")
        }
        guard model.supportsImages else {
            throw .modelUnavailable("\(model.ref.repoID) cannot take images. \(listed)")
        }
        guard model.hasChatTemplate else {
            throw .modelUnavailable("\(model.ref.repoID) has no chat template, so it cannot be asked. \(listed)")
        }
        return model
    }
}
