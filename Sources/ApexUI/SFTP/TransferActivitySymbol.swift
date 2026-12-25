import SwiftUI

/// The system spinner is removed when work ends, so no repeating animation
/// survives on the completed transfer control.
struct TransferActivitySymbol: View {
    let isActive: Bool
    let inactiveSystemName: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if isActive && !reduceMotion {
            ApexMiniSpinner(size: 11, lineWidth: 1.5, tint: ApexStyle.accent)
                .frame(width: 12, height: 12)
        } else {
            Image(systemName: isActive ? "arrow.triangle.2.circlepath" : inactiveSystemName)
                .font(.system(size: 11, weight: .medium))
                .frame(width: 12, height: 12)
        }
    }
}
