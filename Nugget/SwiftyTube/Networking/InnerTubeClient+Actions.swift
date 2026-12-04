//
//  InnerTubeClient+Actions.swift
//  SwiftyTube
//
//  Created on 03/10/2026.
//

import Foundation

// Account, library and queue endpoints. Parsing stays in apps.
public extension InnerTubeClient {
    // MARK: - Auth state

    /// Loads persisted session fields from the app's store.
    func loadState(from store: any AuthStateProvider) async {
        let cookies = await store.cookies()
        let sapisid = await store.sapisid()
        let visitorData = await store.visitorData()
        let dataSyncId = await store.dataSyncId()
        SwiftyTubeLog.debug(
            "[Auth] loadState: cookies=\(cookies.count)"
                + " sapisid=\(sapisid != nil ? "yes" : "no")"
                + " visitorData=\(visitorData != nil ? "yes" : "no")"
                + " dataSyncId=\(dataSyncId != nil ? "yes" : "no")"
        )
        auth = AuthState(
            cookies: cookies,
            sapisid: sapisid,
            visitorData: visitorData,
            dataSyncId: dataSyncId
        )
    }

    /// Ensures visitorData is set, fetching it via the home tab if needed.
    func ensureVisitorData(
        client: YouTubeClient? = nil,
        locale: YouTubeLocale? = nil
    ) async throws {
        if auth.visitorData != nil { return }
        let homeId = config.service == .music ? "FEmusic_home" : "FEwhat_to_watch"
        _ = try await browse(browseId: homeId, client: client, locale: locale)
    }

    /// Duration only, via the iOS client.
    func fetchDuration(videoId: String) async throws -> Int {
        let response: PlayerResponse = try await playerResponse(videoId: videoId, client: .iOS)
        guard let lengthSeconds = response.videoDetails?.lengthSeconds,
              let duration = Int(lengthSeconds) else {
            throw InnerTubeError.decodingFailed
        }
        DurationCache.set(videoId, duration)
        return duration
    }

    /// Resolves a channel avatar when a feed/search renderer omits it.
    /// Search lockups can contain the channel name but neither channel ID nor
    /// avatar; `/player` provides the ID and the channel header provides the
    /// canonical avatar image.
    func resolveChannelAvatar(videoId: String) async -> String? {
        do {
            let playerJSON = try await player(videoId: videoId, client: .iOS)
            guard let videoDetails = playerJSON["videoDetails"] as? [String: Any],
                  let channelId = videoDetails["channelId"] as? String,
                  channelId.hasPrefix("UC") else {
                SwiftyTubeLog.debug("[AvatarResolve] no channelId videoId=\(videoId)")
                return nil
            }
            let channelJSON = try await browse(browseId: channelId, client: .web)
            let avatar = YouTubeChannelParser.avatarURL(in: channelJSON)
            return avatar
        } catch {
            SwiftyTubeLog.debug("[AvatarResolve] failed videoId=\(videoId) error=\(error)")
            return nil
        }
    }

    /// Cached duration, else fetch. Nil while another task fetches.
    func resolveDuration(videoId: String) async -> Int? {
        if let cached = DurationCache.get(videoId), cached > 0 {
            return cached
        }
        guard !DurationCache.isPending(videoId) else { return nil }
        DurationCache.markPending(videoId)
        do {
            return try await fetchDuration(videoId: videoId)
        } catch {
            DurationCache.clearPending(videoId)
            return nil
        }
    }

    // MARK: - Pagination

    /// All pages via continuations. Throws on repeats/cap instead of
    /// returning partial data: callers sweep remote state against the result,
    /// so a truncated page must fail the section, not corrupt the library.
    func paginate<T>(
        browseId: String,
        params: String? = nil,
        maxPages: Int = 50,
        client: YouTubeClient? = nil,
        locale: YouTubeLocale? = nil,
        parse: @escaping ([String: Any]) -> [T],
        continuation: @escaping ([String: Any]) -> String?
    ) async throws -> [T] {
        var allItems: [T] = []
        var token: String?
        var seenTokens = Set<String>()
        var pages = 0
        repeat {
            let json: [String: Any]
            if let token {
                json = try await browse(continuation: token)
            } else {
                json = try await browse(browseId: browseId, params: params, client: client, locale: locale)
            }
            allItems.append(contentsOf: parse(json))
            token = continuation(json)
            pages += 1
            if let token, !seenTokens.insert(token).inserted {
                throw InnerTubeError.truncatedResponse("paginate \(browseId): repeated continuation token")
            }
            if pages >= maxPages {
                throw InnerTubeError.truncatedResponse("paginate \(browseId): hit \(maxPages)-page cap")
            }
        } while token != nil
        return allItems
    }

