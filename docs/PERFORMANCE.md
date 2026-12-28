# Performance regression checks

Use the same hardware, build configuration and dataset on both revisions. Keep cold and warm launches separate. Record the revision, device, OS, power mode, connection type and number of samples. Compare the median and slowest runs. Measure the cost of a change as well as its benefit.

## Choose checks for the change

- **Small UI changes** such as spacing, labels or icons only need a build and installation. Check the affected screen when available.
- **Bug fixes** get focused tests for the affected behavior. For example, run `python3 -B scripts/test_catalyst.py --filter FeedStoreTests` for a feed mixer fix. Use a focused simulator test for a window or gesture bug.
- **Major features and performance changes** get the full script and Catalyst suites, plus the iPhone simulator checks. Run each suite once unless investigating an intermittent problem.
- **Documentation and automation changes** only need validation of the affected files.

The [AppleSky regression checks](../.github/workflows/performance.yml) workflow runs only when started manually. To request an additional hosted check, select **Actions → AppleSky regression checks → Run workflow** on GitHub.

## Repeatable checks

On an Apple silicon Mac with Xcode, run the logic suite with an isolated temporary home and test Keychain names. For intermittent failures, add `--repeat 10` to reuse one compilation and stop at the first failure.

~~~sh
python3 -B scripts/test_catalyst.py
python3 -B -m unittest discover -s scripts -p 'test_*.py'
~~~

Use an expendable simulator for UI smoke tests. Their launch arguments reset preferences. The Catalyst suite excludes the window-backed menu test.

| Surface | Regression to reproduce | What to verify |
| --- | --- | --- |
| Reels | Start at the first post of 60, then paginate or switch to another feed of equal length. | Every forward position accepts the bounded preview window. Replacing the feed drops old work. A detached view, low power, content restrictions and network policy still limit requests. |
| Reels auto-advance | End playback while loading more rows, then change the current post. | Advance only if the original row still owns playback and its index matches. Try a manual swipe and a scrub during loading. |
| Thread replies | Insert a reply under a parent nested 16 levels deep. Repeat the insert and hydrate its media. | A single search visits each branch at most once. Preserve sibling identity, the original tree and the parent count on a duplicate. |
| Related posts | Compare 31 and 32 letters using Japanese, decomposed accents and four-byte letters. | Keep media matches even when captions are too short. Measure short and long text separately. |
| Menus | Open and dismiss the menu twice on a pushed page. | The menu stays under the owning controller, the trigger remains accessible and a scroll dismisses it. |
| Playback audio | Start outside music, scroll muted previews, play a clip with audio, then pause, mute or leave. | Muted previews leave outside audio alone. Audible playback releases the session on each exit path. |

## Measuring the device experience

Use a Release build and [Instruments for SwiftUI](https://developer.apple.com/documentation/Xcode/understanding-and-improving-swiftui-performance) to capture hitches, long view updates and main-thread stalls. Collect first visible poster and first moving frame separately, bytes fetched, cancelled work, peak memory and audio transitions. Include rapid direction changes, a large account, a constrained network and a disconnect.

A preview eligibility count measures scheduling coverage. A timed tree insertion measures CPU work. Neither establishes frame rate or end-to-end latency. Keep the tests independent of wall-clock thresholds because runner performance varies.

## Next measurements

- Count requests and decoded bytes for opening Share with a long conversation history. A changed conversation revision can require reading multiple pages to rank recipients. Check deletions, blocked peers and account switches before introducing incremental counts.
- Measure Forum vote refreshes as the feed grows. Preserve the five-minute freshness check, cancellation and visibility policy. Compare request counts with actual index support before batching.
- Compare script and workflow durations separately. The scheduled discovery job publishes a public catalog. Its runtime does not measure iOS build or test performance.

## Reels investigation on revision 12cf609

In an iPhone 12 Animation Hitches recording of forward and backward swipes, six main-thread hangs lasted 764–808 ms. Matching the blocked thread intervals with the context-switch samples identified six synchronous AVAudioSession deactivations of 637–697 ms each. Five started when the next player took focus. One started during teardown of the previous page. Thermal state stayed nominal. Surface swap counts also include idle time and video surfaces, so they cannot establish scrolling FPS.

The fix transfers an active audio session between audible Reels. When the old page leaves first, allow up to 100 ms for a claim. A pause, mute or interruption of the owner releases immediately. When no player claims the session, iOS can still take time to finish deactivation. Recheck with other audio playing and with a photo between videos. Compare the counts of blocked audio calls per audible handoff. Keep recordings private.

### Partial follow-up on build 196

The sound-on recording transferred with a malformed end marker. An offline copy with the invalid marker treated as padding yielded 3.77 seconds of events. The app main thread had three potential interaction delays, approximately 45, 67 and 71 ms. The two waits longer than 100 ms were idle run-loop waits. The partial data includes scrolling and player work, but does not establish the number of completed audible transitions. Do not use it for before-and-after speedup or FPS claims. Check rendering transactions and player item creation in a longer repeat alongside audio deactivation.

### Repeatable workload checks

- Alternate the order of teardown and activation across 100 player changes. Expect a single activation until exit. Include a failed activation, a delayed claim, automatic advance, mute and interruption.
- Move through 10,000 tentative page IDs. Observing just the motion flag should only trigger at the change of motion state. Changing one carousel should leave observers of another untouched.
- Fill both parked slots with network lookahead disabled and reverse to the oldest URL. Check the player identity and playhead. Simulate pressure and confirm the foreground item stays attached.
- The 27-link Forum fixture includes a duplicated deleted vote. It previously needed 27 resolutions. Expect two with newest-first evaluation. A different voter or a newer record on a later page must still be considered.
- With full pages, the 5,000-message Share fixture takes 50 page reads versus 100 previously. This measures pagination only. A revision change can include older deletions, so the app still rescans that conversation. Do not retain message bodies or assume the latest message proves the rest are unchanged.
- Exercise navigation checkpoint ordering across background saves, account changes and explicit resets. The device trace also showed foreground atomic writes during paging.

The manual regression workflow reuses one Catalyst build for three isolated passes and records compile time, median test time and the slowest pass. Deterministic workload checks fail the run on a regression. Hardware-sensitive durations are informational. The hosted iPhone checks cover a smaller set of window, playback and browser interactions. A full-device pass is still needed for display timing, sustained memory, power use, decoder startup and cold launches.
