import AccountContext
import AsyncDisplayKit
import AvatarNode
import ComponentFlow
import Display
import EmojiStatusComponent
import EntityKeyboard
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import TelegramUIPreferences
import UIKit

private final class IOFeedChannelCell: UITableViewCell {
    private let avatar = MetaDisposable()
    private var peerId: EnginePeer.Id?

    deinit { self.avatar.dispose() }

    override func prepareForReuse() {
        super.prepareForReuse()
        self.peerId = nil
        self.avatar.set(nil)
    }

    func update(context: AccountContext, peer: EnginePeer, theme: PresentationTheme, selected: Bool) {
        self.peerId = peer.id
        self.backgroundColor = theme.list.itemBlocksBackgroundColor
        self.accessoryType = selected ? .checkmark : .none
        if selected { self.accessibilityTraits.insert(.selected) } else { self.accessibilityTraits.remove(.selected) }
        var content = self.defaultContentConfiguration()
        content.text = peer.compactDisplayTitle
        content.textProperties.color = theme.list.itemPrimaryTextColor
        let size = CGSize(width: 32, height: 32)
        content.imageProperties.reservedLayoutSize = size
        content.imageProperties.maximumSize = size
        self.contentConfiguration = content
        self.avatar.set((peerAvatarCompleteImage(account: context.account, peer: peer, size: size)
        |> deliverOnMainQueue).start(next: { [weak self] image in
            guard let self, self.peerId == peer.id, var content = self.contentConfiguration as? UIListContentConfiguration else { return }
            content.image = image
            self.contentConfiguration = content
        }))
    }
}

/// Uses the account's existing emoji cache. Category icons need only the first frame.
func ioFeedCategoryIcon(_ fileId: Int64, context: AccountContext, theme: PresentationTheme) -> UIView {
    let size = CGSize(width: 20, height: 20)
    let view = ComponentHostView<Empty>()
    view.frame = CGRect(origin: .zero, size: size)
    view.isUserInteractionEnabled = false
    let _ = view.update(transition: .immediate, component: AnyComponent(EmojiStatusComponent(
        context: context, animationCache: context.animationCache, animationRenderer: context.animationRenderer,
        content: .animation(content: .customEmoji(fileId: fileId), size: size, placeholderColor: theme.list.mediaPlaceholderColor, themeColor: theme.list.itemAccentColor, loopMode: .count(0)),
        isVisibleForAnimations: false, useSharedAnimation: true, action: nil
    )), environment: {}, containerSize: size)
    return view
}

class IOFeedTableScreen: ViewController {
    let context: AccountContext
    let table = UITableView(frame: .zero, style: .insetGrouped)
    private(set) var presentation: PresentationData
    private var presentationObservation: Disposable?
    var isRussian: Bool { self.presentation.strings.baseLanguageCode == "ru" }

    init(context: AccountContext) {
        self.context = context
        self.presentation = context.sharedContext.currentPresentationData.with { $0 }
        super.init(navigationBarPresentationData: NavigationBarPresentationData(presentationData: self.presentation))
        self.statusBar.statusBarStyle = self.presentation.theme.rootController.statusBarStyle.style
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { self.presentationObservation?.dispose() }

    override func loadDisplayNode() {
        self.displayNode = ASDisplayNode()
        self.table.contentInsetAdjustmentBehavior = .never
        self.table.keyboardDismissMode = .onDrag
        self.displayNode.view.addSubview(self.table)
        self.displayNodeDidLoad()
        self.presentationObservation = (self.context.sharedContext.presentationData
        |> deliverOnMainQueue).start(next: { [weak self] presentation in
            guard let self else { return }
            self.presentation = presentation
            self.statusBar.statusBarStyle = presentation.theme.rootController.statusBarStyle.style
            self.setNavigationBarPresentationData(NavigationBarPresentationData(presentationData: presentation), animated: false)
            self.table.backgroundColor = presentation.theme.list.blocksBackgroundColor
            self.table.separatorColor = presentation.theme.list.itemBlocksSeparatorColor
            self.table.tintColor = presentation.theme.list.itemAccentColor
            self.table.reloadData()
        })
    }

    override func containerLayoutUpdated(_ layout: ContainerViewLayout, transition: ContainedViewLayoutTransition) {
        super.containerLayoutUpdated(layout, transition: transition)
        let top = self.cleanNavigationHeight
        let bottom = layout.insets(options: [.input]).bottom
        transition.updateFrame(view: self.table, frame: CGRect(x: 0, y: top, width: layout.size.width, height: max(0, layout.size.height - top - bottom)))
    }

    func cell(_ title: String, detail: String? = nil) -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        cell.backgroundColor = self.presentation.theme.list.itemBlocksBackgroundColor
        cell.textLabel?.text = title
        cell.textLabel?.textColor = self.presentation.theme.list.itemPrimaryTextColor
        cell.textLabel?.font = .preferredFont(forTextStyle: .body)
        cell.textLabel?.adjustsFontForContentSizeCategory = true
        cell.textLabel?.numberOfLines = 0
        cell.detailTextLabel?.text = detail
        cell.detailTextLabel?.textColor = self.presentation.theme.list.itemSecondaryTextColor
        cell.detailTextLabel?.numberOfLines = 0
        return cell
    }

