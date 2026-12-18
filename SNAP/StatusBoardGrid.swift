// StatusBoardGrid.swift
// SNAP: The Status Board's tile grid, size-aware tiles, and living numbers (v1.6.0)
// Created by Sevag Bardakjian
// Copyright © 2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md
//
// LazyVGrid can't make a tile span columns or rows, so the board lays its
// tiles out with its own `Layout`, using `StatusBoardPacking` for the math.

import SwiftUI
import AppKit

// MARK: - Environment

private struct StatusTileSizeKey: EnvironmentKey {
    static let defaultValue: StatusTileSize = .small
}

private struct StatusBoardEditingKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// The size of the tile a view is drawn in, so tiles can use extra room.
    var statusTileSize: StatusTileSize {
        get { self[StatusTileSizeKey.self] }
        set { self[StatusTileSizeKey.self] = newValue }
    }

    /// True while the board is in Edit Layout.
    var statusBoardEditing: Bool {
        get { self[StatusBoardEditingKey.self] }
        set { self[StatusBoardEditingKey.self] = newValue }
    }
}

// MARK: - Grid layout

private struct TileSizeLayoutKey: LayoutValueKey {
    static let defaultValue: StatusTileSize = .small
}

extension View {
    /// The grid cell size this tile asks `StatusBoardGridLayout` for.
    func statusTileSpan(_ size: StatusTileSize) -> some View {
        layoutValue(key: TileSizeLayoutKey.self, value: size)
    }
}

/// Fixed columns, fixed row height, tiles packed in order with gaps filled.
struct StatusBoardGridLayout: Layout {
    var columns: Int
    var rowHeight: CGFloat
    var spacing: CGFloat

    private func placements(_ subviews: Subviews) -> [TilePlacement] {
        StatusBoardPacking.pack(subviews.map { $0[TileSizeLayoutKey.self] }, columns: columns)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions().width
        let rows = StatusBoardPacking.rowCount(placements(subviews))
        let height = rows == 0 ? 0 : CGFloat(rows) * rowHeight + CGFloat(rows - 1) * spacing
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let frames = StatusBoardPacking.frames(placements(subviews), columns: columns,
                                               width: bounds.width, rowHeight: rowHeight,
                                               spacing: spacing)
        for (sub, frame) in zip(subviews, frames) {
            sub.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                      anchor: .topLeading,
                      proposal: ProposedViewSize(width: frame.width, height: frame.height))
        }
    }
}

// MARK: - Living numbers

/// A number that rolls to its new value and glows faintly when it changes.
/// With Reduce Motion on, it just changes.
private struct LivingNumber<V: Equatable>: ViewModifier {
    let value: V
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    func body(content: Content) -> some View {
        content
            .contentTransition(reduceMotion ? .identity : .numericText())
            .animation(reduceMotion ? nil : .smooth(duration: 0.35), value: value)
            .brightness(pulse ? 0.08 : 0)
            .onChange(of: value) {
                guard !reduceMotion else { return }
                withAnimation(.easeOut(duration: 0.15)) { pulse = true }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    withAnimation(.easeOut(duration: 0.7)) { pulse = false }
                }
            }
    }
}

extension View {
    /// Animates a displayed number to its new value (see `LivingNumber`).
    func livingNumber<V: Equatable>(_ value: V) -> some View {
        modifier(LivingNumber(value: value))
    }
}

// MARK: - Window reader

/// Reports the window a view is in, so the board takes keys only from its
/// own window.
struct BoardWindowReader: NSViewRepresentable {
    let onWindow: (NSWindow?) -> Void

    func makeNSView(context: Context) -> ReaderView {
        let v = ReaderView()
        v.onWindow = onWindow
        return v
    }

    func updateNSView(_ nsView: ReaderView, context: Context) {}

    final class ReaderView: NSView {
        var onWindow: ((NSWindow?) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindow?(window)
        }
    }
}
