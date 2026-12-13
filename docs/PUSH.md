# AppleSky alerts

## On this iPhone

Open **Settings → Notifications → Background alerts** and allow notifications. The switch defaults to off for each account on each device. Expand a category to change the list, alert or audience preferences on your Bluesky account. Those preferences sync across clients.

AppleSky uses [Background App Refresh](https://developer.apple.com/documentation/backgroundtasks/choosing-background-strategies-for-your-app) and [local notifications](https://developer.apple.com/documentation/usernotifications/scheduling-a-notification-locally-from-your-app). It requests a refresh no sooner than 30 minutes later. iOS controls the actual timing and can skip checks entirely. Low Power Mode, force-quitting the app and disabling Background App Refresh can prevent delivery. Opening Notifications still loads the list directly.

- Only the active account gets checked. No extra server, billing account or exported sign-in credentials are needed.
- Each check reads the account preferences, then requests up to 30 matching notifications if any categories have both list and alerts enabled. The background check never marks activity seen.
- AppleSky shows one generic alert for new unread activity. The lock screen message omits handles and post text. A per-account timestamp suppresses repeats and excludes activity predating opt-in. A tap opens Notifications for the matching active account.
- The app and the local signing template both need the fetch background mode and the permitted task identifier named in the app project. Existing audio support stays enabled.

## Remote delivery options

Apple's [capability table](https://developer.apple.com/help/account/reference/supported-capabilities-ios/) allows background modes for free personal signing. The current Personal Team provisioning profile lacks the push entitlement [required for native APNs registration](https://developer.apple.com/documentation/usernotifications/registering-your-app-with-apns). A Cloudflare Worker cannot change that requirement.

[Web Push on iOS](https://webkit.org/blog/13878/web-push-for-web-apps-on-ios-and-ipados/) works without Apple Developer Program membership for a separate Home Screen web app. It would need its own permissions, subscription and sender. Using [Workers Free](https://developers.cloudflare.com/workers/platform/limits/) for that sender would still require a way to obtain authorized activity. No web companion, cloud service or paid plan is configured.
