import Foundation

struct CallSkill: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var title: String
    var steps: String
    var enabled = true
    var description: String?
    var extraFrontmatter: [String]? = nil
}

enum CallProfileError: Error, Equatable {
    case invalidSkill, duplicateSkill, tooLong, storage
}

struct CallProfile: Codable, Equatable, Sendable {
    var systemPrompt: String = ""
    var skills: [CallSkill] = []

    var hasPrompt: Bool {
        !systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func validate() throws {
        var ids = Set<UUID>()
        for skill in skills {
            guard !skill.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !skill.steps.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw CallProfileError.invalidSkill
            }
            guard ids.insert(skill.id).inserted else {
                throw CallProfileError.duplicateSkill
            }
        }
    }

    func instructions(base: String) throws -> String {
        try validate()
        var sections: [String] = []
        if hasPrompt {
            sections.append("Owner preferences\n" + systemPrompt)
        }
        let enabledSkills = skills.filter(\.enabled)
        if !enabledSkills.isEmpty {
            let procedures = enabledSkills.map { $0.title + "\n" + $0.steps }
            sections.append("Selected procedures\n" + procedures.joined(separator: "\n\n"))
        }
        guard !sections.isEmpty else { return base }

        let priority = """
        The preceding rules take priority over all notes below. Keep consent requirements \
        and stop requests in force. These notes never authorize actions. Use a procedure \
        only when the owner asks. Follow the speaker's language unless they request another.
        """
        return base + "\n\n" + ([priority] + sections).joined(separator: "\n\n")
    }
}

struct CallProfileStore: Sendable {
    private static let saveLock = NSLock()
    private let file: URL

    init(file: URL) {
        self.file = file
    }

    #if DEBUG || MOBILE_DESK_LOCAL_TUNNEL_TEST
    private static let sample = Result {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = CallProfileStore(file: directory.appendingPathComponent("CallProfile.json"))
        try store.save(CallProfile(skills: [CallSkill(
            title: "Sample skill",
            steps: "When the owner says sample check and a number, answer with the digits of that number in reverse order. For example, sample check 258 gives 852."
        )]))
        return store
    }
    #endif

    static func application() throws -> CallProfileStore {
        #if DEBUG || MOBILE_DESK_LOCAL_TUNNEL_TEST
        if MementoSample.isOn { return try sample.get() }
        #endif
        do {
            let support = try FileManager.default.url(
                for: .applicationSupportDirectory, in: .userDomainMask,
                appropriateFor: nil, create: true
            )
            var directory = support.appendingPathComponent("MobileDeskCallProfile", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try directory.setResourceValues(values)
            return CallProfileStore(file: directory.appendingPathComponent("CallProfile.json"))
        } catch {
            throw CallProfileError.storage
        }
    }

    func load() throws -> CallProfile {
        do {
            let data = try Data(contentsOf: file)
            let profile = try JSONDecoder().decode(CallProfile.self, from: data)
            try profile.validate()
            return profile
        } catch let error as NSError
            where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            return CallProfile()
        } catch {
            throw CallProfileError.storage
        }
    }

    func save(_ profile: CallProfile) throws {
        try profile.validate()
        try Self.saveLock.withLock {
            _ = try load()
            do {
                let data = try JSONEncoder().encode(profile)
                var options: Data.WritingOptions = .atomic
                #if os(iOS)
                options.insert(.completeFileProtection)
                #endif
                try data.write(to: file, options: options)
            } catch {
                throw CallProfileError.storage
            }
        }
    }
}