    // MARK: - Account

    /// Account menu (verifies signed-in state).
    func accountMenu(
        client: YouTubeClient? = nil,
        locale: YouTubeLocale? = nil,
        poToken: String? = nil
    ) async throws -> [String: Any] {
        var body: [String: Any] = ["context": contextDict(client: client, locale: locale)]
        if let poToken { body["serviceIntegrityDimensions"] = ["poToken": poToken] }
        return try await post(endpoint: "account/account_menu", body: body, client: client)
    }

    /// Probes `account/account_menu` to confirm the session is still valid.
    func verifySession(
        client: YouTubeClient? = nil,
        locale: YouTubeLocale? = nil
    ) async throws -> Bool {
        let json = try await accountMenu(client: client, locale: locale)
        if let runs = BrowseLens.accountNameRuns(json), !runs.isEmpty {
            return true
        }
        guard let identity = BrowseLens.signedInAccount(json) else {
            if let dumpPath = PlaylistDetailService.dumpDiagnosticJSON(playlistId: "account_menu", json: json) {
                SwiftyTubeLog.notice("verifySession: no account header in menu — dumped response to \(dumpPath)")
            } else {
                SwiftyTubeLog.error("verifySession: empty account menu response")
            }
            return false
        }
        SwiftyTubeLog.debug(
            "verifySession: signed in as \(identity.name ?? "?")"
                + " email=\(identity.email != nil ? "yes" : "no")"
                + " photo=\(identity.hasPhoto ? "yes" : "no")"
        )
        return true
    }

    /// Fetches account info (name, email, profile picture).
    func accountInfo(
        client: YouTubeClient? = nil,
        locale: YouTubeLocale? = nil
    ) async throws -> AccountInfo {
        let json = try await accountMenu(client: client, locale: locale)
        let info = Self.extractAccountInfo(from: json)
        if info.name.isEmpty || info.name == "Guest" {
            SwiftyTubeLog.notice("accountInfo: guest-shaped menu — no active account header")
        } else {
            SwiftyTubeLog.notice(
                "accountInfo: name=\(info.name) photo=\(info.thumbnailUrl != nil ? "yes" : "no") email=\(info.email != nil ? "yes" : "no")"
            )
        }
        return info
    }

    /// Probes `/player` with `webMusic` on a standard track to verify whether
    /// the signed-in account receives `itag 141` (256kbps AAC).
    func probePremium256AAC(
        providers: StreamResolveProviders = .none,
        probeVideoId: String = "kJQP7kiw5Fk"
    ) async -> Bool? {
        let client = YouTubeClient.webMusic
        let sigTs = client.useSignatureTimestamp ? await providers.signatureTimestamp?() : nil
        let poToken = client.useWebPoTokens ? await providers.poTokenProvider?(probeVideoId)?.playerRequestPoToken : nil
        do {
            let response: PlayerResponse = try await playerResponse(
                videoId: probeVideoId,
                client: client,
                options: PlayerRequestOptions(signatureTimestamp: sigTs, poToken: poToken)
            )
            guard response.playabilityStatus?.status == "OK",
                  let adaptive = response.streamingData?.adaptiveFormats,
                  !adaptive.isEmpty else {
                return nil
            }
            return adaptive.contains { $0.itag == 141 }
        } catch {
            SwiftyTubeLog.debug("probePremium256AAC failed: \(error.localizedDescription)")
            return nil
        }
    }

