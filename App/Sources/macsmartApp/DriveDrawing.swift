// The drive, drawn with its printed label. macsmart fills the label in: blank until the first
// read, then the model and how much of its write life is gone.

import SwiftUI

struct DriveDrawing<Label: View>: View {
    @ViewBuilder var label: Label

    var body: some View {
        VStack(alignment: .leading, spacing: 14) { label }
            .foregroundStyle(Theme.print)
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, minHeight: 190, alignment: .topLeading)
            .background(Theme.paper, in: RoundedRectangle(cornerRadius: 3))
            .padding(EdgeInsets(top: 20, leading: 20, bottom: 26, trailing: 20))
            .background {
                RoundedRectangle(cornerRadius: 12).fill(Theme.metal)
                    .overlay(alignment: .topLeading) { screw }
                    .overlay(alignment: .topTrailing) { screw }
                    .overlay(alignment: .bottomLeading) { screw }
                    .overlay(alignment: .bottomTrailing) { screw }
                    .accessibilityHidden(true)
            }
            // The SATA connector.
            .overlay(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 2).fill(Theme.connector)
                    .frame(width: 124, height: 14).offset(y: 7)
                    .accessibilityHidden(true)
            }
            .padding(.bottom, 7)
    }

    private var screw: some View { Circle().fill(Theme.screw).frame(width: 9, height: 9).padding(6) }
}

/// 100 flash cells, one for each percent.
struct CellGauge: View {
    let percent: Int
    let meaning: String

    var body: some View {
        let filled = min(max(percent, 0), 100)
        Grid(horizontalSpacing: 3, verticalSpacing: 3) {
            ForEach(0..<4, id: \.self) { row in
                GridRow {
                    ForEach(0..<25, id: \.self) { column in
                        RoundedRectangle(cornerRadius: 1)
                            .fill(row * 25 + column < filled ? Theme.usedCell : Theme.freeCell)
                            .frame(height: 9)
                    }
                }
            }
        }
        .accessibilityElement()
        .accessibilityLabel(meaning)
        .accessibilityValue("\(percent) percent")
    }
}

/// Space on the label that nothing has been printed in yet.
struct BlankSpace: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 3)
            .strokeBorder(Theme.freeCell, style: StrokeStyle(lineWidth: 2, dash: [6, 5]))
            .frame(maxWidth: .infinity, minHeight: 92, maxHeight: .infinity)
            .accessibilityHidden(true)
    }
}
