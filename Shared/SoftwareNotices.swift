import SwiftUI

enum SoftwareNotice: String, CaseIterable, Identifiable {
    case project = "LICENSE.txt"
    case dependencies = "THIRD_PARTY_LICENSES.txt"
    case sources = "THIRD_PARTY_NOTICES.md"

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .project: "Project license"
        case .dependencies: "Third-party licenses"
        case .sources: "Dependency notices"
        }
    }

    func contents(in bundle: Bundle = .main) -> String? {
        guard let url = bundle.url(forResource: rawValue, withExtension: nil) else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }
}

struct SoftwareNoticesButton: View {
    @State private var isPresented = false

    var body: some View {
        Button("Software licenses") { isPresented = true }
            .accessibilityIdentifier("software-licenses")
            .sheet(isPresented: $isPresented) {
                NavigationStack {
                    List(SoftwareNotice.allCases) { notice in
                        NavigationLink {
                            SoftwareNoticeReader(notice: notice)
                        } label: {
                            Text(notice.title)
                        }
                    }
                    .navigationTitle("Software licenses")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { isPresented = false }
                        }
                    }
                }
                #if os(macOS)
                .frame(minWidth: 460, idealWidth: 560, minHeight: 360, idealHeight: 520)
                #endif
            }
    }
}

private struct SoftwareNoticeReader: View {
    let notice: SoftwareNotice

    var body: some View {
        ScrollView {
            if let text = notice.contents() {
                // Render the bundled text literally, including URLs, without making network requests.
                Text(verbatim: text)
                    .font(.footnote)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    #if !os(watchOS)
                    .textSelection(.enabled)
                    #endif
                    .padding()
            } else {
                Text("The license file is missing from this copy of the app.")
                    .padding()
            }
        }
        .navigationTitle(notice.title)
    }
}
