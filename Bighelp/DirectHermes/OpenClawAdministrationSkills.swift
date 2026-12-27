import CryptoKit
import Foundation

extension OpenClawAdministration {
    struct SkillInventory: Equatable {
        let names: [String]
        let selected: Set<String>
        let workspace: String
    }

    private func deployedSkills(_ agent: String) async throws -> (root: String, skills: [Object]) {
        let result = try await request("skills.status", ["agentId": .string(agent)])
        guard result["agentId"] == .string(agent), let root = result["workspaceDir"]?.string,
              !root.isEmpty, root.utf8.count <= 4_096 else { throw WorkspaceClientError.invalidResponse }
        let rows = try OpenClawWorkspace.rows(result["skills"])
        guard rows.count <= 2_048 else { throw WorkspaceClientError.capacityExceeded }
        return (root, rows)
    }

    func skills(settings: Settings) async throws -> SkillInventory {
        guard try await agentID() == settings.agent else { throw WorkspaceClientError.ownerChanged }
        let inventory = try await deployedSkills(settings.agent)
        var names = Set<String>()
        for skill in inventory.skills {
            guard let name = skill["name"]?.string, Self.validName(name, max: 128) else { continue }
            names.insert(name)
        }
        // Keep offline and temporarily undiscoverable entries from the authored
        // list when a user modifies one switch. [] means allow no skills.
        let selected = (settings.allowedSkills ?? settings.inheritedSkills).map(Set.init) ?? names
        return SkillInventory(names: names.sorted(), selected: selected, workspace: inventory.root)
    }

    /// skills.update affects every agent. Patch only this agent's explicit
    /// allowlist and leave the workspace defaults and global policy untouched.
    func setSkills(_ selection: Set<String>?, settings: Settings, inventory: SkillInventory) async throws {
        try begin(.skillsEdit)
        defer { end() }
        let current = try await skills(settings: settings)
        guard current == inventory else { throw WorkspaceClientError.conflict }
        if let selection {
            guard selection.isSubset(of: current.selected.union(current.names)),
                  selection.isSuperset(of: current.selected.subtracting(current.names)) else {
                throw WorkspaceClientError.invalidRequest
            }
        }
        let filter = selection.map { JSON.array($0.sorted().map(JSON.string)) } ?? .null
        let delta: Object = ["agents": .object(["entries": .object([
            settings.agent: .object(["skills": filter])])])]
        let after = try await patch(delta, settings: settings, replacing: ["agents.entries." + settings.agent + ".skills"])
        guard after.allowedSkills == selection?.sorted() else { throw WorkspaceClientError.outcomeUnknown }
    }

    nonisolated static let maximumArchiveBytes = 3 * 1_024 * 1_024

    func installArchive(_ data: Data, slug: String) async throws {
        try begin(.skillsImport)
        defer { end() }
        guard data.count <= Self.maximumArchiveBytes, data.starts(with: [0x50, 0x4b, 3, 4]),
              Self.validName(slug, max: 64), slug == slug.lowercased(), !slug.contains("."),
              !slug.contains("_"), !slug.hasSuffix("-") else { throw WorkspaceClientError.invalidRequest }
        let before = try await settings()
        guard before.acceptsArchives else { throw WorkspaceClientError.unavailable(.unsupportedOperation) }
        let deployed = try await deployedSkills(before.agent)
        guard !deployed.skills.contains(where: { $0["name"] == .string(slug) }) else {
            throw WorkspaceClientError.conflict
        }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let staging = try await request("skills.upload.begin", [
            "kind": .string("skill-archive"), "slug": .string(slug), "force": .boolean(false),
            "sizeBytes": .integer(data.count), "sha256": .string(digest),
            "idempotencyKey": .string(UUID().uuidString)
        ], mutation: true)
        guard let upload = staging["uploadId"]?.string, Self.validName(upload, max: 256),
              staging["receivedBytes"] == .integer(0) else { throw WorkspaceClientError.invalidResponse }
        // Bound each frame well below both the Gateway and Bighelp send limits.
        let bytes = 96 * 1_024
        for offset in stride(from: 0, to: data.count, by: bytes) {
            let end = min(offset + bytes, data.count)
            let chunk = try await request("skills.upload.chunk", [
                "uploadId": .string(upload), "offset": .integer(offset),
                "dataBase64": .string(data[offset..<end].base64EncodedString())
            ], mutation: true)
            guard chunk["uploadId"] == .string(upload), chunk["receivedBytes"] == .integer(end)
            else { throw WorkspaceClientError.invalidResponse }
        }
        let commit = try await request("skills.upload.commit", [
            "uploadId": .string(upload), "sha256": .string(digest)
        ], mutation: true)
        guard commit["uploadId"] == .string(upload), commit["receivedBytes"] == .integer(data.count),
              commit["sha256"] == .string(digest) else { throw WorkspaceClientError.invalidResponse }
        guard try await settings() == before,
              try await deployedSkills(before.agent).root == deployed.root else { throw WorkspaceClientError.conflict }
        let receipt = try await request("skills.install", [
            "source": .string("upload"), "uploadId": .string(upload), "slug": .string(slug),
            "sha256": .string(digest), "force": .boolean(false), "agentId": .string(before.agent)
        ], mutation: true)
        let folder = (deployed.root as NSString).appendingPathComponent("skills/" + slug)
        guard receipt["ok"] == .boolean(true), receipt["slug"] == .string(slug), receipt["sha256"] == .string(digest),
              receipt["targetDir"]?.string?.utf8.elementsEqual(folder.utf8) == true,
              let after = try? await deployedSkills(before.agent), after.root == deployed.root,
              after.skills.contains(where: { $0["baseDir"]?.string?.utf8.elementsEqual(folder.utf8) == true })
        else { throw WorkspaceClientError.outcomeUnknown }
    }
}