    static func extractAccountInfo(from json: [String: Any]) -> AccountInfo {
        guard let actions = json["actions"] as? [[String: Any]],
              let first = actions.first,
              let openPopup = first["openPopupAction"] as? [String: Any],
              let popup = openPopup["popup"] as? [String: Any],
              let multiPageMenu = (popup["multiPageMenuRenderer"]
                  ?? popup["musicMultiPageMenuRenderer"]) as? [String: Any],
              let header = multiPageMenu["header"] as? [String: Any],
              let activeAccount = header["activeAccountHeaderRenderer"] as? [String: Any] else {
            return AccountInfo(name: "Guest")
        }
        let name = InnerTubeJSON.runsText(activeAccount["accountName"] as? [String: Any]) ?? "Guest"
        let email = InnerTubeJSON.runsText(activeAccount["email"] as? [String: Any])
        let handle = InnerTubeJSON.runsText(activeAccount["channelHandle"] as? [String: Any])
        let thumbnails = (activeAccount["accountPhoto"] as? [String: Any])?["thumbnails"] as? [[String: Any]]
        return AccountInfo(
            name: name,
            email: email,
            channelHandle: handle,
            thumbnailUrl: InnerTubeJSON.lastThumbnailURL(thumbnails),
            channelId: channelAccountId(in: activeAccount),
            isPremium: detectPremiumStatus(in: json, menu: multiPageMenu)
        )
    }

    private static func detectPremiumStatus(in json: [String: Any], menu: [String: Any]) -> Bool? {
        if let sections = menu["sections"] as? [[String: Any]] {
            for section in sections {
                guard let items = (section["multiPageMenuSectionRenderer"] as? [String: Any])?["items"] as? [[String: Any]] else {
                    continue
                }
                for item in items {
                    guard let link = item["compactLinkRenderer"] as? [String: Any] else { continue }
                    let title = (InnerTubeJSON.runsText(link["title"] as? [String: Any]) ?? "").lowercased()
                    let nav = link["navigationEndpoint"] as? [String: Any]
                    let browseId = (nav?["browseEndpoint"] as? [String: Any])?["browseId"] as? String ?? ""
                    let url = ((nav?["urlEndpoint"] as? [String: Any])?["url"] as? String ?? "").lowercased()
                    let iconType = ((link["icon"] as? [String: Any])?["iconType"] as? String ?? "").uppercased()

                    if url.contains("music_premium")
                        || browseId == "FEmusic_unlimited"
                        || title.contains("get music premium")
                        || title.contains("try music premium")
                        || title.contains("get youtube premium") {
                        return false
                    }
                    if iconType == "PAID_MEMBERSHIP"
                        || title.contains("paid membership")
                        || title.contains("premium benefit") {
                        return true
                    }
                }
            }
        }

        if let context = json["responseContext"] as? [String: Any],
           let tracking = context["serviceTrackingParams"] as? [[String: Any]] {
            for entry in tracking {
                guard let params = entry["params"] as? [[String: Any]] else { continue }
                for param in params {
                    guard let key = param["key"] as? String,
                          let value = param["value"] as? String else { continue }
                    if key == "yt_music_premium" || key == "is_premium" {
                        if value == "1" || value.lowercased() == "true" { return true }
                        if value == "0" || value.lowercased() == "false" { return false }
                    }
                }
            }
        }
        return nil
    }

    /// The account header links the viewer's own channel. Its nesting varies
    /// (browse endpoint vs. channel URL), so scan the header subtree for the
    /// first canonical "UC…" channel id.
    private static func channelAccountId(in node: Any) -> String? {
        if let dict = node as? [String: Any] {
            if let browseId = dict["browseId"] as? String, browseId.hasPrefix("UC") {
                return browseId
            }
            if let url = dict["url"] as? String, let range = url.range(of: "/channel/") {
                var id = url[range.upperBound...]
                if let slash = id.firstIndex(of: "/") { id = id[..<slash] }
                if id.hasPrefix("UC") { return String(id) }
            }
            for value in dict.values {
                if let id = channelAccountId(in: value) { return id }
            }
        } else if let array = node as? [Any] {
            for value in array {
                if let id = channelAccountId(in: value) { return id }
            }
        }
        return nil
    }

    // MARK: - Likes

    func like(
        videoId: String,
        client: YouTubeClient? = nil,
        locale: YouTubeLocale? = nil
    ) async throws -> [String: Any] {
        let body: [String: Any] = [
            "context": contextDict(client: client, locale: locale),
            "target": ["videoId": videoId]
        ]
        return try await post(endpoint: "like/like", body: body, client: client)
    }

    func unlike(
        videoId: String,
        client: YouTubeClient? = nil,
        locale: YouTubeLocale? = nil
    ) async throws -> [String: Any] {
        let body: [String: Any] = [
            "context": contextDict(client: client, locale: locale),
            "target": ["videoId": videoId]
        ]
        return try await post(endpoint: "like/removelike", body: body, client: client)
    }

