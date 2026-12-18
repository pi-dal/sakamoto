import Combine
import Foundation

/// Equatable projection of the `ConfigStore` state read by `HomeView` through
/// `HomeModel`. Mutations outside this projection (such as `lastAction`, `policy`,
/// `nodesSources`, `importedSource`, or non-empty config text edits) never
/// invalidate `HomeView`.
public struct HomeStoreProjection: Equatable, Sendable {
    public var profileError: String?
    public var hasPendingConfigChange: Bool
    public var canConnect: Bool
    public var sourcesChanged: Bool
    public var hasContent: Bool

    public init(
        profileError: String? = nil,
        hasPendingConfigChange: Bool = false,
        canConnect: Bool = false,
        sourcesChanged: Bool = false,
        hasContent: Bool = false
    ) {
        self.profileError = profileError
        self.hasPendingConfigChange = hasPendingConfigChange
        self.canConnect = canConnect
        self.sourcesChanged = sourcesChanged
        self.hasContent = hasContent
    }
}

public enum HomeStoreObservation {
    private struct SelectionState: Equatable {
        var hasSelectedProfile: Bool
        var sourcesChanged: Bool
    }

    /// Emits once per distinct `HomeStoreProjection` transition after the initial
    /// subscription snapshot, using Combine `removeDuplicates().dropFirst()`.
    public static func changes<
        Profiles: Publisher,
        SelectedID: Publisher,
        Applying: Publisher,
        Generating: Publisher,
        Content: Publisher,
        State: Publisher,
        ProfileError: Publisher
    >(
        profiles: Profiles,
        selectedProfileID: SelectedID,
        applying: Applying,
        generating: Generating,
        content: Content,
        configState: State,
        profileError: ProfileError
    ) -> AnyPublisher<HomeStoreProjection, Never>
    where Profiles.Output == [TunnelProfile], Profiles.Failure == Never,
          SelectedID.Output == String?, SelectedID.Failure == Never,
          Applying.Output == Bool, Applying.Failure == Never,
          Generating.Output == Bool, Generating.Failure == Never,
          Content.Output == String, Content.Failure == Never,
          State.Output == ConfigState, State.Failure == Never,
          ProfileError.Output == String?, ProfileError.Failure == Never {
        let selection = profiles.combineLatest(selectedProfileID)
            .map { profiles, id -> SelectionState in
                let selected = profiles.first { $0.id == id }
                return SelectionState(
                    hasSelectedProfile: selected != nil,
                    sourcesChanged: selected?.sourcesChanged == true
                )
            }
            .removeDuplicates()
        let hasContent = content
            .map { !$0.isEmpty }
            .removeDuplicates()
        let hasPendingConfigChange = configState
            .map { $0 != .clean }
            .removeDuplicates()

        return Publishers.CombineLatest(
            Publishers.CombineLatest4(selection, applying, generating, hasContent),
            Publishers.CombineLatest(hasPendingConfigChange, profileError)
        )
        .map { left, right in
            let (selection, applying, generating, hasContent) = left
            let (hasPendingConfigChange, profileError) = right
            return HomeStoreProjection(
                profileError: profileError,
                hasPendingConfigChange: hasPendingConfigChange,
                canConnect: !applying && !generating && selection.hasSelectedProfile && hasContent,
                sourcesChanged: selection.sourcesChanged,
                hasContent: hasContent
            )
        }
        .removeDuplicates()
        .dropFirst()
        .eraseToAnyPublisher()
    }
}
