//
//  PaperToolPalette.swift
//  Kurn
//
//  Compact floating Liquid Glass drawing palette for the paper recording
//  screen: pen, highlighter, eraser, lasso, curated opaque ink colors, and
//  undo/redo. Tapping the selected pen, highlighter or eraser again opens its
//  size or erase-mode options. Avoids `PKToolPicker` layout conflicts with the portrait coach
//  bar and landscape sidebar while keeping tools one tap away.
//

import PencilKit
import SwiftUI
import UIKit

enum PaperToolKind: String, CaseIterable, Identifiable {
    case pen
    case highlighter
    case eraser
    case lasso

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .pen: return "pencil.tip"
        case .highlighter: return "highlighter"
        case .eraser: return "eraser"
        case .lasso: return "lasso"
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .pen: return NSLocalizedString("paper.tool.pen", comment: "Pen tool")
        case .highlighter: return NSLocalizedString("paper.tool.highlighter", comment: "Highlighter tool")
        case .eraser: return NSLocalizedString("paper.tool.eraser", comment: "Eraser tool")
        case .lasso: return NSLocalizedString("paper.tool.lasso", comment: "Lasso selection tool")
        }
    }

    var accessibilityIdentifier: String { "paper.tool.\(rawValue)" }

    var supportsColor: Bool {
        self == .pen || self == .highlighter
    }
}

struct PaperInkColor: Identifiable, Equatable {
    let id: String
    let localizationKey: String
    let penColor: UIColor
    let highlighterColor: UIColor

    /// The swatch shows the ink the selected tool actually lays down.
    func displayColor(for tool: PaperToolKind, appearance: PaperAppearance = .light) -> Color {
        Color(uiColor: appearance.displayInk(tool == .highlighter ? highlighterColor : penColor))
    }
    var accessibilityLabel: String { NSLocalizedString(localizationKey, comment: "Ink color") }

    static let palette: [PaperInkColor] = [
        PaperInkColor(
            id: "charcoal",
            localizationKey: "paper.color.charcoal",
            penColor: UIColor(red: 0.11, green: 0.14, blue: 0.13, alpha: 1),
            highlighterColor: UIColor(red: 0.96, green: 0.80, blue: 0.26, alpha: 0.7)
        ),
        PaperInkColor(
            id: "blue",
            localizationKey: "paper.color.blue",
            penColor: UIColor(red: 0.11, green: 0.37, blue: 0.62, alpha: 1),
            highlighterColor: UIColor(red: 0.41, green: 0.72, blue: 0.96, alpha: 0.7)
        ),
        PaperInkColor(
            id: "crimson",
            localizationKey: "paper.color.crimson",
            penColor: UIColor(red: 0.75, green: 0.22, blue: 0.17, alpha: 1),
            highlighterColor: UIColor(red: 0.95, green: 0.55, blue: 0.51, alpha: 0.7)
        ),
        PaperInkColor(
            id: "forest",
            localizationKey: "paper.color.forest",
            penColor: UIColor(red: 0.17, green: 0.43, blue: 0.31, alpha: 1),
            highlighterColor: UIColor(red: 0.42, green: 0.83, blue: 0.56, alpha: 0.7)
        )
    ]

    static func resolve(_ id: String) -> PaperInkColor {
        palette.first { $0.id == id } ?? palette[0]
    }
}

/// Stroke thickness offered for the pen and the highlighter.
enum PaperStrokeSize: String, CaseIterable, Identifiable {
    case fine
    case medium
    case bold

    var id: String { rawValue }

    var penWidth: CGFloat {
        switch self {
        case .fine: return 1.8
        case .medium: return 3.0
        case .bold: return 5.5
        }
    }

    var highlighterWidth: CGFloat {
        switch self {
        case .fine: return 10
        case .medium: return 18
        case .bold: return 28
        }
    }

    /// Diameter of the dot that previews this size in the options popover.
    var previewDiameter: CGFloat {
        switch self {
        case .fine: return 5
        case .medium: return 9
        case .bold: return 14
        }
    }

    var accessibilityLabel: String {
        NSLocalizedString("paper.size.\(rawValue)", comment: "Stroke size")
    }
}

/// Whole-stroke erasing (tap a stroke to remove it) or partial erasing
/// (rub out only the ink under the eraser).
enum PaperEraserMode: String, CaseIterable, Identifiable {
    case stroke
    case partial

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .stroke: return "scribble"
        case .partial: return "eraser.line.dashed"
        }
    }

    var label: String {
        NSLocalizedString("paper.eraser.\(rawValue)", comment: "Eraser mode")
    }
}

struct PaperToolState: Equatable {
    var kind: PaperToolKind = .pen {
        didSet { if kind != oldValue { previousKind = oldValue } }
    }
    /// The tool used before the current one, always different from `kind`.
    private(set) var previousKind: PaperToolKind = .eraser
    var colorID: String = PaperInkColor.palette[0].id
    var penSize: PaperStrokeSize = .medium
    var highlighterSize: PaperStrokeSize = .medium
    var eraserMode: PaperEraserMode = .stroke

