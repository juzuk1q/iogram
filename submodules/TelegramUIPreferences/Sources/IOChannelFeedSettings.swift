import Foundation
import SwiftSignalKit
import TelegramCore

public struct IOChannelFeedCategory: Codable, Equatable {
    public let id: Int32
    public var title: String
    public var emoji: String
    public var emojiId: Int64?
    public var channelIds: Set<EnginePeer.Id>
    public var isHidden: Bool

    public init(id: Int32, title: String, emoji: String, emojiId: Int64? = nil, channelIds: Set<EnginePeer.Id>, isHidden: Bool = false) {
        self.id = id
        self.title = title
        self.emoji = emoji
        self.emojiId = emojiId
        self.channelIds = channelIds
        self.isHidden = isHidden
    }

    public var displayTitle: String {
        return self.emoji.isEmpty ? self.title : "\(self.emoji) \(self.title)"
    }
}

public struct IOChannelFeedSettings: Codable, Equatable {
    public var showInTabs = false
    public var widePosts = true
    public var showUnreadCounter = true
    public var includeArchive = false
    public var excludedChannelIds: Set<EnginePeer.Id> = []
    public var categories: [IOChannelFeedCategory] = []
    public var selectedCategoryId: Int32?
    private var nextCategoryId: Int32 = 1

    public init() {}

    public var selectedCategory: IOChannelFeedCategory? {
        return self.categories.first(where: { !$0.isHidden && $0.id == self.selectedCategoryId })
    }

    public func includes(_ channel: EngineFeedChannel) -> Bool {
        return (self.includeArchive || !channel.isArchived) && !self.excludedChannelIds.contains(channel.peer.id)
    }

    public mutating func addCategory(title: String, emoji: String, emojiId: Int64? = nil, channelIds: Set<EnginePeer.Id>) {
        // Positive IDs also identify categories' independent read positions. Never reuse a deleted category's ID.
        guard self.nextCategoryId < Int32.max - 2 else {
            return
        }
        self.categories.append(IOChannelFeedCategory(id: self.nextCategoryId, title: title, emoji: emoji, emojiId: emojiId, channelIds: channelIds))
        self.nextCategoryId += 1
    }
}

private struct IOChannelFeedAccountSettings: Codable {
    struct Account: Codable {
        let id: Int64
        var settings: IOChannelFeedSettings
    }

    // Postbox's Codable adapter supports arrays of records, but not dynamic dictionary keys.
    var accounts: [Account] = []
}

public func readIOChannelFeedSettings(transaction: AccountManagerModifier<TelegramAccountManagerTypes>, accountId: AccountRecordId) -> IOChannelFeedSettings {
    return decodeIOChannelFeedSettings(entry: transaction.getSharedData(ApplicationSpecificSharedDataKeys.ioChannelFeed), accountId: accountId)
}

private func decodeIOChannelFeedSettings(entry: SharedPreferencesEntry?, accountId: AccountRecordId) -> IOChannelFeedSettings {
    return entry?.get(IOChannelFeedAccountSettings.self)?.accounts.first(where: { $0.id == accountId.int64 })?.settings ?? IOChannelFeedSettings()
}

public func ioChannelFeedSettings(accountManager: AccountManager<TelegramAccountManagerTypes>, accountId: AccountRecordId) -> Signal<IOChannelFeedSettings, NoError> {
    let key = ApplicationSpecificSharedDataKeys.ioChannelFeed
    return accountManager.sharedData(keys: [key])
    |> map { sharedData in
        return decodeIOChannelFeedSettings(entry: sharedData.entries[key], accountId: accountId)
    }
    |> distinctUntilChanged
}

public func updateIOChannelFeedSettings(accountManager: AccountManager<TelegramAccountManagerTypes>, accountId: AccountRecordId, _ update: @escaping (inout IOChannelFeedSettings) -> Void) -> Signal<Void, NoError> {
    let key = ApplicationSpecificSharedDataKeys.ioChannelFeed
    let rawId = accountId.int64
    return accountManager.transaction { transaction -> Void in
        transaction.updateSharedData(key, { entry in
            var accountSettings = entry?.get(IOChannelFeedAccountSettings.self) ?? IOChannelFeedAccountSettings()
            let index = accountSettings.accounts.firstIndex(where: { $0.id == rawId })
            var settings = index.map { accountSettings.accounts[$0].settings } ?? IOChannelFeedSettings()
            update(&settings)
            if settings.selectedCategory == nil {
                settings.selectedCategoryId = nil
            }
            if let index {
                accountSettings.accounts[index].settings = settings
            } else {
                accountSettings.accounts.append(IOChannelFeedAccountSettings.Account(id: rawId, settings: settings))
            }
            return SharedPreferencesEntry(accountSettings)
        })
    }
}