    func channelCell(_ peer: EnginePeer, selected: Bool) -> UITableViewCell {
        let identifier = "IOFeedChannel"
        let cell = self.table.dequeueReusableCell(withIdentifier: identifier) as? IOFeedChannelCell ?? IOFeedChannelCell(style: .default, reuseIdentifier: identifier)
        cell.update(context: self.context, peer: peer, theme: self.presentation.theme, selected: selected)
        return cell
    }
}

final class IOChannelFeedSettingsScreen: IOFeedTableScreen, UITableViewDataSource, UITableViewDelegate, UISearchBarDelegate {
    private let channels: Signal<[EngineFeedChannel], NoError>
    private let observations = DisposableSet()
    private var settings = IOChannelFeedSettings()
    private var allChannels: [EngineFeedChannel] = []
    private var shownChannels: [EngineFeedChannel] = []
    private var hiddenChannels: [EngineFeedChannel] = []
    private var query = ""

    init(context: AccountContext, channels: Signal<[EngineFeedChannel], NoError>) {
        self.channels = channels
        super.init(context: context)
        self.title = self.isRussian ? "Настройки ленты" : "Feed Settings"
        self.updateEditButton()
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit { self.observations.dispose() }

    override func loadDisplayNode() {
        super.loadDisplayNode()
        self.table.delegate = self
        self.table.dataSource = self
        let search = UISearchBar(frame: CGRect(x: 0, y: 0, width: 0, height: 54))
        search.searchBarStyle = .minimal
        search.placeholder = self.isRussian ? "Поиск каналов" : "Search Channels"
        search.delegate = self
        self.table.tableHeaderView = search
        let preferences = ioChannelFeedSettings(accountManager: self.context.sharedContext.accountManager, accountId: self.context.account.id)
        self.observations.add((preferences |> deliverOnMainQueue).start(next: { [weak self] settings in
            guard let self, self.settings != settings else {
                return
            }
            self.settings = settings
            self.reloadRows()
        }))
        self.observations.add((self.channels |> deliverOnMainQueue).start(next: { [weak self] channels in
            guard let self, self.allChannels != channels else {
                return
            }
            self.allChannels = channels
            self.reloadRows()
        }))
    }

    private func update(_ apply: @escaping (inout IOChannelFeedSettings) -> Void) {
        let _ = updateIOChannelFeedSettings(accountManager: self.context.sharedContext.accountManager, accountId: self.context.account.id, apply).startStandalone()
    }

    private func reloadRows() {
        self.shownChannels.removeAll(keepingCapacity: true)
        self.hiddenChannels.removeAll(keepingCapacity: true)
        for channel in self.allChannels {
            guard self.settings.includeArchive || !channel.isArchived else {
                continue
            }
            guard self.query.isEmpty || channel.peer.compactDisplayTitle.localizedCaseInsensitiveContains(self.query) else {
                continue
            }
            if self.settings.includes(channel) {
                self.shownChannels.append(channel)
            } else {
                self.hiddenChannels.append(channel)
            }
        }
        if self.table.isEditing && (self.settings.categories.isEmpty || !self.query.isEmpty) {
            self.table.setEditing(false, animated: false)
        }
        self.updateEditButton()
        self.table.reloadData()
    }

    private func rows(for section: Int) -> [EngineFeedChannel] {
        return section == 2 ? self.shownChannels : self.hiddenChannels
    }

    func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
        self.query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        self.reloadRows()
    }

