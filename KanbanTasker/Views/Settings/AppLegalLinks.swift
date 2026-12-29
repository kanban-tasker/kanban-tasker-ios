import SwiftUI

/// Hosted links belong to the managed service, regardless of sign-in or plan.
struct ManagedServiceLinks {
    static let current: ManagedServiceLinks? = AppConfiguration.independent ? nil : ManagedServiceLinks()

    let privacy = URL(string: "https://kanbantasker.app/privacy")!
    let terms = URL(string: "https://kanbantasker.app/terms")!
    let license = URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!
    let feedback = URL(string: "mailto:support@kanbantasker.app?subject=Kanban%20Tasker%20feedback")!
    let updates = URL(string: "https://x.com/KanbanTasker")!
    let deletion = URL(string: "mailto:support@kanbantasker.app?subject=Account%20deletion%20help")!
    let purchase = URL(string: "mailto:support@kanbantasker.app?subject=Apple%20purchase%20account%20help")!
}

/// Optional operator pages are public build metadata. They never receive session information.
struct OperatorServiceLinks {
    static let current = OperatorServiceLinks(
        independent: AppConfiguration.independent, info: Bundle.main.infoDictionary ?? [:]
    )

    let privacy: URL?
    let terms: URL?
    let support: URL?
    var hasLinks: Bool { privacy != nil || terms != nil || support != nil }

    init(independent: Bool, info: [String: Any]) {
        func link(_ key: String) -> URL? {
            guard independent, let raw = info[key] as? String,
                  !raw.contains("$("), !raw.contains("\\"),
                  raw.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
                  var parts = URLComponents(string: raw), parts.scheme == "https",
                  let host = parts.host, !host.isEmpty, !host.contains(".."),
                  parts.port.map({ (1...65535).contains($0) }) ?? true,
                  let destination = parts.url else { return nil }
            parts.path = ""
            // Reuse the server trust boundary, including managed-domain and credential rejection.
            guard let origin = parts.url, ServerLogin.validOrigin(origin) else { return nil }
            return destination
        }
        privacy = link("PRIVACY_URL")
        terms = link("TERMS_URL")
        support = link("SUPPORT_URL")
    }
}

struct AppLegalLinks: View {
    var body: some View {
        if let links = ManagedServiceLinks.current {
            Group {
                Link("Privacy Policy", destination: links.privacy)
                Link("Terms of Use", destination: links.terms)
                Link("Apple Standard License Agreement", destination: links.license)
            }
            .frame(minHeight: 44, alignment: .leading)
        } else if OperatorServiceLinks.current.hasLinks {
            Group {
                if let url = OperatorServiceLinks.current.privacy {
                    Link("Privacy Policy", destination: url)
                }
                if let url = OperatorServiceLinks.current.terms {
                    Link("Terms of Use", destination: url)
                }
                if let url = OperatorServiceLinks.current.support {
                    Link("Contact support", destination: url)
                }
            }
            .frame(minHeight: 44, alignment: .leading)
        } else {
            Text("For support, privacy and terms of use, contact your server operator.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
}