// The Gateway's personal library is distinct from a bot's workspace.
// Only edit the current operator's private, single-document entries.
extension OpenClawAdministration {
    struct LibrarySkill: Identifiable, Equatable {
        let id: String
        let slug: String
        let revision: String
        let owner: String
    }

    var supportsLibrary: Bool {
        capabilities.contains(.skillsEdit) && gateway.methods.isSuperset(of: [
            "skills.library.list", "skills.library.read", "skills.library.save", "skills.library.mutate"
        ])
    }

    func library() async throws -> [LibrarySkill] {
        guard supportsLibrary else { throw WorkspaceClientError.unavailable(.unsupportedOperation) }
        let result = try await request("skills.library.list", ["scope": .string("mine")])
        let rows = try OpenClawWorkspace.rows(result["entries"])
        guard rows.count <= 1_024, let owner = result["profileId"]?.string, !owner.isEmpty else {
            throw WorkspaceClientError.invalidResponse
        }
        return rows.compactMap { row in
            guard row["ownerProfileId"] == .string(owner), row["shared"] == .boolean(false),
                  row["removed"] == .boolean(false), row["canEdit"] == .boolean(true),
                  let id = row["skillId"]?.string, Self.validName(id, max: 128),
                  let slug = row["slug"]?.string, Self.validName(slug, max: 128),
                  let revision = row["revision"]?.string, revision.utf8.count == 64 else { return nil }
            return LibrarySkill(id: id, slug: slug, revision: revision, owner: owner)
        }
    }

    func readLibrarySkill(_ skill: LibrarySkill) async throws -> String {
        guard supportsLibrary else { throw WorkspaceClientError.unavailable(.unsupportedOperation) }
        let result = try await request("skills.library.read", ["skillId": .string(skill.id), "revision": .string(skill.revision)])
        guard let entry = result["entry"]?.object, entry["skillId"] == .string(skill.id),
              entry["revision"] == .string(skill.revision), entry["ownerProfileId"] == .string(skill.owner),
              entry["shared"] == .boolean(false), entry["canEdit"] == .boolean(true),
              result["files"] == .array([]), let content = result["content"]?.string, content.utf8.count <= 100_000
        else { throw WorkspaceClientError.unavailable(.unsupportedOperation) }
        return content
    }

    func saveLibrarySkill(_ skill: LibrarySkill?, slug: String, content: String) async throws {
        try begin(.skillsEdit)
        defer { end() }
        guard supportsLibrary, Self.validName(slug, max: 64), !content.isEmpty, content.utf8.count <= 100_000,
              content.hasPrefix("---"), !content.contains("\0") else { throw WorkspaceClientError.invalidRequest }
        let list = try await library()
        if let skill {
            guard list.contains(skill), skill.slug == slug else { throw WorkspaceClientError.conflict }
            _ = try await readLibrarySkill(skill)
        } else if list.contains(where: { $0.slug == slug }) { throw WorkspaceClientError.conflict }
        var params: Object = ["slug": .string(slug), "content": .string(content),
                              "expectedRevision": skill.map { .string($0.revision) } ?? .null]
        if let skill { params["skillId"] = .string(skill.id) }
        let receipt = try await request("skills.library.save", params, mutation: true)
        guard receipt["state"] == .string("published"), receipt["target"] == .string("personal"),
              let row = receipt["entry"]?.object, let id = row["skillId"]?.string, skill == nil || skill?.id == id,
              let after = try? await library().first(where: { $0.id == id && $0.slug == slug }),
              row["revision"] == .string(after.revision), let readback = try? await readLibrarySkill(after),
              readback.utf8.elementsEqual(content.utf8) else { throw WorkspaceClientError.outcomeUnknown }
    }

    func removeLibrarySkill(_ skill: LibrarySkill) async throws {
        try begin(.skillsEdit)
        defer { end() }
        guard supportsLibrary, try await library().contains(skill) else { throw WorkspaceClientError.conflict }
        _ = try await readLibrarySkill(skill)
        let receipt = try await request("skills.library.mutate", [
            "action": .string("remove"), "skillId": .string(skill.id), "expectedRevision": .string(skill.revision)
        ], mutation: true)
        guard receipt["state"] == .string("removed"), receipt["target"] == .string("personal"),
              receipt["entry"]?.object?["skillId"] == .string(skill.id),
              let list = try? await library(), !list.contains(where: { $0.id == skill.id }) else {
            throw WorkspaceClientError.outcomeUnknown
        }
    }
}
