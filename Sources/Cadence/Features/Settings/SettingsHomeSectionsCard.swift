import QenTerraComponents
import QenTerraDesignTokens
import SwiftUI

struct SettingsHomeSectionsCard: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var orderRawValue: String
    @Binding var hiddenRawValue: String

    @State private var draggedSection: HomeContentSection?
    @State private var dropTarget: HomeContentSection?

    var body: some View {
        SettingsCard(title: "Home", symbol: "house") {
            Text(
                "Choose what appears on Home and drag sections into order."
            )
            .font(.caption)
            .foregroundStyle(.secondary)

            VStack(spacing: 0) {
                ForEach(orderedSections) { section in
                    configurableRow(section)
                    if section != orderedSections.last {
                        SettingsRowSeparator()
                    }
                }
            }
            .background(CadenceTheme.subduedFill)
            .clipShape(
                RoundedRectangle(cornerRadius: CadenceTheme.radiusGroup)
            )
            .overlay {
                RoundedRectangle(cornerRadius: CadenceTheme.radiusGroup)
                    .strokeBorder(CadenceTheme.separator, lineWidth: 0.5)
            }

            HStack {
                Spacer()
                Button("Restore Defaults", systemImage: "arrow.counterclockwise") {
                    withAnimation(reduceMotion ? nil : .smooth(duration: CadenceTheme.motionDismiss)) {
                        orderRawValue = HomeSectionConfiguration.defaultOrderRawValue
                        hiddenRawValue = ""
                    }
                }
            }
        }
    }

    private var orderedSections: [HomeContentSection] {
        HomeSectionConfiguration.orderedConfigurableSections(
            from: orderRawValue
        )
    }

    private func configurableRow(
        _ section: HomeContentSection
    ) -> some View {
        HStack(spacing: CadenceLayout.controlGap) {
            sectionToggle(section)

            Spacer(minLength: CadenceLayout.compactGap)

            Image(systemName: "line.3.horizontal")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color(designToken: CadenceTheme.textSecondary))
                .frame(width: 24, height: 24)
                .help("Drag to reorder")
        }
        .padding(.horizontal, CadenceLayout.controlGap)
        .frame(minHeight: CadenceLayout.rowHeight)
        .contentShape(Rectangle())
        .background {
            if dropTarget == section {
                CadenceTheme.selectionFill
            }
        }
        .opacity(draggedSection == section ? 0.48 : 1)
        .onDrag {
            draggedSection = section
            return NSItemProvider(object: section.rawValue as NSString)
        }
        .dropDestination(for: String.self) { values, _ in
            guard
                let rawValue = values.first,
                let source = HomeContentSection(rawValue: rawValue)
            else {
                return false
            }
            reorder(source, to: section)
            draggedSection = nil
            dropTarget = nil
            return true
        } isTargeted: { targeted in
            dropTarget = targeted ? section : nil
        }
    }

    private func sectionToggle(_ section: HomeContentSection) -> some View {
        let moves = HomeSectionMoveTargets(section: section, in: orderedSections)
        return Toggle(isOn: visibilityBinding(for: section)) {
            Label(section.title, systemImage: section.symbolName)
        }
        .toggleStyle(.checkbox)
        .help("Drag sections to reorder them, or focus a checkbox and press Option–Up or Option–Down.")
        .accessibilityActions {
            if let up = moves.up {
                Button("Move Up") { reorder(section, to: up) }
            }
            if let down = moves.down {
                Button("Move Down") { reorder(section, to: down) }
            }
        }
        .onKeyPress(keys: [.upArrow, .downArrow], phases: .down) { press in
            guard let target = moves.target(for: press.key, modifiers: press.modifiers) else {
                return .ignored
            }
            reorder(section, to: target)
            return .handled
        }
    }

    private func visibilityBinding(
        for section: HomeContentSection
    ) -> Binding<Bool> {
        Binding(
            get: {
                !HomeSectionConfiguration.hiddenSections(
                    from: hiddenRawValue
                ).contains(section)
            },
            set: { isVisible in
                var hidden = HomeSectionConfiguration.hiddenSections(
                    from: hiddenRawValue
                )
                if isVisible {
                    hidden.remove(section)
                } else {
                    hidden.insert(section)
                }
                hiddenRawValue = HomeSectionConfiguration.encode(hidden)
            }
        )
    }

    private func reorder(
        _ source: HomeContentSection,
        to target: HomeContentSection
    ) {
        let reordered = HomeSectionConfiguration.moving(
            source,
            to: target,
            in: orderedSections
        )
        guard reordered != orderedSections else {
            return
        }
        withAnimation(reduceMotion ? nil : .smooth(duration: CadenceTheme.motionDismiss)) {
            orderRawValue = HomeSectionConfiguration.encode(reordered)
        }
    }
}

private struct SettingsRowSeparator: View {
    var body: some View {
        DesignSeparator()
    }
}

struct HomeSectionMoveTargets {
    let up: HomeContentSection?
    let down: HomeContentSection?

    init(section: HomeContentSection, in order: [HomeContentSection]) {
        guard let index = order.firstIndex(of: section) else {
            up = nil
            down = nil
            return
        }
        up = index > order.startIndex ? order[index - 1] : nil
        down = index + 1 < order.endIndex ? order[index + 1] : nil
    }

    func target(for key: KeyEquivalent, modifiers: EventModifiers) -> HomeContentSection? {
        guard modifiers.intersection([.command, .control, .option, .shift]) == .option else {
            return nil
        }
        switch key {
        case .upArrow: return up
        case .downArrow: return down
        default: return nil
        }
    }
}
