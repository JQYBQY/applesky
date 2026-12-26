# Performance regression checks

Use the same hardware, build configuration and dataset on both revisions. Keep cold and warm launches separate. Record the revision, device, OS, power mode, connection type and number of samples. Compare the median and slowest runs. Measure the cost of a change as well as its benefit.

## Repeatable checks

On an Apple silicon Mac with Xcode, run the logic suite with an isolated temporary home and test Keychain names. Ten passes reuse one compilation and stop at the first failure.

~~~sh
python3 -B scripts/test_catalyst.py --repeat 10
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
