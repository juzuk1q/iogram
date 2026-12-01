import AccountContext
import ArrowBadgeUI
import AsyncDisplayKit
import Display
import EmojiStatusComponent
import Foundation
import ItemListUI
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import UIKit

private struct IODebugDiagnosticsActions {
    let setEnabled: (Bool) -> Void
    let refresh: () -> Void
    let clear: () -> Void
}

private enum IODebugDiagnosticsEntry: ItemListNodeEntry {
    case capture(Bool)
    case refresh
    case clear
    case empty
    case line(Int, String)

    var section: ItemListSectionId {
        switch self {
        case .capture, .refresh, .clear:
            return 0
        case .empty, .line:
            return 1
        }
    }

    var stableId: Int {
        switch self {
        case .capture: return 0
        case .refresh: return 1
        case .clear: return 2
        case .empty: return 3
        case let .line(index, _): return 4 + index
        }
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        return lhs.stableId < rhs.stableId
    }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let actions = arguments as! IODebugDiagnosticsActions
        let strings = presentationData.strings
        switch self {
        case let .capture(enabled):
            return ItemListSwitchItem(presentationData: presentationData, systemStyle: .glass, title: strings.IO_DebugDiagnostics_Capture, value: enabled, sectionId: self.section, style: .blocks, updated: actions.setEnabled)
        case .refresh:
            return ItemListActionItem(presentationData: presentationData, systemStyle: .glass, title: strings.IO_DebugDiagnostics_Refresh, kind: .generic, alignment: .natural, sectionId: self.section, style: .blocks, action: actions.refresh)
        case .clear:
            return ItemListActionItem(presentationData: presentationData, systemStyle: .glass, title: strings.IO_DebugDiagnostics_Clear, kind: .generic, alignment: .natural, sectionId: self.section, style: .blocks, action: actions.clear)
        case .empty:
            return ItemListTextItem(presentationData: presentationData, text: .plain(strings.IO_DebugDiagnostics_Empty), sectionId: self.section)
        case let .line(_, text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        }
    }
}

private enum IOArrowBadgeLabItemTag: ItemListItemTag {
    case preview
    case standardTooltip

    func isEqual(to other: ItemListItemTag) -> Bool {
        return (other as? IOArrowBadgeLabItemTag) == self
    }
}

private struct IOArrowBadgeLabActions {
    let updateNumber: (String) -> Void
    let showTooltip: () -> Void
    let openGeometry: () -> Void
    let showDescription: (Bool) -> Void
    let showStandardTooltip: () -> Void
}

private enum IOArrowBadgeLabEntry: ItemListNodeEntry {
    case input(String)
    case result(String)
    case preview(UInt32)
    case geometry
    case rosette(monochrome: Bool)
    case customDescription
    case standardTooltip

    var section: ItemListSectionId { return 0 }

