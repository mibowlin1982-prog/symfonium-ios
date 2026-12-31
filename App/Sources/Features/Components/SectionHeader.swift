import SwiftUI

/// Large bold section header with an optional trailing chevron matching Symfonium's Home layout.
public struct SectionHeader: View {
    public let title: String
    public var showChevron: Bool
    public var action: (() -> Void)?

    public init(
        title: String,
        showChevron: Bool = true,
        action: (() -> Void)? = nil
    ) {
        self.title = title
        self.showChevron = showChevron
        self.action = action
    }

    public var body: some View {
        Group {
            if let action {
                Button(action: action) {
                    headerContent
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(.isHeader)
            } else {
                headerContent
                    .accessibilityAddTraits(.isHeader)
            }
        }
        .padding(.horizontal, 16)
    }

    private var headerContent: some View {
        HStack(alignment: .center, spacing: 8) {
            Text(title)
                .font(.title2.weight(.bold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)

            Spacer(minLength: 8)

            if showChevron && action != nil {
                Image(systemName: "chevron.right")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
    }
}
