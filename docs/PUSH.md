# Push notifications

Parity target: artsky's web push (see `PUSH_NOTIFICATIONS.md` in the artsky repo), which requires a
self-hosted backend that polls Bluesky and delivers web push via VAPID. The same is true on iOS —
**real push needs a server + APNs**; there is no serverless way to get pushed Bluesky notifications.

## What works today without a server

- The Notifications tab polls `app.bsky.notification.listNotifications` on open and marks seen.
- Unread counts come from `getUnreadCount`.

## What a backend would add (same architecture as artsky's)

```
AppleSky ──registers device token──▶ Backend ──polls──▶ Bluesky API
   ▲                                    │
   └────────── APNs push ◀──────────────┘
```

1. App registers for remote notifications, sends the APNs device token + session DID to the backend.
2. Backend polls `listNotifications` per registered account (or uses the firehose/Jetstream).
3. New notifications → APNs alert with the notification reason/author; deep link into the app.

Client-side hooks to add when a backend exists: `UNUserNotificationCenter` authorization,
`didRegisterForRemoteNotificationsWithDeviceToken`, and a deep-link route into
`Destination.post` / `.profile`.

An intermediate no-server option is **BGAppRefreshTask**: schedule background refresh, check
`getUnreadCount`, and post a *local* notification. iOS schedules these opportunistically (typically
a few times a day), so it's a best-effort substitute, not real push.