    var stableId: Int {
        switch self {
        case .input: return 0
        case .result: return 1
        case .preview: return 2
        case .geometry: return 3
        case let .rosette(monochrome): return monochrome ? 5 : 4
        case .customDescription: return 6
        case .standardTooltip: return 7
        }
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        return lhs.stableId < rhs.stableId
    }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let actions = arguments as! IOArrowBadgeLabActions
        switch self {
        case let .input(text):
            return ItemListSingleLineInputItem(presentationData: presentationData, systemStyle: .glass, title: NSAttributedString(), text: text, placeholder: presentationData.strings.IO_ArrowBadgeLab_Number, type: .number, returnKeyType: .done, sectionId: self.section, textUpdated: actions.updateNumber, action: {})
        case let .result(text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        case let .preview(colorRGB):
            let image = IOArrowBadgeGlyph.preview(side: 16.0, scale: UIScreenScale, colorRGB: colorRGB, dark: presentationData.theme.overallDarkAppearance)
            return ItemListDisclosureItem(presentationData: presentationData, systemStyle: .glass, icon: image, title: presentationData.strings.IO_ArrowBadgeLab_FlatPreview, label: "", sectionId: self.section, style: .blocks, disclosureStyle: .none, action: actions.showTooltip, tag: IOArrowBadgeLabItemTag.preview)
        case .geometry:
            return ItemListDisclosureItem(presentationData: presentationData, systemStyle: .glass, title: presentationData.strings.IO_ArrowBadgeLab_Geometry, label: "", sectionId: self.section, style: .blocks, action: actions.openGeometry)
        case let .rosette(monochrome):
            let image = IOArrowBadgeGlyph.preview(side: 24.0, scale: UIScreenScale, colorRGB: 0x55B5F8, dark: presentationData.theme.overallDarkAppearance, appearance: monochrome ? .monochromeRosette : .officialRosette)
            let title = monochrome ? presentationData.strings.IO_ArrowBadgeLab_BannerRosette : presentationData.strings.IO_ArrowBadgeLab_OfficialRosette
            return ItemListDisclosureItem(presentationData: presentationData, systemStyle: .glass, icon: image, title: title, label: "", sectionId: self.section, style: .blocks, disclosureStyle: .none, action: monochrome ? { actions.showDescription(true) } : nil)
        case .customDescription:
            return ItemListActionItem(presentationData: presentationData, systemStyle: .glass, title: presentationData.strings.IO_ArrowBadgeLab_CustomDescriptionTitle, kind: .generic, alignment: .natural, sectionId: self.section, style: .blocks, action: { actions.showDescription(false) })
        case .standardTooltip:
            return ItemListDisclosureItem(presentationData: presentationData, systemStyle: .glass, title: presentationData.strings.IO_ArrowBadgeLab_StandardTooltip, label: "", sectionId: self.section, style: .blocks, disclosureStyle: .none, action: actions.showStandardTooltip, tag: IOArrowBadgeLabItemTag.standardTooltip)
        }
    }
}