    func numberOfSections(in tableView: UITableView) -> Int { 4 }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch section {
        case 0: return self.query.isEmpty ? 4 : 0
        case 1: return self.query.isEmpty ? self.settings.categories.count + 1 : 0
        default: return self.rows(for: section).count
        }
    }

    func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        guard self.tableView(tableView, numberOfRowsInSection: section) != 0 else { return nil }
        let titles = self.isRussian ? ["Общие", "Категории", "В ленте", "Скрытые каналы"] : ["General", "Categories", "Shown in Feed", "Hidden from Feed"]
        return titles[section]
    }

    func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        guard self.query.isEmpty else { return nil }
        switch section {
        case 0: return self.isRussian ? "Включи архив, чтобы добавить в ленту каналы из архивированных чатов." : "Include channels from archived chats when Show Chats From Archive is on."
        case 1: return self.isRussian ? "Категории появляются над постами. Нажми на глаз, чтобы скрыть категорию, или «Изменить», чтобы поменять порядок." : "Categories appear above posts. Tap the eye to hide a category, or Edit to reorder."
        default: return nil
        }
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        switch indexPath.section {
        case 0:
            let items: [(String, WritableKeyPath<IOChannelFeedSettings, Bool>)] = [
                (self.isRussian ? "Показывать в нижней панели" : "Show in Bottom Tabs", \.showInTabs),
                (self.isRussian ? "Широкие посты в ленте" : "Wide Posts in Feed", \.widePosts),
                (self.isRussian ? "Счётчик непрочитанных постов" : "Unread Post Counter", \.showUnreadCounter),
                (self.isRussian ? "Показывать чаты из архива" : "Show Chats From Archive", \.includeArchive)
            ]
            let item = items[indexPath.row]
            let detail = indexPath.row == 0 ? (self.isRussian ? "Лента заменит дополнительную вкладку, если она настроена." : "Replaces the custom tab if you have one.") : nil
            let cell = self.cell(item.0, detail: detail)
            cell.selectionStyle = .none
            let toggle = UISwitch()
            toggle.isOn = self.settings[keyPath: item.1]
            toggle.onTintColor = self.presentation.theme.list.itemAccentColor
            toggle.accessibilityLabel = item.0
            toggle.addAction(UIAction { [weak self, weak toggle] _ in
                guard let self, let toggle else { return }
                let value = toggle.isOn
                self.update { $0[keyPath: item.1] = value }
            }, for: .valueChanged)
            cell.accessoryView = toggle
            return cell
        case 1:
            if indexPath.row == 0 {
                let cell = self.cell(self.isRussian ? "Создать категорию" : "Create Category")
                cell.imageView?.image = UIImage(systemName: "plus")
                cell.textLabel?.textColor = self.presentation.theme.list.itemAccentColor
                return cell
            }
            let category = self.settings.categories[indexPath.row - 1]
            let cell = self.cell(category.displayTitle)
            let eye = UIButton(type: .system, primaryAction: UIAction { [weak self] _ in
                self?.update { settings in
                    guard let index = settings.categories.firstIndex(where: { $0.id == category.id }) else { return }
                    settings.categories[index].isHidden.toggle()
                }
            })
            eye.setImage(UIImage(systemName: category.isHidden ? "eye.slash" : "eye"), for: .normal)
            eye.accessibilityLabel = category.isHidden ? (self.isRussian ? "Показать категорию" : "Show Category") : (self.isRussian ? "Скрыть категорию" : "Hide Category")
            eye.frame = CGRect(x: 0, y: 0, width: 44, height: 44)
            cell.accessoryView = eye
            return cell
        default:
            let channel = self.rows(for: indexPath.section)[indexPath.row]
            return self.channelCell(channel.peer, selected: indexPath.section == 2)
        }
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if indexPath.section == 1 {
            let category = indexPath.row == 0 ? nil : self.settings.categories[indexPath.row - 1]
            let editor = IOFeedCategoryEditor(context: self.context, category: category, channels: self.allChannels) { [weak self] title, emoji, emojiId, ids in
                self?.update { settings in
                    if let category {
                        guard let index = settings.categories.firstIndex(where: { $0.id == category.id }) else { return }
                        settings.categories[index].title = title
                        settings.categories[index].emoji = emoji
                        settings.categories[index].emojiId = emojiId
                        settings.categories[index].channelIds = ids
                    } else {
                        settings.addCategory(title: title, emoji: emoji, emojiId: emojiId, channelIds: ids)
                    }
                }
            }
            (self.navigationController as? NavigationController)?.pushViewController(editor)
        } else if indexPath.section >= 2 {
            let id = self.rows(for: indexPath.section)[indexPath.row].peer.id
            self.update { settings in
                if !settings.excludedChannelIds.insert(id).inserted { settings.excludedChannelIds.remove(id) }
            }
        }
    }

    private func updateEditButton() {
        guard !self.settings.categories.isEmpty && self.query.isEmpty else {
            self.navigationItem.rightBarButtonItem = nil
            return
        }
        self.navigationItem.rightBarButtonItem = UIBarButtonItem(title: self.table.isEditing ? self.presentation.strings.Common_Done : self.presentation.strings.Common_Edit, style: .plain, target: self, action: #selector(self.toggleEditing))
    }

    @objc private func toggleEditing() {
        self.table.setEditing(!self.table.isEditing, animated: !self.presentation.reduceMotion)
        self.updateEditButton()
    }

    func tableView(_ tableView: UITableView, canMoveRowAt indexPath: IndexPath) -> Bool {
        return indexPath.section == 1 && indexPath.row > 0
    }

    func tableView(_ tableView: UITableView, targetIndexPathForMoveFromRowAt sourceIndexPath: IndexPath, toProposedIndexPath proposed: IndexPath) -> IndexPath {
        return proposed.section == 1 ? IndexPath(row: max(1, proposed.row), section: 1) : sourceIndexPath
    }

    func tableView(_ tableView: UITableView, moveRowAt source: IndexPath, to destination: IndexPath) {
        let moved = self.settings.categories.remove(at: source.row - 1)
        self.settings.categories.insert(moved, at: destination.row - 1)
        let next = self.settings.categories.indices.contains(destination.row) ? self.settings.categories[destination.row].id : nil
        self.update { settings in
            guard let from = settings.categories.firstIndex(where: { $0.id == moved.id }) else { return }
            let category = settings.categories.remove(at: from)
            let to = settings.categories.firstIndex(where: { $0.id == next }) ?? settings.categories.endIndex
            settings.categories.insert(category, at: to)
        }
    }

    func tableView(_ tableView: UITableView, canEditRowAt indexPath: IndexPath) -> Bool {
        return indexPath.section == 1 && indexPath.row > 0
    }

    func tableView(_ tableView: UITableView, commit editingStyle: UITableViewCell.EditingStyle, forRowAt indexPath: IndexPath) {
        guard editingStyle == .delete, self.tableView(tableView, canEditRowAt: indexPath) else { return }
        let id = self.settings.categories[indexPath.row - 1].id
        self.update { $0.categories.removeAll(where: { $0.id == id }) }
    }
}