    var selectedColor: PaperInkColor { PaperInkColor.resolve(colorID) }

    /// Apple Pencil double tap, following the action chosen in iPadOS Settings. The palette is
    /// always on screen here, so the "show palette" actions switch to the eraser too.
    mutating func applyPencilDoubleTap(_ preferredAction: PencilPreferredAction) {
        switch preferredAction {
        case .ignore, .runSystemShortcut: break
        case .switchPrevious: kind = previousKind
        default: kind = kind == .eraser ? previousKind : .eraser
        }
    }

    func makePKTool() -> PKTool {
        switch kind {
        case .pen:
            return PKInkingTool(.pen, color: selectedColor.penColor, width: penSize.penWidth)
        case .highlighter:
            return PKInkingTool(.marker, color: selectedColor.highlighterColor, width: highlighterSize.highlighterWidth)
        case .eraser:
            return eraserMode == .stroke ? PKEraserTool(.vector) : PKEraserTool(.bitmap, width: 16)
        case .lasso:
            return PKLassoTool()
        }
    }
}

struct PaperToolPalette: View {
    @Binding var selection: PaperToolState
    let canUndo: Bool
    let canRedo: Bool
    let onUndo: () -> Void
    let onRedo: () -> Void
    /// Narrow screens (iPhone portrait): colours behind one swatch and redo, lasso and
    /// stroke width behind ⋯, so nothing scrolls off the edge.
    var compact = false
    /// The swatches show the ink as it will appear on this paper.
    var appearance: PaperAppearance = .light

    /// Tool whose options popover is open; tapping the already selected pen,
    /// highlighter or eraser opens it, as in other note apps.
    @State private var optionsTool: PaperToolKind?