    func dislike(
        videoId: String,
        client: YouTubeClient? = nil,
        locale: YouTubeLocale? = nil
    ) async throws -> [String: Any] {
        let body: [String: Any] = [
            "context": contextDict(client: client, locale: locale),
            "target": ["videoId": videoId]
        ]
        return try await post(endpoint: "like/dislike", body: body, client: client)
    }

    /// Rates a playlist/album — this is what YouTube Music's
    /// "Save to library" / "Remove from library" actions call.
    /// `rating` is `LIKE` (save), `INDIFFERENT` (remove), or `DISLIKE`.
    func ratePlaylist(
        playlistId: String,
        rating: String,
        client: YouTubeClient? = nil,
        locale: YouTubeLocale? = nil
    ) async throws -> [String: Any] {
        let endpoint: String
        switch rating {
        case "INDIFFERENT": endpoint = "like/removelike"
        case "DISLIKE": endpoint = "like/dislike"
        default: endpoint = "like/like"
        }
        let body: [String: Any] = [
            "context": contextDict(client: client, locale: locale),
            "target": ["playlistId": playlistId]
        ]
        return try await post(endpoint: endpoint, body: body, client: client)
    }

    // MARK: - Comments

    /// Posts a top-level comment. `params` is the server-issued
    /// `createCommentParams` parsed from the comments header's simplebox —
    /// it embeds the video id, so there is no separate target field. The
    /// response carries the created comment under `actions[0].createCommentAction`,
    /// or a `showErrorAction` on failure.
    func createComment(
        params: String,
        text: String,
        client: YouTubeClient? = nil,
        locale: YouTubeLocale? = nil
    ) async throws -> [String: Any] {
        let body: [String: Any] = [
            "context": contextDict(client: client, locale: locale),
            "createCommentParams": params,
            "commentText": text
        ]
        return try await post(endpoint: "comment/create_comment", body: body, client: client, retryPolicy: .singleAttempt)
    }

    /// Votes on a comment (like/unlike/dislike/undislike) by replaying a
    /// server-issued action token parsed from the comments payload's
    /// toolbar surface (`performCommentActionEndpoint.action`). The response
    /// carries no framework updates, so callers update their state locally
    /// after checking `actionResults[0].status == "STATUS_SUCCEEDED"`.
    func performCommentAction(
        action: String,
        client: YouTubeClient? = nil,
        locale: YouTubeLocale? = nil
    ) async throws -> [String: Any] {
        let body: [String: Any] = [
            "context": contextDict(client: client, locale: locale),
            "actions": [action]
        ]
        return try await post(endpoint: "comment/perform_comment_action", body: body, client: client, retryPolicy: .singleAttempt)
    }

    /// Edits an existing comment: replays the server-issued
    /// `updateCommentParams` from the comment's Edit menu item together
    /// with the new text. The response carries `actionResults` like
    /// `perform_comment_action`; check for `STATUS_SUCCEEDED`.
    func updateComment(
        params: String,
        text: String,
        client: YouTubeClient? = nil,
        locale: YouTubeLocale? = nil
    ) async throws -> [String: Any] {
        let body: [String: Any] = [
            "context": contextDict(client: client, locale: locale),
            "updateCommentParams": params,
            "commentText": text
        ]
        return try await post(endpoint: "comment/update_comment", body: body, client: client, retryPolicy: .singleAttempt)
    }

    /// Opens the comment abuse-report panel. `params` is the Report menu
    /// item's `showEngagementPanelEndpoint.globalConfiguration.params`.
    /// Works signed-out (YouTube gates the actual submission instead); the
    /// response carries the reason list plus a `flowStateEntity`.
    func abuseReportPanel(
        params: String,
        client: YouTubeClient? = nil,
        locale: YouTubeLocale? = nil
    ) async throws -> [String: Any] {
        let body: [String: Any] = [
            "context": contextDict(client: client, locale: locale),
            "panelId": "PAabuse_report",
            "params": params
        ]
        return try await post(endpoint: "get_panel", body: body, client: client)
    }

