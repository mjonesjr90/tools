import RDInput
import SwiftUI

/// One key cap. Drawing only; `RemoteKeyboardView` handles touches for the whole keyboard.
struct KeyCapView: View {
    enum State { case normal, pressed, latched, locked }

    let key: KeySpec
    let state: State

    var body: some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(fill)
            .shadow(color: .black.opacity(state == .normal ? 0.25 : 0), radius: 0, y: 1)
            .overlay {
                VStack(spacing: 0) {
                    if let shifted = key.shiftedLabel {
                        Text(shifted).font(.system(size: fontSize * 0.7))
                    }
                    Text(key.label)
                        .font(.system(size: key.shiftedLabel == nil ? fontSize : fontSize * 0.8,
                                      weight: key.isModifier ? .medium : .regular))
                }
                .minimumScaleFactor(0.5)
                .lineLimit(1)
                .padding(.horizontal, 2)
                .foregroundStyle(state == .locked || state == .latched ? Color.white : Color.primary)
            }
            .overlay(alignment: .bottomTrailing) {
                if state == .locked {
                    Circle().fill(.white).frame(width: 4, height: 4).padding(4)
                }
            }
    }

    private var fill: AnyShapeStyle {
        switch state {
        case .normal: AnyShapeStyle(key.isModifier ? Color(uiColor: .systemGray3) : Color(uiColor: .systemBackground).opacity(0.9))
        case .pressed: AnyShapeStyle(Color(uiColor: .systemGray2))
        case .latched, .locked: AnyShapeStyle(Color.accentColor)
        }
    }

    private var fontSize: CGFloat {
        key.label.count > 2 ? 12 : 18
    }
}
