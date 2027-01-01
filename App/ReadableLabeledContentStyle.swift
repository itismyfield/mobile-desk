import SwiftUI

struct ReadableLabeledContentStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        LabeledContent {
            configuration.content.foregroundStyle(.secondaryText)
        } label: {
            configuration.label
        }
        .labeledContentStyle(.automatic)
    }
}
