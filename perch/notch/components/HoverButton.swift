//
//  HoverButton.swift
//  notch
//
//  Created by Kraigo on 04.09.2024.
//

import SwiftUI

struct HoverButton: View {
    var icon: String
    var iconColor: Color = .primary
    var scale: Image.Scale = .medium
    /// Replaces the frame and icon size that `scale` picks.
    var sizeOverride: Size? = nil
    var action: () -> Void
    var contentTransition: ContentTransition = .symbolEffect;
    
    struct Size {
        let frame: CGFloat
        let iconPointSize: CGFloat
    }

    @State private var isHovering = false

    private var iconFont: Font {
        if let sizeOverride { return .system(size: sizeOverride.iconPointSize) }
        return scale == .large ? .largeTitle : .body
    }

    var body: some View {
        let size = sizeOverride?.frame ?? CGFloat(scale == .large ? 40 : 30)
        
        Button(action: action) {
            Rectangle()
                .fill(.clear)
                .contentShape(Rectangle())
                .frame(width: size, height: size)
                .overlay {
                    Capsule()
                        .fill(isHovering ? Color.gray.opacity(0.2) : .clear)
                        .frame(width: size, height: size)
                        .overlay {
                            Image(systemName: icon)
                                .foregroundColor(iconColor)
                                .contentTransition(contentTransition)
                                .font(iconFont)
                        }
                }
        }
        .buttonStyle(PlainButtonStyle())
        .onHover { hovering in
            withAnimation(.smooth(duration: 0.3)) {
                isHovering = hovering
            }
        }
    }
}
