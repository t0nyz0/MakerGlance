import Foundation

public enum ProfileSetup {
    public static func validID(_ value: String) -> Bool {
        value.range(of: "^[0-9]{1,32}$", options: .regularExpression) != nil
    }
    public static func adopt(_ profile: Profile, into state: inout LibraryState) throws {
        // Alert preferences alone do not identify a creator or contain
        // imported data. Keep those choices when establishing the first owner.
        var emptyAccount = AccountState()
        if let account = state.account {
            emptyAccount.preferences = account.preferences
            // Startup reward repair can save an empty list for an unused ledger.
            if account.rewardChanges?.isEmpty == true { emptyAccount.rewardChanges = [] }
        }
        guard state.preferences.userID.isEmpty, state.profile == nil, state.models.isEmpty,
              state.followers.isEmpty, state.activity.isEmpty, state.printHistory == nil,
              state.creatorReport == nil, state.highWater.isEmpty,
              !state.profileImported, !state.followersImported,
              state.account == nil || state.account == emptyAccount,
              validID(profile.id), !profile.handle.isEmpty else { throw PulseError.accountMismatch }
        state.preferences.userID = profile.id; state.preferences.handle = profile.handle
        _ = Analytics.ingestProfile(profile, into: &state, at: Date())
    }
}