    /// Advances the abuse-report flow one step (`reason → details →
    /// confirmation`). `flowState` is the full entity from `get_panel` /
    /// the previous response, mutated with the chosen `reasonKey` and
    /// optional `userComments`; the server requires `reasonKey` (400
    /// INVALID_ARGUMENT without it).
    func abuseReportFlow(
        flowState: [String: Any],
        flowStateEntityKey: String,
        flowId: String,
        targetId: String,
        client: YouTubeClient? = nil,
        locale: YouTubeLocale? = nil
    ) async throws -> [String: Any] {
        let body: [String: Any] = [
            "context": contextDict(client: client, locale: locale),
            "flowId": flowId,
            "targetId": targetId,
            "flowState": flowState,
            "flowStateEntityKey": flowStateEntityKey
        ]
        return try await post(endpoint: "flow", body: body, client: client)
    }

    // MARK: - Transcripts

    /// Transcript segments for a video. `params` is the transcript
    /// continuation token from the watch `next` response's transcript button.
    /// `poToken` is needed by recent YouTube builds (FAILED_PRECONDITION
    /// otherwise); mint one with `PoTokenGenerator`.
    func transcript(
        params: String,
        poToken: String? = nil,
        client: YouTubeClient? = nil,
        locale: YouTubeLocale? = nil
    ) async throws -> [String: Any] {
        var body: [String: Any] = [
            "context": contextDict(client: client, locale: locale),
            "params": params
        ]
        if let poToken {
            body["serviceIntegrityDimensions"] = ["poToken": poToken]
        }
        return try await post(endpoint: "get_transcript", body: body, client: client)
    }

    // MARK: - Library mutations

    /// Library add/remove tokens.
    func feedback(
        tokens: [String],
        client: YouTubeClient? = nil,
        locale: YouTubeLocale? = nil
    ) async throws -> [String: Any] {
        let body: [String: Any] = [
            "context": contextDict(client: client, locale: locale),
            "feedbackTokens": tokens
        ]
        return try await post(endpoint: "feedback", body: body, client: client)
    }

    /// Add, remove, or reorder playlist videos.
    func editPlaylist(
        playlistId: String,
        actions: [[String: Any]],
        client: YouTubeClient? = nil,
        locale: YouTubeLocale? = nil
    ) async throws -> [String: Any] {
        let body: [String: Any] = [
            "context": contextDict(client: client, locale: locale),
            "playlistId": playlistId,
            "actions": actions
        ]
        return try await post(endpoint: "browse/edit_playlist", body: body, client: client)
    }

    /// Create a new playlist.
    func createPlaylist(
        title: String,
        description: String? = nil,
        client: YouTubeClient? = nil,
        locale: YouTubeLocale? = nil
    ) async throws -> [String: Any] {
        var body: [String: Any] = [
            "context": contextDict(client: client, locale: locale),
            "title": title
        ]
        if let description { body["description"] = description }
        return try await post(endpoint: "playlist/create", body: body, client: client)
    }

    /// Delete a playlist.
    func deletePlaylist(
        playlistId: String,
        client: YouTubeClient? = nil,
        locale: YouTubeLocale? = nil
    ) async throws -> [String: Any] {
        let body: [String: Any] = [
            "context": contextDict(client: client, locale: locale),
            "playlistId": playlistId
        ]
        return try await post(endpoint: "playlist/delete", body: body, client: client)
    }

    // MARK: - Subscriptions

    func subscribe(
        channelId: String,
        client: YouTubeClient? = nil,
        locale: YouTubeLocale? = nil
    ) async throws -> [String: Any] {
        let body: [String: Any] = [
            "context": contextDict(client: client, locale: locale),
            "channelIds": [channelId]
        ]
        return try await post(endpoint: "subscription/subscribe", body: body, client: client)
    }

    func unsubscribe(
        channelId: String,
        client: YouTubeClient? = nil,
        locale: YouTubeLocale? = nil
    ) async throws -> [String: Any] {
        let body: [String: Any] = [
            "context": contextDict(client: client, locale: locale),
            "channelIds": [channelId]
        ]
        return try await post(endpoint: "subscription/unsubscribe", body: body, client: client)
    }

    // MARK: - Playback tracking

    struct PlaybackHistorySession: Sendable {
        public let cpn: String
        public let watchtimeUrl: String?
        public let durationSeconds: Int?
    }

