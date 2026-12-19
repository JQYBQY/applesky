import Foundation

// Rules mirrored from social-app/src/features/editPost and atproto's post-edit validator.
enum PostEditError: LocalizedError {
    case changed, expired, tooNew, facets, invalid, unconfirmed

    var errorDescription: String? {
        switch self {
        case .changed: "This post changed. Close the editor and refresh the post."
        case .expired: "Posts can be edited once within five minutes."
        case .tooNew: "Your account needs to be at least seven days old to edit a post."
        case .facets: "Keep the original links, tags and mentions in their original order."
        case .invalid: "Check the text, languages and image descriptions before saving."
        case .unconfirmed: "Your server saved this edit, but Bluesky hasn't confirmed it. Refresh the post later."
        }
    }
}

struct PostEditDraft: Equatable, Sendable {
    var text: String
    var languages: String
    var alts: [String]
    var warnings: Set<String>

    static let labels = ["porn", "sexual", "nudity", "graphic-media"]

    static func eligible(_ post: PostView, owner: String?, now: Date = Date()) -> Bool {
        guard let owner, owner == post.author.did, let at = ATUri(post.uri), at.did == owner,
              at.uri == post.uri, at.collection == "app.bsky.feed.post", !at.rkey.isEmpty,
              !post.cid.isEmpty, post.editedAt == nil, let date = post.indexedAt.flatMap(parseISODate)
        else { return false }
        let elapsed = now.timeIntervalSince(date)
        return elapsed >= -30 && elapsed < 300
    }

    static func accountAllowed(_ created: String?, now: Date = Date()) -> Bool {
        guard let date = created.flatMap(parseISODate) else { return true }
        return now.timeIntervalSince(date) >= 7 * 86400
    }

    static func imageKey(_ media: JSONValue) -> String? {
        switch media["$type"]?.stringValue {
        case "app.bsky.embed.images": "images"
        case "app.bsky.embed.gallery": "items"
        default: nil
        }
    }

    static func media(_ record: JSONValue) -> JSONValue {
        let embed = record["embed"] ?? .null
        return embed["$type"]?.stringValue == "app.bsky.embed.recordWithMedia" ? embed["media"] ?? .null : embed
    }

    static func allowsWarnings(_ record: JSONValue) -> Bool {
        if let labels = record["labels"], labels["$type"]?.stringValue != "com.atproto.label.defs#selfLabels" {
            return false
        }
        let media = media(record)
        return imageKey(media) != nil || ["app.bsky.embed.video", "app.bsky.embed.external"].contains(media["$type"]?.stringValue ?? "")
    }

    init(record: JSONValue) {
        text = record["text"]?.stringValue ?? ""
        languages = record["langs"]?.arrayValue?.compactMap(\.stringValue).joined(separator: ", ") ?? ""
        let media = Self.media(record)
        alts = media[Self.imageKey(media) ?? ""]?.arrayValue?.compactMap { $0["alt"]?.stringValue } ?? []
        warnings = Set(record["labels"]?["values"]?.arrayValue?.compactMap { $0["val"]?.stringValue } ?? [])
    }

    /// Move UTF-8 ranges while keeping each facet's original features, including
    /// shortened link targets, mention DIDs and unknown extension fields.
    static func movedFacets(_ facets: [JSONValue], from old: String, to new: String) throws -> [JSONValue] {
        let bytes = Array(old.utf8)
        var start = new.startIndex
        return try facets.map { facet in
            guard var object = facet.objectValue, var index = object["index"]?.objectValue,
                  case let .int(a) = index["byteStart"], case let .int(b) = index["byteEnd"],
                  a >= 0, b > a, b <= bytes.count, let token = String(bytes: bytes[a..<b], encoding: .utf8),
                  let range = new.range(of: token, options: .literal, range: start..<new.endIndex)
            else { throw PostEditError.facets }
            let offset = new[..<range.lowerBound].utf8.count
            index["byteStart"] = .int(offset)
            index["byteEnd"] = .int(offset + token.utf8.count)
            start = range.upperBound
            object["index"] = .object(index)
            return .object(object)
        }
    }