private final class IOFeedCategoryEditor: IOFeedTableScreen, UITableViewDataSource, UITableViewDelegate {
    private let name = UITextField()
    private let emoji = UITextField()
    private var emojiId: Int64?
    private var customEmojiText: String?
    private let pickEmoji = UIButton(type: .system)
    private let channels: [EngineFeedChannel]
    private let save: (String, String, Int64?, Set<EnginePeer.Id>) -> Void
    private var selection: Set<EnginePeer.Id>

    init(context: AccountContext, category: IOChannelFeedCategory?, channels: [EngineFeedChannel], save: @escaping (String, String, Int64?, Set<EnginePeer.Id>) -> Void) {
        self.channels = channels
        self.emojiId = category?.emojiId
        self.customEmojiText = category?.emoji
        self.save = save
        self.selection = category?.channelIds ?? []
        super.init(context: context)
        self.title = category == nil ? (self.isRussian ? "Новая категория" : "New Category") : (self.isRussian ? "Изменить категорию" : "Edit Category")
        self.name.text = category?.title
        self.name.placeholder = self.isRussian ? "Название" : "Name"
        self.emoji.text = self.emojiId == nil ? category?.emoji : nil
        self.pickEmoji.setImage(UIImage(systemName: "face.smiling"), for: .normal)
        self.pickEmoji.frame = CGRect(x: 0, y: 0, width: 44, height: 44)
        self.pickEmoji.accessibilityLabel = self.isRussian ? "Выбрать эмодзи Telegram" : "Choose Telegram Emoji"
        self.pickEmoji.addTarget(self, action: #selector(self.chooseEmoji), for: .touchUpInside)
        self.emoji.rightView = self.pickEmoji
        self.emoji.rightViewMode = .always
        self.emoji.leftViewMode = .always
        self.updateEmojiIcon()
        self.emoji.addTarget(self, action: #selector(self.typedEmoji), for: .editingChanged)
        self.navigationItem.rightBarButtonItem = UIBarButtonItem(title: self.presentation.strings.Common_Done, style: .done, target: self, action: #selector(self.done))
        self.name.addTarget(self, action: #selector(self.nameChanged), for: .editingChanged)
        self.nameChanged()
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadDisplayNode() {
        super.loadDisplayNode()
        self.table.dataSource = self
        self.table.delegate = self
    }

    func numberOfSections(in tableView: UITableView) -> Int { 2 }
    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { section == 0 ? 2 : self.channels.count }

    func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        return section == 1 ? (self.isRussian ? "Каналы" : "Channels") : nil
    }

    func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        return indexPath.section == 0 ? 48 : UITableView.automaticDimension
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        if indexPath.section == 0 {
            let cell = self.cell("")
            cell.selectionStyle = .none
            let field = indexPath.row == 0 ? self.name : self.emoji
            field.textColor = self.presentation.theme.list.itemPrimaryTextColor
            field.tintColor = self.presentation.theme.list.itemAccentColor
            field.translatesAutoresizingMaskIntoConstraints = false
            cell.contentView.addSubview(field)
            NSLayoutConstraint.activate([
                field.leadingAnchor.constraint(equalTo: cell.contentView.layoutMarginsGuide.leadingAnchor),
                field.trailingAnchor.constraint(equalTo: cell.contentView.layoutMarginsGuide.trailingAnchor),
                field.topAnchor.constraint(equalTo: cell.contentView.topAnchor),
                field.bottomAnchor.constraint(equalTo: cell.contentView.bottomAnchor)
            ])
            return cell
        }
        let peer = self.channels[indexPath.row].peer
        return self.channelCell(peer, selected: self.selection.contains(peer.id))
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard indexPath.section == 1 else { return }
        let id = self.channels[indexPath.row].peer.id
        if !self.selection.insert(id).inserted { self.selection.remove(id) }
        tableView.reloadRows(at: [indexPath], with: .none)
    }

    private func updateEmojiIcon() {
        self.emoji.leftView = self.emojiId.map { ioFeedCategoryIcon($0, context: self.context, theme: self.presentation.theme) }
        self.emoji.placeholder = self.emojiId == nil ? (self.isRussian ? "Эмодзи" : "Emoji") : nil
    }

    @objc private func typedEmoji() {
        if self.emojiId != nil {
            self.emojiId = nil
            self.updateEmojiIcon()
        }
    }

    @objc private func chooseEmoji() {
        self.view.endEditing(true)
        let picker = self.context.sharedContext.makeEmojiStatusSelectionController(
            context: self.context, mode: .backgroundSelection(completion: { [weak self] file in
                guard let self else { return }
                self.emojiId = file?.fileId.id
                self.emoji.text = nil
                self.customEmojiText = file?.attributes.compactMap { attribute -> String? in
                    if case let .CustomEmoji(_, _, alt, _) = attribute { return alt }
                    return nil
                }.first
                self.updateEmojiIcon()
            }), sourceView: self.pickEmoji,
            emojiContent: EmojiPagerContentComponent.emojiInputData(
                context: self.context, animationCache: self.context.animationCache, animationRenderer: self.context.animationRenderer,
                isStandalone: false, subject: .emoji, hasTrending: false, topReactionItems: [],
                areUnicodeEmojiEnabled: false, areCustomEmojiEnabled: true, chatPeerId: self.context.account.peerId, selectedItems: Set()
            ) |> map { $0 },
            currentSelection: self.emojiId, color: nil, destinationItemView: { [weak self] in self?.emoji.leftView ?? self?.pickEmoji }
        )
        self.present(picker, in: .window(.root))
    }

    @objc private func nameChanged() {
        self.navigationItem.rightBarButtonItem?.isEnabled = !(self.name.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @objc private func done() {
        let title = String((self.name.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
        let iconText = self.emojiId == nil ? self.emoji.text : self.customEmojiText
        let emoji = String((iconText ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(1))
        guard !title.isEmpty else { return }
        self.save(title, emoji, self.emojiId, self.selection)
        self.navigationController?.popViewController(animated: true)
    }
}