    func registerPlayback(
        trackingUrl: String,
        playlistId: String? = nil,
        client: YouTubeClient? = nil,
        cpn: String? = nil,
        extraQueryItems: [URLQueryItem] = []
    ) async throws {
        let client = client ?? config.defaultClient
        guard let request = RequestBuilder.buildPlaybackTrackingRequest(
            config: config,
            trackingUrl: trackingUrl,
            client: client,
            auth: auth,
            playlistId: playlistId,
            cpn: cpn,
            extraQueryItems: extraQueryItems
        ) else {
            SwiftyTubeLog.error("Failed to build playback tracking request")
            throw InnerTubeError.invalidResponse
        }
        let (data, http) = try await HttpClient.data(for: request, session: session)
        guard (200 ... 299).contains(http.statusCode) else {
            SwiftyTubeLog.error("Playback tracking HTTP \(http.statusCode)")
            throw InnerTubeError.httpError(statusCode: http.statusCode, data: data)
        }
        SwiftyTubeLog.debug("Playback registered - status=\(http.statusCode) bytes=\(data.count)")
    }

    /// Registers a song play with YouTube Music's watch history using an
    /// authenticated `WEB_REMIX` `/player` call so the tracking URLs match the
    /// active user session and client identity, then sends both the initial
    /// `playback` beacon and a `watchtime` progress ping.
    func reportPlaybackToHistory(
        videoId: String,
        playedSeconds: TimeInterval,
        playlistId: String? = nil,
        fallbackTrackingUrl: String? = nil
    ) async throws -> PlaybackHistorySession {
        let client = YouTubeClient.webRemix
        let cpn = RequestBuilder.randomCpn()

        var playbackUrl: String?
        var watchtimeUrl: String?
        var durationSeconds: Int?

        if let response: PlayerResponse = try? await playerResponse(
            videoId: videoId,
            playlistId: playlistId,
            client: client
        ) {
            playbackUrl = response.playbackTracking?.videostatsPlaybackUrl?.baseUrl
            watchtimeUrl = response.playbackTracking?.videostatsWatchtimeUrl?.baseUrl
            durationSeconds = response.videoDetails?.lengthSeconds.flatMap(Int.init)
        }

        if playbackUrl == nil {
            playbackUrl = fallbackTrackingUrl
        }
        guard let playbackUrl else {
            throw InnerTubeError.invalidResponse
        }

        var playbackExtras: [URLQueryItem] = [URLQueryItem(name: "rtn", value: "0")]
        if let durationSeconds, durationSeconds > 0 {
            playbackExtras.append(URLQueryItem(name: "len", value: "\(durationSeconds)"))
        }
        try await registerPlayback(
            trackingUrl: playbackUrl,
            playlistId: playlistId,
            client: client,
            cpn: cpn,
            extraQueryItems: playbackExtras
        )

        if let watchtimeUrl {
            try? await registerWatchtime(
                trackingUrl: watchtimeUrl,
                cpn: cpn,
                startSeconds: 0,
                endSeconds: playedSeconds,
                durationSeconds: durationSeconds,
                state: "playing",
                isFinal: false,
                playlistId: playlistId,
                client: client
            )
        }

        return PlaybackHistorySession(
            cpn: cpn,
            watchtimeUrl: watchtimeUrl,
            durationSeconds: durationSeconds
        )
    }

    func registerWatchtime(
        trackingUrl: String,
        cpn: String,
        startSeconds: TimeInterval,
        endSeconds: TimeInterval,
        durationSeconds: Int? = nil,
        state: String = "paused",
        isFinal: Bool = true,
        playlistId: String? = nil,
        client: YouTubeClient? = nil
    ) async throws {
        let clampedStart = max(0, startSeconds)
        let clampedEnd = max(clampedStart, endSeconds)
        var extras: [URLQueryItem] = [
            URLQueryItem(name: "st", value: String(format: "%.3f", clampedStart)),
            URLQueryItem(name: "et", value: String(format: "%.3f", clampedEnd)),
            URLQueryItem(name: "cmt", value: String(format: "%.3f", clampedEnd)),
            URLQueryItem(name: "state", value: state)
        ]
        if isFinal {
            extras.append(URLQueryItem(name: "final", value: "1"))
        }
        if let durationSeconds, durationSeconds > 0 {
            extras.append(URLQueryItem(name: "len", value: "\(durationSeconds)"))
        }
        try await registerPlayback(
            trackingUrl: trackingUrl,
            playlistId: playlistId,
            client: client ?? .webRemix,
            cpn: cpn,
            extraQueryItems: extras
        )
    }
}