func ioArrowBadgeLabController(context: AccountContext) -> ViewController {
    IODiagnostics.shared.record(.badge, "lab.opened")
    let provider = LocalDebugBadgeProvider.shared
    let peerId = context.account.peerId
    let existingNumber = provider.resolveBadge(forPeerId: peerId)?.number
    let input = ValuePromise(existingNumber.map { String($0) } ?? "", ignoreRepeated: true)
    let savedNumber = ValuePromise<Int32?>(existingNumber, ignoreRepeated: true)
    weak var labController: ItemListController?
    let actions = IOArrowBadgeLabActions(updateNumber: { input.set($0) }, showTooltip: {
        guard let badge = provider.resolveBadge(forPeerId: peerId),
              let preview = labController?.itemNode(forTag: IOArrowBadgeLabItemTag.preview) else { return }
        context.sharedContext.presentIOExteraBadge(context: context, badge: badge, sourceView: preview.view)
    }, openGeometry: {
        let presentation = context.sharedContext.currentPresentationData.with { $0 }
        let number = provider.resolveBadge(forPeerId: peerId)?.number
        MainActor.assumeIsolated {
            labController?.push(makeIOArrowBadgeLabController(presentationData: presentation, badgeNumber: number))
        }
    }, showDescription: { official in
        guard let labController else { return }
        let strings = context.sharedContext.currentPresentationData.with { $0.strings }
        let title = official ? strings.IO_ArrowBadgeLab_OfficialDescriptionTitle : strings.IO_ArrowBadgeLab_CustomDescriptionTitle
        let description = official ? strings.IO_ArrowBadgeLab_OfficialDescriptionSample(title).string : strings.IO_ArrowBadgeLab_CustomDescriptionSample(title).string
        let badge = provider.descriptionPreview(forPeerId: peerId, official: official, title: title, description: description)
        context.sharedContext.presentIOExteraBadge(context: context, badge: badge, sourceView: labController.view)
    }, showStandardTooltip: {
        guard let preview = labController?.itemNode(forTag: IOArrowBadgeLabItemTag.standardTooltip) else { return }
        let badge = IOExteraBadgeResolved(peerId: peerId, documentId: 0, text: nil, status: .default, number: 8811, kind: .standard, source: .localDebug)
        context.sharedContext.presentIOExteraBadge(context: context, badge: badge, sourceView: preview.view)
    })
    let state: Signal<(ItemListControllerState, (ItemListNodeState, Any)), NoError> = combineLatest(context.sharedContext.presentationData, input.get(), savedNumber.get())
    |> deliverOnMainQueue
    |> map { presentation, text, saved in
        let data = ItemListPresentationData(presentation)
        let number = LocalDebugBadgeProvider.parseNumber(text)
        let isValid = text.isEmpty || number != nil
        let save = ItemListNavigationButton(content: .text(data.strings.Common_Save), style: .bold, enabled: isValid && number != saved, action: {
            provider.setNumber(number, forPeerId: peerId)
            savedNumber.set(provider.resolveBadge(forPeerId: peerId)?.number)
            IODiagnostics.shared.record(.badge, number == nil ? "lab.number.cleared" : "lab.number.saved")
        })
        let result: String
        if !isValid {
            result = data.strings.IO_ArrowBadgeLab_Invalid
        } else if let saved {
            result = data.strings.IO_ArrowBadgeLab_Resolved(String(saved)).string
        } else {
            result = data.strings.IO_ArrowBadgeLab_Empty
        }
        let controller = ItemListControllerState(presentationData: data, title: .text(data.strings.IO_DebugDiagnostics_ArrowBadgeLab), leftNavigationButton: nil, rightNavigationButton: save, backNavigationButton: ItemListBackButton(title: data.strings.Common_Back))
        var entries: [IOArrowBadgeLabEntry] = [.input(text), .result(result)]
        if saved != nil, let badge = provider.resolveBadge(forPeerId: peerId) {
            entries.append(.preview(badge.colorRGB))
        }
        entries.append(.geometry)
        entries.append(.rosette(monochrome: false))
        entries.append(.rosette(monochrome: true))
        entries.append(.customDescription)
        entries.append(.standardTooltip)
        return (controller, (ItemListNodeState(presentationData: data, entries: entries, style: .blocks), actions))
    }
    let controller = ItemListController(sharedContext: context.sharedContext, state: state)
    labController = controller
    return controller
}

func ioDebugDiagnosticsController(sharedContext: SharedAccountContext) -> ViewController {
    let diagnostics = IODiagnostics.shared
    let snapshot = ValuePromise(diagnostics.snapshot, ignoreRepeated: true)
    let actions = IODebugDiagnosticsActions(setEnabled: { enabled in
        diagnostics.setEnabled(enabled)
        snapshot.set(diagnostics.snapshot)
    }, refresh: {
        snapshot.set(diagnostics.snapshot)
    }, clear: {
        diagnostics.clear()
        snapshot.set(diagnostics.snapshot)
    })
    let state: Signal<(ItemListControllerState, (ItemListNodeState, Any)), NoError> = combineLatest(sharedContext.presentationData, snapshot.get())
    |> deliverOnMainQueue
    |> map { presentation, snapshot in
        let data = ItemListPresentationData(presentation)
        let controller = ItemListControllerState(presentationData: data, title: .text(data.strings.IO_DebugDiagnostics_Title), leftNavigationButton: nil, rightNavigationButton: nil, backNavigationButton: ItemListBackButton(title: data.strings.Common_Back))
        var entries: [IODebugDiagnosticsEntry] = [.capture(snapshot.isEnabled), .refresh, .clear]
        if snapshot.lines.isEmpty {
            entries.append(.empty)
        } else {
            entries.append(contentsOf: snapshot.lines.reversed().enumerated().map { .line($0.offset, $0.element) })
        }
        return (controller, (ItemListNodeState(presentationData: data, entries: entries, style: .blocks), actions))
    }
    return ItemListController(sharedContext: sharedContext, state: state)
}
