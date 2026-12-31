enum DictationEvent: Sendable, Equatable {
    case partial(String)
    case final(String?)
    case failure

    init?(text: String?, isFinal: Bool, failed: Bool) {
        if isFinal {
            self = .final(text)
        } else if failed {
            self = .failure
        } else if let text {
            self = .partial(text)
        } else {
            return nil
        }
    }

    var draftText: String? {
        let text: String? = switch self {
        case .partial(let value): value
        case .final(let value): value
        case .failure: nil
        }
        guard let text, !text.allSatisfy(\.isWhitespace) else { return nil }
        return text
    }
}
