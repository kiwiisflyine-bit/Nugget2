//
//  AccountInfo.swift
//  SwiftyTube
//
//  Created on 03/10/2026.
//

import Foundation

/// Signed-in account (from account menu).
public struct AccountInfo: Sendable, Hashable, Codable {
    public var name: String
    public var email: String?
    public var channelHandle: String?
    public var thumbnailUrl: String?
    public var channelId: String?
    public var isPremium: Bool?

    public init(
        name: String,
        email: String? = nil,
        channelHandle: String? = nil,
        thumbnailUrl: String? = nil,
        channelId: String? = nil,
        isPremium: Bool? = nil
    ) {
        self.name = name
        self.email = email
        self.channelHandle = channelHandle
        self.thumbnailUrl = thumbnailUrl
        self.channelId = channelId
        self.isPremium = isPremium
    }
}
