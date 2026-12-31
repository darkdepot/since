import Foundation

/// The owner's profile for agents: read only. The owner edits it in Settings › Profile.
extension MeetMCPServer {
    static let profileTools: [[String: Any]] = [
        tool("get_profile", "Read the owner's profile (Settings › Profile): name (how the owner wants Since and agents to call them; absent until Since has opened once) and emails (the owner's calendar addresses, sorted). Use it to tell the owner apart in transcripts, participants and promises. hasPhoto says whether a photo is set. Agents never change the profile. Works even when Since is closed.", [:], required: [])
    ]

    /// nil: not a profile tool.
    func callProfile(_ name: String, _ args: [String: Any]) throws -> [String: Any]? {
        guard name == "get_profile" else { return nil }
        guard args.isEmpty else { throw MeetReadError.invalid("get_profile takes no arguments.") }
        return Self.profileJSON(try database().ownerProfile())
    }

    static func profileJSON(_ profile: OwnerProfile) -> [String: Any] {
        var result: [String: Any] = ["emails": profile.emails, "hasPhoto": profile.photo != nil]
        let name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { result["name"] = name }
        return result
    }
}
