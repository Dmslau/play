import Foundation

/// Empty and malformed cover fields must not hide another usable source.
enum PlaylistCoverSource {
    static func firstValid(_ candidates: [String?]) -> String? {
        candidates.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { value in
                guard let url = URL(string: value),
                      let scheme = url.scheme?.lowercased(),
                      ["http", "https"].contains(scheme) else { return false }
                return url.host?.isEmpty == false
            }
    }
}
