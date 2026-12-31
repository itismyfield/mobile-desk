import Foundation

enum AppStrings {
    static func resolvedLanguage(defaults: UserDefaults = .standard, bundle: Bundle = .main) -> String {
        if let code = defaults.string(forKey: "language"),
           !code.isEmpty, code != "auto" {
            return code
        }
        guard bundle.path(forResource: "en", ofType: "lproj") != nil else {
            return "ko"
        }
        let preferred = bundle.preferredLocalizations.first ?? Locale.preferredLanguages.first ?? "en"
        return preferred.lowercased().hasPrefix("ko") ? "ko" : "en"
    }

    static func isEnglish(defaults: UserDefaults = .standard, bundle: Bundle = .main) -> Bool {
        resolvedLanguage(defaults: defaults, bundle: bundle).lowercased().hasPrefix("en")
    }

    static func text(
        _ key: StaticString,
        defaultValue: String,
        defaults: UserDefaults = .standard,
        bundle: Bundle = .main
    ) -> String {
        let keyString = String(describing: key)
        if let code = defaults.string(forKey: "language"),
           !code.isEmpty, code != "auto",
           let path = bundle.path(forResource: code, ofType: "lproj"),
           let localizedBundle = Bundle(path: path) {
            return NSLocalizedString(keyString, tableName: nil, bundle: localizedBundle, value: defaultValue, comment: "")
        }
        return NSLocalizedString(keyString, tableName: nil, bundle: bundle, value: defaultValue, comment: "")
    }

    static func format(
        _ key: StaticString,
        defaultValue: String,
        defaults: UserDefaults = .standard,
        bundle: Bundle = .main,
        _ arguments: any CustomStringConvertible...
    ) -> String {
        let template = text(key, defaultValue: defaultValue, defaults: defaults, bundle: bundle)
        return interpolate(template: template, values: arguments.map(\.description))
    }

    private static func interpolate(template: String, values: [String]) -> String {
        var result = ""
        var index = template.startIndex
        var nextSequential = 0
        while index < template.endIndex {
            let ch = template[index]
            guard ch == "%" else {
                result.append(ch)
                index = template.index(after: index)
                continue
            }
            let afterPercent = template.index(after: index)
            guard afterPercent < template.endIndex else {
                result.append("%")
                break
            }
            if template[afterPercent] == "%" {
                result.append("%")
                index = template.index(after: afterPercent)
                continue
            }
            var cursor = afterPercent
            var positionalIndex: Int?
            var digits = ""
            while cursor < template.endIndex, template[cursor].isNumber {
                digits.append(template[cursor])
                cursor = template.index(after: cursor)
            }
            if !digits.isEmpty, cursor < template.endIndex, template[cursor] == "$" {
                positionalIndex = (Int(digits) ?? 1) - 1
                cursor = template.index(after: cursor)
            } else {
                cursor = afterPercent
            }
            let specEnd: String.Index?
            if template[cursor...].hasPrefix("lld") {
                specEnd = template.index(cursor, offsetBy: 3)
            } else if template[cursor...].hasPrefix("ld") {
                specEnd = template.index(cursor, offsetBy: 2)
            } else if cursor < template.endIndex, template[cursor] == "@" || template[cursor] == "d" {
                specEnd = template.index(after: cursor)
            } else {
                specEnd = nil
            }
            if let specEnd {
                let argIdx = positionalIndex ?? {
                    let current = nextSequential
                    nextSequential += 1
                    return current
                }()
                if values.indices.contains(argIdx) {
                    result.append(values[argIdx])
                }
                index = specEnd
            } else {
                result.append("%")
                index = afterPercent
            }
        }
        return result
    }
}
