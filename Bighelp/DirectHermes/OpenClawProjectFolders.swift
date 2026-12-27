import Foundation

extension OpenClawProjectState {
    typealias Object = [String: BighelpJSONValue]

    /// A Gateway project owns exactly one checkout. Bighelp can group other
    /// registrations on this device, but never create filesystem aliases,
    /// transfer ownership, or turn a typed path into a Git authority.
    func linked(_ agent: String, id: String, root: String, registry: [Object]) -> [String: String] {
        let values = metadata(agent, id, root)
        var allowed: [String: String] = [:]
        for row in registry {
            guard let folder = row["repoRoot"]?.string, folder != root, let other = row["id"]?.string,
                  other != id, values["folder." + folder] == other,
                  metadata(agent, other, folder)["archived"] == nil else { continue }
            allowed[folder] = other
        }
        return allowed
    }

    func changeFolder(_ method: String, _ params: Object, agent: String, id: String, root: String,
                      registry: [Object]) throws {
        guard let folder = params["path"]?.string, folder != root,
              folder.hasPrefix("/"), folder.utf8.count <= 4_096, !folder.contains("\\"),
              !folder.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !folder.dropFirst().split(separator: "/", omittingEmptySubsequences: false).contains(where: {
                  $0.isEmpty || $0 == "." || $0 == ".."
              }) else { throw WorkspaceClientError.invalidRequest }
        let current = linked(agent, id: id, root: root, registry: registry)
        var values = metadata(agent, id, root)
        guard values["archived"] == nil else { throw WorkspaceClientError.conflict }
        let common: Set<String> = ["profile", "id", "path"]
        if method == "projects.add_folder" {
            let matches = registry.filter { $0["repoRoot"]?.string?.utf8.elementsEqual(folder.utf8) == true }
            guard Set(params.keys).isSubset(of: common.union(["is_primary", "label"])),
                  let primary = params["is_primary"]?.boolean, current[folder] == nil, current.count < 99,
                  matches.count == 1, let other = matches.first?["id"]?.string, other != id,
                  metadata(agent, other, folder)["archived"] == nil else { throw WorkspaceClientError.conflict }
            if let label = params["label"], label != .null {
                guard let text = label.string, (1...200).contains(text.utf8.count),
                      !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                    throw WorkspaceClientError.invalidRequest
                }
            }
            values["folder." + folder] = other
            values["label." + folder] = params["label"]?.string
            if primary { values["primary"] = folder }
        } else {
            guard Set(params.keys).isSubset(of: common), current[folder] != nil else {
                throw WorkspaceClientError.conflict
            }
            switch method {
            case "projects.remove_folder":
                values["folder." + folder] = nil
                values["label." + folder] = nil
                if values["primary"] == folder { values["primary"] = nil }
            case "projects.set_primary": values["primary"] = folder
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        defaults.set(values, forKey: key(agent, id, root))
    }
}