    func applying(to record: JSONValue) throws -> JSONValue {
        let original = Self(record: record)
        guard var object = record.objectValue, object["$type"]?.stringValue == "app.bsky.feed.post",
              original != self, text.count <= 300, text.utf8.count <= 3000,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || object["embed"] != nil,
              alts.count == original.alts.count, warnings.isSuperset(of: original.warnings)
        else { throw PostEditError.invalid }
        if text != original.text {
            object["text"] = .string(text)
            if let facets = object["facets"]?.arrayValue {
                object["facets"] = .array(try Self.movedFacets(facets, from: original.text, to: text))
            }
        }
        if languages != original.languages {
            let langs = languages.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            guard langs.count <= 3, langs.allSatisfy({
                $0.range(of: "^[A-Za-z]{2,8}(-[A-Za-z0-9]{1,8})*$", options: .regularExpression) != nil
            }) else { throw PostEditError.invalid }
            object["langs"] = langs.isEmpty ? nil : .array(langs.map(JSONValue.string))
        }
        if alts != original.alts {
            let media = Self.media(record)
            guard var embed = record["embed"]?.objectValue, var payload = media.objectValue,
                  let key = Self.imageKey(media), let items = payload[key]?.arrayValue else { throw PostEditError.invalid }
            var iterator = alts.makeIterator()
            payload[key] = .array(try items.map { item in
                guard var image = item.objectValue, image["alt"]?.stringValue != nil else { return item }
                guard let alt = iterator.next(), alt.count <= 2000 else { throw PostEditError.invalid }
                image["alt"] = .string(alt)
                return .object(image)
            })
            if embed["$type"]?.stringValue == "app.bsky.embed.recordWithMedia" {
                embed["media"] = .object(payload)
                object["embed"] = .object(embed)
            } else { object["embed"] = .object(payload) }
        }
        if warnings != original.warnings {
            let added = warnings.subtracting(original.warnings)
            guard Self.allowsWarnings(record), added.isSubset(of: Self.labels) else { throw PostEditError.invalid }
            var labels = object["labels"]?.objectValue ?? ["$type": .string("com.atproto.label.defs#selfLabels")]
            let old = labels["values"]?.arrayValue ?? []
            labels["values"] = .array(old + added.sorted().map { .object(["val": .string($0)]) })
            object["labels"] = .object(labels)
        }
        guard object != record.objectValue else { throw PostEditError.invalid }
        return .object(object)
    }
}

extension BskyAPI {
    static func versions(_ t: XRPCTransport, uri: String) async throws -> [PostView] {
        struct History: Decodable, Sendable { let uri: String; let versions: [PostView] }
        let result: History = try await t.get("app.bsky.feed.getPostVersions", params: ["uri": uri])
        guard result.uri == uri, !result.versions.isEmpty, result.versions.allSatisfy({ $0.uri == uri }) else {
            throw PostEditError.changed
        }
        return result.versions
    }

    static func original(_ t: XRPCTransport, post: PostView, owner: String) async throws -> JSONValue {
        guard PostEditDraft.eligible(post, owner: owner), let at = ATUri(post.uri) else { throw PostEditError.expired }
        let current = try await record(t, repo: owner, collection: at.collection, rkey: at.rkey)
        guard current.uri == post.uri, current.cid == post.cid,
              current.value["$type"]?.stringValue == at.collection else { throw PostEditError.changed }
        return current.value
    }

    static func edit(_ t: XRPCTransport, post: PostView, owner: String, draft: PostEditDraft) async throws -> String {
        struct Write: Encodable, Sendable {
            let repo, collection, rkey, swapRecord: String
            let record: JSONValue
        }
        let original = try await original(t, post: post, owner: owner)
        let updated = try draft.applying(to: original)
        try Task.checkCancellation()
        guard PostEditDraft.eligible(post, owner: owner), let at = ATUri(post.uri) else { throw PostEditError.expired }
        do {
            let output: CreateRecordResponse = try await t.post("com.atproto.repo.putRecord",
                input: Write(repo: owner, collection: at.collection, rkey: at.rkey, swapRecord: post.cid, record: updated))
            guard output.uri == post.uri, !output.cid.isEmpty, output.cid != post.cid else { throw PostEditError.unconfirmed }
            return output.cid
        } catch let error as XRPCError where error.code == "InvalidSwap" {
            throw PostEditError.changed
        }
    }
}
