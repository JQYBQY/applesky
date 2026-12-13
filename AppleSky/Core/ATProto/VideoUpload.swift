import Foundation

/// Video posting (`app.bsky.video.*`).
///
/// Videos don't go to the PDS like image blobs do. They go to Bluesky's video service, which
/// wants its own short-lived service auth token, transcodes asynchronously, and hands back a
/// blob ref once the job finishes. Four steps: mint a token, upload, poll, embed.
enum VideoUpload {
    static let serviceDid = "did:web:video.bsky.app"
    static let service = URL(string: "https://video.bsky.app")!

    struct JobStatus: Decodable, Sendable {
        var jobId: String
        var did: String?
        var state: String
        var progress: Int?
        var blob: JSONValue?
        var error: String?
        var message: String?

        var isComplete: Bool { state == "JOB_STATE_COMPLETED" }
        var isFailed: Bool { state == "JOB_STATE_FAILED" }
    }

    struct JobResponse: Decodable, Sendable { var jobStatus: JobStatus }

    struct Limits: Decodable, Sendable {
        var canUpload: Bool?
        var remainingDailyVideos: Int?
        var remainingDailyBytes: Int?
        var message: String?
        var error: String?
    }

    enum UploadError: LocalizedError {
        case notSignedIn
        case rejected(String)
        case timedOut
        case noBlob

        var errorDescription: String? {
            switch self {
            case .notSignedIn: "Sign in to post video."
            case .rejected(let m): m
            case .timedOut: "The video is still processing. Try posting again in a minute."
            case .noBlob: "The video service finished but returned no video."
            }
        }
    }

    /// Uploads and waits for transcoding, reporting 0...1 progress as it goes.
    /// Returns the blob ref to drop into an `app.bsky.embed.video`.
    @MainActor
    static func upload(_ session: SessionStore, file: URL, filename: String,
                       progress: @escaping @MainActor (Double) -> Void) async throws -> JSONValue {
        guard let did = session.activeDid else { throw UploadError.notSignedIn }

        let token = try await session.withAuthRetry { t in
            try await BskyAPI.serviceAuth(t, aud: serviceDid, lxm: "app.bsky.video.uploadVideo")
        }
        let authed = XRPCTransport(service: service, accessToken: token)

        progress(0.05)
        let started: JobResponse
        do {
            started = try await authed.uploadFile("app.bsky.video.uploadVideo", fileURL: file,
                                                  mimeType: "video/mp4",
                                                  params: ["did": did, "name": filename])
        } catch let e as XRPCError {
            // An already-uploaded identical file comes back as a conflict carrying the job.
            if e.status == 409, let id = e.message, id.contains("already_exists") {
                throw UploadError.rejected("That video was already uploaded.")
            }
            throw UploadError.rejected(e.message ?? e.code ?? "The video service refused the upload.")
        }

        var job = started.jobStatus
        if job.isComplete, let blob = job.blob { return blob }

        // Transcoding: poll for up to ~3 minutes. getJobStatus is public, no auth needed.
        let poller = XRPCTransport(service: service)
        for _ in 0..<90 {
            try await Task.sleep(for: .seconds(2))
            do {
                let next: JobResponse = try await poller.get("app.bsky.video.getJobStatus",
                                                             params: ["jobId": job.jobId])
                job = next.jobStatus
            } catch let error as XRPCError where error.status == 429 || error.status == 503 {
                throw error
            } catch {
                try Task.checkCancellation()
                continue
            }
            // Upload is a fifth of the work, transcoding the rest — keeps the bar honest.
            progress(0.2 + 0.8 * Double(job.progress ?? 0) / 100)
            if job.isFailed { throw UploadError.rejected(job.message ?? job.error ?? "Transcoding failed.") }
            if job.isComplete {
                guard let blob = job.blob else { throw UploadError.noBlob }
                progress(1)
                return blob
            }
        }
        throw UploadError.timedOut
    }

    /// Daily quota check, so the composer can say "no video posts left today" before a long upload.
    @MainActor
    static func limits(_ session: SessionStore) async -> Limits? {
        guard session.activeDid != nil else { return nil }
        guard let token = try? await session.withAuthRetry({ t in
            try await BskyAPI.serviceAuth(t, aud: serviceDid, lxm: "app.bsky.video.getUploadLimits")
        }) else { return nil }
        return try? await XRPCTransport(service: service, accessToken: token)
            .get("app.bsky.video.getUploadLimits")
    }
}

extension BskyAPI {
    /// Short-lived token scoped to one method on one service (`com.atproto.server.getServiceAuth`).
    static func serviceAuth(_ t: XRPCTransport, aud: String, lxm: String,
                            lifetime: TimeInterval = 30 * 60) async throws -> String {
        struct R: Decodable { var token: String }
        let exp = String(Int(Date().addingTimeInterval(lifetime).timeIntervalSince1970))
        let r: R = try await t.get("com.atproto.server.getServiceAuth",
                                   params: ["aud": aud, "lxm": lxm, "exp": exp])
        return r.token
    }
}
