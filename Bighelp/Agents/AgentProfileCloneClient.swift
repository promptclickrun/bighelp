import Foundation

struct AgentProfileClonePlan: Equatable, Sendable {
    let id: UUID
    let owner: WorkspaceOwner
    let sourceProfileID: String
    let destinationProfileID: String
    var includesCredentials: Bool
    let includesMemory: Bool
    var includesHistory: Bool
    var includesSkills: Bool
    var includesAvatar = false
    var offersPolicy = false
    var offersPrivateCopy = false
    var offersHistory = false
    var includesPolicy = false

    func allows(_ reviewed: Self) -> Bool {
        var permitted = self
        if offersPrivateCopy {
            permitted.includesCredentials = reviewed.includesCredentials
            permitted.includesSkills = reviewed.includesSkills
        }
        if offersHistory { permitted.includesHistory = reviewed.includesHistory }
        if offersPolicy { permitted.includesPolicy = reviewed.includesPolicy }
        return permitted == reviewed
    }
}

struct AgentProfileMutationReceipt: Equatable, Sendable {
    let profileID: String
}

@MainActor
protocol AgentProfileCloneClient: AnyObject {
    func prepareClone(sourceProfileID: String, destinationProfileID: String,
                      owner: WorkspaceOwner) async throws -> AgentProfileClonePlan
    func clone(_ reviewedPlan: AgentProfileClonePlan) async throws
        -> WorkspaceMutationOutcome<AgentProfileMutationReceipt>
}