    var body: some View {
        Group {
            if compact { compactRow } else { fullRow }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .glassEffect(.regular.interactive(), in: .capsule)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("paper.tool.palette")
    }

    private var compactRow: some View {
        HStack(spacing: 4) {
            ForEach([PaperToolKind.pen, .highlighter, .eraser]) { tool in
                toolButton(tool)
            }
            paletteDivider
            colorMenu
            undoRedoButton(
                systemImage: "arrow.uturn.backward",
                label: NSLocalizedString("paper.tool.undo", comment: "Undo"),
                identifier: "paper.tool.undo",
                disabled: !canUndo,
                action: onUndo
            )
            moreMenu
        }
    }

    private var colorMenu: some View {
        Menu {
            Picker(NSLocalizedString("paper.tool.color", comment: "Ink colour"), selection: $selection.colorID) {
                ForEach(PaperInkColor.palette) { ink in
                    Text(ink.accessibilityLabel).tag(ink.id)
                }
            }
        } label: {
            Circle()
                .fill(selection.selectedColor.displayColor(for: selection.kind, appearance: appearance))
                .frame(width: 18, height: 18)
                .frame(width: 34, height: 34)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!selection.kind.supportsColor)
        .opacity(selection.kind.supportsColor ? 1 : 0.35)
        .accessibilityLabel(NSLocalizedString("paper.tool.color", comment: "Ink colour"))
        .accessibilityValue(selection.selectedColor.accessibilityLabel)
        .accessibilityIdentifier("paper.color.menu")
    }

    private var moreMenu: some View {
        Menu {
            Button(action: onRedo) {
                Label(NSLocalizedString("paper.tool.redo", comment: "Redo"), systemImage: "arrow.uturn.forward")
            }
            .disabled(!canRedo)
            Button {
                selection.kind = .lasso
            } label: {
                Label(PaperToolKind.lasso.accessibilityLabel, systemImage: PaperToolKind.lasso.systemImage)
            }
            switch selection.kind {
            case .pen:
                strokeSizePicker($selection.penSize)
            case .highlighter:
                strokeSizePicker($selection.highlighterSize)
            case .eraser:
                Picker(NSLocalizedString("paper.tool.eraser", comment: "Eraser tool"), selection: $selection.eraserMode) {
                    ForEach(PaperEraserMode.allCases) { Label($0.label, systemImage: $0.systemImage).tag($0) }
                }
            case .lasso:
                EmptyView()
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(selection.kind == .lasso ? Theme.accent : Theme.textPrimary)
                .accessibilityHidden(true)
                .frame(width: 34, height: 34)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(NSLocalizedString("paper.tool.more", comment: "More drawing tools"))
        .accessibilityIdentifier("paper.tool.more")
    }

    private func strokeSizePicker(_ size: Binding<PaperStrokeSize>) -> some View {
        Picker(NSLocalizedString("paper.tool.size", comment: "Stroke width"), selection: size) {
            ForEach(PaperStrokeSize.allCases) { Text($0.accessibilityLabel).tag($0) }
        }
    }

    private var fullRow: some View {
        HStack(spacing: 4) {
            ForEach(PaperToolKind.allCases) { tool in
                toolButton(tool)
            }

            paletteDivider

            HStack(spacing: 6) {
                ForEach(PaperInkColor.palette) { ink in
                    colorButton(ink)
                }
            }
            .padding(.horizontal, 4)
            .opacity(selection.kind.supportsColor ? 1 : 0.35)
            .allowsHitTesting(selection.kind.supportsColor)

            paletteDivider

            undoRedoButton(
                systemImage: "arrow.uturn.backward",
                label: NSLocalizedString("paper.tool.undo", comment: "Undo"),
                identifier: "paper.tool.undo",
                disabled: !canUndo,
                action: onUndo
            )
            undoRedoButton(
                systemImage: "arrow.uturn.forward",
                label: NSLocalizedString("paper.tool.redo", comment: "Redo"),
                identifier: "paper.tool.redo",
                disabled: !canRedo,
                action: onRedo
            )
        }
    }

    private func toolButton(_ tool: PaperToolKind) -> some View {
        let isSelected = selection.kind == tool
        return Button {
            if isSelected, tool != .lasso {
                optionsTool = tool
            } else {
                selection.kind = tool
            }
        } label: {
            Image(systemName: tool.systemImage)
                .font(.system(size: 16, weight: isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? Theme.accent : Theme.textPrimary)
                .accessibilityHidden(true)
                .frame(width: 36, height: 34)
                .background(
                    isSelected ? Theme.accent.opacity(0.14) : Color.clear,
                    in: Circle()
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(tool.accessibilityLabel)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityHint(isSelected && tool != .lasso
            ? NSLocalizedString("paper.tool.options_hint", comment: "Tap again for size or eraser mode")
            : "")
        .accessibilityIdentifier(tool.accessibilityIdentifier)
        .popover(isPresented: Binding(
            get: { optionsTool == tool },
            set: { if !$0 { optionsTool = nil } }
        )) {
            toolOptions(tool)
                .padding(12)
                .presentationCompactAdaptation(.popover)
        }
    }

    @ViewBuilder
    private func toolOptions(_ tool: PaperToolKind) -> some View {
        switch tool {
        case .pen:
            sizeOptions(selection: $selection.penSize)
        case .highlighter:
            sizeOptions(selection: $selection.highlighterSize)
        case .eraser:
            HStack(spacing: 8) {
                ForEach(PaperEraserMode.allCases) { mode in
                    let isSelected = selection.eraserMode == mode
                    Button {
                        selection.eraserMode = mode
                        optionsTool = nil
                    } label: {
                        Label(mode.label, systemImage: mode.systemImage)
                            .font(Theme.footnoteEmphasized)
                            .foregroundStyle(isSelected ? Theme.accent : Theme.textPrimary)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 44)
                            .background(isSelected ? Theme.accent.opacity(0.14) : Color.clear, in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .accessibilityIdentifier("paper.eraser.\(mode.rawValue)")
                }
            }
        case .lasso:
            EmptyView()
        }
    }

    private func sizeOptions(selection size: Binding<PaperStrokeSize>) -> some View {
        HStack(spacing: 6) {
            ForEach(PaperStrokeSize.allCases) { option in
                let isSelected = size.wrappedValue == option
                Button {
                    size.wrappedValue = option
                    optionsTool = nil
                } label: {
                    Circle()
                        .fill(selection.selectedColor.displayColor(for: selection.kind, appearance: appearance))
                        .frame(width: option.previewDiameter, height: option.previewDiameter)
                        .frame(width: 44, height: 44)
                        .background(isSelected ? Theme.accent.opacity(0.14) : Color.clear, in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(option.accessibilityLabel)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .accessibilityIdentifier("paper.size.\(option.rawValue)")
            }
        }
    }

    private func colorButton(_ ink: PaperInkColor) -> some View {
        let isSelected = selection.colorID == ink.id
        return Button {
            selection.colorID = ink.id
        } label: {
            ZStack {
                Circle()
                    .fill(ink.displayColor(for: selection.kind, appearance: appearance))
                    .frame(width: 18, height: 18)
                if isSelected {
                    Circle()
                        .strokeBorder(Theme.textPrimary, lineWidth: 2)
                        .frame(width: 24, height: 24)
                }
            }
            .frame(width: 28, height: 34)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(ink.accessibilityLabel)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("paper.color.\(ink.id)")
    }

    private func undoRedoButton(
        systemImage: String,
        label: String,
        identifier: String,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(disabled ? Theme.textTertiary : Theme.textPrimary)
                .accessibilityHidden(true)
                .frame(width: 34, height: 34)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }

    private var paletteDivider: some View {
        Rectangle()
            .fill(Theme.separator)
            .frame(width: 1, height: 20)
            .padding(.horizontal, 2)
            .accessibilityHidden(true)
    }
}
