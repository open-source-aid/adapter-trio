import SwiftUI

/// A paragraph the user is meant to stop and read: the exposure warning after
/// a link import, the uncertain-delivery notice on the settings screen.
struct WarningCallout: View {
    let title: String?
    let message: String

    init(title: String? = nil, message: String) {
        self.title = title
        self.message = message
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let title {
                Label(title, systemImage: "exclamationmark.triangle")
                    .font(.subheadline.weight(.bold))
            }
            Text(message)
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 8)
    }
}

struct DetailRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack {
            Text(label)
            Spacer()
            Text(value)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
    }
}

/// The wide button at the foot of an onboarding screen, as the other kits
/// have it.
struct ActionButtonLabel: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.headline)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
    }
}
